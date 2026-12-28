#!/usr/bin/env python3
"""Live integration contract with a harmless local installer fixture."""
import contextlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import tui_live

REAL_PROBE = tui_live.probe

BASE = dict(domain='vpn.example.com', user='main', mode='direct', links=[],
            fp='firefox', warp='n', scan='1', night=True, proxy=False,
            bot=False, f2b=False, migrate=False)
SECRET = 'vless://00000000-0000-4000-8000-000000000001@example.com:443#private-fixture'


class LiveTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in tui_live.SOURCE_FILES:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        self.existing = self.root / 'installed'
        for mock in (patch.object(tui_live, 'ROOT', self.root),
                     patch.object(tui_live, 'EXISTING', (self.existing,)),
                     patch('tui_live.os.geteuid', return_value=0),
                     patch('tui_live.probe', return_value='')):
            mock.start()
            self.addCleanup(mock.stop)

    def test_bot_stdin(self):
        token = '123:' + 'X' * 30
        cfg = dict(BASE, bot=True, bot_now=True, bot_token=token, bot_admin='1234')
        with patch('tui_live.run_install', return_value=('completed', ())) as install, \
                patch('tui_live.subprocess.run') as cmd, \
                patch.object(Path, 'read_text', return_value='{"bot":{"enabled":true,"admins":[1234]}}'):
            self.assertEqual(tui_live.run_live(cfg), ('completed', ()))
            self.assertNotIn(token, repr(install.call_args))
            call = cmd.call_args_list[0]
            self.assertEqual(call.kwargs['input'], (token + '\n').encode())
            self.assertNotIn(token, repr(call.args))
            self.assertNotIn(token, repr(call.kwargs['env']))
            self.assertEqual(call.kwargs['stderr'], subprocess.DEVNULL)
            self.assertEqual(call.kwargs['stdout'], subprocess.DEVNULL)

    def test_bot_failure_and_cancel(self):
        cfg = dict(BASE, bot=True, bot_now=True, bot_token='123:'+'x'*25, bot_admin='42')
        with patch('tui_live.run_install', return_value=('failed', ('installer_exit',))) as run, \
                patch('tui_live.enroll_bot', return_value=False) as setup:
            self.assertEqual(tui_live.run_live(cfg)[0], 'failed')
            run.return_value = ('completed', ())
            self.assertEqual(tui_live.run_live(cfg, cancel_requested=lambda: True)[0], 'failed')
            setup.assert_not_called()
            self.assertEqual(tui_live.run_live(cfg), ('warnings', ('bot_setup',)))

    def test_require_root(self):
        with patch('tui_live.os.geteuid', return_value=1000), patch('tui_live.run_install') as run:
            with self.assertRaisesRegex(ValueError, 'root'):
                tui_live.run_live(BASE)
            run.assert_not_called()

    def test_existing_or_incomplete_tree(self):
        with patch('tui_live.run_install') as run:
            self.existing.symlink_to(self.root / 'missing')
            with self.assertRaisesRegex(ValueError, 'чистый'):
                tui_live.run_live(BASE)
            self.existing.unlink()
            (self.root / 'install.sh').unlink()
            with self.assertRaisesRegex(ValueError, 'копия'):
                tui_live.run_live(BASE)
            run.assert_not_called()

    def test_conflicting_ports_ipv4_ipv6_and_udp(self):
        sockets = """tcp LISTEN 0 128 0.0.0.0:80 0.0.0.0:*
 tcp LISTEN 0 128 [::]:443 [::]:*
 udp UNCONN 0 0 *:443 *:*
 tcp LISTEN 0 128 127.0.0.1:10085 0.0.0.0:*
 tcp LISTEN 0 128 127.0.0.1:10443 0.0.0.0:*
 tcp LISTEN 0 128 [::]:22 [::]:*
 udp UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:*
"""
        with patch('tui_live.probe', side_effect=[sockets, '', '']), patch('tui_live.run_install') as run:
            with self.assertRaises(tui_live.PreflightError) as error:
                tui_live.run_live(BASE)
            for expected in ('80/TCP', '443/TCP', '443/UDP', '10085/TCP', '10443/TCP'):
                self.assertIn(expected, str(error.exception))
            self.assertNotIn('22/TCP', str(error.exception))
            self.assertNotIn('53/UDP', str(error.exception))
            run.assert_not_called()

    def test_proxy_ports_only_if_selected(self):
        sockets = ('tcp LISTEN 0 128 127.0.0.1:8080 0.0.0.0:*\n'
                   'tcp LISTEN 0 128 127.0.0.1:8081 0.0.0.0:*\n'
                   'tcp LISTEN 0 128 127.0.0.1:9000 0.0.0.0:*\n'
                   'tcp LISTEN 0 128 127.0.0.1:9091 0.0.0.0:*')
        with patch('tui_live.probe', side_effect=[sockets, '', '']):
            tui_live.live_request(BASE)
        with patch('tui_live.probe', side_effect=[sockets, '', '']), patch('tui_live.run_install') as run:
            with self.assertRaises(tui_live.PreflightError) as error:
                tui_live.run_live(dict(BASE, proxy=True))
            for port in (8080, 8081, 9000, 9091):
                self.assertIn(f'{port}/TCP', str(error.exception))
            run.assert_not_called()

    def test_conflicting_services_even_without_listeners(self):
        installed = 'hiddify-core.service disabled enabled\nx-ui.service disabled enabled\nssh.service enabled enabled'
        running = 'hiddify-xray.service loaded active running Xray\ncron.service loaded active running cron'
        with patch('tui_live.probe', side_effect=['', installed, running]), patch('tui_live.run_install') as run:
            with self.assertRaises(tui_live.PreflightError) as error:
                tui_live.run_live(BASE)
            for unit in ('hiddify-core.service', 'hiddify-xray.service', 'x-ui.service'):
                self.assertIn(unit, str(error.exception))
            self.assertNotIn('ssh.service', str(error.exception))
            run.assert_not_called()

    def test_clean_server_allows_ssh_dns_cron(self):
        sockets = 'tcp LISTEN 0 128 *:22 *:*\nudp UNCONN 0 0 127.0.0.53%lo:53 *:*'
        installed = 'ssh.service enabled enabled\ncron.service enabled enabled\nfail2ban.service enabled enabled'
        with patch('tui_live.probe', side_effect=[sockets, installed, '']):
            tui_live.live_request(BASE)

    def test_malformed_socket_output_fails_closed(self):
        for value in ('unexpected output', 'tcp LISTEN 0 0 *:unknown *:*'):
            with self.subTest(value=value), patch('tui_live.probe', return_value=value), patch('tui_live.run_install') as run:
                with self.assertRaises(tui_live.PreflightError):
                    tui_live.run_live(BASE)
                run.assert_not_called()

    def test_probe_errors_fail_closed(self):
        # Unmock the probe locally, preserving the setup fixture for other tests.
        for failure in (FileNotFoundError(), subprocess.TimeoutExpired('ss', 10),
                        subprocess.CalledProcessError(1, 'ss', stderr='PRIVATE')):
            with self.subTest(failure=failure), patch('tui_live.subprocess.run', side_effect=failure):
                with self.assertRaises(tui_live.PreflightError) as error:
                    REAL_PROBE(['/usr/bin/ss'], 'порты')
                self.assertNotIn('PRIVATE', str(error.exception))

    def test_worker_preflight_conflict_reports_safe_reason(self):
        path = self.root / 'request.json'
        path.write_text(json.dumps(BASE))
        output = io.StringIO()
        with patch('tui_live.run_live', side_effect=tui_live.PreflightError('заняты порты: 443/TCP')), contextlib.redirect_stdout(output):
            self.assertEqual(tui_live.worker(path), 1)
        self.assertIn('443/TCP', output.getvalue())
        self.assertIn('installer_preflight', output.getvalue())
        self.assertNotIn('####100####', output.getvalue())
        self.assertFalse(path.exists())

    def test_reject_migration(self):
        with patch('tui_live.run_install') as run:
            with self.assertRaisesRegex(ValueError, 'Миграция'):
                tui_live.run_live(dict(BASE, migrate=True))
            run.assert_not_called()

    def test_request_uses_local_checkout_and_clean_environment(self):
        with patch.dict(os.environ, {'AX_DRY': '1', 'AX_BOT_TOKEN': 'PRIVATE',
                                    'BASH_ENV': '/evil', 'AUTOXRAY_RAW': 'https://invalid'}):
            args, env, deferred = tui_live.live_request(dict(BASE, mode='bridge', links=[SECRET],
                                                warp='y', bot=True, proxy=True, f2b=True))
        self.assertEqual(args, ['/bin/bash', str(self.root / 'install.sh'), '--plain', BASE['domain'], SECRET])
        self.assertEqual(env['AUTOXRAY_SRC'], str(self.root))
        self.assertEqual(env['DEBIAN_FRONTEND'], 'noninteractive')
        self.assertEqual((env['AX_TG'], env['AX_FAIL2BAN'], env['AX_WARP'], env['AX_MIGRATE']), ('y','y','n','n'))
        self.assertEqual(env['AX_BOT_TOKEN'], '')
        self.assertTrue(deferred)
        self.assertTrue({'AX_DRY','AUTOXRAY_RAW','BASH_ENV'}.isdisjoint(env))

    def test_release_files_match_preflight(self):
        repo = Path(__file__).resolve().parents[1]
        source = (repo / 'install.sh').read_text()
        files = source.split('\nRELEASE_FILES=(', 1)[1].split(')', 1)[0].split()
        self.assertCountEqual(tui_live.SOURCE_FILES, ['install.sh', *files])
        for name in tui_live.SOURCE_FILES:
            self.assertTrue((repo / name).is_file(), name)

    def test_bot_menu_keeps_dashboard_and_modules(self):
        source = (Path(__file__).resolve().parents[1] / 'autoxray').read_text()
        menu = json.loads(source.split("\nBOT_MAIN_KB='", 1)[1].split("'", 1)[0])
        callbacks = [b['callback_data'] for row in menu['inline_keyboard'] for b in row]
        for action in ('modules', 'dash', 'rules', 'f2b:p:0'):
            self.assertEqual(callbacks.count(action), 1, action)

    def test_actual_child_process_only_fixture(self):
        (self.root / 'install.sh').write_text('''#!/bin/bash
[ "$1" = --plain ] && [ "$2" = vpn.example.com ] && [ "$AX_TG" = n ] || exit 1
printf 'PRIVATE-OUTPUT\\nAX_INSTALL_RESULT=completed\\n'
printf 'PRIVATE-ERROR\\n' >&2
printf '%s\\n' '####99####Установка autoXRAY####Вывод результата####' 'AX_INSTALL_RESULT=completed' >&"$AX_INSTALL_EVENT_FD"
''')
        seen = []
        self.assertEqual(tui_live.run_live(dict(BASE, bot=True), on_progress=lambda *x: seen.append(x)),
                         ('warnings', ('bot_deferred',)))
        self.assertEqual(seen, [(99, 'Вывод результата')])

    def test_private_transport_cleanup(self):
        paths = []
        def inspect(argv):
            path = Path(argv[-1]); paths.append(path)
            self.assertNotIn(SECRET, ' '.join(argv))
            self.assertNotIn('--log', argv)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
            self.assertEqual(json.loads(path.read_text())['links'], [SECRET])
            return 1
        with patch('tui_live.subprocess.call', side_effect=inspect), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(tui_live.launch_live(dict(BASE, mode='bridge', links=[SECRET]), 'logo.txt'), 1)
        self.assertFalse(paths[0].exists())
        self.assertFalse(paths[0].parent.exists())

    def test_post_install_guidance_only_after_success_or_warning(self):
        for rc in (0, 2, 1):
            with self.subTest(rc=rc):
                output = io.StringIO()
                config = dict(BASE, mode='bridge', links=[SECRET], bot=True)
                with patch('tui_live.subprocess.call', return_value=rc), contextlib.redirect_stdout(output):
                    self.assertEqual(tui_live.launch_live(config, 'logo.txt'), rc)
                message = output.getvalue()
                self.assertNotIn(SECRET, message)
                self.assertNotIn('private-fixture', message)
                if rc in (0, 2):
                    for fragment in ('Happ', 'v2rayTun', 'v2rayNG', 'v2rayN', 'winLoadXRAY',
                                     '10808', '2080', '10809', 'autoxray user link ИМЯ',
                                     'autoxray user add ИМЯ --limit 50 --days 30',
                                     'autoxray stats', 'autoxray doctor', 'autoxray firewall',
                                     'autoxray bot setup', '/link ИМЯ', '/modules',
                                     'https://github.com/cergo666/autoXRAY'):
                        self.assertIn(fragment, message)
                else:
                    self.assertNotIn('Куда вставлять подписку', message)

    def test_warning_help_preserves_original_recovery_commands(self):
        from tui_install_result import WARNING_CODES
        self.assertIn('autoxray warp on', tui_live.warning_help('warp_connect', warp='y'))
        self.assertIn('autoxray warp ru on', tui_live.warning_help('warp_connect', warp='ru'))
        for code in ('bot_setup', 'bot_deferred'):
            self.assertIn('autoxray bot setup', tui_live.warning_help(code, warp='n'))
        for code in WARNING_CODES:
            with self.subTest(code=code):
                self.assertNotEqual(tui_live.warning_help(code, warp='n'), 'Проверьте autoxray doctor.')

    def test_worker_outcomes(self):
        for outcome, rc in ((('completed', ()), 0), (('warnings', ('warp_connect',)), 2),
                            (('failed', ('installer_exit',)), 1)):
            with self.subTest(outcome=outcome):
                path = self.root / 'request.json'
                path.write_text(json.dumps(BASE))
                def inspect(*args, **kwargs):
                    self.assertFalse(path.exists())
                    return outcome
                output = io.StringIO()
                with patch('tui_live.run_live', side_effect=inspect), contextlib.redirect_stdout(output):
                    self.assertEqual(tui_live.worker(path), rc)
                self.assertEqual('####100####' in output.getvalue(), rc in (0, 2))
                self.assertEqual('WARNING:' in output.getvalue(), rc == 2)

    def test_diagnostic_worker_opt_in(self):
        for enabled in (False, True):
            path = self.root / 'request.json'
            path.write_text(json.dumps(BASE))
            def inspect(config, **kw):
                self.assertEqual(kw['on_log'] is not None, enabled)
                if kw['on_log']:
                    kw['on_log']('[diagnostic] fixture error')
                return 'failed', ('installer_exit',)
            output = io.StringIO()
            with patch('tui_live.run_live', side_effect=inspect), contextlib.redirect_stdout(output):
                self.assertEqual(tui_live.worker(path, diagnostic_logs=enabled), 1)
            self.assertEqual('fixture error' in output.getvalue(), enabled)

    def test_private_report_keeps_status_and_hides_output(self):
        source = (Path(__file__).resolve().parents[1] / 'install.sh').read_text()
        helper = source.split('install_private_report() {', 1)[1].split('\n}', 1)[0]
        code = ('install_private_report() {' + helper + '\n}\n'
                + "fixture() { echo PRIVATE-REPORT; echo PRIVATE-ERR >&2; return 7; }\n"
                + 'install_private_report fixture')
        env = dict(os.environ, AX_INSTALL_PROGRESS='1', AX_INSTALL_EVENT_FD='9')
        for enabled in ('0', '1'):
            proc = subprocess.run(['/bin/bash', '-c', code],
                                  env=dict(env, AX_INSTALL_DIAGNOSTICS=enabled), capture_output=True)
            self.assertEqual(proc.returncode, 7)
            self.assertEqual(b'PRIVATE-REPORT' in proc.stdout, enabled == '0')
            self.assertEqual(b'PRIVATE-ERR' in proc.stderr, enabled == '0')

    def test_diagnostics_require_local_mode(self):
        result = subprocess.run([sys.executable, str(tui_live.WORKER.with_name('tui_installer.py')),
                                 '--diagnostic-logs'], capture_output=True)
        self.assertEqual(result.returncode, 2)

    def test_cli_rejects_mixed_modes(self):
        result = subprocess.run([sys.executable, str(tui_live.WORKER.with_name('tui_installer.py')),
                                 '--install-local', '--scenario', 'failed'], capture_output=True)
        self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
    unittest.main(verbosity=2)
