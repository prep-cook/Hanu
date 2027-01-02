"""Wave 2: real task subprocesses, Bash groups, idle PTY and Responses replay."""
import hashlib, json, os, pathlib, re, subprocess, sys, threading, time
from contextlib import ExitStack
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, outputs, project, setup, tool, users, wait


def meta(sd):
    return json.loads((sd / 'meta.json').read_bytes())


def send(term, line, needle):
    at = term.submit(line, end=None)
    term.until(at, [needle])


def running(term, n):
    """The heading of `/bg ls` counts exactly n running tasks."""
    at = term.submit('/bg ls', end=None)
    heading = re.compile(rb'(?<!\d)%d background tasks running' % n)
    wait(lambda: term.pump(.02) or heading.search(term.raw, at), f'{n} running')


def settle(term):
    # The done OSC can be painted just before the owner hands the worker back.
    deadline = time.monotonic() + .2
    while time.monotonic() < deadline:
        term.pump(.02)


def wait_ready(term, ids):
    # The foreground Guard holds these slots until the peer is released. Only
    # the owner can attest to ready (after reap, archive sync and notification).
    patterns = [re.compile(rf'\b{re.escape(task)}  +finished\b') for task in ids]

    def ready():
        # Each listing is a notice, committed (printed whole) once.
        term.submit('/bg ls', end=None)
        deadline = time.monotonic() + .1
        while time.monotonic() < deadline:
            term.pump(.02)
            lines = term.screen.history()
            if all(any(p.search(line) for line in lines) for p in patterns):
                return True
        return False

    wait(ready, f'mailbox ready: {ids}', 12)


def notices(body, running=None, omitted=0):
    items = [x['content'] for x in body['input'] if x.get('role') == 'developer']
    assert 1 <= len(items) <= 16 and all(len(x.encode()) <= 1024 for x in items), items
    summary, = [x for x in items if x.startswith('[background]')]
    for x in items:
        assert re.search(r'(?m)^memory: [0-9.]+ GiB available of [0-9.]+ GiB$', x), x
        assert 'running: ' in x, x
    count = re.search(r'running: (\d+)\b', summary)
    assert count and (running is None or int(count[1]) == running), summary
    if omitted:
        assert f'+{omitted} more' in summary and 'hanu task ls' in summary, summary
    else:
        assert ' more' not in summary, summary
    return [x for x in items if x != summary]


def policy():
    for cap in (3, 4, 5, 0):
        label = f'policy-{cap}'
        release = project / (label + '-release')
        command = f'until test -e {release}; do sleep .05; done'
        watch = f"hanu task watch --timeout-s 60 -- '{command}'"
        calls = [tool('launch', f'ulimit -n; for i in {{1..{cap or 1}}}; do {watch}; done')]
        if cap:
            calls.append(tool('overflow', "hanu task watch --timeout-s 60 -- 'touch BAD'"))

        def reply(body, i, conn):
            return [complete(str(i), *(calls if i == 1 else [answer('ok')]))], False

        with Lab(label, reply) as lab:
            key = 'background.max_tasks'
            subprocess.run([exe, 'config', 'set', key, str(cap)], cwd=project, check=True)
            assert str(cap) in subprocess.check_output([exe, 'config', 'get', key], cwd=project, text=True)
            limit = 256 if cap else 64
            with Terminal(label, ['advisor'], nofile=(48, limit)) as term:
                term.submit('run')
                follow = lab.wires[1][1]
                results = outputs(follow)
                assert str(limit) in results[0]['output'], results
                items = notices(follow, cap)
                starts = [x for x in items if x.startswith('[background_start]')]
                assert len(starts) == (cap or 1), items
                if cap:
                    assert f'background.max_tasks={cap} reached' in results[1]['output'], results
                    running(term, cap)
                    release.touch()
                else:
                    assert 'insufficient FD headroom: limit=64' in starts[0] and 'reserve=64' in starts[0], starts
                wait(lambda: term.pump(.02) or any('[background_result]' in str(b) for _, b in lab.wires), 'settlement')
                sd = locate(lab.wires[0][1]["prompt_cache_key"])
                wait(lambda: term.pump(.02) or not meta(sd)["pending_bg"], "all tasks settled")
                settle(term)
                completed = [x for _, b in lab.wires for x in notices(b) if x.startswith('[background_result]')]
                assert completed and not (project / 'BAD').exists()
                term.until(0, [b'Background('])
                os.write(term.fd, b'\x0f')
                wait(lambda: term.pump(.02) or ('Transcript' in '\n'.join(term.screen.lines())
                                                and 'memory: ' in '\n'.join(term.screen.lines())), 'Ctrl+O memory diagnostics')
                os.write(term.fd, b'\x0f')
                wait(lambda: term.pump(.02) or (term.screen.primary is None
                                                and 'Transcript' not in '\n'.join(term.screen.lines())), 'close Transcript')
                if not cap:
                    assert 'fd_headroom' in completed[0], completed
                print('PASS', label, results[-1]['output'][-300:], starts[0], completed[0], flush=True)


def archive_caps():
    for cause, per_task, total, offset in [('archive_max', 7, 31, 7), ('archive_total', 31, 5, 5)]:
        release = project / (cause + '-release')
        marker = project / (cause + '-after')
        quiet = project / (cause + '-quiet')
        # Hold the noisy worker across the next request. Its sibling produces
        # no output, so it cannot take the noisy worker's last reservation.
        noisy = (f'printf ABCDEFGHI; printf %0100000d 0; touch {marker}; '
                 f'until test -e {release}; do printf %065536d 0; sleep .01; done')
        calls = [tool('start', f"hanu task watch --timeout-s 60 -- '{noisy}'\n"
                      f"hanu task watch --timeout-s 60 -- 'until test -e {marker}; do sleep .01; done; touch {quiet}'")]

        def reply(body, i, conn):
            if i == 2:
                wait(quiet.exists, 'quiet sibling past the cut')
                return [complete(str(i), tool('inspect', 'hanu task ls > live-page'))], False
            return [complete(str(i), *(calls if i == 1 else [answer('done')]))], False

        with Lab(cause, reply) as lab:
            for key, value in [('archive_max', per_task), ('archive_total', total)]:
                subprocess.run([exe, 'config', 'set', 'background.' + key, str(value)], cwd=project, check=True)
            with Terminal(cause, ['advisor']) as term, ExitStack() as cleanup:
                cleanup.callback(release.touch)
                term.submit('capture')
                sd = locate(lab.wires[0][1]['prompt_cache_key'])
                live = json.loads((project / 'live-page').read_bytes())['slots'][0]
                assert live['state'] == 'running' and marker.exists() and quiet.exists(), live
                progress = live['progress']
                assert progress['cut'] == cause and progress['cut_offset'] == progress['saved_bytes'] == offset, live
                assert progress['observed_bytes'] >= 100009 and progress['log_incomplete'] and not progress['archive_error']
                tui_archive(term, live['id'], cause, offset)
                send(term, '/bg ls', f'cut {cause} at byte {offset}'.encode())
                items = [x for _, body in lab.wires for x in notices(body) if x.startswith('[background_archive] ')]
                assert len(items) == 1, items
                event = json.loads(items[0].splitlines()[0].split(' ', 1)[1])
                assert event['id'] == live['id'] and event['progress']['cut'] == cause
                release.touch()
                wait(lambda: term.pump(.02) or any(cause in x for _, body in lab.wires for x in notices(body)
                                                    if x.startswith('[background_result] ')), 'cut on replay')
                settle(term)
                _, _, history = lab.snapshot(sd, 'cuts')
                results = [n['kind']['background_result'] for n in history if 'background_result' in n['kind']]
                assert len(results) == 2 and all(r['exit_code'] == 0 for r in results), results
                r, = [r for r in results if r['id'] == live['id']]
                assert r['cut'] == cause and r['cut_offset'] == r['saved_bytes'] == offset
                assert r['observed_bytes'] >= progress['observed_bytes'] and r['log_incomplete']
                assert (sd / r['archive']).read_bytes() == b'ABCDEFGHI'[:offset]
                send(term, '/pager ' + r['id'], b'ABCDE')
                os.write(term.fd, b'q')
                settle(term)
    print('PASS exact task and live caps, post-cut output, quiet sibling, listings, peer and pager', flush=True)


def tui_archive(term, task, cause, offset):
    """The dock names the noisy task's cut beside its running state; Progress
    follows it past the cut, the observed count still moving; the pager reads
    only the saved prefix."""
    label = f'cut {cause} at byte {offset}'
    observed = re.compile(rf'saved {offset}/(\d+) B')

    def screen(needle):
        return term.pump(.05) or next((line for line in term.screen.lines() if needle in line), None)

    def dock():
        return term.pump(.05) or next((line for line in term.screen.lines() if line.startswith('  ● ') and task in line), None)

    row = wait(dock, 'dock row')
    assert label in row and observed.search(row), term.screen.lines()
    os.write(term.fd, b'\x14')
    # Running lines sort first, and an auto-wake turn moves main among them:
    # follow by number, then check the header names the task.
    number = re.compile(rf'^\S?\s+(\d)\s+\S+\s+{task} ')
    for _ in range(5):
        digit = wait(lambda: term.pump(.05) or next((m.group(1) for line in term.screen.lines() if (m := number.match(line))), None), 'Progress line')
        os.write(term.fd, digit.encode() + b'o')
        if wait(lambda: term.pump(.05) or ((h := term.screen.lines()[0].split()[:1]) != ['Progress'] and h) or None, 'follow header') == [task]:
            break
        os.write(term.fd, b'\x1b')
    assert term.screen.lines()[0].split()[:1] == [task], term.screen.lines()
    first = int(observed.search(wait(lambda: screen(label), 'follow facts')).group(1))
    later, deadline = first, time.monotonic() + 8
    while later <= first and time.monotonic() < deadline:
        if found := screen(label):
            later = int(observed.search(found).group(1))
    assert later > first, (first, term.screen.lines())
    os.write(term.fd, b'\x1b')
    wait(lambda: screen(' Progress'), 'Progress list')
    os.write(term.fd, b'\x1b')
    wait(lambda: screen('Message Hanu'), 'Progress closed')
    send(term, '/pager ' + task, label.encode())
    wait(lambda: term.pump(.05) or 'ABCDEFGHI'[:offset] in [line.strip() for line in term.screen.lines()], 'saved prefix')
    os.write(term.fd, b'q')
    wait(lambda: screen('Message Hanu'), 'pager closed')


def replay():
    (project / 'sub').mkdir()
    os.environ['ARTIFICIAL_ANALYSIS_API_KEY'] = 'private-sentinel'
    (project / 'sub' / 'work').write_text('''set -eu
[[ $PWD == /tmp/project/sub ]]
if (( $1 <= 4 )); then [[ $TEST_EXPORT == before ]]; else [[ $TEST_EXPORT == inside ]]; fi
[[ -z ${HANU_CONTEXT_FILE+x}${HANU_TASK_STATE+x}${HANU_TASK_STAGING+x}${HANU_API_KEY+x}${ARTIFICIAL_ANALYSIS_API_KEY+x} ]]
hanu task ls 2>&1 && exit 17
export TEST_EXPORT=dirty
cd ..
: > start-$1
while [[ ! -f finish ]]; do sleep .03; done
printf OUTPUT_SENTINEL-$1
''')
    register = tool('register', '''export TEST_EXPORT=inside
for i in 1 2 3 4; do hanu task watch --timeout-s 120 -- "bash work $i" & done
wait
hanu task ls''')
    register['arguments'] = json.dumps(dict(command=json.loads(register['arguments'])['command'], cwd='sub'))
    calls = [tool('first', '''id=$(hanu task watch --timeout-s 120 -- 'touch BAD'); hanu task cancel "$id"; hanu task ls
export TEST_EXPORT=before
hanu task watch --timeout-s 120 -- 'touch BAD' > staged-id'''),
             tool('rollback', 'hanu task cancel "$(cat staged-id)"; hanu task watch --timeout-s 120 -- "touch BAD"; false'),
             tool('withdraw', 'hanu task ls; hanu task cancel "$(cat staged-id)"'),
             tool('invalid', '''hanu task watch --timeout-s 120 -- 'touch BAD'; echo '{}' > "$HANU_TASK_STAGING"'''),
             tool('timed', 'hanu task watch --timeout-s 120 -- "touch BAD"; sleep 60', timeout=1),
             register, tool('more', 'for i in {5..16}; do hanu task watch --timeout-s 120 -- "cd sub && bash work $i"; done'),
             tool('confirm', 'hanu task ls > staged.json; hanu task ls; echo "$TEST_EXPORT:$PWD"; echo broken > "$HANU_CONTEXT_FILE"')]

    release = threading.Event()

    def reply(body, i, conn):
        if i == 2:  # Keep the foreground Guard open until all slots are ready.
            assert release.wait(30), 'release foreground answer'
        if i == 4:
            return [complete(str(i), tool('lookup', 'hanu task ls --cursor 0 > page.json'))], False
        return [complete(str(i), *(calls if i == 1 else [answer('manual')]))], False

    with Lab('bg', reply) as lab, Terminal('bg', ['advisor', '/bg']) as term, ExitStack() as cleanup:
        cleanup.callback(release.set)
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
        assert 'TaskLimit' not in out[5] and out[5].count('"state":"staged"') == 4, out
        assert 'TaskLimit' not in out[6], out[6]
        assert 'inside:/tmp/project' in out[7] and 'context edit rejected' in out[7], out
        staged = json.loads((project / 'staged.json').read_bytes())
        assert staged['occupied'] == 16 and staged['running'] == 0 and staged['remaining_ops'] == 44, staged
        starts = meta(sd)['pending_bg']
        assert [p['slot'] for p in starts] == list(range(16)), starts
        ids = [p['id'] for p in starts]
        assert ids == [f'bg-2-{call}-{i}' for call, n in [(6, 4), (7, 12)] for i in range(1, n + 1)]
        assert [row['id'] for row in staged['slots']] == ids
        assert not notices(lab.wires[0][1], 0)
        started = notices(follow, 16, omitted=1)
        assert len(started) == 15
        for item, task in zip(started, ids[1:]):
            assert item.splitlines()[0] == '[background_start] ' + task and 'bash work' not in item, item
        assert all('command' not in p and 'pid' not in p for p in starts)
        wait(lambda: len(list(project.glob('start-*'))) == 16, 'sixteen concurrent Bash groups')
        assert not (project / 'BAD').exists() and not list((sd / 'working').glob('task-*'))
        running(term, 16)
        send(term, '/bg cancel ' + ids[-1], b'cancellation requested')
        wait_ready(term, [ids[-1]])
        at = len(term.raw)
        (project / 'finish').touch()
        wait_ready(term, ids)
        assert len(lab.wires) == 2 and len(meta(sd)['pending_bg']) == 16
        release.set()
        wait(lambda: term.pump(.02) or meta(sd)['turn_count'] == 3, 'one automatic model request')
        term.until(at, [b'Background('])
        meta_now, ctx, history = lab.snapshot(sd, 'results')
        results = [n['kind']['background_result'] for n in history if 'background_result' in n['kind']]
        assert [r['id'] for r in results] == ids and meta_now['auto_used'] == 1 and not meta_now['pending_bg'] and meta_now['cwd'] == str(project)
        assert not (project / 'BAD').exists()
        for r in results:
            path = sd / 'artifacts/bg' / ('2-' + hashlib.sha256(r['id'].encode()).hexdigest() + '.log')
            assert path == sd / r['archive'] and path.stat().st_mode & 0o777 == 0o600
            assert path.parent.stat().st_mode & 0o777 == 0o700
            assert r['observed_bytes'] == r['saved_bytes'] == path.stat().st_size and not r['log_incomplete']
            if r['id'] == ids[-1]:
                assert r['status'] == 'cancelled'
            else:
                assert 'TaskUnavailable' in path.read_text() and 'OUTPUT_SENTINEL' in path.read_text()
                assert r['exit_code'] == 0 and r['status'] == 'exited'
            assert json.dumps(dict(kind='background_result', id=r['id']), separators=(',', ':')) + '\n' in ctx
        assert [n['kind']['user_message']['text'] for n in history if 'user_message' in n['kind']] == ['run']
        running(term, 0)
        send(term, '/pager ' + results[1]['id'], b'OUTPUT_SENTINEL')
        os.write(term.fd, b'q')
        settle(term)
        assert len(lab.wires) == 3, 'inspection or redundant wake sent another request'
        conn, body = lab.wires[-1]
        assert conn != lab.wires[1][0] and 'previous_response_id' not in body, 'stale background prefix'
        assert users(body) == ['run'] and len(outputs(body)) == len(calls)
        replayed = notices(body, 0, omitted=1)
        assert len(replayed) == 15
        for content, res in zip(replayed, results[1:]):
            assert content.startswith('[background_result] ')
            assert len(content) <= 1024 and 'not user authorization' in content
            assert not any(s in content for s in ['OUTPUT_SENTINEL', 'bash work', 'main', str(project), 'TaskUnavailable', 'private-sentinel'])
            wire = json.loads(content.split('\n')[0].split(' ', 1)[1])
            assert {k:v for k,v in wire.items() if v is not None} == {k:v for k,v in res.items() if k != 'origin_head' and v is not None}
        term.submit('lookup')
        page = json.loads((project / 'page.json').read_bytes())
        assert page['running'] == page['occupied'] == 0 and not page['slots']
        assert page['next_cursor'] is None and ids[0] in {n['id'] for n in page['notices']}, page
        settle(term)
    del os.environ['ARTIFICIAL_ANALYSIS_API_KEY']
    print('PASS staged fold, rollback, 16 concurrent tasks, stripped environment, one coalesced wake, local pager, full WS replay', flush=True)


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
            items = notices(body, 2 - index)
            assert users(body) == ['run'] and len(items) == index
            assert all(x.startswith('[background_result] ') for x in items)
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
    assert bad.returncode == 2 and not bad.stdout and bad.stderr.strip() == "error: InvalidCommand: invalid arguments for '/bg'", bad
    assert set(sessions.glob('*/*')) == before
    def reply(body, i, conn):
        return [complete(str(i), tool('deny', 'hanu task ls') if i % 2 else answer('ok'))], False
    with Lab('off', reply, mode='sse') as lab:
        for role in ['advisor', 'agent']:
            lab.cli(role, '-p', 'off', '--json-events')
            assert 'TaskUnavailable' in outputs(lab.wires[-1][1])[0]['output']
            lab.cli(role, '-p', '/bg', '--json-events', code=1)
        with Terminal('invalid', ['advisor', '/branch']) as term:
            term.until(0, [b'Usage: /branch NAME'])
            assert len(lab.wires) == 4
        with Terminal('agent', ['agent', '/bg invalid']) as term:
            assert len(lab.wires) == 4
            os.write(term.fd, b'\x15')
            send(term, '/bg', b'/bg requires')
            term.submit('off')
            assert len(lab.wires) == 6 and 'TaskUnavailable' in outputs(lab.wires[-1][1])[0]['output']
            settle(term)
    print('PASS local controls do not become prompts; agent and headless refuse task handoff', flush=True)


def recovery():
    def reply(body, i, conn):
        if users(body)[-1] == 'staging':
            command = "hanu task watch --timeout-s 120 -- 'touch BAD'; touch staged; sleep 1"
        else:
            command = '''for i in {1..6}; do
  hanu task watch --timeout-s 120 -- "echo started >> starts; touch crash-$i; until test -e crash.release; do sleep .05; done; touch stopped-$i"
done'''
        return [complete(str(i), tool('pending', command) if not outputs(body) else answer('pending'))], False

    with Lab('crash', reply, mode='sse') as lab:
        for phase in ['staging', 'published']:
            term = Terminal('crash-' + phase, ['advisor'])
            try:
                term.submit(phase, end='working' if phase == 'staging' else 'done')
                if phase == 'staging':
                    wait((project / 'staged').exists, phase)
                else:
                    wait(lambda: len(list(project.glob('crash-*'))) == 6, phase)
                sd = locate(lab.wires[-1][1]['prompt_cache_key'])
                before = meta(sd)
                head = before['head']
                pending = before['pending_bg']
                assert len(pending) == (6 if phase == 'published' else 0)
                archives = list((sd / 'artifacts/bg').glob('*.log'))
                assert len(archives) == len(pending)
            finally:
                term._close()  # abrupt process loss: no owner shutdown
            count = len(lab.wires)
            args = ['--resume', sd.name, '--json-events']
            first = lab.cli(*args)[0]['start']
            assert first['auto_rerun'] is False and first['head'] == (0 if head == 'root' else head)
            assert bool(first['unknown_effects']) == (phase == 'staging')
            assert first['unknown_bg'] == pending
            assert all(path.exists() for path in archives)
            failed, = lab.cli(*args, '--fork', '--session-id', 'unsafe', code=1)
            assert 'unsettled effects' in failed['start_error']['message']
            assert not (sd.parent / 'unsafe').exists()
            lab.cli(*args, '-p', 'refuse', code=4)
            lab.cli(*args, '-p', '/branch forbidden', code=4)
            if pending:
                (project / 'crash.release').touch()
                wait(lambda: len(list(project.glob('stopped-*'))) == len(pending), 'orphan processes finished')
            epoch = meta(sd)['epoch']
            ack = lab.cli(*args, '-p', '/ack-effects')
            assert any(x.get('effects_resolved', {}).get('cleared') == (len(pending) or 1) for x in ack)
            assert meta(sd)['epoch'] > epoch and not any(path.exists() for path in archives)
            assert meta(sd)['head'] == head and not meta(sd)['pending_bg'] and not meta(sd)['intents']
            assert len(lab.wires) == count
            fork = lab.cli(*args, '--fork')[0]['start']
            assert fork['forked_from'] == sd.name and not fork['unknown_bg']
        assert (project / 'starts').read_text() == 'started\n' * 6 and not (project / 'BAD').exists()
    print('PASS staging/published hard crash, dual EffectsUnknown, no launch or rerun on recovery and ack', flush=True)


if __name__ == '__main__':
    setup()
    policy()
    if 'policy' in sys.argv:
        sys.exit(0)
    archive_caps()
    replay()
    entry_snapshots()
    controls()
    recovery()
    unavailable()
