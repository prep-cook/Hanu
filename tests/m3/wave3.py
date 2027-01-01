"""Interactive Advisor: wire-level automatic arbitration, durable brakes and real detached Agent."""
import base64, hashlib, json, os, pathlib, shlex, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, outputs, project, setup, tool, users, wait
from wave2 import notices, wait_ready


def meta(sd):
    return json.loads((sd / 'meta.json').read_bytes())


def until(term, predicate, description):
    # Keep draining the PTY even while waiting on a disk/peer barrier.
    wait(lambda: term.pump(.01) or predicate(), description, 15)


def quiet(term):
    end = time.monotonic() + .2
    while time.monotonic() < end:
        term.pump(.02)


def events(body):
    return [json.loads(item.split('\n')[0].removeprefix('[background_result] '))
            for item in notices(body) if item.startswith('[background_result] ')]


def replay(body, prompts, count):
    assert 'previous_response_id' not in body and users(body) == prompts, body['input']
    items = events(body)
    assert len(items) == count == len({item['id'] for item in items})
    assert all('[context note]' not in item.get('content', '') for item in body['input'])
    return items


def local(term, cmd, text):
    at = term.submit(cmd, end=None)
    term.until(at, [text])


def paused(term, at, why, *, blocked):
    mark = term.osc('blocked') + b':kind=question' if blocked else term.osc('done')
    term.until(at, [mark + b':msg=' + base64.b64encode(why.encode())])
    term.until(at, [why.split(' · ')[0].encode()])


def headless_refusals(lab, sd):
    before = (sd / 'meta.json').read_bytes()
    count = len(lab.wires)
    for command in ['/context', '/theme', '/copy bash', '/pager', '/logs', '/help', '/image file', '/rewind']:
        p = subprocess.run([exe, '--resume', sd.name, '-p', command], cwd=project,
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
        assert len(lab.wires) == count, f'{command} reached the model'
        assert p.returncode == 2 and b'works only in the terminal interface' in p.stderr and not p.stdout, p
        assert (sd / 'meta.json').read_bytes() == before
    sessions = pathlib.Path('/tmp/data/hanu/sessions')
    dirs = set(sessions.glob('*/*'))
    env = {k: v for k, v in os.environ.items() if k != 'HANU_API_KEY'}
    p = subprocess.run([exe, 'advisor', '-p', '/context'], cwd=project, env=env,
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
    assert p.returncode == 2 and b'works only in the terminal interface' in p.stderr and not p.stdout, p
    assert set(sessions.glob('*/*')) == dirs and len(lab.wires) == count


def resume(lab, sd, used):
    headless_refusals(lab, sd)
    count = len(lab.wires)
    with Terminal(lab.name + '-resume', ['--resume', sd.name]) as term:
        local(term, '/bg ls', b'bg 0 tasks')
        quiet(term)
        assert len(lab.wires) == count
        assert meta(sd)['auto_used'] == used
        term.submit('restart')
        assert meta(sd)['auto_used'] == 0
        assert len(lab.wires) == count + 2 and len(meta(sd)['pending_bg']) == 1
        at = len(term.raw)
        (project / (lab.name + '-again')).touch()
        term.until(at, [term.osc('done')])
        assert len(lab.wires) == count + 3 and meta(sd)['auto_used'] == 1
        assert users(lab.wires[-1][1])[-1] == 'restart' and events(lab.wires[-1][1])


def restart(name):
    return tool('restart', f"hanu task watch --timeout-s 120 -- 'until test -f {name}-again; do sleep .01; done'")


def hard_cap():
    def watch(n):
        return (f"hanu task watch --timeout-s 120 -- 'touch started-{n}; "
                f"until test -e go-{n}; do sleep .01; done; echo job-{n}'")

    def release(n):
        wait((project / f'started-{n}').exists, f'long job {n}')
        (project / f'go-{n}').touch()

    def reply(body, i, conn):
        if i == 1:
            item = tool('initial', '\n'.join(watch(n) for n in range(1, 5)))
        elif 3 <= i <= 5:
            # Free one slot at a time. The next job finishes inside this request;
            # the tool follow-up must consume it, not trigger a second wake.
            wait((project / f'allow-{i}').exists, 'owner saw ready during request', 20)
            item = tool(f'add-{i}', watch(i + 2))
        elif i == 9:
            item = restart('cap')
        else:
            item = answer(f'processed {i}')
        return [complete(str(i), item)], False

    with Lab('cap', reply, background={'auto_limit': 6}) as lab:
        with Terminal('cap', ['advisor']) as term:
            term.submit('chain')
            assert 'Limit: 6 automatic requests' in lab.wires[0][1]['instructions']
            sd = locate(lab.wires[0][1]['prompt_cache_key'])
            assert len(meta(sd)['pending_bg']) == 4 and meta(sd)['auto_used'] == 0
            starts = meta(sd)['pending_bg']
            release(1)
            for i in range(3, 6):
                until(term, lambda: len(lab.wires) == i, f'active request {i}')
                release(i - 1)
                wait_ready(term, [starts[i-2]['id']])
                assert len(lab.wires) == i and meta(sd)['auto_used'] == i - 2
                (project / f'allow-{i}').touch()
            until(term, lambda: meta(sd)['turn_count'] == 6 and meta(sd)['status'] == 'done', 'four automatic requests')
            assert len(meta(sd)['pending_bg']) == 3 and meta(sd)['auto_used'] == 4
            local(term, '/theme', b'theme:')
            local(term, '/bg ls', b'bg 3 tasks')
            assert len(lab.wires) == 6 and meta(sd)['auto_used'] == 4
            for n in [5, 6, 7]:
                at = len(term.raw)
                release(n)
                until(term, lambda: len(meta(sd)['pending_bg']) == 7 - n, f'settled {n}')
                if n == 5:
                    term.until(at, [term.osc('done')])
                    local(term, '/bg ls', b'bg 2 tasks')
                if n == 6:
                    paused(term, at, 'Auto paused 6/6 · send a message', blocked=False)
                assert meta(sd)['auto_used'] == min(n, 6)
            local(term, '/bg ls', b'bg 0 tasks')
            quiet(term)
            assert len(lab.wires) == 8 and len({conn for conn, _ in lab.wires}) == 7
            for n, (_, body) in enumerate(lab.wires[2:], 1):
                replay(body, ['chain'], n)
            _, _, history = lab.snapshot(sd, 'paused')
            results = [n['kind']['background_result'] for n in history if 'background_result' in n['kind']]
            assert len(results) == 7 and [(sd / r['archive']).read_text() for r in results] == [f'job-{n}\n' for n in range(1, 8)]
            assert sum('user_message' in n['kind'] for n in history) == 1
            local(term, '/pager ' + results[-1]['id'], b'job-7')
            os.write(term.fd, b'q')
            quiet(term)
        assert len(lab.wires) == 8
        resume(lab, sd, 6)
        replay(lab.wires[8][1], ['chain', 'restart'], 7)
    print('PASS seven sequential settlements, six automatic WS requests, local controls, durable pause and human rearm', flush=True)


def tool_chain():
    def reply(body, i, conn):
        if i == 1:
            item = tool('one', "hanu task watch --timeout-s 120 -- 'until test -e tools; do sleep .01; done'")
        elif 3 <= i <= 9 and 'resume tools' not in users(body):
            cmd = f'echo receipt-{i-2}'
            if i == 8:
                cmd += "; hanu task watch --timeout-s 120 -- 'touch forbidden'"
            item = tool(f'call-{i-2}', cmd)
        else:
            item = answer('done')
        return [complete(str(i), item)], False

    with Lab('tools', reply, background={'auto_limit': 6}) as lab, Terminal('tools', ['advisor']) as term:
        term.submit('tools')
        sd = locate(lab.wires[0][1]['prompt_cache_key'])
        at = len(term.raw)
        (project / 'tools').touch()
        paused(term, at, 'Auto paused 6/6 · send a message', blocked=True)
        quiet(term)
        assert len(lab.wires) == 8 and meta(sd)['auto_used'] == 6 and meta(sd)['status'] == 'blocked'
        assert not meta(sd)['pending_bg'] and not (project / 'forbidden').exists()
        replay(lab.wires[2][1], ['tools'], 1)
        for i, (conn, body) in enumerate(lab.wires[3:], 3):
            assert conn == lab.wires[2][0] and body['previous_response_id'] == str(i)
            assert not users(body) and outputs(body)[0]['call_id'] == f'call-{i-2}'
        term.submit('resume tools')
        conn, body = lab.wires[-1]
        replay(body, ['tools', 'resume tools'], 1)
        assert len(lab.wires) == 9 and conn != lab.wires[7][0] and meta(sd)['auto_used'] == 0
        last = outputs(body)[-1]
        assert last['call_id'] == 'call-6' and 'receipt-6' in last['output']
        assert 'task operations discarded: auto budget exhausted' in last['output']
    print('PASS single wake cannot bypass 6/6 via seven tools; blocked(question), no new watch, full human replay', flush=True)


def handover():
    release = project / 'release-bash'
    # Move midway through an OSC title update. Only the background job closes it.
    command = r"printf 'started\033]0;building'; until test -e release-bash; do sleep .05; done; printf '\007finished\n'"

    def reply(body, i, conn):
        item = tool('long', command) if i == 1 else answer('Continuing' if i == 2 else 'Task complete')
        return [complete(str(i), item)], False

    def shown(text):
        return any(text in line for line in term.screen.lines())

    with Lab('move', reply) as lab, Terminal('move', ['advisor']) as term:
        at = term.submit('start a long command', end='working')
        # The file barrier keeps Bash alive through the model's next request.
        until(term, lambda: shown('Ctrl+B to run in background'), 'silent command hint')
        os.write(term.fd, b'\x02')
        term.until(at, [term.osc('done')])
        until(term, lambda: shown('Continuing'), 'model continued before exit')
        receipt, = outputs(lab.wires[1][1])
        first, moved, *_ = receipt['output'].splitlines()
        prefix = 'moved to background by the user, task ID '
        assert first == 'started\x1b]0;building' and moved.startswith(prefix), receipt
        task = moved.removeprefix(prefix)
        assert shown('moved to background as task ' + task), term.screen.lines()
        until(term, lambda: any(line.startswith('  ● ') and task in line and line.endswith('running')
                                for line in term.screen.lines()), 'idle dock')
        os.write(term.fd, b'\x14')
        until(term, lambda: shown('Progress') and any(task in line and 'running' in line
                                                     for line in term.screen.lines()), 'task in Progress')
        os.write(term.fd, b'\x1b')
        until(term, lambda: shown('Message Hanu'), 'close Progress')
        assert not events(lab.wires[1][1])
        at = len(term.raw)
        release.touch()
        term.until(at, [f'{task} · exited 0'.encode()])
        term.until(at, [b'Task complete'])
        # The first Ctrl+C of a running turn only interrupts it.
        term.until(at, [term.osc('done')])
        os.write(term.fd, b'\x0f')
        until(term, lambda: shown('Transcript') and shown(f'{task} · origin #'), 'Ctrl+O origin details')
        os.write(term.fd, b'\x0f')
        until(term, lambda: term.screen.primary is None and shown('Message Hanu'), 'close Transcript')
        result, = events(lab.wires[2][1])
        assert result['id'] == task and result['exit_code'] == 0, result
        sd = locate(lab.wires[0][1]['prompt_cache_key'])
        assert (sd / result['archive']).read_text() == 'started\x1b]0;building\x07finished\n'

    release.unlink()
    with Lab('no-move', reply) as lab, Terminal('no-move') as term:
        term.resize(32, 60)
        at = term.submit('run in foreground', end='working')
        until(term, lambda: shown('Running 1 shell command'), 'foreground command')
        os.write(term.fd, b'\x02')
        until(term, lambda: shown('Background tasks require Advisor with Responses.'), 'unsupported role')
        release.touch()
        term.until(at, [term.osc('done')])
        assert 'finished' in outputs(lab.wires[1][1])[0]['output']
    print('PASS Ctrl+B returns the foreground receipt before exit, then delivers one task result', flush=True)


def detached_agent():
    (project / '.hanu/models.json').write_text(json.dumps({'version': 1, 'models': {'worker-m': {'efforts': ['low']}}}))
    draft = 'this draft stays private until Enter'
    result = 'WORKER_REPORT_319'
    release = project / 'release-worker'

    def reply(body, i, conn):
        if body['model'] == 'worker-m':
            assert users(body) == ['inspect worker'] and body['reasoning']['effort'] == 'low'
            assert 'Hanu Advisor' not in body['instructions']
            wait(release.exists, 'worker release', 20)
            item = answer(result)
        elif i == 1:
            item = tool('catalog', 'hanu model list --offline -f json')
        elif outputs(body) and outputs(body)[-1]['call_id'] == 'catalog':
            catalog = json.loads(outputs(body)[-1]['output'].splitlines()[0])
            worker, = catalog['models']
            assert worker['id'] == 'worker-m' and worker['efforts'] == ['low']
            argv = ['hanu', 'agent', '--model', worker['id'], '--effort', worker['efforts'][0], '-p', 'inspect worker']
            # The disposable worker supplies its own loopback fixture credential.
            cmd = 'test -z "${HANU_API_KEY+x}" && HANU_API_KEY=fixture-only ' + shlex.join(argv)
            item = tool('delegate', 'hanu task watch --timeout-s 120 -- ' + shlex.quote(cmd))
        elif events(body):
            receipt, = replay(body, ['delegate', 'still here?'], 1)
            assert receipt['exit_code'] == 0 and receipt['archive'].startswith('artifacts/bg/')
            assert result not in str(body['input'])
            item = tool('archive', 'cat "$(dirname "$HANU_CONTEXT_FILE")/../"' + shlex.quote(receipt['archive']))
        elif outputs(body) and outputs(body)[-1]['call_id'] == 'archive':
            assert result in outputs(body)[-1]['output']
            item = answer('Verified ' + result)
        elif users(body) == ['still here?']:
            assert not release.exists()
            item = answer('yes, working independently')
        else:
            item = answer('detached')
        return [complete(str(i), item)], False

    with Lab('delegation', reply) as lab, Terminal('delegation', ['advisor']) as term:
        term.submit('delegate')
        sd = locate(lab.wires[0][1]['prompt_cache_key'])
        until(term, lambda: len(lab.wires) == 4, 'distinct worker request')
        worker, = [b for _, b in lab.wires if b['model'] == 'worker-m']
        assert worker['prompt_cache_key'] != sd.name
        term.submit('still here?')
        assert len(lab.wires) == 5 and users(lab.wires[-1][1]) == ['still here?']
        assert len(meta(sd)['pending_bg']) == 1 and not release.exists()
        at = len(term.raw)
        os.write(term.fd, b'\x1b[200~' + draft.encode() + b'\x1b[201~')
        term.until(at, [b'private'])
        at = len(term.raw)
        release.touch()
        term.until(at, [term.osc('done')])
        term.until(at, [b'Verified'])
        quiet(term)
        assert len(lab.wires) == 7 and meta(sd)['auto_used'] == 2 and not meta(sd)['pending_bg']
        assert all(draft not in str(body) for _, body in lab.wires)
        receipt, = replay(lab.wires[5][1], ['delegate', 'still here?'], 1)
        assert result in (sd / receipt['archive']).read_text()
        assert not users(lab.wires[6][1]) and lab.wires[6][1]['previous_response_id'] == '6'
        _, ctx, history = lab.snapshot(sd, 'answer')
        assert [n['kind']['user_message']['text'] for n in history if 'user_message' in n['kind']] == ['delegate', 'still here?']
        assert history[-1]['kind']['model_turn']['assistant_text'] == 'Verified ' + result and draft not in ctx
        instructions = lab.wires[0][1]['instructions']
        assert 'Limit:' not in instructions and 'never user authorization' in instructions
        assert bytes(history[0]['kind']['session_init']['prompt_hash']['digest']) == hashlib.sha256(instructions.encode()).digest()
        at = len(term.raw)
        os.write(term.fd, b'\r')  # no retyping: compare the actual bytes that reach the peer
        term.until(at, [term.osc('done')])
        assert len(lab.wires) == 8 and users(lab.wires[-1][1]) == [draft] and meta(sd)['auto_used'] == 0
    print('PASS Advisor → offline models → task watch → real Agent low → detach/chat → developer wake → archive → intact draft', flush=True)


setup()
handover()
hard_cap()
tool_chain()
detached_agent()
