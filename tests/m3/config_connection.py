"""Offline Config: catalog, exact destinations, key lifecycle and relaunch."""
import base64, json, os, pathlib, re, stat, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, click, exe, project, records, setup
from settings import close, see
from config import DOWN, UP, HOME, END

FIRST, SECOND = b'FQ7N4rKxb2Z9wGv8', b'yV6XcP8jW3Mh7ZsE'
ROOT = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'hanu'
KEYS = pathlib.Path.home() / '.config/hanu/credentials'
CONFIG, CATALOG = ROOT/'config.json', ROOT/'models.json'
REVIEW, BACK = b'\x13', b'\x07'
KEY, MODEL = HOME + DOWN * 3, HOME + DOWN * 12


def scan(term):
    # Check the stream (including crash output) and decoded OSC payloads.
    def private(data):
        assert all(key not in data for key in (FIRST, SECOND))
    private(term.raw)
    assert chr(0x273b).encode() not in term.raw
    for osc in re.findall(rb'\x1b\](.*?)(?:\x07|\x1b\\)', term.raw, re.S):
        private(osc)
        if osc.startswith(b'52;'):
            private(base64.b64decode(osc.split(b';')[-1], validate=True))
    # Include all logs, journals and history files, not just known filenames.
    for root in (records, project, pathlib.Path.home(), ROOT, pathlib.Path('/tmp/data'),
                 pathlib.Path('/tmp/state'), pathlib.Path('/tmp/cache')):
        for item in root.rglob('*'):
            if item.is_file() and item != KEYS:
                private(item.read_bytes())
    for name in ('cmdline', 'environ'):
        path = pathlib.Path(f'/proc/{term.pid}/{name}')
        try:
            private(path.read_bytes())
        except (ProcessLookupError, FileNotFoundError):
            pass


def cli(*args):
    data = subprocess.check_output([exe, *args], cwd=project, stderr=subprocess.STDOUT, timeout=10)
    assert FIRST not in data and SECOND not in data
    return data.decode()


def keys(t, seq, message):
    os.write(t.fd, seq)
    try:
        return see(t, message)
    except AssertionError:
        scan(t)
        print(*t.screen.lines(), sep='\n')
        raise


def paste(data):
    return b'\x1b[200~' + data + b'\x1b[201~'



def route_matrix():
    # Record only booleans. A redirected request to either path fails the test.
    import http.server, threading
    seen = []

    class Sink(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            seen.append((self.path == '/v1/chat/completions',
                         self.headers.get('Authorization', '').encode() == b'Bearer ' + FIRST))
            self.send_error(400, 'fixture')

    with http.server.HTTPServer(('127.0.0.1', 0), Sink) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = f'http://127.0.0.1:{server.server_port}/v1'
        CONFIG.write_text(json.dumps(dict(model='atlas', base_url=base)))
        api = 'chat_completions'
        CATALOG.write_text(json.dumps(dict(version=1, models={'atlas':dict(api=api, profile='glm')})))
        KEYS.write_text(json.dumps(dict(version=1, providers={p:dict(api=api, profile=p,
                                   base=base, key=key.decode()) for p, key in [('glm', FIRST), ('kimi', SECOND)]})))
        overlay = project/'.hanu/models.json'
        for url_match, profile_match in [(True, True), (False, True), (True, False), (False, False)]:
            profile = 'glm' if profile_match else 'kimi'
            overlay.write_text(json.dumps(dict(version=1, models={'atlas':dict(profile=profile)})))
            env = dict(os.environ, HANU_BASE_URL=base + ('/chat/completions/' if url_match else '/other'))
            seen.clear()
            result = subprocess.run([exe, '-p', 'offline'], cwd=project, env=env, capture_output=True, timeout=10)
            assert not any(v in result.stdout + result.stderr for v in (FIRST, SECOND))
            if url_match and profile_match:
                assert seen == [(True, True)]
            else:
                assert result.returncode == 77 and not seen
        overlay.unlink()
        server.shutdown()
        thread.join()
    print('PASS #84 trusted profile and normalized URL: control and three mismatches')


def click_through(t, first, second, path, result):
    before = path.read_bytes()
    rows = see(t, first)
    button = click(rows, len(rows) - 1, first)
    rows = keys(t, button, second)
    assert click(rows, len(rows) - 1, second) == button
    time.sleep(.06)
    os.write(t.fd, button)
    time.sleep(.55)
    assert second in see(t, second)[-1] and path.read_bytes() == before
    keys(t, button, result)
    assert path.read_bytes() != before


def quick_clicks(t):
    """A click elsewhere counts at once, whatever the last click replaced."""
    def on(rows, label):
        return click(rows, next(i for i, row in enumerate(rows) if label in row), label)

    def within(prepare, second):
        for _ in range(3):
            prepare()
            first = time.monotonic()
            second()
            if time.monotonic() - first < .45:
                return
        raise AssertionError('no second click within 500 ms')

    def config():
        time.sleep(.55)
        keys(t, on(see(t, 'Config'), 'Config'), 'Write to:')

    def usage_from_status():
        close(t)
        time.sleep(.55)
        keys(t, b'/status\r', 'Setting sources')
        keys(t, on(see(t, 'Config'), 'Config'), 'Write to:')

    keys(t, b'/status\r', 'Setting sources')
    within(usage_from_status, lambda: keys(t, on(see(t, 'Usage'), 'Usage'), 'Agents'))
    close(t)

    # Config is no longer a target once clicked; a key and Ctrl+S review follow.
    keys(t, b'/config\r]' + END + UP * 9 + b'\ra/tmp/more\r' + BACK + HOME, 'User only')

    def config_tab():
        if 'Enter save' in '\n'.join(t.screen.lines()):
            keys(t, BACK, 'Ctrl+S review')
        keys(t, b'\t', 'Agents')
        config()
        keys(t, HOME, 'Ctrl+S review')

    within(config_tab, lambda: keys(t, on(see(t, 'Ctrl+S review'), 'Ctrl+S review'), 'Enter save'))
    close(t)


def http():
    remote = 'http://gateway.invalid/proxy/v1'
    CONFIG.write_text(json.dumps(dict(model='atlas', base_url=remote, extra_headers={'X-Example':'fixture-header'})))
    before = KEYS.read_bytes()
    os.environ['CUSTOM_TOKEN'] = 'env-only-value'
    with Terminal('http') as t:
        keys(t, b'/config\r' + KEY + b'\r]]' + DOWN + paste(FIRST) + b'\r' + REVIEW, 'X-Example')
        keys(t, b'\r', 'Confirm unencrypted HTTP')
        see(t, remote)
        keys(t, BACK, 'Enter continue')
        assert before == KEYS.read_bytes()
        close(t)
        assert before == KEYS.read_bytes()
        # Warn for an environment key too, and remove headers on request.
        seq = HOME + DOWN*2 + b'\r' + HOME + b'\x1b[3~'*12 + b'CUSTOM_TOKEN' + DOWN + b']' + DOWN + b' \r'
        keys(t, b'/config\r' + seq + REVIEW, 'env CUSTOM_TOKEN')
        keys(t, b'\r', 'Confirm unencrypted HTTP')
        keys(t, b'\r', 'Restart now')
        close(t)
        assert before == KEYS.read_bytes()
        assert json.loads(CONFIG.read_bytes())['extra_headers'] == {}
        keys(t, b'/config\r' + KEY + b'\r]]' + DOWN + paste(SECOND) + b'\r' + REVIEW, 'Enter continue')
        click_through(t, 'Enter continue', 'Enter allow and save', KEYS, 'Restart now')
        assert json.loads(KEYS.read_bytes())['providers']['responses']['base'] == remote
        assert 'env CUSTOM_TOKEN' in cli('status')
        assert b'env-only-value' not in KEYS.read_bytes() + CONFIG.read_bytes() + t.raw
        assert b'fixture-header' not in t.raw
        close(t)
    scan(t)
    del os.environ['CUSTOM_TOKEN']
    assert 'saved (Responses)' in cli('status')
    print('PASS refused HTTP, environment warning and precedence, confirmed HTTP')


def model_edit():
    CONFIG.write_text(json.dumps(dict(model='atlas', base_url='https://atlas.invalid')))
    before = CATALOG.read_bytes()
    with Terminal('model-edit') as t:
        keys(t, b'/model\r', 'Switch model')
        keys(t, b'e', 'Edit model')
        keys(t, DOWN*5 + b'1', 'USD')
        close(t)
        assert CATALOG.read_bytes() == before
        keys(t, b'/model\r', 'Switch model')
        keys(t, b'a', 'Add model')
        keys(t, b'aster\r', 'Name already in use')
        close(t)
        keys(t, b'/config\r]' + MODEL + b'\r' + HOME + b'e', 'Edit model')
        assert "USD" not in "\n".join(t.screen.lines())
        close(t)
    assert CATALOG.read_bytes() == before
    assert not (project/".hanu/models.json").exists()
    print("PASS standalone add/edit, duplicate rejection, cancel and user-only prices")


def provider_change():
    os.environ['OPENAI_KEY'] = 'old-provider-fixture'
    CONFIG.write_text(json.dumps(dict(api_key_env='OPENAI_KEY', model='atlas', base_url='https://atlas.invalid')))
    with Terminal('provider') as t:
        keys(t, b'/config\r\r[' + DOWN + b'https://messages.invalid' + DOWN*2 + b']]' + DOWN + paste(FIRST) + b'\r', 'Choose a model')
        keys(t, b'a', 'Max output')
        keys(t, b'orion' + DOWN*2 + b'low,high' + DOWN + b'[' + DOWN + b'10000' + DOWN + b'900\r' + REVIEW, 'Enter save')
        see(t, 'https://messages.invalid/v1/messages')
        see(t, 'HANU_API_KEY')
        see(t, 'Commands can read OPENAI_KEY in any session that never used it as a key.')
        assert b'old-provider-fixture' not in t.raw
        keys(t, b'\r', 'Restart now')
        assert 'saved (Messages)' in cli('status')
        orion = json.loads(CATALOG.read_bytes())['models']['orion']
        assert orion['max_tokens'] == 900 and orion['default_effort'] == 'high'
        assert json.loads(CONFIG.read_bytes())['model'] == 'orion'
        assert 'responses' in json.loads(KEYS.read_bytes())['providers']
        keys(t, b'\r\x1b[Z', 'atlas')
        close(t)
    scan(t)
    del os.environ['OPENAI_KEY']
    print('PASS provider change through filtered catalog, Messages limit, three-file save and Later')


def variable_change():
    from unittest.mock import patch
    from fixture import answer, complete, locate, tool

    def reply(body, i, conn):
        if i % 2:
            cmd = 'test -z "${OLD_KEY+x}${NEXT_KEY+x}${HANU_API_KEY+x}" && touch private'
            return [complete(str(i), tool(str(i), cmd))], False
        return [complete(str(i), answer('done'))], False

    for sid, name in [('restart', 'HANU_API_KEY'), ('existing', 'NEXT_KEY'), ('later', 'NEXT_KEY')]:
        with patch.dict(os.environ, OLD_KEY='old-fixture', OTHER='stable'), Lab(sid, reply) as lab:
            if sid != 'later':
                os.environ[name] = 'fixture-only'
            CONFIG.write_text(json.dumps(dict(api_key_env='OLD_KEY', base_url=lab.base_url)))
            with Terminal(sid, ['--session-id', sid]) as t:
                seq = HOME + DOWN*2 + b'\r' + HOME + b'\x1b[3~'*7 + name.encode() + b'\r'
                keys(t, b'/config\r' + seq + REVIEW, 'Enter save')
                see(t, 'Commands can read OLD_KEY in any session that never used it as a key.')
                keys(t, b'\r', 'Restart now')
                if sid == 'restart':
                    at = len(t.raw)
                    os.write(t.fd, DOWN + b'\r')
                    t.until(at, [t.osc('idle')])
                    keys(t, b'/status\r', 'env HANU_API_KEY')
                else:
                    keys(t, b'\r\x1b[Z', 'env OLD_KEY')
                close(t)
            os.environ[name] = 'fixture-only'
            resume = ['--resume', sid, '--json-events']
            for extra in ([], ['--fork', '--session-id', sid+'-copy']):
                with patch.dict(os.environ, OTHER='different'):
                    lab.cli(*resume, *extra, '-p', 'check')
                (project/'private').unlink()
            # The fork retains both earlier names when the provider changes again.
            os.environ["HANU_API_KEY"] = "fixture-only"
            lab.cli("--resume", sid+"-copy", "--api-key-env", "HANU_API_KEY", "--json-events", "-p", "check")
            (project/"private").unlink()
            journal = (locate(sid)/'session.jsonl').read_bytes()
            assert b'old-fixture' not in journal + t.raw and b'fixture-only' not in journal + t.raw
            assert 'OLD_KEY' in json.loads(journal.splitlines()[0])['nodes'][0]['kind']['session_init']['key_names']
    print('PASS key variable changes: Restart now, Later, resume, fork and private Bash environment')


def click_connection(t):
    def pick(label, expected, *, rapid=False):
        rows = see(t, label)
        y = next(i for i, row in enumerate(rows) if label in row and (label != 'Later' or row.strip() == 'Later'))
        keys(t, click(rows, y, label), expected)
        if not rapid:
            time.sleep(.55)

    keys(t, b'/status\r', 'Setting sources')
    pick('Config', 'Write to: User')
    pick('API key', 'A nonempty environment', rapid=True)
    pick('❯ API key', 'Use environment')
    pick('Save', 'Paste key', rapid=True)
    pick('Paste key', 'Paste key', rapid=True)
    keys(t, paste(FIRST), '*****')
    pick('Enter stage', 'Pending:')
    pick('Ctrl+S review', 'Enter save')
    assert not KEYS.exists()
    pick('Enter save', 'Restart now')
    pick('Restart now', 'Restart now')
    pick('Restart now', 'Restart now')
    pick('Later', 'Later')
    pick('Enter select', 'Write to: User')  # Ctrl+S review is painted in this cell next
    assert json.loads(KEYS.read_bytes())['providers']['responses']['key'].encode() == FIRST
    close(t)
    assert not t.screen.mouse_modes
    # In Project the first row is locked, so review and save share a cell.
    path = project/'.hanu/config.json'
    keys(t, b'/config\r]' + END + UP * 9 + b'\ra/tmp/skills\r' + BACK + HOME, 'User only')
    click_through(t, 'Ctrl+S review', 'Enter save', path, 'Saved')
    close(t)
    quick_clicks(t)
    scan(t)


def main():
    setup()
    del os.environ['HANU_API_KEY']
    with Lab('connection', None) as lab:
        (project/'.hanu/config.json').write_text('{}')
        CONFIG.write_text(json.dumps(dict(model='atlas', base_url=lab.base_url)))
        CATALOG.write_text('{"version":1,"models":{"atlas":{"api":"responses","context_budget":0.2500,"context_window":1000}}}')
        with Terminal('click-connection') as t:
            click_connection(t)
        scan(t)
        KEYS.unlink()
        KEYS.parent.chmod(0o775)
        with Terminal('unsafe-key') as t:
            keys(t, b'/config\r' + KEY + b'\r]]' + DOWN, 'Paste key')
            keys(t, paste(FIRST) + b'\r', 'chmod g-w ~/.config/hanu')
            assert not KEYS.exists()
            close(t)
        KEYS.parent.chmod(0o700)
        with Terminal('connection', ['--session-id', 'key-test']) as t:
            keys(t, b'/config\r', 'API key')
            keys(t, KEY + b'\r]]' + DOWN, 'Paste key')
            keys(t, paste(FIRST), '*****')
            keys(t, b'\t\x1b[Z\r', 'Type masked values again')
            keys(t, paste(FIRST) + b'\r', 'Pending:')
            keys(t, REVIEW, '~/.config/hanu/credentials')
            assert not KEYS.exists()
            keys(t, b'\r', 'Restart now')
            assert stat.S_IMODE(KEYS.stat().st_mode) == 0o600
            assert json.loads(KEYS.read_bytes())['providers']['responses']['key'].encode() == FIRST
            scan(t)
            assert 'Key: saved (Responses)' in cli('status')
            keys(t, b'\r', 'Write to: User')  # Later by default
            keys(t, b'\x1b[Z', 'Key              none')
            keys(t, b'\t' + KEY + b'\r]]' + DOWN + b'\r', 'Type a key')
            assert json.loads(KEYS.read_bytes())['providers']['responses']['key'].encode() == FIRST
            keys(t, paste(SECOND) + b'\r' + REVIEW, 'Replace')
            keys(t, b'\r', 'Restart now')
            assert json.loads(KEYS.read_bytes())['providers']['responses']['key'].encode() == SECOND
            scan(t)
            at = len(t.raw)
            os.write(t.fd, DOWN + b'\r')
            t.until(at, [t.osc('idle')])
            see(t, 'Message Hanu')
            keys(t, b'/status\r', 'saved (Responses)')
            see(t, 'key-test')
            close(t)
            keys(t, b'/config\r' + KEY + b'\r[\r' + REVIEW, 'Remove')
            keys(t, b'\r', 'Restart now')
            assert not json.loads(KEYS.read_bytes())['providers']
            keys(t, b'\r', 'Write to: User')
            keys(t, MODEL + b'\r', 'a add')
            keys(t, b'a', 'USD')
            # ID, provider, supported levels, default, window, four rates.
            keys(t, b'aster' + DOWN*2 + b'low,high' + DOWN + b'[' + DOWN + b'8192' + DOWN + b'0.123456789' + DOWN + b'2.5000\r', '$0.123456789/$2.5')
            keys(t, BACK, 'Pending:')
            keys(t, REVIEW, 'models.json')
            keys(t, b'\r', 'Restart now')
            assert 'aster' in cli('model', 'show', 'aster', '--offline')
            assert b'0.123456789' in CATALOG.read_bytes() and b'0.2500' in CATALOG.read_bytes()
            close(t)
        scan(t)
        assert not lab.wires and not lab.gets and not lab.posts
    http()
    model_edit()
    provider_change()
    route_matrix()
    variable_change()
    print('PASS Config Save, Replace, Remove, Later, Restart now, model prices and isolation')


if __name__ == '__main__':
    main()
