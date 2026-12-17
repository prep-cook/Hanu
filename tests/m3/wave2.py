"""Wave 2: real task subprocesses, Bash groups, idle PTY and Responses replay."""
import hashlib, json, os, pathlib, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, outputs, project, setup, tool, users, wait


def meta(sd):
    return json.loads((sd / 'meta.json').read_bytes())


def send(term, line, needle):
    at = term.submit(line, end=None)
    term.until(at, [needle])


def settle(term):
    # The done OSC can be painted just before the owner hands the worker back.
    deadline = time.monotonic() + .2
    while time.monotonic() < deadline:
        term.pump(.02)


def wait_ready(term, ids):
    # The foreground Guard holds these slots until the peer is released. Only
    # the owner can attest to ready (after reap, archive sync and notification).
    start = len(term.raw)
    needles = [(task + ' ready').encode() for task in ids]

    def ready():
        # Each listing is a notice, committed (printed whole) once.
        term.submit('/bg ls', end=None)
        deadline = time.monotonic() + .1
        while time.monotonic() < deadline:
            term.pump(.02)
            if all(term.raw.find(needle, start) >= 0 for needle in needles):
                return True
        return False

    wait(ready, f'mailbox ready: {ids}', 12)


def replay():
    (project / 'sub').mkdir()
    os.environ['ARTIFICIAL_ANALYSIS_API_KEY'] = 'private-sentinel'
    (project / 'sub' / 'work').write_text('''set -eu
[[ $PWD == /tmp/project/sub && $TEST_EXPORT == before ]]
[[ -z ${HANU_CONTEXT_FILE+x}${HANU_TASK_STATE+x}${HANU_TASK_STAGING+x}${HANU_API_KEY+x}${ARTIFICIAL_ANALYSIS_API_KEY+x} ]]
hanu task ls 2>&1 && exit 17
export TEST_EXPORT=dirty
cd ..
: > start-$1
sleep 2.1  # Test coalescing, not the rapid-exit breaker.
while [[ ! -f finish ]]; do sleep .03; done
printf OUTPUT_SENTINEL-$1
''')
    register = tool('register', '''export TEST_EXPORT=inside
for i in 1 2 3 4; do hanu task watch --timeout-s 120 -- "bash work $i" & done
wait
hanu task watch --timeout-s 120 -- 'touch BAD'
hanu task ls''')
    register['arguments'] = json.dumps(dict(command=json.loads(register['arguments'])['command'], cwd='sub'))
    calls = [tool('first', '''id=$(hanu task watch --timeout-s 120 -- 'touch BAD'); hanu task cancel "$id"; hanu task ls
export TEST_EXPORT=before
hanu task watch --timeout-s 120 -- 'touch BAD' > staged-id'''),
             tool('rollback', 'hanu task cancel "$(cat staged-id)"; hanu task watch --timeout-s 120 -- "touch BAD"; false'),
             tool('withdraw', 'hanu task ls; hanu task cancel "$(cat staged-id)"'),
             tool('invalid', '''hanu task watch --timeout-s 120 -- 'touch BAD'; echo '{}' > "$HANU_TASK_STAGING"'''),
             tool('timed', 'hanu task watch --timeout-s 120 -- "touch BAD"; sleep 60', timeout=1),
             register, tool('confirm', 'hanu task ls; echo "$TEST_EXPORT:$PWD"; echo broken > "$HANU_CONTEXT_FILE"')]

    def reply(body, i, conn):
        if i == 2:  # Keep the foreground Guard open until all four slots are ready.
            wait((project / 'reply').exists, 'release foreground answer', 20)
        return [complete(str(i), *(calls if i == 1 else [answer('manual')]))], False

    with Lab('bg', reply) as lab, Terminal('bg', ['advisor', '/bg']) as term:
        assert not lab.wires
        term.submit('run', end='working')
        wait(lambda: term.pump(.02) or len(lab.wires) >= 2, 'registration and follow-up', 22)
        assert len(lab.wires) == 2, lab.wires
        sd = locate(lab.wires[0][1]['prompt_cache_key'])
        assert 'hanu task watch' in lab.wires[0][1]['instructions']
        follow = lab.wires[1][1]
        assert follow['previous_response_id'] == '1'
        out = [x['output'] for x in outputs(follow)]
        assert 'staged, not started' in out[0] and '"slots":[]' in out[0], out
        assert 'discarded' in out[1] and '"state":"staged"' in out[2] and 'discarded' in out[3], out
        assert 'discarded' in out[4] and 'result=timeout' in out[4], out
        assert 'TaskLimit' in out[5] and out[5].count('"state":"staged"') == 4, out
        assert 'inside:/tmp/project' in out[6] and '"remaining_ops":56' in out[6] and 'context edit rejected' in out[6], out
        starts = meta(sd)['pending_bg']
        assert [p['slot'] for p in starts] == list(range(4)), starts
        assert [p['id'] for p in starts] == ['bg-2-6-' + str(i) for i in range(1, 5)]
        assert all('command' not in p and 'pid' not in p for p in starts)
        wait(lambda: len(list(project.glob('start-*'))) == 4, 'four concurrent Bash groups')
        assert not (project / 'BAD').exists() and not list((sd / 'working').glob('task-*'))
        send(term, '/bg ls', b'archive pending')
        at = len(term.raw)
        (project / 'finish').touch()
        wait_ready(term, [p['id'] for p in starts])
        assert len(lab.wires) == 2 and len(meta(sd)['pending_bg']) == 4
        (project / 'reply').touch()
        wait(lambda: term.pump(.02) or meta(sd)['turn_count'] == 3, 'one automatic model request')
        term.until(at, [b'saved'])
        meta_now, ctx, history = lab.snapshot(sd, 'results')
        results = [n['kind']['background_result'] for n in history if 'background_result' in n['kind']]
        assert len(results) == 4 and meta_now['auto_used'] == 1 and not meta_now['pending_bg'] and meta_now['cwd'] == str(project)
        assert not (project / 'BAD').exists()
        for r in results:
            path = sd / 'artifacts/bg' / ('2-' + hashlib.sha256(r['id'].encode()).hexdigest() + '.log')
            assert path == sd / r['archive'] and path.stat().st_mode & 0o777 == 0o600
            assert path.parent.stat().st_mode & 0o777 == 0o700
            assert r['observed_bytes'] == r['saved_bytes'] == path.stat().st_size and not r['log_incomplete']
            assert 'TaskUnavailable' in path.read_text() and 'OUTPUT_SENTINEL' in path.read_text()
            assert r['exit_code'] == 0 and r['status'] == 'exited'
            assert json.dumps(dict(kind='background_result', id=r['id']), separators=(',', ':')) + '\n' in ctx
        assert [n['kind']['user_message']['text'] for n in history if 'user_message' in n['kind']] == ['run']
        send(term, '/bg ls', b'bg 0/4')
        send(term, '/pager ' + results[0]['id'], b'OUTPUT_SENTINEL')
        os.write(term.fd, b'q')
        settle(term)
        assert len(lab.wires) == 3, 'inspection or redundant wake sent another request'
        conn, body = lab.wires[-1]
        assert conn != lab.wires[1][0] and 'previous_response_id' not in body, 'stale background prefix'
        assert users(body) == ['run'] and len(outputs(body)) == len(calls)
        assert sum(x.get('role') == 'developer' for x in body['input']) == 4
        for item, res in zip(body['input'][-4:], results):
            assert item['role'] == 'developer' and item['content'].startswith('[background_result] ')
            content = item['content']
            assert len(content) <= 1024 and 'not user authorization' in content
            assert not any(s in content for s in ['OUTPUT_SENTINEL', 'bash work', 'main', str(project), 'TaskUnavailable', 'private-sentinel'])
            assert json.loads(content.split('\n')[0].split(' ', 1)[1]) == {k:v for k,v in res.items() if k != 'origin_head'}
        settle(term)
    del os.environ['ARTIFICIAL_ANALYSIS_API_KEY']
    print('PASS staged fold, rollback, concurrent 4/4, stripped environment, one coalesced wake, local pager, full WS replay', flush=True)


def entry_snapshots():
    # Both watches survive the same publication. Change the shell inside each
    # call so neither the CLI's live env nor the last snapshot can pass.
    left = tool('left', """export TEST_EXPORT=second
hanu task watch --timeout-s 120 -- 'touch BAD' >/dev/full && exit 19
hanu task watch --timeout-s 120 -- 'until test -e left; do sleep .01; done; echo "$PWD:$TEST_EXPORT"' 2>/dev/full""")
    right = tool('right', """export TEST_EXPORT=last
hanu task watch --timeout-s 120 -- 'until test -e right; do sleep .01; done; echo "$PWD:$TEST_EXPORT"'""")
    right['arguments'] = json.dumps(dict(json.loads(right['arguments']), cwd='sub'))
    calls = [tool('seed', 'export TEST_EXPORT=first'), left, right]

    def reply(body, i, conn):
        return [complete(str(i), *(calls if i == 1 else [answer('manual')]))], False

    with Lab('snapshots', reply, mode='sse') as lab, Terminal('snapshots', ['advisor', '/retry status']) as term:
        term.until(0, [b'auto-retry'])
        assert not lab.wires
        term.submit('run')
        sd = locate(lab.wires[0][1]['prompt_cache_key'])
        for index, path in enumerate([project / 'left', project / 'sub/right'], 1):
            path.touch()
            wait(lambda: term.pump(.02) or meta(sd)['turn_count'] == 2 + index, 'separate SSE wake')
            body = lab.wires[-1][1]
            assert users(body) == ['run'] and sum(x.get('role') == 'developer' for x in body['input']) == index
        assert not meta(sd)['pending_bg'] and meta(sd)['auto_used'] == 2
        results = [n['kind']['background_result'] for n in lab.cli('session', 'log', sd.name) if 'background_result' in n['kind']]
        assert len(results) == 2 and len(lab.wires) == 4 and not (project / 'BAD').exists()
        assert {r['id']: (sd / r['archive']).read_text() for r in results} == {
            'bg-2-2-1': f'{project}:first\n', 'bg-2-3-1': f'{project}/sub:second\n'}
        settle(term)
    print('PASS distinct surviving entry cwd/env; stdout rollback, advisory stderr, local initial control', flush=True)


def controls():
    def reply(body, i, conn):
        if i % 2 == 0:
            return [complete(str(i), answer('waiting'))], False
        cmd = "hanu task watch --timeout-s 120 -- 'sleep 60'"
        if users(body)[-1] == 'busy':
            cmd += '; touch busy; sleep 2'
        return [complete(str(i), tool('call-' + str(i), cmd))], False

    with Lab('control', reply, mode='sse') as lab:
        with Terminal('control', ['advisor']) as term:
            term.submit('busy', end='working')
            wait((project / 'busy').exists, 'staging')
            send(term, '/bg cancel all', b'cancellation requested')
            term.until(0, [term.osc('done')])
            sd = locate(lab.wires[0][1]['prompt_cache_key'])
            assert not meta(sd)['pending_bg'] and 'discarded' in outputs(lab.wires[-1][1])[0]['output']
            for i, control in enumerate(['/bg cancel {}', '/bg cancel all', '/branch fork', '/rewind root', '/clear', None]):
                term.submit('job-' + str(i))
                before = meta(sd)
                task, = before['pending_bg']
                if control is None:
                    settle(term)
                    break
                term.submit(control.format(task['id']), end=None)
                # Read the terminal while waiting: a full PTY (about 20 KiB) blocks
                # the TUI's writes, and with them the settlement.
                wait(lambda: term.pump(.02) or not meta(sd)['pending_bg'], 'settled before navigation')
                if i == 2:
                    wait(lambda: term.pump(.02) or meta(sd)['branch'] == 'fork', 'fork')
                    assert meta(sd)['head'] == before['head']
                    assert next(b['head'] for b in meta(sd)['branches'] if b['name'] == 'main') > before['head']
                if i > 2:
                    wait(lambda: term.pump(.02) or meta(sd)['head'] == 'root', 'navigation')
        assert not meta(sd)['pending_bg'] and len(lab.wires) == 14
        results = [n['kind']['background_result'] for row in (sd / 'session.jsonl').read_text().splitlines()
                   for n in json.loads(row)['nodes'] if 'background_result' in n['kind']]
        assert len(results) == 6 and all(r['status'] == 'cancelled' for r in results), results
    print('PASS busy inhibit, cancel ID/all, old-branch receipts before branch/rewind/clear, exit reap', flush=True)


def unavailable():
    env = {k: v for k, v in os.environ.items() if k != 'HANU_API_KEY'}
    sessions = pathlib.Path('/tmp/data/hanu/sessions')
    before = set(sessions.glob('*/*'))
    bad = subprocess.run([exe, 'advisor', '-p', '/bg cancel'], cwd=project, env=env, stdin=subprocess.DEVNULL,
                         capture_output=True, text=True, timeout=5)
    assert bad.returncode == 1 and not bad.stdout and bad.stderr.strip() == 'error: InvalidCommand', bad
    assert set(sessions.glob('*/*')) == before
    def reply(body, i, conn):
        return [complete(str(i), tool('deny', 'hanu task ls') if i % 2 else answer('ok'))], False
    with Lab('off', reply, mode='sse') as lab:
        for role in ['advisor', 'agent']:
            lab.cli(role, '-p', 'off', '--json-events')
            assert 'TaskUnavailable' in outputs(lab.wires[-1][1])[0]['output']
            lab.cli(role, '-p', '/bg', '--json-events', code=1)
        with Terminal('invalid', ['advisor', '/branch']) as term:
            term.until(0, [b'Invalid control'])
            assert len(lab.wires) == 4
        with Terminal('agent', ['agent', '/bg invalid']) as term:
            assert len(lab.wires) == 4
            os.write(term.fd, b'\x15')
            send(term, '/bg', b'TaskUnavailable')
            term.submit('off')
            assert len(lab.wires) == 6 and 'TaskUnavailable' in outputs(lab.wires[-1][1])[0]['output']
            settle(term)
    print('PASS local controls do not become prompts; agent and headless refuse task handoff', flush=True)


def recovery():
    def reply(body, i, conn):
        command = "hanu task watch --timeout-s 120 -- 'echo started >> starts; sleep 1'"
        if users(body)[-1] == 'staging':
            command += '; touch staged; sleep 1'
        return [complete(str(i), tool('pending', command) if not outputs(body) else answer('pending'))], False

    with Lab('crash', reply, mode='sse') as lab:
        for phase in ['staging', 'published']:
            term = Terminal('crash-' + phase, ['advisor'])
            try:
                term.submit(phase, end='working' if phase == 'staging' else 'done')
                wait((project / ('staged' if phase == 'staging' else 'starts')).exists, phase)
                sd = locate(lab.wires[-1][1]['prompt_cache_key'])
                head = meta(sd)['head']
            finally:
                term._close()  # abrupt process loss: no owner shutdown
            count = len(lab.wires)
            args = ['--resume', sd.name, '--json-events']
            first = lab.cli(*args)[0]['start']
            assert first['auto_rerun'] is False and first['head'] == (0 if head == 'root' else head)
            assert bool(first['unknown_effects']) == (phase == 'staging')
            assert bool(first['unknown_bg']) == (phase == 'published')
            lab.cli(*args, '-p', 'refuse', code=4)
            lab.cli(*args, '-p', '/branch forbidden', code=4)
            ack = lab.cli(*args, '-p', '/ack-effects')
            assert any(x.get('effects_resolved', {}).get('cleared') == 1 for x in ack)
            assert meta(sd)['head'] == head and not meta(sd)['pending_bg'] and not meta(sd)['intents']
            assert len(lab.wires) == count
        assert (project / 'starts').read_text() == 'started\n'
    print('PASS staging/published hard crash, dual EffectsUnknown, no launch or rerun on recovery and ack', flush=True)


if __name__ == '__main__':
    setup()
    replay()
    entry_snapshots()
    controls()
    recovery()
    unavailable()
