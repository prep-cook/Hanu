"""Run /model and /effort against the isolated gateway and real launch layers."""
import json, os, pathlib, subprocess, sys, threading
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Reject, Terminal, answer, click, complete, exe, locate, project, setup, tool, users, wait
from settings import close, see

USER = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
PROJECT = project / '.hanu/config.json'
CATALOG = USER.with_name('models.json')
UP, DOWN, HOME, END = b'\x1b[A', b'\x1b[B', b'\x1b[H', b'\x1b[F'
SESSION = 'Applied to this session only.'
SAVED = 'Saved as default and applied now.'
MASKED = 'Saved; project setting takes precedence; session unchanged'
MODEL = 'Switch model'
EFFORT = 'Reasoning effort'


def prepare(**overrides):
    # Keep the lab's transport and retry policy, but bind the default in User.
    cfg = json.loads(PROJECT.read_bytes())
    user = dict(json.loads(USER.read_bytes()), model=cfg.pop('model'), reasoning_effort='low')
    USER.write_text(json.dumps(user))
    PROJECT.write_text(json.dumps(dict(cfg, **overrides)))
    models = {name: dict(api='responses', efforts=['low', 'high'], default_effort='low',
                         price=dict(input=rate, output=rate), context_window=rate * 64000)
              for name, rate in [('fixture', 1), ('second', 2)]}
    models.update({f'test-{i}': dict(api='responses') for i in range(6)})
    models['only-high'] = dict(api='responses', efforts=['high'])
    models['z-chat'] = dict(api='chat_completions', profile='glm')
    CATALOG.write_text(json.dumps(dict(version=1, models=models)))
    return user


def press(t, keys, expected):
    os.write(t.fd, keys)
    try:
        return see(t, expected)
    except AssertionError:
        print('\n'.join(t.screen.lines()), flush=True)
        raise


def pick(t, keys, expected):
    press(t, b'/model\r', MODEL)
    return press(t, keys, expected)


def reply(body, i, conn):
    reasoning = dict(type='reasoning', id=f'private-{i}', encrypted_content=f'opaque-{i}', summary=[])
    event = complete(f'r{i}', reasoning, answer(f'answer {i}'))
    event['response']['model'] = 'served-alias'
    return [event], False


def idle():
    with Lab('idle', reply) as lab:
        prepare()
        with Terminal('idle', ['--session-id', 'idle'], shell=True) as t:
            journal = locate('idle') / 'session.jsonl'
            files = [journal, USER, PROJECT, CATALOG]
            before = [p.read_bytes() for p in files]
            press(t, b'/effort high\r', '[PROVIDER/]ID or /effort')
            press(t, b'/model a b\r', '[PROVIDER/]ID')
            press(t, b'\x15/model test-1\r', '❯ test-1')
            press(t, b'\x1b', 'Message Hanu')
            press(t, b'/m\t', '❯ /model')
            lines = press(t, b'\r', MODEL)
            assert t.screen.mouse_modes and t.screen.primary is None
            for label, expected in [('second', '❯ second'), ('high', '[high]'), ('Esc cancel', 'Message Hanu')]:
                y = next(i for i, row in enumerate(lines) if label in row and (label != 'high' or '[low]' in row))
                lines = press(t, click(lines, y, label), expected)
            assert not t.screen.mouse_modes
            lines = press(t, b'/model\r', MODEL)
            assert not lines[-4], lines
            lines = press(t, b'\x1b[6~', '❯ test-3')
            assert lines[-4].strip() == 'Switching models re-reads the context once.', lines
            lines = press(t, b'\x1b[5~', '❯ fixture')
            assert not lines[-4], lines
            lines = press(t, END, 'Conversation preserved; restart required')
            assert any('❯ z-chat' in line for line in lines) and 'Enter save default' in lines[-1], lines
            press(t, HOME + DOWN, 'Choose an effort')
            press(t, b']', '[high]')
            press(t, DOWN, '❯ second')
            for rows, cols in [(20, 60), (40, 120), (20, 46), (16, 40), (8, 40), (20, 60)]:
                fits = rows > 8
                needle = '❯ second' if fits else 'Enlarge the terminal'
                _, lines = t.repaint(rows, cols, lambda lines: any(needle in line for line in lines))
                if fits:
                    y = next(i for i, line in enumerate(lines) if needle in line)
                    assert lines[y].endswith('$2/$2') and '128k' in lines[y] and lines[y + 1] == '  ◐  [low]  high', lines
                    assert 'Enter save default' in lines[-1] and lines[-1].endswith('Esc cancel'), lines
                else:
                    os.write(t.fd, b's\r')
                    t.pump(.1)
            start = len(t.raw)
            os.write(t.fd, b'\x1a')
            t.until(start, [t.prompt])
            press(t, b'fg\r', '❯ second')
            os.write(t.fd, b'\x1b[200~s\rq\x1b[201~\x02\x13\x10\x0f\x14\x12\x1b[1;3A\t')
            press(t, b']', '[high]')
            press(t, b'\x03', 'Message Hanu')
            for command, cancel in [(b'/m', b'q'), (b'/e', b'\x1b'), (b'/ef\t', b'q'), (b'/effort', b'\x03')]:
                press(t, command + b'\r', MODEL if command == b'/m' else EFFORT)
                press(t, cancel, 'Message Hanu')
            os.write(t.fd, UP)
            t.pump(.1)
            assert any('Message Hanu' in l for l in t.screen.lines())
            assert not lab.wires and lab.gets == lab.posts == 0
            assert [p.read_bytes() for p in files] == before
            assert all(x not in t.raw for x in (b'\x1b[?1049h', b'\x1b[?1049l', chr(0x273b).encode()))
            press(t, b'/model\r', MODEL)
            CATALOG.write_text(CATALOG.read_text() + '\n')
            press(t, END + HOME + b']\r', 'Settings changed')
            press(t, b'q', 'Message Hanu')
            assert [p.read_bytes() for p in files[:3]] == before[:3]
    print('PASS picker local commands, modal keys, resize, suspend, stale file')


def settled(journal, turns):
    # The Git annotation can land just after the done OSC.
    wait(lambda: journal.read_bytes().count(b'"turn_files":') == turns, 'turn annotations')
    return journal.read_bytes()


def wire(mode):
    with Lab(mode, reply, mode=mode) as lab:
        user = prepare()
        project_bytes = PROJECT.read_bytes()
        with Terminal(mode, ['--session-id', mode]) as t:
            journal = locate(mode) / 'session.jsonl'
            t.submit('one')
            prefix = settled(journal, 1)
            lines = press(t, b'/effort\r', 'Reasoning effort')
            if mode == 'ws':
                y = next(i for i, row in enumerate(lines) if '[low]' in row and 'high' in row)
                lines = press(t, click(lines, y, 'high'), '[high]')
                press(t, click(lines, len(lines) - 1, 's session only'), SESSION)
                assert not t.screen.mouse_modes
            else:
                press(t, b']s', SESSION)
            assert json.loads(USER.read_bytes()) == user and journal.read_bytes() == prefix
            t.submit('two')
            pick(t, DOWN * 2 + b's', SESSION)
            pick(t, HOME + b's', SESSION)
            t.submit('three')
            prefix = settled(journal, 3)
            pick(t, DOWN * 2 + b']\r', SAVED)
            assert json.loads(USER.read_bytes()) == dict(user, model='second', reasoning_effort='high')
            assert PROJECT.read_bytes() == project_bytes and journal.read_bytes() == prefix
            lines = press(t, b'/status\r', 'Setting sources')
            assert '  Model            second' in lines and '  Effort           high' in lines, lines
            close(t)
            press(t, b'/context\r', '10/128k')
            close(t)
            t.submit('four')
            t.submit('five')
            lines = press(t, b'/usage\r', '5 requests')
            rows = [l.split()[:5] for l in lines if l.strip().startswith(('fixture', 'second'))]
            assert sorted(rows) == [['fixture', '30', '12', '9', '$0.000039'], ['second', '20', '8', '6', '$0.000052']], lines
            close(t)
            assert len(lab.wires) == 5
            ids, bodies = zip(*lab.wires)
            assert [b['model'] for b in bodies] == ['fixture'] * 3 + ['second'] * 2
            assert [b['reasoning']['effort'] for b in bodies] == ['low', 'high', 'low', 'high', 'high']
            assert all(b['prompt_cache_key'] == mode for b in bodies)
            assert b'opaque-1' not in json.dumps(bodies[3]).encode()
            prompts = ['one', 'two', 'three', 'four', 'five']
            if mode == 'ws':
                assert ids[0] == ids[1] == ids[2] != ids[3] == ids[4], ids
                assert [b.get('previous_response_id') for b in bodies] == [None, 'r1', 'r2', None, 'r4']
                assert users(bodies[3]) == prompts[:4] and users(bodies[4]) == ['five']
            else:
                assert all('previous_response_id' not in b and users(b) == prompts[:i+1] for i, b in enumerate(bodies))
            # Enter changes only the effort on the newly saved default.
            prefix = settled(journal, 5)
            press(t, b'/e\r', EFFORT)
            press(t, b'[\r', SAVED)
            assert json.loads(USER.read_bytes()) == dict(user, model='second')
            assert journal.read_bytes() == prefix and PROJECT.read_bytes() == project_bytes
        for args in [('--resume', mode), ('-c',), ('--resume', mode, '--fork')]:
            start = lab.cli(*args, '--json-events')[0]['start']
            assert start['resumed'] and (start['model'], start['effort']) == ('second', 'high'), start
            assert start['forked_from'] == (mode if '--fork' in args else None)
            turns = [n['kind']['model_turn'] for n in lab.cli('session', 'log', start['session_id']) if 'model_turn' in n['kind']]
            assert [(v['model'], v['usage']['cost_microusd']) for v in turns] == [('fixture', 13)] * 3 + [('second', 26)] * 2
        result = lab.cli('--resume', mode, '-p', 'six', '--json-events')[-1]['result']
        assert (result['requested_model'], result['model']) == ('second', 'served-alias'), result
    print('PASS picker', mode, 'replay, pricing, Status, Context, Usage, resume and fork')


def nondefault(name, default, running, layer, env):
    with patch.dict(os.environ, env), Lab(name, reply) as lab:
        user = prepare(**layer)
        USER.write_text(json.dumps(dict(user, model=default)))
        before = USER.read_bytes(), PROJECT.read_bytes()
        with Terminal(name, ['--session-id', name]) as t:
            if name == 'temporary':
                pick(t, DOWN * 2 + b's', SESSION)
            press(t, b'/effort\r', EFFORT)
            warning = running + ' is not your default; s to apply, /model to save'
            if env:
                warning = next(iter(env)) + ' sets it. Not saved. s to apply.'
            lines = press(t, b']\r', warning)
            assert lines[-3].strip() == warning and '[high]' in lines[-5], lines
            assert (USER.read_bytes(), PROJECT.read_bytes()) == before
            lines = press(t, b's', SESSION)
            assert running + ' · high' in lines[-1], lines
            if name == 'temporary':
                lines = press(t, b'/status\r', 'Setting sources')
                assert '  Model            second (session only)' in lines, lines
                close(t)
            assert (USER.read_bytes(), PROJECT.read_bytes()) == before and not lab.wires
        start = lab.cli('--resume', name, '--json-events')[0]['start']
        expected = default if name == 'temporary' else running
        assert (start['model'], start['effort']) == (expected, 'low'), start
    print('PASS effort stays local on a nondefault model:', name)


def precedence():
    nondefault('project', 'second', 'fixture', dict(model='fixture'), {})
    nondefault('environment', 'fixture', 'second', {}, dict(HANU_MODEL='second'))
    nondefault('effort-env', 'second', 'fixture', dict(model='fixture'), dict(HANU_REASONING_EFFORT='low'))
    nondefault('temporary', 'fixture', 'second', {}, {})
    for name, layer, cmd, keys, saved, message in [
        ('project-model', dict(model='fixture'), b'/model', DOWN * 2 + b']',
         dict(model='second', reasoning_effort='high'), MASKED),
        ('project-effort', dict(reasoning_effort='low'), b'/effort', b']',
         dict(reasoning_effort='high'), MASKED),
        ('unsupported', dict(reasoning_effort='low'), b'/model', DOWN + b']',
         dict(model='only-high', reasoning_effort='high'), 'Saved; session unchanged; effort unsupported here'),
    ]:
        with Lab(name, reply) as lab:
            user = prepare(**layer)
            project_bytes = PROJECT.read_bytes()
            with Terminal(name, ['--session-id', name]) as t:
                journal = locate(name) / 'session.jsonl'
                initial = journal.read_bytes()
                press(t, cmd + b'\r', MODEL if cmd == b'/model' else EFFORT)
                lines = press(t, keys + b'\r', message)
                assert sum(l.strip() == message for l in lines) == 1, lines
                assert any(l.endswith('In use: fixture · low') for l in lines), lines
                assert json.loads(USER.read_bytes()) == dict(user, **saved)
                published = USER.read_bytes()
                lines = press(t, b's', SESSION)
                assert saved.get('model', 'fixture') + ' · high' in lines[-1], lines
                assert PROJECT.read_bytes() == project_bytes and USER.read_bytes() == published
                assert initial == journal.read_bytes() and not lab.wires
            if name == 'unsupported':
                failed = subprocess.run([exe, 'status'], cwd=project, capture_output=True, timeout=10)
                assert failed.returncode != 0 and b'UnsupportedEffort' in failed.stderr, failed
            else:
                start = lab.cli('--resume', name, '--json-events')[0]['start']
                assert start['model'] == 'fixture' and start['effort'] == 'low', start
    for key, value, command, change in [('HANU_MODEL', 'fixture', b'/model', DOWN * 2),
                                         ('HANU_REASONING_EFFORT', 'low', b'/effort', b']')]:
        with patch.dict(os.environ, {key: value}), Lab(key, reply) as lab:
            prepare()
            before = USER.read_bytes()
            with Terminal(key) as t:
                press(t, command + b'\r', MODEL if command == b'/model' else EFFORT)
                press(t, change + b'\r', key + ' sets it. Not saved. s to apply.')
                press(t, b's', SESSION)
                assert USER.read_bytes() == before and not lab.wires
    print('PASS project model, effort, unsupported next launch and both environment locks')


def invalid_launch():
    with Lab('invalid-launch', reply):
        user = prepare()
        with Terminal('invalid-launch', ['--effort', 'low']) as t:
            lines = pick(t, DOWN + b']\r', 'Saved and applied. --effort blocks startup.')
            assert 'only-high · high' in lines[-1], lines
            assert json.loads(USER.read_bytes()) == dict(user, model='only-high', reasoning_effort='high')
        failed = subprocess.run([exe, 'status', '--effort', 'low'], cwd=project, capture_output=True, timeout=10)
        assert failed.returncode != 0 and b'UnsupportedEffort' in failed.stderr, failed
        with Terminal('launch-levels') as t:
            line = next(line for line in press(t, b'/effort\r', EFFORT) if '[high]' in line)
            assert 'low' not in line and 'max' not in line, line
            press(t, b'q', 'Message Hanu')
    print('PASS saved and applied despite invalid launch override')


def relaunch():
    with Lab('relaunch', reply) as lab:
        user = prepare()
        target = lab.cli('-n', 'destination', '-p', 'original', '--json-events')[0]['start']['session_id']
        with Terminal('relaunch', ['--model', 'fixture', '--effort', 'high']) as t:
            lines = pick(t, DOWN * 2 + b'[\r', 'Saved; applied; CLI flag takes precedence on next launch')
            assert 'second · low' in lines[-1] and json.loads(USER.read_bytes()) == dict(user, model='second')
            press(t, b'/resume\r', 'Resume session')
            press(t, b'dest', '❯ destination')
            at = len(t.raw)
            os.write(t.fd, b'\r')
            t.until(at, [b'Hanu session not saved:'])
            t.until(t.raw.find(b'Hanu session not saved:', at), [t.osc('idle')])
            t.submit('after')
            last = lab.wires[-1][1]
            assert users(last) == ['original', 'after'] and last['prompt_cache_key'] == target
            assert last['model'] == 'fixture' and last['reasoning']['effort'] == 'high'
        assert lab.cli('--resume', target, '--json-events')[0]['start']['model'] == 'fixture'
    print('PASS /resume retains CLI overrides; independent restart uses last turn')


def busy():
    release = threading.Event()
    def active(body, i, conn):
        if i == 1:
            def stream():
                yield {'type': 'response.output_text.delta', 'delta': 'partial reply'}
                release.wait(15)
                yield complete('stream', answer('streaming answer'))
            return stream(), False
        if i == 2:
            return [complete('bash', tool('hold', 'touch busy; until test -e release; do sleep .05; done'))], False
        if i == 4:
            return Reject(503, {'error': {'message': 'try later'}})
        return [complete(str(i), answer('done'))], False

    with Lab('busy-picker', active, mode='sse', retry=dict(initial_delay_ms=3000, max_delay_ms=3000)) as lab:
        prepare()
        before = USER.read_bytes()
        with Terminal('busy-picker', ['advisor']) as t:
            for work in ['streaming answer', 'bash', 'retry']:
                at = t.submit(work, 'working')
                if work == 'bash':
                    wait((project / 'busy').exists, 'Bash active')
                else:
                    see(t, 'retry ' if work == 'retry' else 'partial reply')
                try:
                    press(t, b'/model\r', MODEL)
                    press(t, DOWN * 2 + b'\x02\x13\r', 'Wait until the session is idle')
                    press(t, b's', 'Wait until the session is idle')
                    press(t, b'\x1b', 'Queue another message')
                    assert USER.read_bytes() == before
                finally:
                    if work == 'streaming answer': release.set()
                    if work == 'bash': (project / 'release').touch()
                t.until(at, [t.osc('done')])
            assert len(lab.wires) == 5 and all(b['model'] == 'fixture' for _, b in lab.wires)
            assert users(lab.wires[-1][1]) == ['streaming answer', 'bash', 'retry']
            assert b'\x1b[?1049h' not in t.raw
    print('PASS no steering, interruption or handover during streaming, Bash or retry')


def headless():
    with Lab('headless-picker', reply) as lab:
        prepare()
        for verb in ['/model', '/effort']:
            for opts in [[], ['--json-events']]:
                result = subprocess.run([exe, *opts, '-p', verb], cwd=project, stdin=subprocess.DEVNULL,
                                        capture_output=True, timeout=10)
                assert result.returncode == 2 and b'works only in the terminal interface' in result.stderr, result
                assert (b'"code":"TuiOnly"' in result.stdout) == bool(opts), result
            assert not lab.wires
        for verb in ['/model', '/effort']:
            data = json.dumps({'control': verb}) + '\n' + json.dumps({'user': verb}) + '\n'
            result = subprocess.run([exe, '--json-events'], cwd=project, text=True, input=data,
                                    capture_output=True, timeout=10)
            assert result.returncode == 0 and 'line 1: invalid control' in result.stdout, result
            assert 'line 2: terminal interface command' in result.stdout and '"result"' not in result.stdout, result
            lab.cli('-p', verb + 'x fails', '--json-events')
            assert users(lab.wires[-1][1]) == [verb + 'x fails']
        assert len(lab.wires) == 2
    print('PASS TUI-only prompts, JSON controls and users, and near misses')


if __name__ == '__main__':
    setup()
    idle()
    wire('ws')
    wire('sse')
    precedence()
    invalid_launch()
    relaunch()
    busy()
    headless()
