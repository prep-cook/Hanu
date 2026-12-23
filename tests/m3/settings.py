"""Running selection, local settings commands and full-window lifecycle."""
import json, os, pathlib, re, subprocess, sys, threading
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, project, setup, tool, wait

ENTER, LEAVE = b'\x1b[?1049h', b'\x1b[?1049l'
TABS = '  Status · Config · Usage · Stats'
CACHE = pathlib.Path('/tmp/cache')
FLAGS = ['--model', 'fixture', '--effort', 'high']
SECRETS = (b'fixture-only', b'fixture-saved', b'fixture-argument')


def see(term, text):
    def visible():
        term.pump(.02)
        return not term.screen.syncing and any(text in line for line in term.screen.lines())
    wait(visible, text)
    return term.screen.lines()


def close(term, expected='Message Hanu'):
    start = len(term.raw)
    os.write(term.fd, b'\x1b')
    term.until(start, [LEAVE])
    see(term, expected)


def selection(lab, name, source):
    cli = subprocess.check_output([exe, 'status', *FLAGS], cwd=project, timeout=10)
    assert all(secret not in cli for secret in SECRETS)
    expected = dict(line.split(': ', 1) for line in cli.decode().splitlines())
    assert expected['Key'] == source, expected
    with Terminal('settings-' + name, FLAGS) as term:
        at = term.submit('/status', None)
        lines = see(term, 'Setting sources')
        assert lines[0] == TABS and term.screen.primary is not None, lines
        for label, value in expected.items():
            assert f'  {label:<17}{value}' in lines, lines
        assert '  Session name     unnamed' in lines
        assert '  MCP servers      demo, notes' in lines, lines
        assert term.osc('working') not in term.raw[at:]
        close(term)
    assert not lab.wires and lab.gets == lab.posts == 0
    assert all(secret not in term.raw for secret in SECRETS)
    assert not pathlib.Path('/tmp/mcp-started').exists()


def reports(term):
    # Another name for /config, typed by hand.
    os.write(term.fd, b'/settings')
    see(term, '\u276f /config')
    os.write(term.fd, b'\r')
    see(term, '\u276f Provider')
    close(term)
    at = term.submit('/config', None)
    lines = see(term, '❯ Provider')
    assert lines[0] == TABS and any(re.match(r'❯ Provider +Responses', l) for l in lines), lines
    assert any(re.match(r'  model +fixture +flag', l) for l in lines), lines
    for rows, cols in ((20, 60), (40, 120), (20, 60)):
        _, lines = term.repaint(rows, cols, lambda ls: ls[0] == TABS)
        assert lines[-1].endswith('Esc close') and len(lines[-1]) == cols - 2, lines
    os.write(term.fd, b'\x1b[<65;4;5M\x1b[<65;4;5M')
    wait(lambda: term.pump(.02) or not any('❯ Provider' in l for l in term.screen.lines()), 'wheel')
    os.write(term.fd, b'\x1b[H')
    see(term, '❯ Provider')
    os.write(term.fd, b'\t')
    header = [TABS, '', '  Session · Agents', '', '  this session']
    assert see(term, 'no responses yet')[:5] == header
    os.write(term.fd, b']')
    assert see(term, 'no worker runs')[:5] == header
    os.write(term.fd, b'r[')
    see(term, 'no responses yet')
    assert not list(CACHE.rglob('usage-stats-v1.json'))
    os.write(term.fd, b'\x1b[C')
    see(term, 'active days')
    cache, = CACHE.rglob('usage-stats-v1.json')
    stamp = cache.stat().st_mtime_ns
    os.write(term.fd, b'r')
    see(term, 'this machine · 7d')
    os.write(term.fd, b'\x12\x13\x0f\x14\x10\x1b[200~qr\x1b[201~\t')
    see(term, 'Setting sources')
    os.write(term.fd, b'\x1b[Z')
    see(term, 'this machine · 7d')
    close(term)
    assert cache.stat().st_mtime_ns == stamp
    assert term.raw[at:].count(ENTER) == term.raw[at:].count(LEAVE) == 1
    assert b'\x1b]52;' not in term.raw[at:]
    assert chr(0x273b).encode() not in term.raw
    term.submit('/cost', None)
    see(term, 'no responses yet')
    os.write(term.fd, b'\t')
    see(term, 'this machine · all time')
    see(term, 'active days')
    close(term)


def main():
    setup()
    release = threading.Event()

    def reply(body, i, conn):
        if i == 1:
            return [complete('cd', tool('move', 'mkdir changed && cd changed'))], False
        def stream():
            yield {'type': 'response.output_text.delta', 'delta': 'PENDING'}
            assert release.wait(25)
            yield complete('ok', answer('FINISHED'))
        return stream(), False

    with Lab('settings', reply) as lab:
        config = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu'
        (config / 'models.json').write_text(json.dumps({'version': 1, 'models': {'fixture': {'api': 'responses'}}}))
        server = dict(transport='stdio', command='/bin/sh', args=['-c', 'touch /tmp/mcp-started', 'fixture-argument'])
        (config / 'config.json').write_text(json.dumps(dict(base_url=lab.base_url, mcp_servers={'notes': server, 'demo': server})))
        live = os.environ.pop('HANU_API_KEY')
        selection(lab, 'none', 'none')
        credentials = pathlib.Path.home() / '.config/hanu/credentials'
        credentials.parent.mkdir(parents=True, mode=0o700)
        credentials.write_text(json.dumps(dict(version=1, providers={'responses': dict(
            api='responses', base=lab.base_url, key='fixture-saved')})))
        credentials.chmod(0o600)
        selection(lab, 'saved', 'saved (Responses)')
        os.environ['HANU_API_KEY'] = live
        selection(lab, 'live', 'env HANU_API_KEY')
        with Terminal('settings-keys', FLAGS, shell=True) as term:
            reports(term)
            assert not lab.wires and lab.gets == lab.posts == 0
            term.submit('/rename example', None)
            see(term, 'renamed: example')
            term.submit('/usage', None)
            see(term, 'no responses yet')
            start = len(term.raw)
            os.write(term.fd, b'\x1a')
            term.until(start, [term.prompt])
            assert LEAVE in term.raw[start:]
            os.write(term.fd, b'fg\r')
            see(term, 'no responses yet')
            close(term)
            try:
                at = term.submit('change directory', 'working')
                term.until(at, [b'PENDING'])
                term.submit('/status', None)
                lines = see(term, 'Setting sources')
                assert '  Session name     example' in lines and '  cwd              /tmp/project/changed' in lines, lines
                os.write(term.fd, b'\t\r\x13')
                see(term, 'Turn in progress')
                close(term, 'PENDING')
            finally:
                release.set()
            term.until(at, [term.osc('done')])
            see(term, 'FINISHED')
            # The shell moved, but Project still means the launch directory.
            term.submit('/config', None)
            see(term, 'Write to: User')
            os.write(term.fd, b']' + b'\x1b[B' * 8 + b'\r]\r\x13')
            see(term, 'Enter save')
            os.write(term.fd, b'\r')
            see(term, 'Restart now')
            assert json.loads((project / '.hanu/config.json').read_bytes())['transport'] == 'sse'
            assert not (project / 'changed/.hanu/config.json').exists()
            close(term, 'FINISHED')
            assert len(lab.wires) == 2
            assert all(secret not in term.raw for secret in SECRETS)
    print('PASS settings: running status, sources, tabs, resize, suspend, busy Esc', flush=True)


if __name__ == '__main__':
    main()
