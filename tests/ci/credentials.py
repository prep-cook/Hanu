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
os.umask(0o022)  # each test sets the modes it is about
saved, live, header = 'saved-fixture-291', 'live-fixture-837', 'proxy-fixture-417'
repair = b'chmod 600 "$HOME/.config/hanu/credentials"'
uid = os.geteuid()
groups = {os.getegid(), *os.getgroups()} | ({1} if uid == 0 else set())
private = uid if uid in groups or uid == 0 else None
shared = next((g for g in sorted(groups) if g != uid), None)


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

    def test_user_files(self):
        """Refuse what others can change, through any link, and name the repair."""
        models = '{"version":1,"models":{"m":{"api":"responses"}}}'
        files = {'config.json': '{}', 'models.json': models}
        everyone = 'others; run chmod o-w' if private is not None else 'everyone; run chmod go-w'
        changes = [  # mode, group, owner, words for a directory, whether a file is refused
            (None, None, None, None, False),
            (0o775, private, None, None, False),
            (0o775, shared, None, 'is writable by its group; run chmod g-w ', True),
            (0o777, private, None, f'is writable by {everyone} ', True),
            (0o777, shared, None, 'is writable by everyone; run chmod go-w ', True),
            (0o755, None, 65534, 'is not yours; use a directory you own', True),
        ]
        case = 0
        for explicit in (False, True):
            label = '"$XDG_CONFIG_HOME/hanu"' if explicit else '~/.config/hanu'
            for level in ('hanu', 'file') if explicit else ('.config', 'hanu', 'file'):
                for link in (False, True):
                    for mode, group, owner, words, refused in changes:
                        if group is None and mode in (0o775, 0o777) or owner and uid:
                            continue
                        for names in ([], ['config.json'], ['models.json'], list(files)):
                            if level == 'file' and not names:
                                continue
                            case += 1
                            home = self.root / f'home{case}'
                            hanu = home / ('xdg/hanu' if explicit else '.config/hanu')
                            hanu.mkdir(parents=True)
                            for name in names:
                                (hanu / name).write_text(files[name])
                            if explicit:
                                hanu.parent.chmod(0o777)
                            target = {'.config': hanu.parent, 'hanu': hanu}.get(level) or hanu / names[-1]
                            if link:
                                real = home / 'dotfiles'
                                target.rename(real)
                                target.symlink_to(real)
                            if group is not None:
                                os.chown(target, -1, group)
                            if owner:
                                os.chown(target, owner, -1)
                            if mode:
                                target.chmod(mode & 0o666 if level == 'file' else mode)
                            want = None
                            if refused and level == 'file':
                                path = f'{label}/{names[-1]}'
                                want = f'{path} is not yours' if owner else f'{names[-1]} is writable by others; run chmod go-w {path}'
                            elif refused:
                                place = '~/.config' if level == '.config' else label
                                want = f'{place} {words}' + ('' if owner else place)
                            with self.subTest(explicit=explicit, level=level, link=link, mode=mode and oct(mode),
                                              group=group, owner=owner, names=names):
                                start = self.invoke('--json-events', HOME=str(home), HANU_API_KEY=live,
                                                    XDG_CONFIG_HOME=str(home / 'xdg') if explicit else '')
                                if want is None:
                                    self.assertEqual(start.returncode, 0, start.stderr)
                                    self.assertIn(b'"start":', start.stdout)
                                else:
                                    self.assertEqual(start.returncode, 1, start.stderr)
                                    self.assertIn(want.encode(), start.stderr)
                                    self.assertIn(want, json.loads(start.stdout)['start_error']['message'])

    def test_planted_config(self):
        """Another user who can write ~/.config must not choose where the key goes."""
        for name in ('HANU_BASE_URL', 'HANU_MODEL', 'XDG_CONFIG_HOME'):
            del self.env[name]
        config = self.path.with_name('config.json')
        config.write_text(json.dumps(dict(base_url=self.base, model='m')))
        for args in [('-p', 'test'), ('probe',)]:
            self.server.received.clear()
            self.invoke(*args, HANU_API_KEY=live)
            self.assertTrue(set(self.server.received) == {'Bearer ' + live}, 'the control must reach the server')
        self.server.received.clear()
        for path in (config.parent.parent, config.parent, config):
            mode = path.stat().st_mode & 0o777
            path.chmod(mode | 0o022)
            for args in [('-p', 'test'), ('probe',), ('status',), ('config', 'show'), ('model', 'list'), ('skill', 'list'), ('mcp', 'ls')]:
                with self.subTest(path=path.name, args=args):
                    result = self.invoke(*args, HANU_API_KEY=live)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(b'; run chmod ', result.stderr)
                    self.assertFalse(self.server.received)
            path.chmod(mode)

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
                    if private is None:
                        continue
                    os.chown(directory, -1, private)
                    directory.chmod(0o775)
                    hint = f'{name} is writable by its group; run chmod g-w {name}'
                catalog = self.path.with_name('models.json')
                for present in [False, True]:
                    with self.subTest(path=name, link=link, catalog=present):
                        if present:
                            catalog.write_text('{"version":1,"models":{"m":{"api":"responses"}}}')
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

    def test_hard_linked_config(self):
        config = self.user / 'config.json'
        config.write_text('{}')
        os.link(config, self.root / 'second')
        result = self.invoke('config', 'set', 'model', 'new')
        self.assertEqual(result.returncode, 1)
        self.assertIn(b'config.json: Hanu does not replace a file with several hard links; edit it directly', result.stderr)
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
        (skills / 'gone').symlink_to('nowhere')
        starts(skills / 'gone')
        for name in ('dangling', 'directory', 'fifo', 'empty'):
            (skills / name).mkdir()
        (skills / 'dangling/SKILL.md').symlink_to('nowhere')
        starts(skills / 'dangling/SKILL.md')
        (skills / 'directory/SKILL.md').mkdir()
        starts(skills / 'directory/SKILL.md')
        os.mkfifo(skills / 'fifo/SKILL.md')
        starts(skills / 'fifo/SKILL.md')
        self.assertNotIn(b'skills/empty', self.invoke('skill', 'list').stderr)
        (skills / 'a\u009bb').symlink_to('a\u009bb')
        named = self.invoke('skill', 'list').stderr
        self.assertNotIn('\u009b'.encode(), named)
        self.assertIn(b'a\\xc2\\x9bb', named)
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
