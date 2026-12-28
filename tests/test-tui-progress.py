#!/usr/bin/env python3
"""Optional engine tests: run inside the pinned TUI virtual environment."""
import ast
import importlib.util
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import Mock
from enum import Enum
from types import SimpleNamespace
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from tui_progress import prepare_engine


def source_path():
    override = os.environ.get('AX_TEST_CLI_PROGRESS_SOURCE')
    if override:
        return Path(override)
    spec = importlib.util.find_spec('cli_progress')
    return Path(spec.origin).parent if spec and spec.origin else None


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.source = source_path()
        if self.source is None:
            self.skipTest('cli_progress 3.0.6 not installed')
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / 'cli_progress'
        self.before = (self.source / 'app.py').read_bytes()
        prepare_engine(self.source, self.target)

    def test_bot_fields(self):
        from unittest.mock import patch
        import urwid as u
        import tui_installer as t
        def drive(loop):
            frame=loop.widget.original_widget
            walker=frame.body.original_widget.body
            def find(k):
                return next(x for x in walker if getattr(x,'help_key',None)==k)
            def enter(k):
                find(k).keypress((76,), 'enter')
            def toggle(k):
                w=find(k).original_widget
                w.set_state(not w.state)
                loop.set_alarm_in.call_args.args[1]()
            enter('next');enter('next')
            toggle('bot');toggle('bot_later')
            token=find('bot_token').original_widget
            admin=find('bot_admin').original_widget
            token.set_edit_text('12345:'+'Z'*32)
            admin.set_edit_text('456')
            assert b'ZZZZ' not in b''.join(token.render((76,)).text)
            toggle('bot')
            assert not token.edit_text and not admin.edit_text
            toggle('bot')
            token.set_edit_text('12345:'+'Z'*32)
            admin.set_edit_text('456')
            enter('next')
            assert b'ZZZZ' not in b''.join(frame.render((90,44)).text)
            self.assertIn(b'456', b''.join(frame.render((90,44)).text))
        with patch.object(u.MainLoop, 'run', drive), patch.object(u.MainLoop, 'set_alarm_in'):
            self.assertEqual(t.run('completed'), 0)

    def test_overlay(self):
        self.assertEqual(self.before, (self.source / 'app.py').read_bytes())
        self.assertIn(b'"HHHH", fcntl.ioctl', (self.target / 'app.py').read_bytes())
        self.assertFalse((self.target / 'app.py.bak').exists())
        self.assertFalse((self.target / '__pycache__').exists())
        for path in self.target.glob('*.py'):
            compile(path.read_text(), str(path), 'exec')

    def test_reject_modified(self):
        bad = Path(self.tmp.name) / 'bad'
        shutil.copytree(self.source, bad)
        with (bad / 'theme.py').open('ab') as stream:
            stream.write(b'\n# changed\n')
        with self.assertRaisesRegex(ValueError, 'Unsupported cli_progress'):
            prepare_engine(bad, Path(self.tmp.name) / 'other')

    def test_finish_logic(self):
        # Execute the actual patched method bodies in isolation: no terminal or
        # Urwid dependency needed for testing final progress/exit semantics.
        class Phase(Enum):
            done = 'done'
            warnings = 'warnings'
            failed = 'failed'
        def method(file, cls, name):
            tree = ast.parse((self.target / file).read_text())
            node = next(n for n in tree.body if isinstance(n, ast.ClassDef) and n.name == cls)
            fn = next(n for n in node.body if isinstance(n, ast.FunctionDef) and n.name == name)
            namespace = dict(Phase=Phase, time=time, STOPPED_BY_USER=130)
            exec(compile(ast.Module(body=[fn], type_ignores=[]), file, 'exec'), namespace)
            return namespace[name]
        finish = method('app.py', 'ProgressApp', 'finish')
        snap = method('widgets.py', 'Bar', 'finish')
        set_value = method('widgets.py', 'Bar', 'set')
        for code, enabled, phase, percent in ((0, True, Phase.done, 100),
              (2, True, Phase.warnings, 100), (2, False, Phase.failed, 50),
              (1, True, Phase.failed, 50), (130, True, Phase.failed, 50)):
            with self.subTest(code=code, enabled=enabled):
                bar = SimpleNamespace(shown=38.2, target=50, _invalidate=Mock())
                bar.set = lambda p: set_value(bar, p)
                bar.finish = lambda ph, p: snap(bar, ph, p)
                app = SimpleNamespace(warnings_exit_2=enabled, percent=50, bar=bar,
                    logo=Mock(), steps=Mock(), auto_exit=5, _showing_log=False,
                    _dialog=None, close_at=None, close_dialog=Mock())
                finish(app, code)
                self.assertEqual((app.phase, app.exit_code, app.percent), (phase, code, percent))
                self.assertEqual((bar.phase, bar.shown, bar.target), (phase, percent, percent))
                bar._invalidate.assert_called_once()
                app.steps.finish.assert_called_once_with(failed=phase is Phase.failed)
                self.assertEqual(app.logo.phase, phase)
                self.assertEqual(app.close_at is not None, phase is Phase.done)

    def test_urwid_widgets(self):
        if importlib.util.find_spec('urwid') is None:
            self.skipTest('Urwid not installed; visual widgets not tested')
        # Load the patched package, never the system copy.
        sys.path.insert(0, str(self.target.parent))
        self.addCleanup(sys.path.remove, str(self.target.parent))
        from cli_progress.widgets import Bar, Logo, Phase, Steps
        steps = Steps()
        steps.advance('Пропущено — WARP')
        steps.finish()
        steps.tick(time.monotonic(), Phase.done)
        row = b''.join(steps.render((76,)).text).decode()
        self.assertIn('–', row)
        self.assertNotIn('✓', row)
        from cli_progress.theme import PALETTE
        bar = Bar()
        bar.finish(Phase.warnings, 100)
        canvas = bar.render((76,))
        self.assertIn(b'100%', b''.join(canvas.text))
        self.assertIn('bar_warn', [attr for row in canvas.content() for attr, _, _ in row])
        logo = Logo(['AUTO XRAY'])
        logo.phase = Phase.warnings
        self.assertEqual(logo._markup(0), [('logo_warn', 'AUTO XRAY')])
        names = {entry[0] for entry in PALETTE}
        self.assertTrue({'bar_warn', 'logo_warn', 'warning_title', 'warning_box'} <= names)
        for name in list(sys.modules):
            if name == 'cli_progress' or name.startswith('cli_progress.'):
                del sys.modules[name]


if __name__ == '__main__':
    unittest.main(verbosity=2)
