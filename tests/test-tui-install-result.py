#!/usr/bin/env python3
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_install_result import PREFIX, classify_result


class ResultTest(unittest.TestCase):
    def test_completed(self):
        self.assertEqual(classify_result(0, [PREFIX + 'completed']), ('completed', ()))

    def test_warnings(self):
        self.assertEqual(classify_result(0, [PREFIX + 'warnings:warp_connect,bot_setup']),
                         ('warnings', ('warp_connect', 'bot_setup')))

    def test_bot_deferred(self):
        self.assertEqual(classify_result(0, [PREFIX + 'completed'], bot_deferred=True),
                         ('warnings', ('bot_deferred',)))

    def test_nonzero_and_signals_override_success(self):
        for rc in (1, 130, -15):
            self.assertEqual(classify_result(rc, [PREFIX + 'completed']),
                             ('failed', ('installer_exit',)))

    def test_missing_duplicate_malformed(self):
        for records in ([], [PREFIX + 'completed'] * 2, ['####99####'],
                        [PREFIX + 'warnings:'], [PREFIX + 'warnings:warp_connect,warp_connect'],
                        [PREFIX + 'warnings:secret-token'], [PREFIX + 'completed\n']):
            self.assertEqual(classify_result(0, records), ('failed', ('result_protocol',)))


if __name__ == '__main__':
    unittest.main(verbosity=2)
