"""Real Bash edits, sealed receipts, full PTY repaints and both headless modes. Run via container.sh or namespace.sh."""
import json
import os
import pathlib
import re
import subprocess
import sys
import termios
import threading

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, outputs, project, setup, tool, users
from w3_recovery import event, plain


CAP = ['--context-window', '922000']
GOLD = '246;193;119'
PROMPTS = ['ORIGINAL', 'COMPRESS', 'REVISE']
# The second edit rewrites a user without changing its count AND drops a different user.
EDIT = '''import json, os, pathlib, sys
p = pathlib.Path(os.environ['HANU_CONTEXT_FILE'])
rows = [json.loads(line) for line in p.read_text().splitlines()]
if sys.argv[1] == 'compress':
    rows = [rows[0], rows[-1], dict(kind='note', text='short summary')]
    print('REAL-OUTPUT')
else:
    assert rows.pop(0)['text'] == 'ORIGINAL'
    for r in rows:
        if r['kind'] == 'user':
            r['text'] = 'REPLACED'
        if r['kind'] == 'tool_output':
            r['output'] = 'FORGED'
tmp = p.with_suffix('.tmp')
tmp.write_text(''.join(json.dumps(row, sort_keys=True) + '\\n' for row in rows))
tmp.replace(p)
'''


def frame(t, title='Hanu', width=None):
    # Never match a prior diff: resizing forces vaxis to redraw every cell, and
    # the screen is read only after that repaint. raw holds the bytes since the resize.
    # By default grow by one column (at least to 110): a wider screen keeps the inline
    # region and repaints it in place; a narrower one leaves the old rows above it.
    cols = termios.tcgetwinsize(t.fd)[1]
    width = width or max(110, cols + 1)
    rule = '─' * width
    def full(text):
        if title == 'Hanu':
            c = max((i for i, row in enumerate(text) if row.startswith('❯')), default=0)
            last = max((i for i, row in enumerate(text) if row), default=0)
            return 0 < c and c + 2 == last and text[last].startswith('◆') and text[c - 1] == text[c + 1] == rule
        return title in text[0] and text[1] == rule
    raw, text = t.repaint(48, width, full)
    return raw, '\n'.join(text), next(row for row in reversed(text) if row)


def context(t):
    at = t.submit('/context', None)
    t.until(at, [b'i raw'])
    at = len(t.raw)
    os.write(t.fd, b'i')
    t.until(at, [b'head #'])
    _, text, _ = frame(t, 'Context')
    at = len(t.raw)
    os.write(t.fd, b'q')
    t.until(at, [b'Hanu'])
    return text


def warning(raw, text):
    # At full width the divider can wrap between "tools" and "altered".
    joined = ' '.join(text.replace('─', ' ').split())
    assert 'users removed 2, added 1 · tools altered 1' in joined, text
    start = raw.index('check /context')
    for fact in ['check /context', 'users removed 2', 'tools', 'altered 1']:
        colors = re.findall(r'\x1b\[38;2;(\d+;\d+;\d+)m', raw[:raw.index(fact, start)])
        assert colors[-1] == GOLD, (fact, colors[-1])


def ledger(lab, sd, name):
    meta, ctx, history = lab.snapshot(sd, name)
    journal = [n for line in (sd/'session.jsonl').read_text().splitlines() for n in json.loads(line)['nodes']]
    assert history == journal  # linear selected branch; `hanu session log` must not read the edited projection
    kinds = [n['kind'] for n in history]
    assert [k['user_message']['text'] for k in kinds if 'user_message' in k] == PROMPTS
    receipts = {k['tool_exec']['call_id']: k['tool_exec']['head_tail_output'] for k in kinds if 'tool_exec' in k}
    assert all(' soft=' not in receipt for receipt in receipts.values())
    assert receipts['compress'].startswith('REAL-OUTPUT\n\n[meter last_in=(pre-edit)/'), receipts
    assert 'FORGED' not in receipts['compress'] and 'cost=?' in receipts['revise']
    assert 'last_cached=50000 file=0/8388608 total=100000/50000/1000' in receipts['original']
    for name in ('compress', 'revise'):
        assert 'last_cached=?' in receipts[name] and receipts[name].endswith(' cwd="/tmp/project"]')
    rows = [json.loads(line) for line in ctx.splitlines()]
    assert [r['text'] for r in rows if r['kind'] == 'user'] == ['REPLACED', 'REVISE']
    assert next(r for r in rows if r.get('call_id') == 'compress')['output'] == 'FORGED'
    assert meta['context_edits'] == 2 and meta['usage']['turn'] == 6
    assert (meta['usage']['context'], meta['usage']['input'], meta['usage']['output']) == (150200, 420000, 18400)
    return meta, len(ctx.encode())


def interactive(lab, waiting, release):
    with Terminal('known', CAP) as t:
        sd = locate()
        footer = frame(t)[2]
        assert 'hit ' not in footer and '—/922k' in footer and not any(c in footer for c in '%━─'), footer
        t.submit('ORIGINAL')
        t.submit('COMPRESS')
        _, text, footer = frame(t)
        assert 'context edited · bytes' in text and 'notes 1' in text and 'check /context' not in text, text
        assert '39.8k/922k' in footer, footer
        at = t.submit('REVISE', 'working')
        try:
            assert waiting.wait(8)
            stale_meta, ctx, _ = lab.snapshot(sd, 'pending')
            assert stale_meta['usage']['turn'] == 5
            raw, text, footer = frame(t)
            warning(raw, text)
            size = len(ctx.encode())
            assert 'hit ' not in footer and f'edited · file {size} B/8 MiB' in footer and not any(c in footer for c in '%━─'), footer
            info = context(t)
            for fact in ['last in 40000/922000(cfg) · pre-edit', 'user messages 2 · in history 3',
                         'users differ', 'session.jsonl', 'FORGED', f'{size} bytes / 8 MiB']:
                assert fact in info, (fact, info)
        finally:
            release.set()
        t.until(at, [t.osc('done')])
        raw, text, footer = frame(t)
        assert 'ctx ~16% · 150.2k/922k' in footer, footer
        assert 'edited' not in footer and not any(s in text for s in ('^P', '^O', '● done', '● idle')), text
        wide = frame(t, width=132)[2]
        assert '150.2k/922k' in wide and not any(s in wide for s in ('hit ', '210000', 'turn ', 'Σ ', 'ws#', 'cost')), wide
        info = context(t)
        assert 'last in 150200/922000(cfg) · ~16% · cached 75100 · out 11400' in info, info
        assert 'Σ in 420000 · cached 210000 (50%) · out 18400 · cost — · turn 6' in info, info
        assert 'notes 1' in info and 'edits 2' in info and 'session.jsonl' in info and 'ws#' in info
        _, narrow, footer = frame(t, width=32)
        assert '~16%' in footer and '150.2k/922k' not in footer and '❯' in narrow and 'Σ' not in footer and 'hit' not in footer, narrow
        final, _ = ledger(lab, sd, 'interactive')
        frame(t)  # cells are committed once at the current width: widen before /rewind
        t.submit('/rewind ' + str(stale_meta['head']), 'idle')
        raw, text, footer = frame(t)
        warning(raw, text)
        assert 'edited' in footer and '~16%' not in footer, footer
    with Terminal('restored', [*CAP, '--resume', sd.name]) as t:
        raw, text, footer = frame(t)
        warning(raw, text)
        assert 'edited · file' in footer and 'turn 5' not in footer and '~' not in footer, footer
        assert 'pre-edit' in context(t)
        t.submit('/rewind ' + str(final['head']), 'idle')
        assert 'last in 150200/922000(cfg) · ~16%' in context(t)
    print('PTY: known capacity, clean compression, gold alert, stale → fresh, 32 columns, rewind and restore')


def check_restored_budget(restored, response):
    # DESIGN §5.3: only completed responses name the requested and served models.
    assert 'requested_model' not in restored and 'model' not in restored, restored
    assert response == {**restored, 'requested_model': 'fixture', 'model': None}, (restored, response)


def headless(lab):
    with Terminal('unknown-initial') as t:
        footer = frame(t)[2]
        assert '—/?' in footer and not any(c in footer for c in '%━─'), footer
        info = context(t)
        assert 'last in ?/? · ? · cached ? · out ?' in info and 'cached 0 (?)' in info, info
        assert 'cost —' in info and '$0' not in info and '~0%' not in info, info
    args = []
    summaries = []
    for i, prompt in enumerate(PROMPTS):
        header, *events = lab.cli(*args, '-p', prompt, '--json-events')
        first = header['start']
        sd = locate(first['session_id'])
        args = ['--resume', sd.name]
        assert first['meter'] == first['budget']['usage'] and first['budget']['capacity'] == 0
        assert [v['summary'] for v in first['restored_edits']] == summaries
        if i == 0:
            assert all(first['budget'][key] is None for key in ['last_in', 'last_cached', 'last_out'])
        assert not any('meter' in row or 'diagnostic' in row for row in events)
        staged, fresh = [row['budget'] for row in events if 'budget' in row]
        assert staged['last_stale'] == (i != 0) and not fresh['last_stale']
        assert first['budget']['soft_budget'] == staged['soft_budget'] == fresh['soft_budget'] == 0
        assert fresh['capacity'] == 0 and fresh['usage']['cost_microusd'] is None
        assert fresh['last_in'] == fresh['usage']['context'] and fresh['last_out'] > 0
        assert type(fresh['last_cached']) is int and fresh['last_cached'] == fresh['last_in']//2
        assert type(staged['last_cached']) is int and staged['last_cached'] == staged['last_in']//2
        if i:
            change = event(events, 'context_edited')
            summaries.append(change)
            assert change['before_bytes'] == first['budget']['file']['bytes']
            assert change['before_rows'] == first['budget']['file']['rows'] and change['after_notes'] == 1
            assert change['after_rows'] + 3 == staged['file']['rows']
            assert (change['users_removed'], change['users_added'], change['tools_altered']) == ((0, 0, 0) if i == 1 else (2, 1, 1))
            assert f'file={change["after_bytes"]}/8388608' in outputs(lab.wires[-1][1])[-1]['output']
    meta, size = ledger(lab, sd, 'json')
    assert fresh['file']['bytes'] == size and fresh['file']['users'] == 2 and fresh['lineage_users'] == 3
    restored = lab.cli(*args, '--json-events')[0]['start']
    assert restored['meter'] == meta['usage']
    check_restored_budget(restored['budget'], fresh)
    assert [v['summary'] for v in restored['restored_edits']] == summaries
    with Terminal('unknown', args) as t:
        raw, text, footer = frame(t)
        warning(raw, text)
        assert '150.2k/?' in footer and not any(c in footer for c in '%━─'), footer
        info = context(t)
        assert 'last in 150200/? · ? · cached 75100 · out 11400' in info and 'cost —' in info and '$0' not in info, info
    print('JSONL: typed budgets, exact EditSummary vs sealed receipts, immutable log, unknown-capacity PTY restore')

    args = []
    for i, prompt in enumerate(PROMPTS):
        text = plain(lab, *args, '-p', prompt)
        session_line, = [line for line in text.splitlines() if line.startswith('[session ')]
        args = ['--resume', session_line.split(']')[0].split()[1]]
        initial, staged, fresh = [line for line in text.splitlines() if line.startswith('[budget]')]
        assert ' · soft ' not in text
        assert '$0' not in text and 'cost=?' in fresh and '/?' in fresh
        if i == 0:
            assert 'last_in=?/?' in initial and '0%' not in initial and 'turn=0' in initial
        else:
            assert '(pre-edit)/?' in staged and 'pre-edit' not in fresh
            assert 'context edited · bytes' in text and 'rows' in text and 'notes 1' in text
            assert ('[warning]' in text) == (i == 2), text
    assert 'users removed 2, added 1 · tools altered 1' in text and 'check /context' in text
    assert 'last_in=150200/? last_cached=75100 last_out=11400' in fresh and 'total_in=420000 cached=210000 (50%) total_out=18400' in fresh
    ledger(lab, locate(args[1]), 'plain')
    restored = plain(lab, *args)
    budget, = [line for line in restored.splitlines() if line.startswith('[budget]')]
    assert fresh == budget + ' · requested=fixture served=?', (budget, fresh)
    assert '[restored #' in restored and '[warning]' in restored and 'session.jsonl' in restored
    plain(lab, *args, '-p', '/clear')
    cleared = lab.cli(*args, '--json-events')[0]['start']
    assert not cleared['restored_edits'] and cleared['budget']['last_in'] is None
    assert '[warning]' not in plain(lab, *args)
    print('Plain: per-commit budget and warnings, stale and fresh lines, restored warnings and cleared lineage')


def color(raw, fact):
    # A full repaint paints the footer, the bottom row, last.
    row = raw[raw.rindex('◆'):]
    return re.findall(r'\x1b\[38;2;(\d+;\d+;\d+)m', row[:row.index(fact)])[-1]


def soft_footer(resume):
    baseline = None
    for value, share, warn in [('0.5', '461000 (130%)', True), ('600000', '600000 (100%)', True),
                               ('600001', '600001 (99%)', False)]:
        with Terminal('soft-' + value, [*resume, *CAP, '--context-budget', value]) as t:
            raw, _, footer = frame(t)
            assert 'ctx ~65% · 600k/922k' in footer and 'soft' not in footer, footer
            assert baseline is None or footer == baseline
            baseline = footer
            for fact in ('~65%', '600k/922k'):
                assert (color(raw, fact) == GOLD) == warn, (value, fact, raw[-500:])
            info = context(t)
            assert f'last in 600000/922000(cfg) · ~65% · soft {share} · cached 300000' in info, info


def soft_budget(lab, *, pty):
    plain(lab, '-p', 'unused', '--context-budget', code=2, error="error: option '--context-budget' needs a value")
    ratio = ['--context-budget', '0.5', *CAP]
    header, *events = lab.cli(*ratio, '-p', 'SEED', '--json-events')
    first = header['start']
    sd = locate(first['session_id'])
    resume = ['--resume', sd.name]
    staged, fresh = [e['budget'] for e in events if 'budget' in e]
    assert first['budget']['last_in'] is None
    for b in (first['budget'], staged, fresh):
        assert b['capacity'] == 922000 and b['soft_budget'] == 461000 and 'soft_budget' not in b['usage']
    assert staged['last_in'] == fresh['last_in'] == 600000 and fresh['usage']['input'] == 1200000
    receipt = outputs(lab.wires[1][1])[0]['output']
    assert '[meter last_in=600000/922000(cfg) soft=461000(130%) last_cached=300000 ' in receipt, receipt
    assert ' · soft 461000 (130%) · ' in plain(lab, *resume, *ratio)
    journal = (sd/'session.jsonl').read_bytes()

    if pty:
        soft_footer(resume)
        assert (sd/'session.jsonl').read_bytes() == journal

    # Change both settings. The old wire receipt must survive full replay, even after an edit.
    absolute = [*resume, '--context-budget', '300000']
    text = plain(lab, *absolute, '-p', 'EDIT')
    initial, stale, final = [line for line in text.splitlines() if line.startswith('[budget]')]
    assert all(' · soft 300000 (200%) · ' in line for line in (initial, final))
    assert 'last_in=600000(pre-edit)/?' in stale and ' · soft 300000 (pre-edit (stale)) · ' in stale
    assert outputs(lab.wires[2][1])[0]['output'] == receipt
    old, edited = outputs(lab.wires[3][1])
    assert old['output'] == receipt and '[meter last_in=(pre-edit)/? soft=300000(?) last_cached=?' in edited['output']
    meta, _, history = lab.snapshot(sd, 'changed')
    tools = [n for n in history if 'tool_exec' in n['kind']]
    assert [n['kind']['tool_exec']['head_tail_output'] for n in tools] == [receipt, edited['output']]
    assert (sd/'session.jsonl').read_bytes().startswith(journal) and 'soft_budget' not in meta['usage']
    restored = lab.cli(*absolute, '-p', f"/rewind {tools[1]['id']}", '--json-events')
    b = event(restored[1:], 'budget')
    assert b['last_stale'] and b['soft_budget'] == 300000 and b['last_in'] == 600000 and b['capacity'] == 0
    if pty:
        with Terminal('soft-stale', absolute) as t:
            raw, _, footer = frame(t)
            assert 'edited · file' in footer and '%' not in footer and color(raw, 'edited') != GOLD, footer
            assert ' · soft 300000 (pre-edit)' in context(t)
    instructions, = {body['instructions'] for _, body in lab.wires}
    assert 'soft=' in instructions and not re.search(r'461000|922000|600000|300000', instructions)
    assert len(lab.wires) == 4
    print('Soft: 0.5 → 461000 (130%), 300000 (200%) without capacity, stale ?, '
          'plain/JSONL/wire, immutable replay and static instructions' + (', PTY 100% gold vs 99%' if pty else ''))


def full_suite():
    zero_cases = ('omitted', 'explicit')

    def zero(body, i, conn):
        packet = complete(str(i), tool(zero_cases[i-1], 'true') if i <= 2 else answer('ok'))
        usage = packet['response']['usage']
        if i == 1:
            del usage['input_tokens_details']
        elif i == 2:
            usage['input_tokens_details']['cached_tokens'] = 0
        return [packet], False

    (project/'edit.py').write_text(EDIT)
    waiting, release = threading.Event(), threading.Event()

    def reply(body, i, conn):
        if body['input'][-1].get('role') == 'user':
            index = PROMPTS.index(users(body)[-1])
            item = tool(PROMPTS[index].lower(), ['printf seed', 'python3 edit.py compress', 'python3 edit.py revise'][index])
            slot = 2 * index
        else:
            calls = outputs(body)
            last = calls[-1]
            index = PROMPTS.index(last['call_id'].upper())
            cap = '922000(cfg)' if not release.is_set() else '?'
            expected = '(pre-edit)' if index else '100000'
            assert f'[meter last_in={expected}/{cap} ' in last['output'] and 'cost=?' in last['output'], last
            if index == 2:
                assert users(body) == ['REPLACED', 'REVISE'] and calls[0]['output'] == 'FORGED'
                waiting.set()
                assert release.wait(15)
            item, slot = answer('acknowledged'), 2 * index + 1
        packet = complete(str(i), item)
        n = [100000, 50000, 40000, 39800, 40000, 150200][slot]
        packet['response']['usage'] = dict(input_tokens=n, input_tokens_details=dict(cached_tokens=n//2),
                                           output_tokens=[1000, 2000, 1000, 1000, 2000, 11400][slot])
        return [packet], False

    with Lab('w4', reply) as lab:
        interactive(lab, waiting, release)
        headless(lab)
        assert len(lab.wires) == 18
    with Lab('zero', zero) as lab:
        row, *events = lab.cli('-p', 'zero', '--json-events')
        budgets = [e['budget'] for e in events if 'budget' in e]
        assert [b['last_cached'] for b in budgets] == [0, 0, 4]  # distinct final answer
        assert all(type(b['last_cached']) is int for b in budgets)
        sid = row['start']['session_id']
        args = ['--resume', sid]
        tools = [n for n in lab.cli('session', 'log', sid) if 'tool_exec' in n['kind']]
        assert len(tools) == 2 and len(lab.wires) == 3
        for i, name in enumerate(zero_cases):
            receipt = outputs(lab.wires[i+1][1])[-1]
            assert receipt['call_id'] == tools[i]['kind']['tool_exec']['call_id'] == name
            assert ' last_cached=0* ' in receipt['output']
            # Inspect the very same tool turn, never the subsequent answer.
            restored = lab.cli(*args, '-p', f"/rewind {tools[i]['id']}", '--json-events')
            check_restored_budget(event(restored[1:], 'budget'), budgets[i])
            assert 'last_cached=0*' in plain(lab, *args)
            with Terminal('zero-' + name, args) as t:
                footer = frame(t)[2]
                assert 'hit' not in footer and 'turn ' not in footer, footer
                info = context(t)
                assert 'cached 0* · out 3' in info and f'turn {i+1}' in info
            print(f'cache: {name} zero → 0* on wire, plain and /context; JSON 0')
        assert len(lab.wires) == 3


def resumed_costs():
    def reply(body, i, conn):
        return [complete(str(i), answer('ok'))], False

    with Lab('resumed-costs', reply, mode='sse') as lab:
        models = {name: {'price': {'input': rate, 'output': rate}}
                  for name, rate in [('first-model', 1), ('next-model', 2)]}
        (pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json').write_text(json.dumps({'version': 1, 'models': models}))
        start, *_ = lab.cli('--model', 'first-model', '-p', 'first', '--json-events')
        sid = start['start']['session_id']
        with Terminal('resumed-costs', ['--resume', sid, '--model', 'next-model']) as t:
            t.submit('second')
            t.submit('/usage', None)
            _, session = t.repaint(40, 112, lambda lines: any('2 requests' in line for line in lines))
            os.write(t.fd, b'\t')  # Usage to Stats
            _, overview = t.repaint(40, 114, lambda lines: any('active days' in line for line in lines))
            assert any('sessions 1 ' in line for line in overview), overview
            os.write(t.fd, b']')
            _, stats = t.repaint(40, 112, lambda lines: any('first-model' in line for line in lines))
            assert any('<2 days' in line for line in stats), stats
            os.write(t.fd, b'q')
        turns = [n['kind']['model_turn'] for n in lab.cli('session', 'log', sid) if 'model_turn' in n['kind']]
        recorded = [(turn.get('model'), turn['usage']['cost_microusd']) for turn in turns]
        export = json.loads(subprocess.check_output([exe, 'session', 'export', sid, '-f', 'json'],
                                                    cwd=project, timeout=10))
        exported = {k: v['cost_microusd'] for k, v in export.get('usage_by_model', {}).items()}
        expected = [('first-model', 13), ('next-model', 26)]
        panels = [[line.split() for line in lines if line.strip().startswith(tuple(models))]
                  for lines in (session, stats)]
        print('recorded:', recorded, 'export:', exported, 'Session, Stats:', panels, flush=True)
        assert [body['model'] for _, body in lab.wires] == list(models)
        assert recorded == expected and exported == dict(expected)
        for rows in panels:
            assert sorted(row[:5] for row in rows) == [[name, '10', '4', '3', f'${cost / 1e6:.6f}']
                                                       for name, cost in expected], rows


def costs():
    catalog = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json'
    price = {'input': 1.25, 'cached_input': 0.125, 'output': 10}
    cases = (
        ('unknown', None, 10, 3, {'cached_tokens': 4}, None, '?'),
        ('known', price, 10, 3, {'cached_tokens': 4}, 38, '$0.000038'),
        ('fallback', {'input': 1.25, 'output': 10}, 10, 3, {'cached_tokens': 4}, 43, '$0.000043'),
        ('writes', {'input': 1.25, 'cached_input': 0.125, 'cache_write': 2.5, 'output': 10}, 10, 3, {'cached_tokens': 4, 'cache_write_tokens': 2}, 41, '$0.000041'),
        ('unpriced-writes', price, 10, 3, {'cached_tokens': 4, 'cache_write_tokens': 2}, None, '?'),
        ('half-up', {'input': 0.15, 'output': 0.05}, 3, 1, {'cached_tokens': 0}, 1, '$0.000001'),
        ('below-half', {'input': 0.15, 'output': 0.049999999}, 3, 1, {'cached_tokens': 0}, 0, '$0'),
        ('free', {'input': 0, 'cached_input': 0, 'output': 0}, 10, 3, {'cached_tokens': 4}, 0, '$0'),
        ('omitted', price, 10, 3, None, 43, '~$0.000043'),
        ('empty-detail', price, 10, 3, {}, 43, '~$0.000043'),
    )
    for name, rates, n, out, details, micro, cost in cases:
        def reply(body, i, conn):
            packet = complete(str(i), tool('measure', 'true') if i == 1 else answer('ok'))
            usage = dict(input_tokens=n, output_tokens=out)
            if details is not None or i == 2:
                usage['input_tokens_details'] = details if i == 1 else {'cached_tokens': 0}
            packet['response']['usage'] = usage
            return [packet], False

        with Lab('cost-' + name, reply, mode='sse') as lab:
            catalog.write_text(json.dumps({'version': 1, 'models': {'fixture': {} if rates is None else {'price': rates}}}))
            row, *_ = lab.cli('-p', 'Measure', '--json-events')
            sid = row['start']['session_id']
            receipt = outputs(lab.wires[1][1])[0]['output'].splitlines()[-1]
            detail = subprocess.run([exe, 'model', 'show', 'fixture', '--offline'], cwd=project,
                                    check=True, capture_output=True, text=True, timeout=10).stdout
            if name in ('unknown', 'known'):
                print(f'{name}: hanu model show fixture --offline\n{detail}{receipt}', flush=True)
            assert f' cost={cost} ' in receipt, (name, receipt)
            rows = lab.cli('model', 'show', 'fixture', '--offline', '-f', 'json')
            model, = rows[0]['models']
            if rates is None:
                assert re.search(r'^price +-$', detail, re.M) and 'price' not in model, (detail, model)
            else:
                assert re.search(r'^price +' + re.escape(json.dumps(rates, separators=(',', ':'))) + '$', detail, re.M), detail
                assert model['price'] == rates and model['field_sources']['price'] == 'user', model
            turns = [r['kind']['model_turn']['usage'] for r in lab.cli('session', 'log', sid) if 'model_turn' in r['kind']]
            assert turns[0]['cost_microusd'] == micro, turns
            assert turns[0]['cost_estimated'] == cost.startswith('~'), turns
            total = None if micro is None else sum(t['cost_microusd'] for t in turns)
            if name == 'half-up':
                assert total == 2, turns
            amount = '—' if total is None else f'{"~" if cost.startswith("~") else ""}$0.' + f'{total:06d}'.rstrip('0').ljust(2, '0')
            with Terminal('cost-' + name, ['--resume', sid]) as terminal:
                info = context(terminal)
                assert f'cost {amount} · turn 2' in info, info


def main():
    if sys.argv[1:] not in ([], ['soft-headless'], ['cost']):
        raise SystemExit('usage: w4_budget.py [soft-headless|cost]')
    setup()
    if sys.argv[1:] == ['cost']:
        resumed_costs()
        costs()
        return
    pty = len(sys.argv) == 1
    if pty:
        full_suite()

    def soft(body, i, conn):
        append = r'''printf '%s\n' '{"kind":"note","text":"kept"}' >> "$HANU_CONTEXT_FILE"'''
        item = [tool('seed', 'printf seed'), answer('ok'), tool('edit', append), answer('ok')][i-1]
        packet = complete(str(i), item)
        packet['response']['usage'].update(input_tokens=600000, input_tokens_details=dict(cached_tokens=300000))
        return [packet], False

    with Lab('soft', soft) as lab:
        soft_budget(lab, pty=pty)

    def measure(body, i, conn):
        return [complete(str(i), tool('measure', 'true') if i % 2 else answer('ok'))], False

    with Lab('limited', measure) as lab:
        (pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json').write_text(json.dumps({'version': 1, 'models': {'fixture': {'price': {'input': 1, 'output': 1}}}}))
        for flags in ([], ['--max-turns', '10', '--max-cost', '0.50', '--timeout', '30m']):
            lab.cli('-p', 'measure', '--json-events', *flags)
            receipt = outputs(lab.wires[-1][1])[0]['output'].splitlines()[-1]
            print(receipt, flush=True)
            fields = r'cost=\$0.000013/\$0.50 turns=1/10 time=(?:\d+s|\d+m(?:[0-5]\ds)?)/30m' if flags else r'cost=\$0.000013 turn=1 elapsed=\d+s'
            assert re.search(' ' + fields + ' result=exit:0', receipt), receipt


if __name__ == '__main__':
    main()
