"""Exercise the real resolver. Only the loopback server sees fixture secrets."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

exe = Path(sys.argv.pop(1)).resolve()
saved, live, header = 'saved-fixture-291', 'live-fixture-837', 'proxy-fixture-417'
repair = b'chmod 600 "$HOME/.config/hanu/credentials"'


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length', 0)))
        key = self.headers.get('Authorization', '').removeprefix('Bearer ')
        self.reply(400, {'error': {'message': f'denied {key} {header}'}})

    def do_GET(self):
        self.reply(200, {'data': [{'id': self.server.reflect}]})

    def reply(self, status, body):
        self.server.received.append(self.headers.get('Authorization'))
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Credentials(unittest.TestCase):
    def setUp(self):
        server = HTTPServer(('127.0.0.1', 0), Gateway)
        self.server = server
        server.received = []
        thread = threading.Thread(target=server.serve_forever, args=(0.02,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.base = f'http://127.0.0.1:{server.server_port}/proxy/v1'
        self.env = dict(HOME=str(self.root), XDG_CONFIG_HOME=str(self.root / 'xdg'),
                        HANU_BASE_URL=self.base, HANU_MODEL='m', HANU_TRANSPORT='sse',
                        HANU_EXTRA_HEADERS=json.dumps({'x-proxy': header}))
        self.project = self.root / '.hanu'
        self.project.mkdir()
        self.user = self.root / 'xdg/hanu'
        self.user.mkdir(parents=True)
        self.path = self.root / '.config/hanu/credentials'
        self.path.parent.mkdir(parents=True)
        self.records = {'responses': dict(api='responses', base=self.base, key=saved)}
        self.save()

    def save(self):
        self.path.write_text(json.dumps(dict(version=1, providers=self.records)))
        self.path.chmod(0o600)

    def invoke(self, *args, **env):
        result = subprocess.run([exe, *args], cwd=self.root, env=self.env | env,
                                capture_output=True, timeout=10, stdin=subprocess.DEVNULL)
        self.clean(result.stdout + result.stderr)
        self.assertNotIn(b'panic:', result.stderr)
        for tree in ('.local', '.cache'):
            for file in (self.root / tree).rglob('*'):
                if file.is_file():
                    self.clean(file.read_bytes())
        return result

    def clean(self, data):
        for secret in (saved, live, header):
            self.assertFalse(secret.encode() in data, 'secret exposed')

    def status(self, label, *args, **env):
        result = self.invoke('status', *args, **env)
        self.assertEqual(result.returncode, 0)
        self.assertIn(b'Key: ' + label.encode(), result.stdout)
        return result.stderr

    def test_home_layouts(self):
        self.env.update(XDG_CONFIG_HOME='', XDG_DATA_HOME=str(self.root / 'data'))
        for directory in [self.path.parent.parent, self.path.parent]:
            name = '~/' + str(directory.relative_to(self.root))
            for link in [True, False]:
                if link:
                    directory.rename(self.root / 'dotfiles')
                    directory.symlink_to(self.root / 'dotfiles')
                    hint = name + ' is a symbolic link'
                else:
                    directory.chmod(0o775)
                    hint = f'{name} is writable by its group; run chmod g-w {name}'
                catalog = self.path.with_name('models.json')
                for present in [False, True]:
                    with self.subTest(path=name, link=link, catalog=present):
                        if present:
                            catalog.write_text('{"version":1,"models":{"m":{"api":"responses"}}}')
                            catalog.chmod(0o664)
                        start = self.invoke('--json-events', HANU_API_KEY=live)
                        self.assertEqual(start.returncode, 0, start.stderr)
                        self.assertIn(b'"start":', start.stdout)
                        self.assertNotIn(b'credentials', start.stderr)
                catalog.unlink()
                for args in [('-p', 'test'), ('config', 'set', 'model', 'm')]:
                    with self.subTest(path=name, link=link, args=args):
                        result = self.invoke(*args)
                        self.assertEqual(result.returncode, 77 if args[0] == '-p' else 1)
                        self.assertIn(hint.encode(), result.stderr)
                        if link:
                            self.assertIn(b'real directory', result.stderr)
                self.assertFalse(self.server.received)
                if link:
                    directory.unlink()
                    (self.root / 'dotfiles').rename(directory)
                else:
                    directory.chmod(0o755)

    def test_dotfiles(self):
        for name, content in [('config.json', '{}'), ('models.json', '{"version":1,"models":{"m":{"api":"messages"}}}')]:
            (self.root / name).write_text(content)
            (self.user / name).symlink_to(self.root / name)
        with self.subTest(read=True):
            self.assertIn(b'Provider: Messages', self.invoke('status', HANU_API_KEY=live).stdout)
            self.assertEqual(self.invoke('--json-events', HANU_API_KEY=live).returncode, 0)
        result = self.invoke('config', 'set', 'model', 'new')
        self.assertEqual(result.returncode, 1)
        self.assertIn(b'config.json', result.stderr)
        self.assertIn(b'does not write through a symbolic link', result.stderr)
        self.assertEqual((self.root / 'config.json').read_text(), '{}')

    def test_group_writable_config(self):
        config = self.user / 'config.json'
        config.write_text('{}')
        config.chmod(0o664)
        result = self.invoke('config', 'set', 'model', 'new')
        self.assertEqual(result.returncode, 1)
        self.assertIn(b'config.json', result.stderr)
        self.assertIn(b'chmod', result.stderr)
        self.assertEqual(config.read_text(), '{}')

    def test_bad_skills(self):
        skills = self.project / 'skills'
        self.env['HANU_API_KEY'] = live

        def starts(path):
            with self.subTest(path=path):
                result = self.invoke('--json-events')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr.count(str(path.relative_to(self.root)).encode()), 1, result.stderr)

        skills.touch()
        starts(skills)
        skills.unlink()
        skills.mkdir()
        if os.geteuid():
            skills.chmod(0)
            starts(skills)
            skills.chmod(0o755)
        (skills / 'loop').symlink_to('loop')
        starts(skills / 'loop')
        (skills / 'good').mkdir()
        (skills / 'good/SKILL.md').write_text('---\nname: good\ndescription: Still here\n---\n')
        self.assertIn(b'good', self.invoke('skill', 'list').stdout)

    def test_running(self):
        self.env['HANU_API_KEY'] = live
        self.assertEqual(self.invoke('--session-id', 'held', '--json-events').returncode, 0)
        with next(self.root.rglob('session.jsonl')).open() as journal:
            fcntl.flock(journal, fcntl.LOCK_EX)
            result = self.invoke('--resume', 'held', '--json-events')
            self.assertEqual(result.returncode, 1)
            self.assertIn(b'session held is running in another process', result.stderr)
            self.assertEqual(json.loads(result.stdout)['start_error']['code'], 'SessionRunning')

    def test_precedence(self):
        self.status('env HANU_API_KEY', HANU_API_KEY=live)
        self.status('saved (Responses)', HANU_API_KEY='')
        self.status('none', HANU_AGENT_RUN='worker')
        self.status('none', HANU_API_KEY_ENV='HANU_WORKER_KEY')
        self.path.unlink()
        self.status('none')

    def test_permissions(self):
        for mode in (0o640, 0o604):
            self.path.chmod(mode)
            for args in [('status',), ('probe',), ('-p', 'test')]:
                with self.subTest(mode=mode, args=args):
                    self.server.received.clear()
                    denied = self.invoke(*args)
                    self.assertIn(repair, denied.stderr)
                    self.assertFalse(self.server.received)
                    allowed = self.invoke(*args, HANU_API_KEY=live)
                    self.assertIn(repair, allowed.stderr)
                    if args[0] == 'status':
                        self.assertIn(b'Key: env HANU_API_KEY', allowed.stdout)
                    else:
                        self.assertTrue(self.server.received == ['Bearer ' + live])
                    self.assertEqual(self.path.stat().st_mode & 0o777, mode)

    def test_links(self):
        copy = self.root / 'other'
        os.link(self.path, copy)
        self.assertIn(b'credentials', self.status('none'))
        self.path.unlink()
        self.path.symlink_to(copy)
        self.assertIn(b'credentials', self.status('none'))
        self.path.unlink()
        copy.rename(self.path)
        self.path.parent.rename(self.root / 'alias')
        self.path.parent.symlink_to(self.root / 'alias')
        self.assertIn(b'credentials', self.status('none'))

    def test_unsafe_modes(self):
        for path, mode in [(self.path, 0o700), (self.path, 0o400), (self.path.parent, 0o770),
                           (self.path.parent.parent, 0o707), (self.root, 0o770)]:
            original = path.stat().st_mode & 0o777
            path.chmod(mode)
            self.assertIn(b'credentials', self.status('none'))
            path.chmod(original)

    def test_destination(self):
        for base in (self.base.replace('http:', 'https:'), self.base.replace('127.0.0.1', 'localhost'),
                     'http://127.0.0.1:1/proxy/v1', self.base + '/other'):
            self.assertIn(b'base_url', self.status('none', '--base-url', base))
        self.status('saved (Responses)', '--base-url', self.base + '/responses/')
        self.status('none', HOME='relative')
        self.status('env HANU_API_KEY', HOME='relative', HANU_API_KEY=live)

    def test_invalid(self):
        record = json.dumps(self.records['responses'])
        for content in [saved, '{"version":1,"providers":{"responses":' + record + ',"responses":' + record + '}}',
                        json.dumps(dict(version=1, providers=self.records | {'glm': self.records['responses']}))]:
            self.path.write_text(content)
            self.assertIn(b'credentials', self.status('none'))
            self.status('env HANU_API_KEY', HANU_API_KEY=live)
            self.assertTrue(self.path.read_text() == content)
            self.assertNotIn(b'credentials', self.invoke('model', 'list', '--offline').stderr)

    def test_binding(self):
        (self.project / 'config.json').write_text('{"base_url":"http://localhost"}')
        self.assertNotEqual(self.invoke('probe').returncode, 0)
        (self.project / 'config.json').unlink()
        for profile in ('glm', 'kimi'):
            self.records[profile] = dict(api='chat_completions', profile=profile, base=self.base, key=saved)
        self.save()
        def catalog(folder, profile):
            (folder / 'models.json').write_text(json.dumps(dict(version=1, models={
                'm': dict(api='chat_completions', profile=profile), 'other': dict(api='messages')})))
        catalog(self.user, 'glm')
        for profile, path in [('kimi', ''), ('glm', '/elsewhere'), ('kimi', '/elsewhere')]:
            catalog(self.project, profile)
            self.assertEqual(self.invoke('probe', HANU_BASE_URL=self.base + path).returncode, 77)
            self.assertFalse(self.server.received)
        catalog(self.project, 'glm')
        self.status('saved (GLM)')
        self.invoke('probe', HANU_BASE_URL=self.base + '/chat/completions/')
        self.assertTrue(self.server.received == ['Bearer ' + saved])
        self.records['messages'] = dict(api='messages', base=self.base, key=saved)
        self.save()
        del self.env['HANU_MODEL']
        (self.user / 'config.json').write_text('{"model":"m"}')
        (self.project / 'config.json').write_text('{"model":"other"}')
        self.status('none')
        self.status('saved (Messages)', '--model', 'other')
        self.status('saved (Messages)', HANU_MODEL='other')

    def test_http(self):
        for key in (live, ''):
            result = self.invoke('probe', HANU_API_KEY=key)
            self.assertNotIn(b'unencrypted', result.stderr)
        remote = 'http://0.0.0.0:1/proxy/v1'
        warn = self.invoke('probe', '--base-url', remote, HANU_API_KEY=live)
        self.assertNotEqual(warn.returncode, 0)
        self.assertIn(remote.encode(), warn.stderr)
        self.assertIn(b'HTTP sends the gateway key unencrypted', warn.stderr)
        redacted = self.invoke('probe', '--base-url', f'http://0.0.0.0:1/{live}/v1', HANU_API_KEY=live)
        self.assertNotEqual(redacted.returncode, 0)
        self.assertIn(b'HTTP sends the gateway key unencrypted to [redacted]', redacted.stderr)
        result = self.invoke('-p', 'test')
        self.assertIn(b'denied [redacted] [redacted]', result.stdout + result.stderr)
        self.invoke('--json-events', '-p', 'test')
        self.assertTrue(self.server.received == ['Bearer ' + live] + ['Bearer ' + saved] * 3)

    def test_catalog(self):
        for value in (header, saved):
            self.server.reflect = value
            result = self.invoke('model', 'list', '--refresh', '-f', 'json')
            self.assertNotIn(b'unencrypted', result.stderr)
        remote = 'http://0.0.0.0:1/proxy/v1'
        warn = self.invoke('model', 'list', '--refresh', '-f', 'json', '--base-url', remote, HANU_API_KEY=live)
        self.assertIn(remote.encode(), warn.stderr)
        self.assertIn(b'HTTP sends the gateway key unencrypted', warn.stderr)
        self.assertTrue(self.server.received == ['Bearer ' + saved] * 2)


if __name__ == '__main__':
    unittest.main()
