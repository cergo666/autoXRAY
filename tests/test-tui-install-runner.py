#!/usr/bin/env python3
import os
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_install_runner import STAGES, run_install


class RunnerTest(unittest.TestCase):
    def run_fixture(self, body, progress=None, **kw):
        script = '''import os, sys
fd = int(os.environ['AX_INSTALL_EVENT_FD'])
def emit(s): os.write(fd, (s+'\\n').encode())
print('vless://PRIVATE-STDOUT')
print('PRIVATE-STDERR', file=sys.stderr)
print('AX_INSTALL_RESULT=completed')
print('####99####Установка autoXRAY####Вывод результата####')
''' + body
        return run_install([sys.executable, '-c', script], os.environ,
                           on_progress=progress, **kw)

    def test_isolation(self):
        seen = []
        result = self.run_fixture('''emit('####0####Установка autoXRAY####Проверка окружения####')
emit('####99####Установка autoXRAY####Вывод результата####')
emit('AX_INSTALL_RESULT=completed')
''', lambda n, label: seen.append((n, label)))
        self.assertEqual(result, ('completed', ()))
        self.assertEqual(seen, [(0, STAGES[0]), (99, STAGES[99])])

    def test_stdout_cannot_claim_success(self):
        self.assertEqual(self.run_fixture('pass'), ('failed', ('result_protocol',)))

    def test_reject_unknown_event(self):
        seen = []
        result = self.run_fixture("emit('####99####Установка autoXRAY####SECRET####')\n"
                                  "emit('AX_INSTALL_RESULT=completed')", lambda *a: seen.append(a))
        self.assertEqual(result, ('failed', ('result_protocol',)))
        self.assertEqual(seen, [])

    def test_warning_and_deferred(self):
        self.assertEqual(self.run_fixture("emit('####99####Установка autoXRAY####Вывод результата####')\n"
                                          "emit('AX_INSTALL_RESULT=warnings:warp_connect')", bot_deferred=True),
                         ('warnings', ('warp_connect', 'bot_deferred')))

    def test_nonzero(self):
        self.assertEqual(self.run_fixture("emit('####99####Установка autoXRAY####Вывод результата####')\n"
                                          "emit('AX_INSTALL_RESULT=completed')\nsys.exit(1)"),
                         ('failed', ('installer_exit',)))

    def test_bad_records(self):
        for suffix in ["emit('AX_INSTALL_RESULT=completed')\nemit('AX_INSTALL_RESULT=completed')",
                       "emit('AX_INSTALL_RESULT=warnings:SECRET')",
                       "os.write(fd,b'AX_INSTALL_RESULT=completed')",
                       "os.write(fd,b'x'*65537)"]:
            self.assertEqual(self.run_fixture("emit('####99####Установка autoXRAY####Вывод результата####')\n" + suffix),
                             ('failed', ('result_protocol',)))

    def test_diagnostics_preserve_failure_and_neutralize_markers(self):
        logs = []
        result = self.run_fixture("print('curl: (22) The requested URL returned error: 404', file=sys.stderr)\nsys.exit(22)",
                                  on_log=logs.append)
        self.assertEqual(result, ('failed', ('installer_exit',)))
        self.assertTrue(any('404' in line for line in logs))
        self.assertTrue(any('exit code: 22' in line for line in logs))
        self.assertFalse(any('####' in line for line in logs))
        self.assertFalse(any('PRIVATE-STDOUT' in line for line in logs))
        self.assertEqual(self.run_fixture('pass', on_log=logs.append),
                         ('failed', ('result_protocol',)))

    def test_diagnostics_filter_sensitive_output(self):
        logs = []
        body = r"""print('https://vpn.example.com/private-sub?key=TOPSECRET')
print('123456789:abcdefghijklmnopqrstuvwxyz123')
print('00000000-0000-4000-8000-000000000001')
print('password=TOPSECRET')
print('\x1b[31mERROR: download failed\x1b[0m')
print('-----BEGIN PRIVATE KEY-----')
print('PEM-SECRET')
print('-----END PRIVATE KEY-----')
print('x'*20000)
print('final line', end='')
emit('####99####Установка autoXRAY####Вывод результата####')
emit('AX_INSTALL_RESULT=completed')
"""
        self.assertEqual(self.run_fixture(body, on_log=logs.append), ('completed', ()))
        output = '\n'.join(logs)
        for secret in ('TOPSECRET', 'private-sub', 'abcdefghijklmnopqrstuvwxyz123',
                       '00000000-0000-4000-8000-000000000001', 'PEM-SECRET', '\x1b'):
            self.assertNotIn(secret, output)
        for useful in ('vpn.example.com', 'ERROR: download failed', 'oversized line omitted', 'final line'):
            self.assertIn(useful, output)

    def test_diagnostics_stream_before_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            ack = Path(tmp) / 'ack'
            body = ("import time, pathlib\n"
                    "print('early diagnostic', flush=True)\n"
                    f"ack = pathlib.Path({str(ack)!r})\n"
                    "deadline = time.monotonic() + 5\n"
                    "while not ack.exists() and time.monotonic() < deadline: time.sleep(0.02)\n"
                    "if not ack.exists(): sys.exit(7)\n"
                    "emit('####99####Установка autoXRAY####Вывод результата####')\n"
                    "emit('AX_INSTALL_RESULT=completed')")
            def on_log(line):
                if 'early diagnostic' in line:
                    ack.touch()
            self.assertEqual(self.run_fixture(body, on_log=on_log), ('completed', ()))

    def test_diagnostics_output_cap(self):
        seen = []
        with patch('tui_install_runner.MAX_DIAGNOSTIC_BYTES', 1024):
            self.assertEqual(self.run_fixture("print('z'*100000)\nemit('####99####Установка autoXRAY####Вывод результата####')\nemit('AX_INSTALL_RESULT=completed')", on_log=seen.append), ('completed', ()))
        self.assertEqual(sum('output limit reached' in line for line in seen), 1)

    def test_cancel_before_launch(self):
        with patch('tui_install_runner.subprocess.Popen') as launch:
            self.assertEqual(run_install(['unused'], os.environ,
                                         cancel_requested=lambda: True),
                             ('failed', ('installer_cancelled',)))
            launch.assert_not_called()

    def test_cancel_stops_process_group(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = Path(tmp) / 'survived'
            ready = Path(tmp) / 'ready'
            child = ("import signal,time,pathlib; "
                     "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                     f"pathlib.Path({str(ready)!r}).touch(); "
                     "time.sleep(0.7); "
                     f"pathlib.Path({str(marker)!r}).touch()")
            body = ("import subprocess,time\n"
                    f"subprocess.Popen([sys.executable,'-c',{child!r}])\n"
                    "time.sleep(10)\n")
            started = time.monotonic()
            self.assertEqual(self.run_fixture(body, cancel_requested=lambda: ready.exists() or
                                              time.monotonic()-started>3, cancel_grace=0.1),
                             ('failed', ('installer_cancelled',)))
            self.assertTrue(ready.exists())
            self.assertLess(time.monotonic()-started, 3)
            time.sleep(0.8)
            self.assertFalse(marker.exists())

    def test_callback_failure_cleans_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = Path(tmp) / 'survived'
            def fail(*_):
                raise BrokenPipeError('consumer failed')
            body = ("import time,pathlib\n"
                    "emit('####0####Установка autoXRAY####Проверка окружения####')\n"
                    "time.sleep(0.5)\n"
                    f"pathlib.Path({str(marker)!r}).touch()\n")
            with self.assertRaisesRegex(BrokenPipeError, 'consumer failed'):
                self.run_fixture(body, fail, cancel_grace=0.1)
            time.sleep(0.6)
            self.assertFalse(marker.exists())

    def test_launch_error(self):
        self.assertEqual(run_install(['/no-such-installer-private'], os.environ),
                         ('failed', ('installer_launch',)))

    def test_bash_helpers(self):
        root = Path(__file__).resolve().parents[1]
        text = (root / 'install.sh').read_text()
        for n, label in STAGES.items():
            self.assertIn(f'install_progress {n} "{label}"', text)
        script = """source /dev/stdin <<< "$(sed -n '/^install_event() {$/,/^}$/p; /^install_progress() {$/,/^}$/p; /^install_result() {$/,/^}$/p' "$1")"
INSTALL_WARNINGS=()
echo 'PRIVATE-STDOUT'
install_progress 0 'Проверка окружения'
install_progress 99 'Вывод результата'
install_result
"""
        self.assertEqual(run_install(['bash', '-c', script, 'test', str(root / 'install.sh')], os.environ),
                         ('completed', ()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
