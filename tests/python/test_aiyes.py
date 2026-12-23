import http.server
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest

HELPER = Path(__file__).resolve().parents[2] / 'bin/aiyes'
JPEG = b'\xff\xd8picture\xff\xd9'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.requests.append(self.path)
        status, body = self.server.answers.pop(0)
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)


class AiyesTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.requests, self.server.answers = [], []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def run_helper(self, *args, port=None):
        env = {'HOME': str(self.home), 'PATH': str(self.bin),
               'AIYES_TEST_PORT': str(port or self.server.server_port)}
        python = os.path.realpath('/usr/bin/python3')
        return subprocess.run([python, str(HELPER), *args], env=env, capture_output=True, text=True, timeout=30)

    def test_empty_and_cut_off_answers_are_retried_and_never_saved(self):
        self.server.answers = [(200, b''), (200, JPEG[:-3]), (200, JPEG)]
        result = self.run_helper('look')
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = Path(result.stdout.strip())
        self.assertEqual(saved.read_bytes(), JPEG)
        self.assertEqual(saved.stat().st_mode & 0o777, 0o600)

        self.server.answers = [(200, b'')] * 3
        result = self.run_helper('look')
        self.assertEqual((result.returncode, result.stdout), (1, ''))
        self.assertEqual(list(saved.parent.iterdir()), [saved])

    def test_camera_that_is_off_gives_no_picture_and_its_own_status(self):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            result = self.run_helper('look', port=probe.getsockname()[1])
        self.assertEqual((result.returncode, result.stdout), (3, ''))
        self.assertIn('camera is off', result.stderr)

    def test_password_stays_out_of_output_and_the_process_list(self):
        fake = self.bin / 'ffmpeg'
        fake.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$HOME/args"\n/bin/cat > "$HOME/stdin"\nexit 1\n')
        fake.chmod(0o755)
        self.server.answers = [(401, b'')]
        result = self.run_helper('look')
        self.assertEqual(result.returncode, 2)
        self.assertIn('test-password', (self.home / 'stdin').read_text())
        self.assertNotIn('test-password', (self.home / 'args').read_text() + result.stdout + result.stderr)

    def test_move_refuses_values_the_camera_would_run_in_its_shell(self):
        for bad in (['left;reboot'], ['left', '--time', '1;reboot'], ['left', '--time', 'nan']):
            self.assertNotEqual(self.run_helper('move', *bad).returncode, 0, bad)
        self.assertEqual(self.server.requests, [])


if __name__ == '__main__':
    unittest.main()
