"""Edit collections offline. The config file is the only plaintext destination."""
import json, os, pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, project, records, setup
from settings import see, close
from config import DOWN, UP, HOME, END

TOKEN = b'fixture-header-Y6r3K'
ARG = b'fixture-argument-P5g9X'
BACK, SAVE = b'\x07', b'\x07\x13\r'


def main():
    setup()
    os.environ['MCP_TEST'] = 'fixture-bound-value'
    with Lab('collection', None) as lab, Terminal('collection') as term:
        def keys(data, match):
            os.write(term.fd, data)
            try:
                return see(term, match)
            except AssertionError:
                print(*term.screen.lines(), sep='\n')
                raise

        user = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
        path = project / '.hanu/config.json'
        initial, original = user.read_bytes(), path.read_bytes()
        term.submit('/config', None)
        see(term, 'Write to: User')
        keys(DOWN * 4 + b'\raAuthorization' + DOWN + TOKEN + b'\r', 'Reserved header')
        assert user.read_bytes() == initial
        keys(BACK + b'aX-Demo' + DOWN + TOKEN, '*****')
        keys(b'\x10\x12\x0f\x14\t\x1b[Z', 'Type masked values again')
        keys(b'\x1b[200~' + TOKEN + b'\x1b[201~\r', 'Pending: 1')
        keys(b'\t\x1b[Z' + BACK + b'\x13', 'Type masked values again')
        assert user.read_bytes() == initial
        keys(b'\re' + DOWN + TOKEN + b'\r' + SAVE, 'Saved')
        assert json.loads(user.read_bytes())['extra_headers'] == {'X-Demo': TOKEN.decode()}
        before = user.read_bytes()
        keys(b'\rax-DEMO' + DOWN + TOKEN + b'\r', 'Name already in use')
        assert user.read_bytes() == before
        keys(BACK + BACK, 'Ctrl+S review')
        keys(END + UP * 9 + b'\rademo' + DOWN + b'/never/start' + DOWN + b'PATH=MCP_TEST\r', 'Invalid binding')
        assert user.read_bytes() == before
        keys(HOME + b'\x1b[3~' * 4 + b'KEY' + DOWN + b'["' + ARG + b'"]\r', 'Pending: 1')
        keys(SAVE, 'Saved')
        saved = json.loads(user.read_bytes())
        assert saved['mcp_servers']['demo'] == dict(transport='stdio', command='/never/start',
                                                    args=[ARG.decode()], env={'KEY': 'MCP_TEST'})
        assert saved['extra_headers'] == {'X-Demo': TOKEN.decode()}
        keys(HOME + b']' + DOWN * 4 + b'\r', 'User only')
        keys(END + UP * 7 + b'\ra/tmp/skills\r', 'Pending: 1')
        keys(b'[', '2. /tmp/skills')
        keys(DOWN + b'd', '2. /tmp/skills')
        assert path.read_bytes() == original
        keys(SAVE, 'Saved')
        assert json.loads(path.read_bytes())['skills_dirs'] == ['~/.agents/skills', '/tmp/skills']
        close(term)
        assert not lab.wires and not lab.posts and not lab.gets
        assert b'\x1b]52;' not in term.raw and chr(0x273b).encode() not in term.raw
    for secret in TOKEN, ARG, b'fixture-bound-value':
        assert secret not in term.raw
        for root in (records, pathlib.Path('/tmp/home'), pathlib.Path('/tmp/data'), pathlib.Path('/tmp/state')):
            for item in root.rglob('*'):
                if item.is_file():
                    assert secret not in item.read_bytes(), item
    print('PASS config collections: validation, scope, masked input, re-entry, offline save')


if __name__ == '__main__':
    main()
