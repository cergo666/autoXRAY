#!/usr/bin/env python3
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_install_config import build_request

BASE = dict(domain='vpn.example.com', user='main', mode='direct', links=[],
            fp='firefox', warp='n', scan='1', night=True, proxy=False,
            bot=False, f2b=False, migrate=True)
LINK = 'vless://00000000-0000-4000-8000-000000000001@example.com:443?security=tls&type=xhttp#test'


class ConfigTest(unittest.TestCase):
    def request(self, **overrides):
        return build_request({**BASE, **overrides})

    def test_direct_defaults(self):
        args, env, deferred = self.request()
        self.assertEqual(args, ['vpn.example.com'])
        self.assertEqual(env, {'AX_INSTALL_PROGRESS': '1', 'AX_USER': 'main',
            'AX_FP': 'firefox', 'AX_TG': 'n', 'AX_OXIDNS': 'n', 'AX_FAIL2BAN': 'n',
            'AX_MIGRATE': 'y', 'AX_WARP': 'n', 'AX_WARP_SCAN': '1',
            'AX_WARP_NIGHT': 'n', 'AX_NO_BOT': '1', 'AX_BOT_TOKEN': '',
            'AX_BOT_ADMIN': ''})
        self.assertFalse(deferred)

    def test_oxidns(self):
        self.assertEqual(self.request(oxidns=True)[1]['AX_OXIDNS'], 'y')
        with self.assertRaises(ValueError):
            self.request(oxidns='y')

    def test_modules_independent(self):
        for proxy in (False, True):
            for f2b in (False, True):
                for bot in (False, True):
                    _, env, deferred = self.request(proxy=proxy, f2b=f2b, bot=bot)
                    self.assertEqual(env['AX_TG'], 'y' if proxy else 'n')
                    self.assertEqual(env['AX_FAIL2BAN'], 'y' if f2b else 'n')
                    self.assertEqual(deferred, bot)
                    self.assertEqual(env['AX_BOT_TOKEN'], '')
                    self.assertEqual(env['AX_NO_BOT'], '1')

    def test_warp(self):
        for mode in ('y', 'ru'):
            _, env, _ = self.request(warp=mode, scan='3', night=False)
            self.assertEqual(env['AX_WARP'], mode)
            self.assertEqual(env['AX_WARP_SCAN'], '3')
            self.assertEqual(env['AX_WARP_NIGHT'], 'n')
        _, env, _ = self.request(warp='y', scan='2', night=True)
        self.assertEqual(env['AX_WARP_NIGHT'], 'y')

    def test_bridge_arguments_and_hidden_warp(self):
        second = LINK + '2'
        args, env, _ = self.request(mode='bridge', links=[LINK, second], warp='ru')
        self.assertEqual(args, ['vpn.example.com', LINK, second])
        self.assertEqual(env['AX_WARP'], 'n')
        self.assertEqual(env['AX_WARP_NIGHT'], 'n')

    def test_migration_fingerprint_user(self):
        _, env, _ = self.request(migrate=False, fp='chrome', user='alice-1')
        self.assertEqual((env['AX_MIGRATE'], env['AX_FP'], env['AX_USER']), ('n', 'chrome', 'alice-1'))

    def test_reject_invalid(self):
        for invalid in ({'domain': 'x..com'}, {'user': 'bad user'}, {'mode': 'wrong'},
                        {'mode': 'bridge'}, {'links': [LINK]}, {'fp': 'bad'},
                        {'warp': 'bad'}, {'scan': '4'}, {'proxy': 'n'},
                        {'mode': 'bridge', 'links': ['vless://invalid']},
                        {'mode': 'bridge', 'links': [LINK + '\nsecret']}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.request(**invalid)


if __name__ == '__main__':
    unittest.main(verbosity=2)
