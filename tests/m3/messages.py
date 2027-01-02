"""Messages through the production CLI, SSE transport, journal and Bash."""
import hashlib, json, os, pathlib, subprocess, sys, threading
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from apis import ARGS, GLM, PRIVATE, events, final, run
from config_connection import keys
from fixture import Lab, Reject, Terminal, answer, complete, exe, locate, project, setup, tool, users
from settings import see


FX = pathlib.Path(__file__).with_name('messages')
OPUS, SONNET = 'claude-opus-5-5', 'claude-sonnet-5-5'
PRICE = dict(input=4, cached_input=1, cache_write=5, output=8)


def stream(name):
    return [json.loads(line[6:]) for line in (FX / (name + '.sse')).read_text().splitlines()
            if line.startswith('data: ')]


def blocks(name):
    # Compare wire and blob with the recorded fields, including split signatures.
    result = []
    for e in stream(name):
        if 'content_block' in e:
            block = e['content_block']
            result.append(block)
            args = ''
        if e['type'] == 'content_block_delta':
            for key, part in e['delta'].items():
                if key == 'partial_json':
                    args += part
                elif key != 'type':
                    block[key] += part
        if e['type'] == 'content_block_stop' and args:
            block['input'] = json.loads(args)
    return result


def catalog():
    with Lab('catalog', None, mode='auto') as lab:
        lab.catalog = json.loads((FX / 'models.json').read_text())
        shown = run('config', 'show')
        assert 'fixture-only' not in shown and 'fixture-extra' not in shown
        rows = lab.cli('model', 'list', '-f', 'json', '--base-url', lab.base_url[:-3])[0]['models']
        models = {m['id']: m for m in rows}
        for record in lab.catalog['data']:
            got = models[record['id']]
            assert got['availability'] == 'listed'
            assert (got['max_input_tokens'], got['max_tokens']) == (record['max_input_tokens'], 64000 if record['id'] == SONNET else record['max_tokens'])
            levels = record['capabilities']['effort']
            assert got['efforts'] == ([name for name in ('low', 'medium', 'high', 'xhigh', 'max') if levels[name]['supported']] or None)
        assert models[OPUS]['api'] == 'messages' and models[OPUS]['profile'] is None
        assert models['claude-opus-5']['api'] is None
        row, = lab.cli('model', 'show', OPUS, '--offline', '-f', 'json')[0]['models']
        assert row['max_tokens'] == 128000
        window, = (line.split() for line in run('config', 'show').splitlines() if line.startswith('context_window'))
        assert window[1:] == [str(row['max_input_tokens']), 'cache'] and row['max_input_tokens'], window
        assert lab.gets == 1 and not lab.posts
        os.environ['HANU_MODEL'] = GLM
        try:
            row, = lab.cli('model', 'show', SONNET, '--refresh', '-f', 'json', '-c', 'max_input_tokens', '-c', 'max_tokens')[0]['models']
            assert row == dict(max_input_tokens=1000000, max_tokens=64000) and lab.gets == 2
        finally:
            os.environ['HANU_MODEL'] = OPUS


def output_limit(model, expected):
    with Lab('output-' + model, lambda *_: (stream('answer'), False), mode='auto') as lab:
        lab.cli('--model', model, *ARGS)
        (_, body), = lab.wires
        assert body['max_tokens'] == expected, body['max_tokens']
        assert not lab.gets


def catalog_limit():
    output_limit(SONNET, 64000)


def fallback_limit():
    output_limit(OPUS, 16384)


def unsupported_effort():
    with Lab('effort', None, mode='auto') as lab:
        for level in ('none', 'minimal', 'ultra'):
            err, = lab.cli('--effort', level, *ARGS, code=1)
            assert err['start_error']['code'] == 'UnsupportedEffort', err
        assert not lab.gets and not lab.posts


def probe():
    def reply(body, i, conn):
        assert body['max_tokens'] == 1 and body['output_config'] == {'effort': 'low'}
        assert 'tools' not in body and 'system' not in body and 'tool_choice' not in body
        if i == 2:
            return Reject(529, stream('overload')[0])
        data = stream('answer')
        data[-2]['delta']['stop_reason'] = 'max_tokens'
        data[-2]['usage']['output_tokens'] = 1
        return data, False

    with Lab('probe', reply, mode='auto') as lab:
        out = run('probe', '--base-url', lab.base_url[:-3])
        assert 'sse PASS: api=messages' in out and 'input=10 cached=3 output=1 writes=2' in out
        assert 'max_tokens=1' in out and 'effort=low' in out and OPUS in out
        assert 'HTTP 529' in run('probe', code=1)
        assert 'InvalidConfig' in run('probe', '--transport', 'ws', code=1)
        assert 'SKIP' in run('probe', '--api-key-env', 'MISSING_KEY', code=77)
        assert lab.posts == 2 and lab.gets == 0


def check(body, model=OPUS, effort='medium'):
    assert set(body) == {'model', 'stream', 'max_tokens', 'thinking', 'output_config', 'tool_choice', 'tools',
                         'system', 'messages', 'cache_control'}
    assert body['model'] == model and body['max_tokens'] == 16384 and body['stream'] is True
    assert body['thinking'] == dict(type='adaptive', display='summarized') and body['output_config'] == dict(effort=effort)
    assert body['cache_control'] == body['system'][-1]['cache_control'] == dict(type='ephemeral')
    assert 'hanu task watch' not in str(body['system'])
    assert body['tool_choice'] == dict(type='auto') and 'input_schema' in body['tools'][0]
    return body['messages']


def recorded():
    # Each tuple is fresh, reads, writes, output. No separate write count in the journal.
    sequence = [('parallel', (125, 0, 13124, 98)), ('cached', (2, 13124, 282, 44)),
                ('growth', (4, 13406, 61, 51)), ('text', (88, 0, 13109, 10)),
                ('tool', (106, 0, 13109, 54)), ('replay', (173, 13109, 0, 15))]

    def reply(body, i, conn):
        messages = check(body, effort='xhigh')
        if i in (2, 4, 6):
            prefix = blocks(sequence[i-2][0])
            assert messages[-2] == dict(role='assistant', content=prefix)
            assert [r['tool_use_id'] for r in messages[-1]['content']] == [b['id'] for b in prefix]
        return stream(sequence[i-1][0]), False

    with Lab('cache', reply, mode='auto') as lab:
        for n in range(3):
            rows = lab.cli(*(['-c'] if n else []), '--effort', 'xhigh', *ARGS)
        sd = locate(rows[0]['start']['session_id'])
        meta, ctx, hist = lab.snapshot(sd, 'cache')
        turns = events(hist, 'model_turn')
        assert lab.posts == len(turns) == 6 and not lab.gets and len(events(hist, 'tool_exec')) == 4
        total = 0
        for turn, (_, (fresh, reads, writes, output)) in zip(turns, sequence):
            usage = turn['usage']
            cost = fresh * 4 + reads + writes * 5 + output * 8
            total += cost
            assert [usage[k] for k in ('input', 'cached', 'output', 'cost_microusd')] == [fresh+reads+writes, reads, output, cost]
            assert 'writes' not in usage and 'cache_write' not in usage
        assert meta['usage']['cost_microusd'] == total


def interactive(lab, cancel):
    # The server pauses after a sealed call. Send steering or cancel only once
    # the client has decoded that preview (and therefore message_start usage).
    with subprocess.Popen([exe, '--json-events'], cwd=project, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        child.stdin.write('{"user":"go"}\n')
        child.stdin.flush()
        rows = []
        for line in child.stdout:
            row = json.loads(line)
            rows.append(row)
            if 'tool_ready' in row:
                child.stdin.write('{"cancel":true}\n' if cancel else '{"user":"steering"}\n')
                child.stdin.close()
                if not cancel:
                    lab.release.set()
                break
        try:
            assert child.wait(timeout=10) == (130 if cancel else 0), child.stderr.read()
        finally:
            lab.release.set()
        rows.extend(json.loads(line) for line in child.stdout)
        lab.record(dict(argv=[], stdout=str(rows), stderr=child.stderr.read()))
        return rows


def paused(lab):
    data = stream('calls')
    yield from data[:-2]
    assert lab.release.wait(12)
    yield from data[-2:]


def resume():
    calls, signed = blocks('calls'), blocks('signed')
    secrets = [calls[1]['signature'], calls[2]['data'], signed[0]['signature']]
    summary = signed[0]['thinking']
    assert calls[1]['thinking'] == '' and all(secrets) and summary

    def reply(body, i, conn):
        if body['model'] in (GLM, 'fixture', SONNET):
            assert all(secret not in str(body) for secret in [*secrets, summary[:35]])
            assert calls[0]['id'] in str(body)
            if body['model'] == GLM:
                return final('glm')
            if body['model'] == 'fixture':
                private = dict(type='reasoning', id='r', summary=[], encrypted_content='responses-secret')
                return [complete('response', private, answer('public'))], False
            return stream('text'), False
        messages = check(body)
        assert PRIVATE not in str(body) and 'responses-secret' not in str(body)
        if i == 1:
            return paused(lab), False
        # Later runs take no live input. That changes the system prompt, which the signatures cover.
        kept = calls if i == 2 else [calls[0], calls[3]]
        assert messages[1] == dict(role='assistant', content=kept)
        results = messages[2]['content']
        assert [r['tool_use_id'] for r in results[:2]] == [calls[0]['id'], calls[3]['id']]
        assert results[0]['content'].startswith('/tmp/project\n')
        assert results[2:] == [dict(type='text', text='steering')]
        if i == 3:
            return stream('signed'), False
        if i >= 4:
            assert messages[5] == dict(role='assistant', content=signed)
        return stream('answer'), False

    with Lab('resume', reply, mode='sse') as lab:
        lab.release = threading.Event()
        rows = interactive(lab, False)
        sd = locate(rows[0]['start']['session_id'])
        meta, ctx, hist = lab.snapshot(sd, 'calls')
        assert len(events(hist, 'tool_exec')) == 2 and meta['usage']['cost_microusd'] == 178
        assert rows[-1]['result']['cost_microusd'] == 178
        lab.cli('-c', *ARGS)
        for target in (GLM, OPUS, 'fixture', OPUS, SONNET, OPUS):
            lab.cli('--resume', sd.name, '--model', target, *ARGS)
        assert lab.posts == 10 and not lab.gets
        meta, ctx, hist = lab.snapshot(sd, 'resume')
        contents = []
        for blob in (sd / 'blobs').iterdir():
            assert hashlib.sha256(blob.read_bytes()).hexdigest() == blob.name and blob.name in ctx
            contents.append(json.loads(blob.read_bytes())['item'].get('content'))
        assert signed in contents and calls in contents
        assert [t['reasoning_summary'] for t in events(hist, 'model_turn') if t.get('reasoning_summary')] == [summary]
        for report in [ctx, (sd/'session.jsonl').read_text(), run('session', 'show', sd.name),
                       run('session', 'export', sd.name, '-f', 'json'), run('session', 'export', sd.name, '-f', 'md'),
                       *(p.read_text() for p in (sd/'handoff').glob('*')),
                       *(line for line in pathlib.Path(lab.log.name).read_text().splitlines() if 'argv' in json.loads(line))]:
            assert all(secret not in report for secret in secrets)
    with Lab('endpoint', lambda *_: (stream('answer'), False), mode='auto') as lab:
        lab.cli('--resume', sd.name, *ARGS)
        assert all(secret not in str(lab.wires) for secret in [*secrets, summary[:35]])


def call(command):
    # Replace only the command, so a premature or duplicate spawn leaves evidence.
    data = stream('tool')
    parts = [e['delta'] for e in data if 'partial_json' in e.get('delta', {})]
    for part in parts:
        part['partial_json'] = ''
    parts[-1]['partial_json'] = json.dumps(dict(command=command))
    return data


def edits():
    signed = blocks('signed')

    def reply(body, i, conn):
        if i <= 2:
            # Responses calls Bash without any reasoning item.
            return [complete(f'r{i}', tool('plain', 'true') if i == 1 else answer('done'))], False
        messages = check(body)
        used = messages[1]['content'][0]
        assert (used['type'], used['id'], used['input']['command']) == ('tool_use', 'plain', 'true')
        if i == 3:
            return stream('signed'), False
        if i == 4:
            assert messages[-2] == dict(role='assistant', content=signed)
            return call("""sed -i '1s/"go"/"edited"/' "$HANU_CONTEXT_FILE"; echo done"""), False
        assert messages[0]['content'] == [dict(type='text', text='edited')]
        assert signed[0]['signature'] not in str(body)
        assert dict(role='assistant', content=signed[1:]) in messages
        return stream('answer'), False

    with Lab('edits', reply, mode='sse') as lab:
        rows = lab.cli('--model', 'fixture', *ARGS)
        for _ in range(2):
            lab.cli('--resume', rows[0]['start']['session_id'], '--model', OPUS, *ARGS)
        assert lab.posts == 6
        _, _, hist = lab.snapshot(locate(rows[0]['start']['session_id']), 'edits')
        assert len(events(hist, 'context_edit')) == 1


def errors():
    for name in ('budget', 'temperature', 'effort', 'choice', 'unknown', 'auth', 'denied', 'limit', 'server', 'busy', 'early', 'late'):
        status = dict(unknown=404, auth=401, denied=403, limit=429, server=500, busy=529, early=529, late=529).get(name, 400)
        fault = json.loads((FX / (name+'.json')).read_text()) if status in (400, 404) else stream('overload')[0]
        message = fault['error']['message']
        if status not in (400, 404):
            fault['error']['message'] += ' x-api-key: fixture-only'
            message += ' x-api-key: [redacted]'
        def reply(body, i, conn):
            if i > 1:
                return stream('answer'), False
            if name in ('early', 'late'):
                return (stream('answer')[:3] if name == 'late' else []) + [fault], False
            return Reject(status, fault)

        retry = status in (429, 500, 529) and name != 'late'
        with Lab('error-' + name, reply, mode='auto') as lab:
            rows = lab.cli(*ARGS, code=int(not retry))
            sd = locate(rows[0]['start']['session_id'])
            meta, ctx, hist = lab.snapshot(sd, name)
            retries = [row['retrying'] for row in rows if 'retrying' in row]
            detail = retries[0]['reason'] if retry else rows[-1]['result']['error_detail']
            assert detail == f'http {status}: {message}', detail
            assert 'fixture-only' not in str(rows) and lab.posts == 1 + retry and len(retries) == int(retry)
            assert not events(hist, 'tool_exec') and not lab.gets
            turns = events(hist, 'model_turn')
            if retry:
                assert len(turns) == 1 and turns[0]['status'] == 'completed'
            else:
                assert not ctx and not list((sd/'blobs').iterdir())
                assert (len(turns) == 1 and turns[0]['status'] == 'incomplete') if name == 'late' else not turns


def drops():
    for name in ('early', 'late', 'retry', 'truncated', 'cancel'):
        marker = project / name
        def reply(body, i, conn):
            if name == 'truncated':
                return stream('truncated'), False
            if name == 'cancel':
                return paused(lab), False
            if name == 'early':
                return (stream('answer')[:1], True) if i == 1 else (stream('answer'), False)
            if i == 3:
                return stream('answer'), False
            assert not marker.exists()
            data = call(f'echo x >> {name}')
            return (data[:-2], True) if i == 1 else (data, False)

        with Lab('drop-' + name, reply, mode='auto', retry={'retry_on_midstream_drop': name == 'retry'}) as lab:
            lab.release = threading.Event()
            rows = interactive(lab, True) if name == 'cancel' else lab.cli(*ARGS, code=int(name != 'retry'))
            sd = locate(rows[0]['start']['session_id'])
            meta, ctx, hist = lab.snapshot(sd, name)
            turns = events(hist, 'model_turn')
            result, = [row['result'] for row in rows if 'result' in row]
            cost = result['cost_microusd']
            assert len(events(hist, 'tool_exec')) == int(name == 'retry')
            if name != 'truncated':
                assert cost is None
            if name == 'retry':
                assert marker.read_text() == 'x\n'
                assert lab.posts == 3 and len(turns) == 2
                retry, = [row['retrying'] for row in rows if 'retrying' in row]
                assert 'may have been billed' in retry['reason'] and meta['usage']['cost_microusd'] is not None
            else:
                assert not marker.exists() and lab.posts == 1 and not list((sd/'blobs').iterdir())
                assert bool(ctx) == (name == 'cancel')
                if name == 'cancel':
                    # The response had not ended: its message stays, its calls and private blocks do not.
                    assert len(turns) == 1 and turns[0]['status'] == 'interrupted' and not turns[0]['tool_calls']
                    assert [row['text'] for row in events(hist, 'user_message')] == ['go']
                else:
                    assert len(turns) == 1 and turns[0]['status'] == 'incomplete'
                    if name == 'truncated':
                        assert cost == 106*4 + 13124 + 400*8
                    else:
                        assert 'may have been billed' in result['error_detail']


def limits():
    with Lab('limits', lambda *_: (stream('answer'), False), mode='auto') as lab:
        args = ['--model', 'unpriced', *ARGS, '--max-cost', '1']
        err, = lab.cli(*args, '--hard-limits', code=2)
        assert err['start_error']['code'] == 'CostUnenforceable' and 'price.cache_write' in err['start_error']['message']
        rows = lab.cli(*args)
        assert not rows[0]['start']['limits']['cost_enforced'] and rows[-1]['result']['cost_microusd'] is None
        assert lab.posts == 1 and not lab.gets
    with Lab('cap', lambda *_: (stream('calls'), False), mode='auto') as lab:
        rows = lab.cli(*ARGS, '--max-cost', '0.000088', '--hard-limits', code=3)
        result = rows[-1]['result']
        assert result['stop_reason'] == 'cost_limit' and result['cost_microusd'] == 89 and lab.posts == 1


def switch():
    """/model goes to another API and back in the same conversation."""
    watch = "hanu task watch --timeout-s 60 -- 'until test -f release; do sleep .05; done'"

    def reply(body, i, conn):
        if 'messages' in body:
            return stream('answer'), False
        last = body['input'][-1]
        return [complete(str(i), tool('watch', watch) if last == dict(role='user', content='watch') else answer('ok'))], False

    def restarts(t, data):
        at = len(t.raw)
        os.write(t.fd, data)
        t.until(at, [t.osc('idle')])
        see(t, 'Message Hanu')

    with patch.dict(os.environ), Lab('switch', reply, mode='sse') as lab:
        del os.environ['HANU_MODEL']
        config = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
        shared = project / '.hanu/config.json'
        rest = json.loads(shared.read_text())
        config.write_text(json.dumps(dict(json.loads(config.read_text()), model=rest.pop('model'))))
        shared.write_text(json.dumps(rest))

        def default():
            return json.loads(config.read_text())['model']

        with Terminal('switch', ['advisor', '--session-id', 'switch']) as t:
            t.submit('one')
            lines = keys(t, f'/model {OPUS}\r'.encode(), 'Conversation preserved; restart required')
            assert not any('Restart Hanu to use' in line or 'replay' in line for line in lines), lines
            restarts(t, b'\r')
            assert default() == OPUS
            see(t, 'one')
            t.submit('two')
            last = lab.wires[-1][1]
            assert last['model'] == OPUS
            assert 'one' in json.dumps(last['messages'][0]) and 'two' in json.dumps(last['messages'][-1]), last['messages']
            keys(t, b'/model fixture\r', 'Conversation preserved')
            restarts(t, b's')
            assert default() == OPUS
            t.submit('watch')
            assert lab.wires[-1][1]['model'] == 'fixture' and users(lab.wires[-1][1]) == ['one', 'two', 'watch']
            at = len(t.raw)
            (project / 'release').touch()
            t.until(at, [t.osc('done')])
            # Messages cannot replay the result: nothing is saved and this process goes on.
            config.write_text(json.dumps(dict(json.loads(config.read_text()), model='fixture')))
            before, sent = config.read_bytes(), len(lab.wires)
            for key in (b'\r', b's'):
                keys(t, f'/model {OPUS}\r'.encode(), 'Conversation preserved')
                keys(t, key, 'This API format does not support background results.')
                keys(t, b'\x1b', 'Message Hanu')
            assert config.read_bytes() == before and len(lab.wires) == sent
            t.submit('four')
            assert lab.wires[-1][1]['model'] == 'fixture'
        # Nor can another Messages model, which needs no restart.
        with Terminal('switch-resumed', ['--resume', 'switch', '--model', OPUS]) as t:
            for key in (b'\r', b's'):
                keys(t, f'/model {SONNET}\r'.encode(), 're-reads the context')
                keys(t, key, 'This API format does not support background results.')
                keys(t, b'\x1b', 'Message Hanu')
            assert config.read_bytes() == before


if __name__ == '__main__':
    setup()
    os.environ.update(HANU_MODEL=OPUS, HANU_EXTRA_HEADERS='{"X-Test":"fixture-extra"}',
                      HANU_API_KEY_ENV='TEST_KEY', TEST_KEY=os.environ.pop('HANU_API_KEY'))
    models = {model: dict(api='messages', price=PRICE) for model in (OPUS, SONNET)}
    models[SONNET]['max_tokens'] = 64000
    models['unpriced'] = dict(api='messages', price=dict(input=4, output=8))
    models[GLM] = dict(api='chat_completions', profile='glm')
    models['fixture'] = dict(api='responses')
    (pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json').write_text(json.dumps(dict(version=1, models=models)))
    for case in (catalog, catalog_limit, fallback_limit, unsupported_effort, probe, recorded, resume, edits, errors, drops, limits, switch):
        if len(sys.argv) == 1 or case.__name__ in sys.argv[1:]:
            case()
            print('PASS Messages', case.__name__, flush=True)
