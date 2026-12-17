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
        assert p.returncode == 1 and b'TuiOnly' in p.stderr and not p.stdout, p
        assert (sd / 'meta.json').read_bytes() == before
    sessions = pathlib.Path('/tmp/data/hanu/sessions')
    dirs = set(sessions.glob('*/*'))
    env = {k: v for k, v in os.environ.items() if k != 'HANU_API_KEY'}
    p = subprocess.run([exe, 'advisor', '-p', '/context'], cwd=project, env=env,
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
    assert p.returncode == 1 and b'TuiOnly' in p.stderr and not p.stdout, p
    assert set(sessions.glob('*/*')) == dirs and len(lab.wires) == count


def resume(lab, sd, used, tripped):
    headless_refusals(lab, sd)
    count = len(lab.wires)
    with Terminal(lab.name + '-resume', ['--resume', sd.name]) as term:
        local(term, '/bg ls', b'bg 0 tasks')
        quiet(term)
        assert len(lab.wires) == count
        assert meta(sd)['auto_used'] == used and meta(sd)['auto_tripped'] is tripped
        term.submit('restart')
        assert meta(sd)['auto_used'] == 0 and meta(sd)['auto_tripped'] is False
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
        return (f"hanu task watch --timeout-s 120 -- 'sleep 2.1; touch started-{n}; "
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

    with Lab('cap', reply) as lab:
        with Terminal('cap', ['advisor']) as term:
            term.submit('chain')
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
                assert meta(sd)['auto_used'] == min(n, 6) and not meta(sd)['auto_tripped']
            local(term, '/bg ls', b'bg 0 tasks')
            quiet(term)
            assert len(lab.wires) == 8 and len({conn for conn, _ in lab.wires}) == 7
            for n, (_, body) in enumerate(lab.wires[2:], 1):
                replay(body, ['chain'], n)
            _, _, history = lab.snapshot(sd, 'paused')
            results = [n['kind']['background_result'] for n in history if 'background_result' in n['kind']]
            assert len(results) == 7 and [(sd / r['archive']).read_text() for r in results] == [f'job-{n}\n' for n in range(1, 8)]
            assert all(r['duration_ms'] > 2000 for r in results)
            assert sum('user_message' in n['kind'] for n in history) == 1
            local(term, '/pager ' + results[-1]['id'], b'job-7')
            os.write(term.fd, b'q')
            quiet(term)
        assert len(lab.wires) == 8
        resume(lab, sd, 6, False)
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

    with Lab('tools', reply) as lab, Terminal('tools', ['advisor']) as term:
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


def rapid():
    # Register one fast task per wake. Release it at the immediately following
    # request, never after waiting for other tasks, PTY frames or model answers.
    def reply(body, i, conn):
        if i in (1, 3, 5):
            cmd = 'exit 1' if i == 3 else 'true'
            item = tool(f'fast-{i}', f"hanu task watch --timeout-s 120 -- 'until test -e rapid-{i}; do sleep .01; done; {cmd}'")
        elif i in (2, 4, 6):
            assert outputs(body)[-1]['call_id'] == f'fast-{i-1}'
            (project / f'rapid-{i-1}').touch()
            item = answer('fast result')
        else:
            item = restart('rapid') if i == 7 else answer('done')
        return [complete(str(i), item)], False

    with Lab('rapid', reply) as lab:
        with Terminal('rapid', ['advisor']) as term:
            at = term.submit('quick', end='working')
            until(term, lambda: lab.wires, 'quick request')
            sd = locate(lab.wires[0][1]['prompt_cache_key'])
            paused(term, at, 'rapid exits · /bg · send a message', blocked=True)
            quiet(term)
            # Two wakes and their two tool follow-ups; no third wake.
            assert len(lab.wires) == 6 and meta(sd)['auto_used'] == 4 and meta(sd)['auto_tripped']
            for n in (1, 2):
                replay(lab.wires[2*n][1], ['quick'], n)
            assert not meta(sd)['pending_bg']
            results = [n['kind']['background_result'] for n in lab.cli('session', 'log', sd.name) if 'background_result' in n['kind']]
            assert [r['exit_code'] for r in results] == [0, 1, 0] and max(r['duration_ms'] for r in results) <= 2000
        resume(lab, sd, 4, True)
    print('PASS live rapid exits latch before third wake, persist across resume, reset only on human publication', flush=True)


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
        assert '6 automatic requests' in instructions and 'never user authorization' in instructions
        assert bytes(history[0]['kind']['session_init']['prompt_hash']['digest']) == hashlib.sha256(instructions.encode()).digest()
        at = len(term.raw)
        os.write(term.fd, b'\r')  # no retyping: compare the actual bytes that reach the peer
        term.until(at, [term.osc('done')])
        assert len(lab.wires) == 8 and users(lab.wires[-1][1]) == [draft] and meta(sd)['auto_used'] == 0
    print('PASS Advisor → offline models → task watch → real Agent low → detach/chat → developer wake → archive → intact draft', flush=True)


setup()
hard_cap()
tool_chain()
rapid()
detached_agent()
