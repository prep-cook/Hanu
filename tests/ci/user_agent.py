"""Check the build identity on the wire through the real CLI."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread
import unittest

exe = Path(sys.argv.pop(1)).resolve()


class Peer(BaseHTTPRequestHandler):
    def record(self):
        self.server.requests.append((self.command, self.path, self.headers.get('Upgrade'),
                                     self.headers.get_all('User-Agent')))
        self.send_error(401)

    do_GET = do_POST = record

    def log_message(self, *args):
        pass


class UserAgent(unittest.TestCase):
    def test_build_version(self):
        version = subprocess.check_output([exe, '--version'], text=True)
        self.assertRegex(version, r'^hanu \S+\n\Z')
        self.assertNotEqual(version, 'hanu 0.0.0\n')

    def test_requests(self):
        version = subprocess.check_output([exe, '--version'], text=True).strip().split()[1]
        with tempfile.TemporaryDirectory() as home, HTTPServer(('127.0.0.1', 0), Peer) as server:
            catalog = Path(home, '.hanu/models.json')
            catalog.parent.mkdir()
            catalog.write_text('{"version":1,"models":{"chat":{"api":"chat_completions","profile":"glm"}}}')
            env = dict(HOME=home, PATH=os.environ['PATH'], HANU_API_KEY='fixture',
                       HANU_BASE_URL=f'http://127.0.0.1:{server.server_port}/v1')
            thread = Thread(target=server.serve_forever)
            thread.start()
            try:
                for method, path, upgrade, args in (
                    ('POST', 'responses', None, ['-p', 'hello', '--transport', 'sse']),
                    ('POST', 'chat/completions', None, ['-p', 'hello', '--model', 'chat']),
                    ('GET', 'responses', 'websocket', ['probe', '--transport', 'ws']),
                    ('GET', 'models', None, ['model', 'list', '--refresh']),
                ):
                    for custom in (False, True):
                        with self.subTest(path=path, method=method, custom=custom):
                            server.requests = []
                            extra = ['--extra-headers', '{"uSeR-aGeNt":"custom"}'] if custom else []
                            result = subprocess.run([exe, *args, *extra], cwd=home, env=env,
                                                    capture_output=True, stdin=subprocess.DEVNULL, timeout=10)
                            agent = 'custom' if custom else 'hanu/' + version
                            self.assertEqual(server.requests, [(method, '/v1/' + path, upgrade, [agent])],
                                             result.stderr.decode())
            finally:
                server.shutdown()
                thread.join()


if __name__ == '__main__':
    unittest.main()
