import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

HELPER = Path(__file__).resolve().parents[2] / 'bin/footy-games'
TOKEN = 'FAKE-FOOTY-READ-TOKEN-0123456789abcdef'
FIRST, SECOND = 'a' * 32, 'b' * 32


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        server = self.server
        server.requests.append(self.path)
        if server.redirect:
            self.send_response(302)
            self.send_header('Location', 'https://example.invalid/steal')
            self.end_headers()
            return
        if self.headers.get('Authorization') != 'Bearer ' + TOKEN:
            return self._send(401, b'')
        if server.busy > 0:
            server.busy -= 1
            self.send_response(429)
            self.send_header('Retry-After', '0')
            self.end_headers()
            return
        if self.path == '/export/runs':
            return self._send(200, json.dumps(server.listed if server.listed is not None else [
                {'id': run, 'bytes': len(body), 'modified': stamp} for run, (body, stamp) in server.runs.items()]).encode())
        run = self.path.removeprefix('/export/runs/')
        if run in server.runs:
            return self._send(200, server.runs[run][0])
        self._send(404, b'')

    def _send(self, status, body):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class FootyGamesTest(unittest.TestCase):
    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.requests, self.server.redirect, self.server.busy, self.server.listed = [], False, 0, None
        # .NET writes seven digits of a second.
        self.server.runs = {FIRST: (b'{"Game":1}', '2026-12-28T22:41:07.1234567Z'), SECOND: (b'{"Game":22}', '2026-12-28T23:05:00Z')}
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.folder = tempfile.TemporaryDirectory()
        self.mirror = Path(self.folder.name) / 'mirror'

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.folder.cleanup()

    def run_helper(self, *args, token=TOKEN):
        env = {k: v for k, v in os.environ.items() if not k.startswith('FOOTY_GAMES')}
        env['HOME'] = '/nonexistent'
        env['FOOTY_GAMES_TEST_URL'] = f'http://127.0.0.1:{self.server.server_port}'
        if token is not None:
            env['FOOTY_GAMES_TEST_TOKEN'] = token
        r = subprocess.run(['python3', str(HELPER), *args], env=env, capture_output=True, text=True, timeout=60)
        self.assertNotIn(TOKEN, r.stdout + r.stderr)
        return r

    def downloads(self):
        return [path for path in self.server.requests if path != '/export/runs']

    def test_pull_fetches_new_and_changed_runs_and_nothing_else(self):
        # A pull that fetched everything each time would hit the server's request limit; one that missed a changed
        # run would show an agent a stale game.
        r = self.run_helper('pull', str(self.mirror))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('2 new, 0 changed, 0 unchanged', r.stdout)
        self.assertEqual((self.mirror / 'runs' / f'{FIRST}.json').read_bytes(), b'{"Game":1}')
        self.assertEqual((self.mirror / 'runs' / f'{SECOND}.json').read_bytes(), b'{"Game":22}')

        self.server.requests.clear()
        self.assertIn('0 new, 0 changed, 2 unchanged', self.run_helper('pull', str(self.mirror)).stdout)
        self.assertEqual(self.downloads(), [])

        # A leftover part file that is a link must not be written through.
        outside = Path(self.folder.name) / 'outside'
        outside.write_bytes(b'mine')
        (self.mirror / 'runs' / f'.{FIRST}.part').symlink_to(outside)
        self.server.runs[FIRST] = (b'{"Game":1,"More":2}', '2026-12-28T23:59:00Z')
        self.assertIn('0 new, 1 changed, 1 unchanged', self.run_helper('pull', str(self.mirror)).stdout)
        self.assertEqual(self.downloads(), [f'/export/runs/{FIRST}'])
        self.assertEqual((self.mirror / 'runs' / f'{FIRST}.json').read_bytes(), b'{"Game":1,"More":2}')
        self.assertEqual(outside.read_bytes(), b'mine')
        self.assertEqual((self.mirror / 'runs' / f'{FIRST}.json').stat().st_mode & 0o077, 0)

    def test_a_listed_name_that_is_no_run_id_writes_nothing(self):
        # The listed id becomes a file name, so a server that lists "../x" must not get a file written outside.
        self.server.listed = [{'id': '../../escaped', 'bytes': 2, 'modified': '2026-12-28T23:05:00Z'}]
        r = self.run_helper('pull', str(self.mirror))
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.downloads(), [])
        self.assertEqual([p.name for p in Path(self.folder.name).rglob('*') if p.is_file()], [])

    def test_a_busy_server_is_waited_out(self):
        # The first full mirror runs into the request limit; it must go on, not stop half-way.
        self.server.busy = 2
        r = self.run_helper('pull', str(self.mirror))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('2 new', r.stdout)

    def test_redirect_is_refused(self):
        self.server.redirect = True
        r = self.run_helper('list')
        self.assertEqual(r.returncode, 2)
        self.assertIn('redirect refused', r.stderr)
        self.assertEqual(self.server.requests, ['/export/runs'])

    def test_test_url_must_be_loopback(self):
        env = dict(os.environ, HOME='/nonexistent', FOOTY_GAMES_TEST_URL='https://evil.invalid', FOOTY_GAMES_TEST_TOKEN=TOKEN)
        r = subprocess.run(['python3', str(HELPER), 'list'], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 2)
        self.assertIn('loopback', r.stderr)


if __name__ == '__main__':
    unittest.main()
