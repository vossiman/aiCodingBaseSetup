import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import unittest

HELPER = Path(__file__).resolve().parents[2] / 'bin/aiyes'
JPEG = b'\xff\xd8picture\xff\xd9'


class AiyesTest(unittest.TestCase):
    """The camera is a fake ssh that answers with the next prepared file."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        (self.bin / 'python3').symlink_to(os.path.realpath('/usr/bin/python3'))
        self.tool('ssh', 'echo "$@" >> "$HOME/calls"; export -p >> "$HOME/calls"\n'
                         '[ -e "$HOME/open" ] || "$SSH_ASKPASS" > "$HOME/typed"\n'
                         '[ -e "$HOME/drop" ] && { /bin/rm "$HOME/drop"; exec <&-; echo aiyes-ready; exit 0; }\n'
                         'for a; do case $a in UserKnownHostsFile=*) /bin/cat "${a#*=}" > "$HOME/known";; esac; done\n'
                         'for f in "$HOME"/answer-*; do { read -r first; echo "$first"; read -r go <&3\n'
                         '[ "$go" = go ] && { echo > "$HOME/started"; /bin/cat; }; } 3<&0 < "$f"; /bin/rm "$f"; exit 0; done')
        self.listener = socket.create_server(('127.0.0.1', 0))
        self.addCleanup(self.listener.close)

    def tool(self, name, body):
        path = self.bin / name
        path.write_text(f'#!/bin/sh\n{body}\n')
        path.chmod(0o755)

    def answers(self, *bodies, marker=b'aiyes-ready\n'):
        for number, body in enumerate(bodies):
            (self.home / f'answer-{number}').write_bytes(marker + body)

    def calls(self):
        path = self.home / 'calls'
        return path.read_text() if path.exists() else ''

    def run_helper(self, *args, port=None):
        env = {'HOME': str(self.home), 'PATH': str(self.bin),
               'AIYES_TEST_PORT': str(port or self.listener.getsockname()[1])}
        python = os.path.realpath('/usr/bin/python3')
        return subprocess.run([python, str(HELPER), *args], env=env, capture_output=True, text=True, timeout=30)

    def test_empty_and_cut_off_answers_are_retried_and_never_saved(self):
        self.answers(b'', JPEG[:-3], JPEG)
        (self.home / 'drop').touch()  # the first connection ends right after the login
        result = self.run_helper('look')
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = Path(result.stdout.strip())
        self.assertEqual(saved.read_bytes(), JPEG)

        self.answers(b'', b'', b'')
        result = self.run_helper('look')
        self.assertEqual((result.returncode, result.stdout), (1, ''))
        self.assertEqual(list(saved.parent.iterdir()), [saved])

    def test_unreachable_camera_gives_no_picture_and_its_own_status(self):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            result = self.run_helper('look', port=probe.getsockname()[1])
        self.assertEqual((result.returncode, result.stdout), (3, ''))

    def test_only_the_pinned_camera_is_accepted_and_the_password_stays_private(self):
        self.answers(JPEG)
        result = self.run_helper('look')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        for option in ('-F /dev/null', 'StrictHostKeyChecking=yes', 'GlobalKnownHostsFile=/dev/null',
                       'HostKeyAlias=aiyes-camera'):
            self.assertIn(option, calls)
        known = (self.home / 'known').read_text()
        self.assertTrue(re.fullmatch(r'aiyes-camera ecdsa-sha2-nistp256 [A-Za-z0-9+/=]{140}\n', known), known)
        self.assertEqual((self.home / 'typed').read_text(), 'test-password\n')
        self.assertNotIn('test-password', calls + result.stdout + result.stderr)

        self.tool('ssh', 'echo "Host key verification failed." >&2; exit 255')
        result = self.run_helper('look')
        self.assertEqual((result.returncode, result.stdout), (2, ''))

    def test_no_picture_when_the_owner_switched_the_camera_off_or_it_needs_no_password(self):
        self.answers(JPEG, marker=b'aiyes-switched-off\n')
        result = self.run_helper('look')
        self.assertEqual((result.returncode, result.stdout), (1, ''))
        self.assertIn('SWITCH_ON=no', self.calls())
        self.answers(JPEG, marker=b'aiyes-switch-unknown\n')
        self.assertEqual(self.run_helper('look').returncode, 1)

        self.answers(JPEG)
        (self.home / 'open').touch()
        result = self.run_helper('look')
        self.assertEqual((result.returncode, result.stdout), (2, ''))
        self.assertFalse((self.home / 'started').exists())

    def test_password_prompt_prints_no_other_file(self):
        secret = self.home / 'other'
        secret.write_text('other-secret\n')
        env = {'HOME': str(self.home), 'PATH': str(self.bin), 'AIYES_ASKPASS': str(secret)}
        result = subprocess.run(['python3', str(HELPER), 'status'], env=env, capture_output=True, text=True, timeout=30)
        self.assertNotIn('other-secret', result.stdout + result.stderr)

    def test_move_refuses_values_the_camera_would_run_in_its_shell(self):
        for bad in (['left;reboot'], ['left', '--time', '1;reboot'], ['left', '--time', 'nan']):
            self.assertNotEqual(self.run_helper('move', *bad).returncode, 0, bad)
        self.assertEqual(self.calls(), '')

    def test_picture_replaces_a_readable_file_with_a_private_one(self):
        target = self.home / 'old.jpg'
        target.write_bytes(b'old')
        target.chmod(0o644)
        self.answers(JPEG)
        self.assertEqual(self.run_helper('look', '--out', str(target)).returncode, 0)
        self.assertEqual((target.read_bytes(), target.stat().st_mode & 0o777), (JPEG, 0o600))

    def test_out_in_or_at_the_picture_folder_is_refused_before_the_camera_is_used(self):
        cache = self.home / '.cache' / 'aiyes'
        for out in (cache, cache / 'keep.jpg'):
            result = self.run_helper('look', '--out', str(out))
            self.assertEqual((result.returncode, result.stdout), (1, ''), out)
        self.assertEqual((cache.exists(), self.calls()), (False, ''))


if __name__ == '__main__':
    unittest.main()
