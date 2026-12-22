"""Edit collections offline. The config file is the only plaintext destination."""
import base64, json, os, pathlib, re, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, project, records, setup
from settings import see, close
from config import DOWN, UP, HOME, END

TOKEN = b'Kz9Qw7Bn2Lc5Vg6D'
ARG = b'J4yh8Tf6M2Wx3Uq9'
BOUND = b'Fg3Hk7Wq5Yx8Np2B'
FRAGMENTS = {value[i:i+4] for value in (TOKEN, ARG, BOUND) for i in range(len(value)-3)}


def private(data):
    assert not any(fragment in data for fragment in FRAGMENTS)


BACK, SAVE = b'\x07', b'\x07\x13\r'


def main():
    setup()
    os.environ['MCP_TEST'] = BOUND.decode()
    with Lab('collection', None) as lab, Terminal('collection', shell=True) as term:
        def keys(data, match):
            os.write(term.fd, data)
            try:
                lines = see(term, match)
                private('\n'.join(lines).encode())
                return lines
            except AssertionError:
                print(*term.screen.lines(), sep='\n')
                raise

        def type_secret(data):
            for byte in data:
                start = len(term.raw)
                os.write(term.fd, bytes([byte]))
                term.until(start, [b'\x1b[?2026l'])
                private(term.raw[start:])
                screen = '\n'.join(term.screen.lines()).encode()
                private(screen)
                assert b'*****' in screen and b'******' not in screen

        user = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
        path = project / '.hanu/config.json'
        initial, original = user.read_bytes(), path.read_bytes()
        term.submit('/config', None)
        see(term, 'Write to: User')
        keys(DOWN * 7 + b'\raAuthorization' + DOWN, 'Authorization')
        type_secret(TOKEN)
        keys(b'\r', 'Reserved header')
        assert user.read_bytes() == initial
        keys(BACK + b'aX-Demo' + DOWN, 'X-Demo')
        type_secret(TOKEN)
        start = len(term.raw)
        os.write(term.fd, b'\x1a')
        term.until(start, [term.prompt])
        keys(b'fg\r', 'Type masked values again')
        type_secret(TOKEN)
        keys(b'\x10\x12\x0f\x14\t\x1b[Z', 'Type masked values again')
        keys(b'\x1b[200~left\tright\x1b[201~\r', 'Paste rejected')
        assert user.read_bytes() == initial
        keys(b'tail\r', 'Paste rejected')
        keys(b'\x15\x1b[200~' + TOKEN + b'\x1b[201~\r', 'Pending: 1')
        keys(b'\t\x1b[Z' + BACK + b'\x13', 'Type masked values again')
        assert user.read_bytes() == initial
        keys(b'\re' + DOWN, 'Enter stage')
        type_secret(TOKEN)
        keys(b'\r' + SAVE[:-1], 'Enter save')
        keys(b'\r', 'Restart now')
        keys(b'\r', 'Saved')
        assert json.loads(user.read_bytes())['extra_headers'] == {'X-Demo': TOKEN.decode()}
        before = user.read_bytes()
        keys(b'\rax-DEMO' + DOWN, 'x-DEMO')
        type_secret(TOKEN)
        keys(b'\r', 'Name already in use')
        assert user.read_bytes() == before
        lines = keys(BACK + BACK, 'Enter edit')
        assert 'Ctrl+S review' not in lines[-1]  # no pending changes
        keys(END + UP * 10 + b'\rademo' + DOWN + b'/never/start' + DOWN + b'PATH=MCP_TEST\r', 'Invalid binding')
        assert user.read_bytes() == before
        keys(HOME + b'\x1b[3~' * 4 + b'KEY' + DOWN, 'KEY=MCP_TEST')
        type_secret(b'["' + ARG + b'"]')
        keys(b'\r', 'Pending: 1')
        keys(SAVE, 'Saved')
        saved = json.loads(user.read_bytes())
        assert saved['mcp_servers']['demo'] == dict(transport='stdio', command='/never/start',
                                                    args=[ARG.decode()], env={'KEY': 'MCP_TEST'})
        assert saved['extra_headers'] == {'X-Demo': TOKEN.decode()}
        keys(HOME + b']' + DOWN * 7 + b'\r', 'User only')
        keys(END + UP * 8 + b'\ra/tmp/skills\r', 'Pending: 1')
        keys(b'[', '2. /tmp/skills')
        keys(DOWN + b'd', '2. /tmp/skills')
        assert path.read_bytes() == original
        keys(SAVE, 'Saved')
        assert json.loads(path.read_bytes())['skills_dirs'] == ['~/.agents/skills', '/tmp/skills']
        close(term)
        assert not lab.wires and not lab.posts and not lab.gets
        assert b'\x1b]52;' not in term.raw and chr(0x273b).encode() not in term.raw
        keys(b'\x0f', 'Transcript')
        keys(b'q', 'Message Hanu')
        keys(b'/help\r', 'Type /')
        start = len(term.raw)
        os.write(term.fd, b'y')
        term.until(start, [b'\x1b]52;c;'])
        keys(b'q', 'Message Hanu')
        clips = re.findall(rb'\x1b\]52;c;([A-Za-z0-9+/=]*)\x1b\\', term.raw)
        assert len(clips) == 1
        copied = base64.b64decode(clips[0], validate=True)
        assert b'Type /' in copied
        private(copied)
    private(term.raw)
    for root in (records, project, pathlib.Path('/tmp/home'), pathlib.Path('/tmp/data'), pathlib.Path('/tmp/state')):
        for item in root.rglob('*'):
            if item.is_file():
                private(item.read_bytes())
    print('PASS config collections: validation, scope, masked input, re-entry, offline save')


if __name__ == '__main__':
    main()
