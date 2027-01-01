"""Headless send boundaries and cancellation against a local Responses peer."""
import fcntl
import json
import os
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, answer, complete, exe, locate, outputs, project, setup, tool, wait


setup()
args = ['--json-events', '-p', 'go']
catalog = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/models.json'
with Lab('unpriced', lambda *_: ([complete('end', answer('ok'))], False)) as lab:
    error, = lab.cli(*args, '--max-cost', '1', '--hard-limits', code=2)
    assert error['start_error']['code'] == 'CostUnenforceable' and not lab.wires
    for name in ('HANU_MAX_TURNS', 'HANU_MAX_COST', 'HANU_TIMEOUT', 'HANU_HARD_LIMITS'):
        bad = subprocess.run([exe, *args], cwd=project, env={**os.environ, name: 'bad'},
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        assert bad.returncode == 2 and name in bad.stderr
        assert name in json.loads(bad.stdout)['start_error']['message']
    rows = lab.cli(*args, '--max-cost', '1')
    assert not rows[0]['start']['limits']['cost_enforced']
    notice, = [r['limit'] for r in rows if 'limit' in r]
    assert not notice['known'] and rows[-1]['result']['cost_total'] is None

catalog.write_text(json.dumps({'version': 1, 'models': {'fixture': {'price': {'input': 1, 'output': 1}}}}))


def retry(body, i, conn):
    if i == 1:
        return [{'type': 'response.failed', 'status': 500,
                 'response': {'usage': {'input_tokens': 1, 'output_tokens': 2}}}], False
    return [complete(str(i), tool('step' + str(i), 'true'))], False


for mode in ('ws', 'sse'):
    with Lab('turns-' + mode, retry, mode=mode) as lab:
        rows = lab.cli(*args, '--max-turns', '2', '--hard-limits', code=3)
        result = rows[-1]['result']
        assert len(lab.wires) == 3 and result['stop_reason'] == 'turn_limit', result
        assert result['status'] == 'blocked' and result['cost_microusd'] == 29
        assert (result['cost_own'], result['cost_children'], result['cost_total']) == (29, 0, 29)
        start = rows[0]['start']
        assert not start['handoff_note'] and start['handoff_dir'].endswith('/' + start['session_id'] + '/handoff')
        assert pathlib.Path(result['handoff']['json']).parent == pathlib.Path(start['handoff_dir'])
        handoff = json.loads(pathlib.Path(result['handoff']['json']).read_text())
        assert handoff['usage']['own']['cost_microusd'] == 29 and handoff['note'] is None
        assert handoff['changed_files'] is None and handoff['changed_files_error']
    with Lab('cost-' + mode, retry, mode=mode) as lab:
        rows = lab.cli(*args, '--max-cost', '0.000003', '--hard-limits', code=3)
        assert len(lab.wires) == 1 and rows[-1]['result']['stop_reason'] == 'cost_limit'
    for hard in (False, True):
        def drop(body, i, conn):
            return ([], True) if i == 1 else ([complete('end', answer('ok'))], False)
        with Lab(f'drop-{mode}-{hard}', drop, mode=mode) as lab:
            rows = lab.cli(*args, '--max-cost', '1', *(['--hard-limits'] if hard else []), code=3 if hard else 0)
            assert len(lab.wires) == (1 if hard else 2) and rows[-1]['result']['cost_total'] is None
            assert rows[-1]['result']['stop_reason'] == ('cost_limit' if hard else 'done')
            notice, = [r['limit'] for r in rows if 'limit' in r]
            assert not notice['known'] and notice['hard'] == hard

with Lab('plain-retry', drop) as lab:
    p = subprocess.run([exe, '-p', 'go'], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
    assert p.returncode == 0 and p.stdout == 'ok\n' and len(lab.wires) == 2, p
    line, = [line for line in p.stderr.splitlines() if line.startswith('[retry ')]
    assert line.startswith('[retry 2/') and 'ms · ' in line, line


def tools(body, i, conn):
    if i == 1:
        return [complete('one', tool('a', 'true'), tool('b', 'true'))], False
    return [complete(str(i), tool('c', 'true') if i == 2 else answer('ok'))], False


with Lab('notice', tools) as lab:
    rows = lab.cli(*args, '--max-cost', '0.000013')
    assert rows[-1]['result']['stop_reason'] == 'cost_limit'
    first, last, after = [r['output'] for _, body in lab.wires for r in outputs(body)]
    assert '[host:' not in first + after
    assert last.endswith('[host: cost limit $0.000013 reached. Finishing may be cheaper than restarting; decide whether to wrap up or continue. Includes workers.]'), last
    event, = [r['limit'] for r in rows if 'limit' in r]
    assert (event['cost_own'], event['cost_children'], event['cost_total']) == (13, 0, 13)

with Lab('timeout', lambda *_: ([complete('one', tool('sleep', 'echo $$ > group; exec sleep 60'))], False)) as lab:
    rows = lab.cli(*args, '--timeout', '1s', '--hard-limits', timeout=8, code=124)
    result, = [r['result'] for r in rows if 'result' in r]
    assert result['status'] == 'cancelled' and result['stop_reason'] == 'timeout' and len(lab.wires) == 1
    pgid = int((project / 'group').read_text())
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError(f'process group {pgid} survived cancellation')

# A gateway that only answers 429 must not keep a soft limit waiting.
with Lab('retry-timeout', lambda *_: ([], True), handshake=lambda n: (429, None),
         retry={'max_attempts': 11, 'initial_delay_ms': 2000, 'max_delay_ms': 60000}) as lab:
    began = time.monotonic()
    rows = lab.cli(*args, '--timeout', '3s', timeout=12, code=1)
    assert 2.5 < time.monotonic() - began < 4.5
    first, second = [r['retrying']['wait_ms'] for r in rows if 'retrying' in r]
    assert first == 2000 and second <= 1000, (first, second)
    result, = [r['result'] for r in rows if 'result' in r]
    assert (result['status'], result['stop_reason'], result['error']) == ('error', 'timeout', 'ProviderFailed'), result
    assert '429' in result['error_detail'] and pathlib.Path(result['handoff']['json']).is_file()
    assert len([r for r in rows if 'limit' in r]) == 1 and lab.gets + lab.posts == 2

with Lab('idle', lambda *_: ([], True)) as lab:
    with subprocess.Popen([exe, '--json-events', '--timeout', '1s', '--hard-limits'], cwd=project,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        try:
            assert proc.wait(timeout=6) == 124
            rows = [json.loads(line) for line in proc.stdout]
            assert rows[-1]['limit']['idle'] and not any('result' in r for r in rows)
        finally:
            if proc.poll() is None:
                proc.kill()


def handover(body, i, conn):
    if i == 1:
        return [complete('one', tool('c1', 'sleep 2; echo new > "new file"; exit 7'))], False
    if i == 2:
        return [complete('two', tool('c2', 'echo "Tests left: run make" > "$HANU_NOTE_FILE"'))], False
    return [complete('three', answer('stopping'))], False


with Lab('handoff', handover) as lab:
    rows = lab.cli(*args, '--max-turns', '1', '--handoff-note', '--handoff', 'out', '--heartbeat', '1s')
    start, result = rows[0]['start'], rows[-1]['result']
    assert start['handoff_note'] and start['handoff_dir'] == str(project / 'out')
    assert start['note_file'] == result['note_file']
    beat = next(r['heartbeat'] for r in rows if 'heartbeat' in r and r['heartbeat']['phase'] == 'tool')
    assert beat['turn'] == 1 and beat['call_id'] == 'c1' and beat['quiet_ms'] >= 1000
    assert len(lab.wires) == 3 and result['stop_reason'] == 'turn_limit'
    receipt, = outputs(lab.wires[1][1])
    assert receipt['output'].endswith('Before you stop, write a handoff to $HANU_NOTE_FILE: progress, remaining work, next step, pitfalls.]')
    js, md = (pathlib.Path(result['handoff'][ext]) for ext in ('json', 'md'))
    assert js.with_suffix('.md') == md and js.name.endswith('-t1.json')
    assert all(p.stat().st_mode & 0o777 == 0o600 for p in (js, md))
    data = json.loads(js.read_text())
    assert data['complete'] and data['note'] == 'Tests left: run make\n' and data['last_answer'] == 'stopping'
    assert data['commands'][0]['exit_code'] == 7 and data['limits_crossed'] == ['turns']
    assert data['changed_files'] is None and data['changed_files_error']
    assert all(s in md.read_text() for s in ('turn_limit', 'exit 7', 'new file', 'Tests left: run make', 'stopping'))
    print(json.dumps(beat), result['handoff'], receipt['output'].splitlines()[-1], md.read_text(), sep='\n')

with Lab('hard-no-note', lambda *_: ([complete('one', tool('hard', 'test -z "${HANU_NOTE_FILE+x}"'))], False)) as lab:
    config = project / '.hanu/config.json'
    config.write_text(json.dumps({**json.loads(config.read_text()), 'handoff_note': True}))
    rows = lab.cli(*args, '--hard-limits', '--max-turns', '1', code=3)
    assert not rows[0]['start']['handoff_note'] and len(lab.wires) == 1
    assert rows[0]['start']['note_file'] is None and rows[-1]['result']['note_file'] is None
    assert json.loads(pathlib.Path(rows[-1]['result']['handoff']['json']).read_text())['commands'][0]['exit_code'] == 0

with Lab('note-only', handover) as lab:
    os.environ['HANU_HANDOFF_NOTE'] = 'true'
    rows = lab.cli(*args, '--max-turns', '1', '--no-handoff', '--handoff', 'notes')
    del os.environ['HANU_HANDOFF_NOTE']
    assert rows[0]['start']['handoff_note'] and rows[-1]['result']['handoff'] is None
    note, = (project / 'notes').iterdir()
    assert note.name.endswith('-note.md') and note.read_text() == 'Tests left: run make\n'
    assert rows[0]['start']['note_file'] == rows[-1]['result']['note_file'] == str(note)

with Lab('plain-beat', handover) as lab:
    plain = subprocess.run([exe, '-p', 'go', '--heartbeat', '1s', '--max-turns', '1', '--hard-limits', '--no-handoff'],
                           cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8)
    assert plain.returncode == 3 and not plain.stdout and '[heartbeat] tool ' in plain.stderr
    print(next(line for line in plain.stderr.splitlines() if line.startswith('[heartbeat]')))

# A slow Git probe makes the ordering of startup, stdin and export observable.
git = pathlib.Path(exe).with_name('git')
git.write_text(r'''#!/bin/bash
if [[ $* == *symbolic-ref* ]]; then
    echo branch >> launch-probes
    exit 1
fi
if [[ $* == *--git-common-dir* ]]; then
    echo paths >> launch-probes
    exit 1
fi
grep -q '^{"start":' events || touch early
if [[ $* == *--git-path* && -d .git ]]; then
    touch turn-scan
    exit 1
fi
if [[ $* == *status* ]] && ! mkdir first-probe 2>/dev/null; then
    touch probing
    sleep 1
    printf '?? a|`b\nc\0'
    printf '?? file%050d\0' {1..1500}
fi
''')
git.chmod(0o755)
with Lab('slow-export', lambda *_: ([complete('one', tool('stop', 'true'))], False)) as lab:
    events = project / 'events'
    with events.open('w') as out, subprocess.Popen([exe, *args, '--max-turns', '1', '--hard-limits'],
            cwd=project, stdin=subprocess.PIPE, stdout=out, text=True) as child:
        try:
            wait((project / 'probing').exists, 'export probe', timeout=5)
            child.communicate('{"control":"/retry off"}\n{}\n', timeout=6)
            assert child.returncode == 3
        finally:
            if child.poll() is None:
                child.kill()
    rows = [json.loads(line) for line in events.read_text().splitlines()]
    diagnostic = next(i for i, row in enumerate(rows) if 'diagnostic' in row)
    result = next(i for i, row in enumerate(rows) if 'result' in row)
    control = next(i for i, row in enumerate(rows) if 'retry_enabled' in row)
    assert diagnostic < result < control, (diagnostic, result, control)
    assert (project / 'launch-probes').read_text().splitlines() == ['branch', 'paths']
    assert not (project / 'early').exists(), 'handoff probe ran before start'
    paths = rows[result]['result']['handoff']
    changed = json.loads(pathlib.Path(paths['json']).read_text())['changed_files']
    assert changed['truncated'] and len(changed['paths']) == 200
    assert changed['paths'][-1]['path'] == f'file{199:050d}'
    assert r"a\|'b c" in pathlib.Path(paths['md']).read_text()


# Even without a handoff the journal consumes the turn scan. Keep the turn
# open until discovery starts, so cancellation cannot race the marker.
def scan_reply(*_):
    wait((project / 'turn-scan').exists, 'turn discovery', timeout=30)
    return [complete('end', answer('ok'))], False


(project / '.git').mkdir()
scratch = pathlib.Path(f'/tmp/hanu-diff-{os.geteuid()}')
scratch.mkdir(mode=0o700, exist_ok=True)
scratch /= os.urandom(16).hex()
scratch.mkdir(mode=0o700)
(scratch / 'repo').mkdir()
with Lab('crash-scan', scan_reply) as lab:
    fd = os.open(scratch, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        rows = lab.cli(*args, '--no-handoff', timeout=45)
        result = rows[-1]['result']
        journal = locate(result['session_id']) / 'session.jsonl'
        assert json.loads(journal.read_bytes().splitlines()[-1])['turn_files']['head'] == result['head']
        assert (scratch / 'repo').is_dir()
    finally:
        os.close(fd)  # Simulate a crash: release the lock without cleaning up.
    lab.cli('--json-events', '--no-handoff')
    assert not scratch.exists()
(project / '.git').rmdir()
git.unlink()


def two_turns(body, i, conn):
    if i in (1, 3):
        cmd = 'echo first > "$HANU_NOTE_FILE"; sleep 2' if i == 1 else 'sleep 2'
        return [complete(str(i), tool(str(i) * 192, cmd))], False
    return [complete(str(i), answer('ok'))], False


with Lab('turn-clock', two_turns) as lab:
    events = project / 'turns'
    with events.open('w') as out, subprocess.Popen([exe, *args, '--heartbeat', '1s', '--handoff-note', '--no-handoff'],
            cwd=project, stdin=subprocess.PIPE, stdout=out, text=True) as child:
        try:
            wait(lambda: '{"result":' in events.read_text(), 'turn one', timeout=6)
            child.communicate('{"user":"next"}\n', timeout=6)
            assert child.returncode == 0
        finally:
            if child.poll() is None:
                child.kill()
    rows = [json.loads(line) for line in events.read_text().splitlines()]
    first, second = [r['result'] for r in rows if 'result' in r]
    beat = next(r['heartbeat'] for r in rows if r.get('heartbeat', {}).get('turn') == 2)
    assert beat['elapsed_ms'] <= second['duration_ms'], (beat, second['duration_ms'])
    assert beat['call_id'] == '3' * 64
    assert first['note_file'] == rows[0]['start']['note_file'] and second['note_file'] is None

print('PASS: attempt charging, limits, deadline, heartbeat, handoff and optional note')
