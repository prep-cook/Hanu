"""The launch notice goes to the user and to the model at a stable input position."""
import json, os, pathlib, subprocess, sys
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, project, setup, tool, users, wait

NOTICE = 'Launch environment differs from the previous run.'
SHOWN = 'Launch environment changed since the previous run'


def changes():
    for key, value in [('PATH', os.environ['PATH']), ('HOME', '/tmp/home'), ('EXAMPLE', 'a')]:
        for old, new in [(value, value + ':/new'), (None, value), (value, None)]:
            yield key, old, new


def prefix():
    def reply(body, i, conn):
        item = tool('probe', 'true') if i == 2 else answer('ok')
        return [complete(str(i), item)], False

    with Lab('prefix', reply, mode='sse') as lab, patch.dict(os.environ):
        lab.raw_posts = []
        with Terminal('initial', ['--session-id', 'prefix']) as t:
            t.submit('first')
        os.environ['EXAMPLE'] = 'changed'
        with Terminal('changed', ['--resume', 'prefix']) as t:
            t.submit('second')
            t.submit('third')
        os.environ['EXAMPLE'] = 'changed again'
        with Terminal('reopened', ['--resume', 'prefix']) as t:
            t.submit('fourth')
        assert len(lab.raw_posts) == 5
        for previous, following in zip(lab.raw_posts, lab.raw_posts[1:]):
            head, separator, _ = previous.partition(b'],"tools":')
            assert separator and following.startswith(head + b',')
        for (_, body), count in zip(lab.wires, (0, 1, 1, 1, 2)):
            assert body['input'].count(dict(role='developer', content=NOTICE)) == count


def private_names():
    # Use separate sources: resuming one also copies its root names to meta.
    # The background command waits at a FIFO until its turn has ended, so it always wakes the
    # model in a new turn. Ctrl+C during that turn would cancel it instead of leaving.
    gate = project / 'gate'
    os.mkfifo(gate)

    def release():
        try:
            return os.open(gate, os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            return None  # no reader yet

    def reply(body, i, conn):
        if body['input'][-1] != dict(role='user', content='check'):
            return [complete(str(i), answer('done'))], False
        check = 'test -z "${MCP_FORMER_KEY+x}${HANU_API_KEY+x}"'
        cmd = (f'{check} && touch foreground; '
               'hanu mcp ls 2>&1 | grep -q "MissingEnvironment: MCP_FORMER_KEY" && touch missing; '
               f"hanu task watch --timeout-s 30 -- '{check} && touch background; cat gate'")
        return [complete(str(i), tool(str(i), cmd))], False

    with patch.dict(os.environ, MCP_FORMER_KEY='fixture-only'), Lab('names', reply, mode='sse') as lab:
        cfg = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
        probe = dict(transport='stdio', command='/bin/sh', args=['-c',
                     'test -z "${MCP_FORMER_KEY+x}${HANU_API_KEY+x}${BOUND+x}" && touch /tmp/project/server'])
        servers = dict(probe=probe, binding=dict(probe, env=dict(BOUND='MCP_FORMER_KEY')))
        cfg.write_text(json.dumps(dict(base_url=lab.base_url, mcp_servers=servers)))
        observed = {}
        for sid, extra in [('original', []), ('source', ['--fork'])]:
            lab.cli('advisor', '--session-id', sid, '--api-key-env', 'MCP_FORMER_KEY', '--json-events')
            with Terminal(sid, ['--resume', sid, *extra]) as t:
                t.submit('check')
                at = len(t.raw)
                os.close(wait(release, 'background command at the gate'))
                t.until(at, [t.osc('done')])
            markers = ('foreground', 'background', 'server', 'missing')
            observed[sid] = [m for m in markers if not (project/m).exists()]
            for marker in markers:
                (project/marker).unlink(missing_ok=True)
        assert observed == {'original': [], 'source': []}, observed


def main():
    setup()
    prefix()
    private_names()
    with Lab('resume-env', lambda b, i, c: ([complete(str(i), answer('ok'))], False)) as lab:
        for mode in ('json', 'text', 'tty'):
            for entry in ('--resume', '-c', '--fork', '/resume'):
                if entry == '/resume' and mode != 'tty':
                    continue
                for i, (key, old, new) in enumerate(changes()):
                    sid = f'{mode}-{entry.strip("-").replace("/", "picker-")}-{i}'
                    args = ['-c'] if entry == '-c' else ['--resume', sid]
                    if entry == '--fork':
                        args.append('--fork')
                    with patch.dict(os.environ):
                        for value in (old, new):
                            if value is None:
                                os.environ.pop(key, None)
                            else:
                                os.environ[key] = value
                            if value == old:
                                lab.cli('--session-id', sid, '-p', sid, '--json-events')
                        at = len(lab.wires)
                        if mode == 'tty':
                            with Terminal(sid, [] if entry == '/resume' else args) as t:
                                if entry == '/resume':
                                    os.write(t.fd, b'/resume\r')
                                    wait(lambda: t.pump(.02) or sid in '\n'.join(t.screen.lines()), sid, 8)
                                    os.write(t.fd, b'\r')
                                t.until(0, [SHOWN.encode()])
                                t.submit('next')
                                t.submit('again')
                                assert NOTICE not in lab.wires[-1][1]['instructions']
                        else:
                            cmd = [exe, *args, '-p', 'next']
                            if mode == 'json':
                                cmd.append('--json-events')
                            r = subprocess.run(cmd, capture_output=True, text=True, cwd=project,
                                               stdin=subprocess.DEVNULL, timeout=15)
                            assert r.returncode == 0 and (r.stdout + r.stderr).count(NOTICE) == 1, (sid, r)
                            if mode == 'json':
                                assert {'diagnostic': NOTICE} in [json.loads(row) for row in r.stdout.splitlines()]
                        body = lab.wires[at][1]
                        assert users(body) == [sid, 'next'] and NOTICE not in body['instructions'], (sid, body)
                        assert body['input'][-2] == dict(role='developer', content=NOTICE)
                print('PASS', mode, entry, 'changed, added and removed PATH, HOME and EXAMPLE', flush=True)


if __name__ == '__main__':
    main()
