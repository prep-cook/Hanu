"""Edit public settings over the PTY. Only review can publish a layer."""
import json, os, pathlib, subprocess, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, exe, project, setup
from settings import see, close

DOWN, UP, HOME, END = b'\x1b[B', b'\x1b[A', b'\x1b[H', b'\x1b[F'


def main():
    setup()
    os.environ['HANU_HANDOFF_NOTE'] = '1'
    with Lab('config', None) as lab, Terminal('config', ['--effort', 'high']) as term:
        def keys(data, message):
            os.write(term.fd, data)
            try:
                return see(term, message)
            except AssertionError:
                print(*term.screen.lines(), sep='\n')
                raise

        user = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu/config.json'
        path = project / '.hanu/config.json'
        before = path.read_bytes()
        term.submit('/config', None)
        see(term, 'Write to: User')
        user_before = user.read_bytes()
        keys(DOWN * 13 + b'\r', 'Enter stage')  # inherited --effort
        see(term, 'Source     flag')
        keys(b'\r\x13', 'No pending changes')
        assert user.read_bytes() == user_before
        keys(END + UP, 'Applies on next start')
        keys(HOME + b']', 'User only')
        keys(b'\r' + DOWN * 8 + b'\r', 'Enter stage')
        keys(b']\r', 'Pending: 1')  # ws -> sse
        keys(b'[', 'Save or discard')
        keys(DOWN + b'\r \r', 'User only')  # store
        keys(DOWN + b'\r' + b'\x7f' * 4 + b'wrong\r', 'Invalid value')
        assert path.read_bytes() == before
        keys(b'\x7f' * 5 + b'1200\r', 'Pending: 2')
        keys(DOWN * 2 + b'\ra\x1b[200~fixtureq[r]\x1b[201~\r', 'fixtureq[r]')
        keys(b'\r', 'Pending: 5')  # catalog, model and effort
        keys(DOWN + b'\r', 'Enter stage')  # keep --effort out of this batch too
        keys(b'\r' + UP + b'\x13', 'Enter save')
        assert path.read_bytes() == before
        keys(b'\r', 'Restart now')
        keys(b'\r', 'Saved')
        expected = dict(json.loads(before), transport='sse', ws_soft_ttl_s=1200, model='fixtureq[r]', reasoning_effort='medium')
        assert json.loads(path.read_bytes()) == expected
        cli = subprocess.check_output([exe, 'config', 'show'], cwd=project).decode()
        assert all(any(l.startswith(k + ' ') and json.dumps(expected[k]) in l and l.endswith('project')
                       for l in cli.splitlines()) for k in ('transport', 'ws_soft_ttl_s', 'model'))
        keys(b'r\x13', 'Enter save')
        keys(b'\r', 'Restart now')
        keys(b'\r', 'inherits')
        del expected['model']
        assert json.loads(path.read_bytes()) == expected
        keys(END + b'\r', 'User only')
        keys(UP * 10 + b'r\r', 'HANU_HANDOFF_NOTE')
        keys(HOME + b'[' + END + UP * 2 + b'\r]\r\x13\r', 'Saved')
        assert json.loads(user.read_bytes()) == dict(base_url=lab.base_url, tui='fullscreen')
        keys(UP + b'\r]', '繁體中文')
        keys(b'\t\x1b[Z\x07', 'Write to: User')
        keys(UP + b'\r]\r\x13', 'Enter save')
        saved = user.read_bytes() + b' '
        user.write_bytes(saved)
        keys(b'\r', 'File changed')
        close(term)
        assert user.read_bytes() == saved
        term.submit('/tui', None)
        see(term, 'Display mode: inline · set to fullscreen (config.json)')
        term.submit('/config', None)
        see(term, 'Write to: User')
        keys(END + UP * 3 + b'\r]\r\x13\r', '已儲存')
        close(term, '傳訊息給 Hanu')
        term.submit('/status', None)
        see(term, '狀態 · 設定 · 用量 · 統計')
        assert json.loads(user.read_bytes())['language'] == 'zh-TW'
        close(term, '傳訊息給 Hanu')
        assert not lab.wires and not lab.posts and not lab.gets
        assert b'fixture-only' not in term.raw
    print('PASS config: staged scalars, CLI parity, scopes, reset, preview and stale save')


if __name__ == '__main__':
    main()
