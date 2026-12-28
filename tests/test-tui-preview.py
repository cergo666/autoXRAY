#!/usr/bin/env python3
from pathlib import Path
import stat
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_installer import summary
from tui_install_runner import SKIPPED, STAGES
from tui_preview import launch_preview, run_preview

BASE = dict(domain='vpn.example.com', user='main', mode='direct', links=[],
            fp='firefox', warp='n', scan='1', night=True, proxy=False,
            bot=False, f2b=False, migrate=True)


class PreviewTest(unittest.TestCase):
    def test_completed_and_skips(self):
        seen = {}
        self.assertEqual(run_preview(BASE, delay=0, on_progress=seen.__setitem__), ('completed', ()))
        self.assertEqual(seen, {**STAGES, **SKIPPED})
        source = (Path(__file__).resolve().parents[1] / 'install.sh').read_text()
        for n, label in SKIPPED.items():
            self.assertIn(f'install_progress {n} "{label}"', source)

    def test_selected(self):
        seen = {}
        cfg = dict(BASE, oxidns=True, proxy=True, warp='y', f2b=True, bot=True)
        self.assertEqual(run_preview(cfg, delay=0, on_progress=seen.__setitem__),
                         ('warnings', ('bot_deferred',)))
        self.assertEqual(seen, {**STAGES, 97: 'Telegram Bot — настройка после установки'})

    def test_summary(self):
        direct = summary(dict(BASE, migrate=False))
        self.assertNotIn('Узлов Bridge', direct)
        self.assertIn('WARP: Выключен', direct)
        self.assertIn('Миграция: Отключена', direct)
        bridge = summary(dict(BASE, mode='bridge', links=['secret'], bot=True))
        self.assertIn('Узлов Bridge: 1', bridge)
        self.assertNotIn('secret', bridge)
        self.assertIn('Недоступен в Bridge', bridge)

    def test_warnings_and_deferred(self):
        self.assertEqual(run_preview(dict(BASE, warp='y', bot=True), 'warnings', delay=0),
                         ('warnings', ('warp_connect', 'bot_deferred')))
        self.assertEqual(run_preview(dict(BASE, bot=True), delay=0), ('warnings', ('bot_deferred',)))

    def test_cancellation(self):
        seen = []
        self.assertEqual(run_preview(BASE, delay=0.25,
                                     on_progress=lambda n, _: seen.append(n),
                                     cancel_requested=lambda: bool(seen)),
                         ('failed', ('installer_cancelled',)))
        self.assertEqual(seen, [0])

    def test_bot_preview(self):
        token = '12345:' + 'z' * 32
        cfg = dict(BASE, bot=True, bot_now=True, bot_token=token, bot_admin='987654321')
        self.assertNotIn(token, summary(cfg))
        self.assertEqual(run_preview(cfg, delay=0), ('completed', ()))
        def inspect(argv):
            data = Path(argv[-2]).read_text()
            for secret in (token, cfg['bot_admin']):
                self.assertNotIn(secret, data + repr(argv))
            return 0
        with patch('tui_preview.subprocess.call', side_effect=inspect):
            self.assertEqual(launch_preview(cfg, 'logo.txt'), 0)
        for override in (dict(bot=False), dict(bot_token=token+'\n'), dict(bot_admin='0'),
                         dict(bot_admin='-5'), dict(bot_admin='12x'), dict(bot_admin=str(2**52))):
            with self.assertRaises(ValueError):
                launch_preview({**cfg, **override}, 'logo.txt')

    def test_failure(self):
        seen = []
        self.assertEqual(run_preview(BASE, 'failed', delay=0, on_progress=lambda n, _: seen.append(n)),
                         ('failed', ('installer_exit',)))
        self.assertEqual(seen[-1], 50)

    def test_private_transport_and_cleanup(self):
        secret = 'vless://00000000-0000-4000-8000-000000000001@example.com:443#private-fixture'
        cfg = dict(BASE, mode='bridge', links=[secret])
        paths = []
        def inspect(argv):
            path = Path(argv[-2]); paths.append(path)
            self.assertNotIn(secret, ' '.join(argv))
            self.assertNotIn('--log', argv)
            self.assertTrue(argv[1].endswith('/tui_progress.py'))
            self.assertIn('--warnings-exit-2', argv)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
            self.assertNotIn(secret, path.read_text())
            self.assertIn("vless://", path.read_text())
            return 1
        with patch('tui_preview.subprocess.call', side_effect=inspect):
            self.assertEqual(launch_preview(cfg, 'logo.txt'), 1)
        self.assertFalse(paths[0].exists())
        self.assertFalse(paths[0].parent.exists())

    def test_reject_before_launch(self):
        with patch('tui_preview.subprocess.call') as call:
            with self.assertRaises(ValueError):
                launch_preview(dict(BASE, domain='bad'), 'logo.txt')
            call.assert_not_called()


if __name__ == '__main__':
    unittest.main(verbosity=2)
