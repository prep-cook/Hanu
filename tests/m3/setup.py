"""First run and `hanu setup` on a PTY, against local servers only."""
import contextlib, http.server, json, os, pathlib, shutil, signal, socket, stat, subprocess, sys, termios, threading, time
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import QUERY, Terminal, answer, complete, exe, project, setup, wait
from look import DARK, LIGHT, WHITE
from pty_overlay import reaped

KEY = b'FQ7N4rKxb2Z9wGv8'
DOWN, ESC, ENTER = b'\x1b[B', b'\x1b', b'\r'
UP = b'\x1b[A'
DOTS = '•' * 20
MODELS = {'object': 'list', 'data': [{'id': name, 'object': 'model', 'created': at} for name, at in (('atlas-1', 1), ('borealis', 3), ('atlas-2', 2), ('atlas-image', 4))]}
MODELS['data'][2].update(context_length=272000, max_completion_tokens=128000, thinking={'levels': ['low', 'high']})
MODELS['data'][1].update(supportedOutputModalities=['TEXT', 'image'])
MODELS['data'][3].update(supportedOutputModalities=['image'])


class Server(http.server.ThreadingHTTPServer):
    """Answers GET with `reply`: a status, a body and headers, once `gate` opens."""
    daemon_threads = True

    def __init__(self, status=200, body=MODELS, **headers):
        self.reply, self.seen, self.posts, self.gate = (status, body, headers), [], [], threading.Event()
        self.gate.set()

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                server = self.server
                server.seen.append((self.path, self.headers.get('Authorization', '').encode() == b'Bearer ' + KEY))
                server.gate.wait(20)
                status, body, headers = server.reply
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                with contextlib.suppress(OSError):
                    self.send_response(status)
                    for name, value in ({'Content-Type': 'application/json'} | headers).items():
                        self.send_header(name.replace('_', '-'), value)
                    self.send_header('Content-Length', str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                self.server.posts.append((self.path, self.headers.get('Authorization', '').encode() == b'Bearer ' + KEY, body))
                data = b'data: ' + json.dumps(complete('r1', answer('Hello from atlas.'))).encode() + b'\n\n'
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        super().__init__(('127.0.0.1', 0), Handler)
        self.url = f'http://127.0.0.1:{self.server_port}/v1'
        threading.Thread(target=self.serve_forever, daemon=True).start()


@contextlib.contextmanager
def home(**names):
    """An empty HOME, without the fixture's key, URL and XDG directories."""
    root = pathlib.Path('/tmp/case')
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir()
    with patch.dict(os.environ):
        for name in list(os.environ):
            if name.startswith(('HANU_', 'XDG_')):
                del os.environ[name]
        os.environ.update(HOME=str(root), LANG='en_US.UTF-8', **names)
        yield root


def see(t, text, seconds=8):
    def shown():
        t.pump(.02)
        return text in '\n'.join(t.screen.lines())
    try:
        wait(shown, text, seconds)
    except AssertionError:
        print(*t.screen.lines(), sep='\n')
        raise
    assert KEY not in t.raw


def send(t, *steps):
    """Pairs of input and the text its screen then shows."""
    for data, text in zip(steps[::2], steps[1::2]):
        os.write(t.fd, data)
        see(t, text)


def paste(data):
    return b'\x1b[200~' + data + b'\x1b[201~'


def opened(name, *args, **kw):
    return Terminal('setup-' + name, args or ('setup',), ready=b'Choose a readable theme', **kw)


def to_key(t, url):
    """The key screen of an OpenAI compatible gateway, filled in."""
    send(t, ENTER, 'Choose provider', DOWN * 5, 'any URL', ENTER, 'Tab other field')
    send(t, paste(url.encode()), url, b'\t', 'Saved in', paste(KEY), DOTS)


def written(root):
    return sorted(p.name for p in root.rglob('*') if p.is_file())


def signals():
    slow, fast = Server(), Server()
    slow.gate.clear()
    for place in ('look', 'provider', 'key', 'request', 'model'):
        for sig, code in ((signal.SIGINT, 130), (signal.SIGTERM, 143), (signal.SIGHUP, 129)):
            with home() as root, opened(f'{place}-{sig.name}') as t:
                if place == 'provider':
                    send(t, ENTER, 'Choose provider')
                elif place != 'look':
                    to_key(t, (slow if place == 'request' else fast).url)
                if place == 'request':
                    asked = len(slow.seen)
                    send(t, ENTER, 'Connecting')
                    wait(lambda: len(slow.seen) > asked, 'request')
                elif place == 'model':
                    send(t, ENTER, 'Connected to')
                at = len(t.raw)
                os.kill(t.pid, sig)
                started = time.monotonic()
                assert reaped(t.pid) == code, (place, sig)
                t.exited = True
                assert time.monotonic() - started < 3, 'waited for the request'
                while not t.closed:
                    t.pump(.02)
                if sig != signal.SIGHUP:
                    assert b'\x1b[?1049l' in t.raw[at:] and b'\x1b[?2004l' in t.raw[at:]
                assert KEY not in t.raw and written(root) == [], (place, sig, written(root))
        print('PASS setup: signals on', place, flush=True)
    slow.gate.set()


def closed_terminal():
    slow = Server()
    slow.gate.clear()
    for busy in (False, True):
        with home() as root, opened(f'closed-{busy}') as t:
            to_key(t, slow.url)
            if busy:
                send(t, ENTER, 'Connecting')
            os.close(t.fd)
            t.fd = os.open('/dev/null', os.O_RDWR)
            assert reaped(t.pid) == 129
            t.exited = t.closed = True
            assert written(root) == []
    slow.gate.set()
    print('PASS setup: a closed terminal', flush=True)


def shell():
    """Job control, and what the shell reads after setup leaves."""
    server = Server()
    with home() as root, opened('shell', shell=True) as t:
        to_key(t, server.url)
        # What was read with Ctrl+Z reaches neither setup nor the shell.
        at = len(t.raw)
        os.write(t.fd, b'\x1aecho leaked-$((40+2))\r')
        t.until(at, [t.prompt])
        os.write(t.fd, b'echo shell-$((40+2))\r')
        t.until(at, [b'shell-42'])
        assert b'leaked' not in t.raw[at:]
        os.write(t.fd, b'fg\r')
        see(t, 'Ctrl+Z cleared the key')
        send(t, ENTER, 'Paste a key', paste(KEY), DOTS, ENTER, 'Connected to')
        at = len(t.raw)
        os.write(t.fd, b'\x1a')
        t.until(at, [t.prompt])
        os.write(t.fd, b'fg\r')
        see(t, 'Ctrl+Z cleared the key')
        at = len(t.raw)
        os.write(t.fd, b'\x03echo leaked-$((40+2))\r')
        t.until(at, [t.prompt])
        os.write(t.fd, b'echo code-$?; stty -a\r')
        t.until(at, [b'code-130'])
        t.until(at, [b'echoe'])
        t.pump(.2)
        assert b'leaked' not in t.raw[at:] and KEY not in t.raw
        assert b'-icanon' not in t.raw[at:] and b'-isig' not in t.raw[at:]
        assert written(root) == [], written(root)
        os.write(t.fd, b'exit\r')
        assert reaped(t.pid) == 0
        t.exited = True
    print('PASS setup: Ctrl+Z, fg and the shell afterwards', flush=True)


def config(root, name='config.json'):
    return json.loads((root / '.config/hanu' / name).read_text())


def first_run():
    """The chat opens with the command's own message and flags, on what was saved."""
    server = Server()
    with home(HANU_TRANSPORT='sse') as root:
        with opened('first', '--effort', 'ultra', 'say hello') as t:
            to_key(t, server.url)
            send(t, ENTER, 'Connected to 127.0.0.1', ENTER, 'Choose a model')
            see(t, ' · 3 models')
            assert 'atlas-image' not in '\n'.join(t.screen.lines())
            assert '❯' not in '\n'.join(t.screen.lines()) and written(root) == []
            send(t, DOWN * 2, '❯ atlas-2', ENTER, 'Hello from atlas.')
            assert t.raw.count(b'say hello') and KEY not in t.raw
        assert server.seen == [('/v1/models', True)]
        (path, authorized, body), = server.posts
        assert path == '/v1/responses' and authorized and body['model'] == 'atlas-2' and body['reasoning']['effort'] == 'ultra'
        assert 'say hello' in json.dumps(body['input'])
        assert config(root) == dict(base_url=server.url, api_key_env='HANU_API_KEY', model='atlas-2')
        assert config(root, 'models.json')['models'] == {'atlas-2': {'api': 'responses', 'context_window': 272000}}
        saved = root / '.config/hanu/credentials'
        assert stat.S_IMODE(saved.stat().st_mode) == 0o600 and config(root, 'credentials')['providers']['responses']['base'] == server.url
        assert all(KEY not in p.read_bytes() for p in root.rglob('*') if p.is_file() and p != saved)

        # The next plain start opens the chat; `hanu setup` starts from what is saved.
        with Terminal('setup-second') as t:
            assert b'Choose a readable theme' not in t.raw
        with opened('again') as t:
            send(t, b'\x1b[C', 'Nerd Font', ENTER, 'OpenAI compatible', ENTER, 'Uses saved key', ENTER, 'Connected to')
            send(t, b'', '\U000f0142 atlas-2')
            os.write(t.fd, ENTER)
            assert reaped(t.pid) == 0
            t.exited = True
            while not t.closed:
                t.pump(.02)
            assert b'Settings saved.' in t.raw
        assert config(root) == dict(base_url=server.url, api_key_env='HANU_API_KEY', model='atlas-2', symbols='nerd')

        # A file that changes meanwhile is left as it is.
        with opened('changed') as t:
            send(t, ENTER, 'Choose provider', ENTER, 'Uses saved key')
            path = root / '.config/hanu/config.json'
            path.write_text('{"model": "elsewhere"}')
            send(t, ENTER, 'nothing written')
            os.write(t.fd, ENTER)
            assert reaped(t.pid) == 1
            t.exited = True
            assert path.read_text() == '{"model": "elsewhere"}'
    print('PASS setup: first run, the next start, setup again and a changed file', flush=True)


def light_terminal():
    """The chat after the first setup is light from its first frame and asks nothing again."""
    for mode in ('default', 'fullscreen'):
        server = Server()
        with home(HANU_TRANSPORT='sse', HANU_TUI=mode), opened('light-' + mode, 'say hello', background=WHITE) as t:
            to_key(t, server.url)
            send(t, ENTER, 'Connected to 127.0.0.1')
            at = len(t.raw)
            send(t, DOWN + ENTER, 'Hello from atlas.')
            assert LIGHT in t.raw[at:] and DARK not in t.raw[at:], mode
            assert t.raw.count(QUERY) == 1, (mode, t.raw.count(QUERY))
            os.write(t.fd, b'\x03\x03')
            assert reaped(t.pid) == 0
            t.exited = True
    print('PASS setup: a light terminal stays light', flush=True)
    for mode in ('default', 'fullscreen'):
        for attempt in range(8):
            if late_reply(mode, attempt):
                break
        else:
            raise AssertionError(mode + ': setup never ended within the wait for the reply')
    print('PASS setup: a reply after the save still counts', flush=True)


def late_reply(mode, attempt):
    """Save before the terminal answers; False when that took longer than Hanu waits (500 ms)."""
    server, started = Server(), time.monotonic()
    with home(HANU_TRANSPORT='sse', HANU_TUI=mode) as root, Terminal(
            f'setup-late-{mode}-{attempt}', ['say hello'], silent=True, ready=QUERY) as t:
        keys = ENTER + DOWN * 5 + ENTER + paste(server.url.encode()) + b'\t' + paste(KEY) + ENTER
        send(t, keys, 'Connected to 127.0.0.1')
        at = len(t.raw)
        os.write(t.fd, DOWN + ENTER)
        wait(lambda: 'config.json' in written(root), 'save')
        os.write(t.fd, WHITE + b'\x1b[1;1R')
        intime = time.monotonic() - started < .45
        t.silent = False
        see(t, 'Hello from atlas.')
        if intime:
            assert LIGHT in t.raw[at:] and DARK not in t.raw[at:], mode
            assert t.raw.count(QUERY) == 1, (mode, t.raw.count(QUERY))
        os.write(t.fd, b'\x03\x03')
        assert reaped(t.pid) == 0
        t.exited = True
        return intime


def failures():
    server, other = Server(), Server()
    with home() as root, opened('failures') as t:
        to_key(t, server.url)
        for reply, text in [((401, {}, {}), 'Wrong key (401)'), ((403, {}, {}), 'refused this key (403)'), ((404, {}, {}), 'No model list at this URL; check its path, such as /v1'),
                            ((500, {'error': 'leaked-body'}, {}), 'HTTP status 500'), ((302, {}, {'Location': other.url + '/models'}), 'No model list at this URL'),
                            ((200, {'data': []}, {}), 'there are no models'), ((200, b'<html>', {'Content-Type': 'text/html'}), 'No model list at this URL'),
                            ((200, {'data': [{'name': 'x'}]}, {}), 'The model list is unreadable'), ((200, b'{"data"', {}), 'The model list is unreadable')]:
            server.reply = reply
            asked = len(server.seen)
            os.write(t.fd, ENTER)
            wait(lambda: len(server.seen) > asked, 'request')
            see(t, text)
            see(t, 'Ctrl+S save anyway')
        assert other.seen == [] and b'leaked-body' not in t.raw
        # Esc leaves a slow request, a resize does not, and it ends by itself.
        server.gate.clear()
        send(t, ENTER, 'Connecting', ESC, 'Tab other field', ENTER, 'Connecting')
        t.resize(20, 60)
        see(t, 'Connecting')
        see(t, 'No answer within 5 seconds')
        server.gate.set()
        send(t, b'\x13', 'Model ID')
        send(t, b'my-model', 'my-model')
        assert written(root) == []
        os.write(t.fd, ENTER)
        assert reaped(t.pid) == 0
        t.exited = True
        assert config(root)['model'] == 'my-model'
    with socket.socket() as unused:
        unused.bind(('127.0.0.1', 0))
        with home(), opened('refused') as t:
            to_key(t, f'http://127.0.0.1:{unused.getsockname()[1]}/v1')
            send(t, ENTER, 'Cannot reach 127.0.0.1')
            quit(t)
    print('PASS setup: failures on the key screen', flush=True)


def quit(t):
    os.write(t.fd, b'\x03')
    assert reaped(t.pid) == 130
    t.exited = True


def overrides():
    """What the next launch would send elsewhere is never sent from here."""
    server = Server()
    cases = [(dict(HANU_BASE_URL='http://127.0.0.1:1/v1'), (), 'HANU_BASE_URL overrides'),
             ({}, ('--base-url', 'http://127.0.0.1:1/v1'), '--base-url overrides'),
             (dict(HANU_API_KEY='another-key'), (), 'HANU_API_KEY overrides'),
             (dict(HANU_API_KEY_ENV='OTHER'), (), 'HANU_API_KEY_ENV overrides')]
    for env, flags, text in cases:
        with home(**env) as root, opened('overrides', *(flags or ('--effort', 'low'))) as t:
            send(t, ENTER, 'Choose provider', DOWN * 5, 'any URL', ENTER, 'Tab other field')
            if b'127.0.0.1:1/v1' in t.raw:
                os.write(t.fd, b'\t')
            send(t, b'\x15' + paste(server.url.encode()), server.url, b'\t' + paste(KEY), DOTS, ENTER, text)
            quit(t)
            assert server.seen == [] and written(root) == []
    print('PASS setup: overrides stop before a request', flush=True)


def plain_http():
    with home() as root, opened('http') as t:
        to_key(t, 'http://relay.invalid/v1')
        send(t, ENTER, 'Unencrypted URL', ESC, 'Tab other field', ENTER, 'Unencrypted URL', ENTER, 'Connecting')
        quit(t)
        assert written(root) == []
    print('PASS setup: plain HTTP asks first', flush=True)


def repair():
    """Settings that stopped working name their file, and setup still opens."""
    server = Server()
    old = dict(base_url=server.url, model='atlas-2', transport='ws', store=True)
    with home() as root:
        user = root / '.config/hanu'
        user.mkdir(parents=True)
        (user / 'config.json').write_text(json.dumps(old))
        # A typed model announces what the save removes, like the list does.
        server.reply = (404, {}, {})
        with opened('typed-model') as t:
            send(t, ENTER, 'Choose provider', UP * 5 + DOWN * 3, 'Zhipu AI', ENTER, 'Tab other field', b'\t\x15' + paste(server.url.encode()), server.url)
            send(t, b'\t' + paste(KEY), DOTS, ENTER, 'No model list at this URL', b'\x13', 'Model ID', b'glm-x', 'Saving removes', b'', 'transport, store')
            quit(t)
        server.reply = (200, MODELS, {})
        (user / 'models.json').write_text(json.dumps(dict(version=1, models={'atlas-2': dict(api='chat_completions', profile='glm')})))
        for args in (('status',), ('-p', 'x'), ('--json-events', '-p', 'x')):
            r = subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=12)
            assert r.returncode and str(user / 'config.json') in r.stderr and 'run hanu setup' in r.stderr, r
        assert 'config.json' in r.stdout, r
        with opened('repair') as t:
            see(t, 'setup uses defaults')
            to_key(t, server.url)
            send(t, ENTER, 'Connected to', DOWN, '❯ borealis')
            os.write(t.fd, ENTER)
            assert reaped(t.pid) == 0
            t.exited = True
        r = subprocess.run([exe, 'status'], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=12)
        assert r.returncode == 0 and 'Model: borealis' in r.stdout, r
        (user / 'config.json').write_text('{')
        with opened('unusable') as t:
            see(t, 'Cannot read settings file')
            os.write(t.fd, ENTER)
            assert reaped(t.pid) == 1
            t.exited = True
        assert (user / 'config.json').read_text() == '{'
        (user / 'config.json').write_text('{}')
        shared = project / '.hanu/config.json'
        shared.write_text('{')
        try:
            r = subprocess.run([exe, 'status'], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=12)
        finally:
            shared.unlink()
        assert r.returncode == 1 and '.hanu/config.json does not work' in r.stderr and 'hanu setup' not in r.stderr, r
        # Stopped between two files, with the changed model chosen only by the project.
        (user / 'config.json').write_text(json.dumps(old | dict(model='other')))
        shared.write_text(json.dumps(dict(model='atlas-2')))
        (user / 'models.json').write_text(json.dumps(dict(version=1, models={'atlas-2': dict(api='chat_completions', profile='glm')})))
        try:
            runs = [subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=12)
                    for args in (('status',), ('-p', 'x'), ('config', 'set', '--project', 'retry.max_attempts', '0'))]
        finally:
            shared.unlink()
        assert all(r.returncode for r in runs), runs
        assert all(str(user / 'config.json') in r.stderr and 'run hanu setup' in r.stderr for r in runs[:2]), runs
        assert 'does not work' not in runs[2].stderr, runs[2]
    print('PASS setup: settings that do not work', flush=True)


def stays_closed():
    server = Server()
    with home() as root:
        (root / '.config/hanu').mkdir(parents=True)
        (root / '.config/hanu/config.json').write_text('{}')
        with Terminal('setup-config') as t:
            assert b'Choose a readable theme' not in t.raw
    with home(HANU_BASE_URL=server.url, HANU_API_KEY='fixture-only'), Terminal('setup-env') as t:
        assert b'Choose a readable theme' not in t.raw
    with home() as root:
        def run(*args):
            return subprocess.run([exe, *args], cwd=project, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=12)
        r = run()
        assert r.returncode == 2 and 'no prompt' in r.stderr and not r.stdout, r
        for args in (('-p', 'x'), ('--json-events', '-p', 'x')):
            r = run(*args)
            assert r.returncode == 77 and 'run hanu setup' in r.stdout + r.stderr, r
        r = run('setup')
        assert r.returncode == 2 and 'needs a terminal' in r.stderr, r
        assert written(root) == [] and server.seen == []
    print('PASS setup: other starts are unchanged', flush=True)


if __name__ == '__main__':
    setup()
    for case in (signals, closed_terminal, shell, first_run, light_terminal, failures, overrides, plain_http, repair, stays_closed):
        if sys.argv[1:] in ([], [case.__name__]):
            case()
