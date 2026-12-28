#!/usr/bin/env python3
"""Context help tests; the widget test is optional without Urwid."""
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_installer import FINGERPRINTS, HELP, update_context_help

try:
    import urwid
except ImportError:
    urwid = None


class HelpTest(unittest.TestCase):
    def test_all_controls_have_help(self):
        keys = {'domain', 'user', 'mode_direct', 'mode_bridge', 'nodes',
                'warp_n', 'warp_y', 'warp_ru', 'scan_1', 'scan_2', 'scan_3',
                'night', 'bot', 'proxy', 'f2b', 'migrate', 'confirmed',
                'next', 'back', 'exit', 'preview', 'install'}
        keys.update('fp_' + fp for fp in FINGERPRINTS)
        for key in keys:
            with self.subTest(key=key):
                self.assertTrue(HELP[key].strip())

    def test_original_warp_explanation(self):
        self.assertIn('autoxray warp add', HELP['warp_y'])
        self.assertIn('autoxray user set имя --ru server', HELP['warp_ru'])
        self.assertIn('напрямую с устройства', HELP['warp_ru'])
        for key, count in [('scan_1', '15'), ('scan_2', '280'), ('scan_3', '3500')]:
            self.assertIn(count, HELP[key])
            self.assertIn('через туннель на российских сайтах', HELP[key])
        self.assertIn('300 мс', HELP['night'])

    def test_original_prompt_details(self):
        for key, fragments in {
            'domain': ('одна A-запись', 'несовпадении DNS'),
            'user': ('24', 'main', 'autoxray user add', '/add имя 50 30'),
            'mode_bridge': ('RU', 'WARP недоступен', 'автобалансир'),
            'nodes': ('autoxray user link имя --plain', 'security=tls', 'REALITY'),
            'warp_n': ('по умолчанию', 'autoxray warp on'),
            'warp_ru': ('autoxray warp ru on', '/ru имя server', 'VLESS'),
            'night': ('15', '300 мс', 'перезапускается', 'autoxray warp nightly'),
            'bot': ('@BotFather', '/newbot', 'autoxray bot setup', '/help'),
            'proxy': ('443', 'autoxray telegram update', 'autoxray telegram remove', '/modules'),
            'f2b': ('24 часа', '30 дней', '/fail2ban', '/unban IP'),
            'migrate': ('UUID', 'пароль Hysteria2', 'ссылка подписки', 'миграция отключена'),
            'install': ('root', '80/TCP', '443/UDP', 'Debian 12/13'),
        }.items():
            for fragment in fragments:
                with self.subTest(key=key, fragment=fragment):
                    self.assertIn(fragment, HELP[key])
        for key, depth in [('scan_1', 'quick'), ('scan_2', 'more'), ('scan_3', 'all')]:
            for fragment in ('yandex.ru, vk.ru, rutube.ru', 'задержка', 'с паузой', '2–3 минуты', 'autoxray warp depth ' + depth):
                self.assertIn(fragment, HELP[key])
        for fp in FINGERPRINTS:
            self.assertIn('autoxray fingerprint ' + fp, HELP['fp_' + fp])
            self.assertIn('маскировки', HELP['fp_' + fp])

    def test_telegram_alternatives_match_dispatch(self):
        source = (Path(__file__).resolve().parents[1] / 'autoxray').read_text()
        for command in ('/ru', '/warp', '/modules', '/fail2ban', '/unban', '/add', '/status'):
            self.assertIn(command + ')', source)
        self.assertIn('/warp) bot_do cmd_warp status;', source)
        self.assertIn('только показывает состояние', HELP['warp_y'])
        self.assertIn('/modules) bot_modules_show', source)
        self.assertIn('cmd_user_set "$name" --ru "${a[1]}"', source)

    def test_focus_not_selected_value(self):
        walker, target = Mock(), Mock()
        for key in ('warp_ru', 'warp_y', 'scan_3', 'back'):
            walker.get_focus.return_value = (SimpleNamespace(help_key=key, state=False), 0)
            update_context_help(walker, target)
            target.set_text.assert_called_with(HELP[key])

    def test_no_secret_values_or_missing_widget(self):
        walker, target = Mock(), Mock()
        for widget in (None, SimpleNamespace(help_key='unknown'),
                       SimpleNamespace(help_key='nodes', edit_text='SECRET-VLESS')):
            walker.get_focus.return_value = (widget, 0)
            update_context_help(walker, target)
            message = target.set_text.call_args.args[0]
            self.assertNotIn('SECRET-VLESS', message)
            self.assertEqual(message, HELP['nodes'] if getattr(widget, 'help_key', '') == 'nodes' else HELP['default'])

    @unittest.skipIf(urwid is None, 'Urwid not installed')
    def test_urwid_navigation_updates_help(self):
        group = []
        first = urwid.AttrMap(urwid.RadioButton(group, 'off', state=True), None, 'focus')
        second = urwid.AttrMap(urwid.RadioButton(group, 'ru', state=False), None, 'focus')
        first.help_key, second.help_key = 'warp_n', 'warp_ru'
        walker = urwid.SimpleFocusListWalker([first, second])
        target = urwid.Text('')
        urwid.connect_signal(walker, 'modified', lambda *_: update_context_help(walker, target))
        update_context_help(walker, target)
        form = urwid.ListBox(walker)
        form.render((76, 8), focus=True)
        self.assertEqual(target.get_text()[0], HELP['warp_n'])
        form.keypress((76, 8), 'down')
        self.assertEqual(target.get_text()[0], HELP['warp_ru'])
        self.assertFalse(second.original_widget.state)
        form.keypress((76, 8), 'up')
        self.assertEqual(target.get_text()[0], HELP['warp_n'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
