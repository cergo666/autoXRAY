"""Private compatibility overlay for the pinned Hiddify cli_progress 3.0.6.

Only exact known upstream sources (or the previously patched app.py) are
accepted. No package is modified in place; no network or elevated permissions
are needed. The child executes in this same process, preserving signal handling.
Exit 2 means warnings ONLY for our validated worker and explicit opt-in flag.
"""
import hashlib
import importlib.util
from pathlib import Path
import sys
import tempfile

SOURCE_HASHES = {'VERSION': '21d493e8ecb5556975bc8214a308bb26c080daaed989b2564fd9d83d6782a3f6',
 '__init__.py': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
 '__main__.py': '5c4428f5f6448a340d37de70311d7ae8f8788f7ac1adbf16f2155d249111d308',
 'ansi.py': 'b13846256e0a2dde179869e601fe240602663412f72a1ae2eec015e4489f2b44',
 'app.py': 'c44523353e28bf84a8e5a225b2ec96e9d82505d1ac08dcb1d21f3a50eb841441',
 'logo.py': 'e58aa2ed3fa200cfab1e5acf96a24a0bf7b77fd7785a31070261cae5f1a58b9a',
 'plain.py': '398ab0682d4a85db6cc987117a906a19868b11da152f26962d9dab17056e63c0',
 'progress_ui.py': '5059bc4e835dc6d4840b29cce6a33c792f68aab170e86db28274a525259b0ead',
 'runner.py': 'f2debc627f68b70c0d5753804ab2ab13a52064188be3e7022c9550ce2b0effa8',
 'theme.py': '5f08a35f4dc6aab268fc65cc7477a608d82b7e8ce94d5e13874254bfd3b8f8e1',
 'widgets.py': '11efaab107b51a291723d18b2c3009e51da37566106d8c01b05d1d549c279505'}
ORIGINAL_APP_HASH = '4c57f296a62f6399d5b086e0001e1edfb203b2730d00d825c6c67275740eaf94'

EDITS = {
    'widgets.py': [
        ('    done = "done"\n',
         '    done = "done"\n    warnings = "warnings"\n', 1),
        ('if self.phase in (Phase.done, Phase.failed):\n            attr = "logo_ok" if self.phase is Phase.done else "logo_fail"',
         'if self.phase in (Phase.done, Phase.warnings, Phase.failed):\n            attr = {Phase.done: "logo_ok", Phase.warnings: "logo_warn", Phase.failed: "logo_fail"}[self.phase]', 1),
        ('    def tick(self) -> bool:\n',
         '    def finish(self, phase: Phase, percent: float) -> None:\n        """Freeze the display at the confirmed final value, without interpolation."""\n        self.phase = phase\n        self.set(percent)\n        self.shown = self.target\n        self._invalidate()\n\n    def tick(self) -> bool:\n', 1),
        ('{Phase.done: "bar_ok", Phase.failed: "bar_fail"}',
         '{Phase.done: "bar_ok", Phase.warnings: "bar_warn", Phase.failed: "bar_fail"}', 1),
    ],
    'theme.py': [
        ('    ("bar_ok",',
         '    ("bar_warn", "yellow", "default", "", "#fc3", BG),\n    ("bar_ok",', 1),
        ('    ("logo_ok",',
         '    ("logo_warn", "yellow", "default", "", "#fc3", BG),\n    ("logo_ok",', 1),
        ('    ("failure_box",',
         '    ("warning_box", "yellow", "default", "", "#fc3", BG),\n    ("warning_title", "yellow,bold", "default", "bold", "#fc3,bold", BG),\n    ("failure_box",', 1),
    ],
    '__main__.py': [
        ('    parser.add_argument("--plain",',
         '    parser.add_argument("--warnings-exit-2", action="store_true", help="treat exit code 2 as completed with warnings")\n    parser.add_argument("--plain",', 1),
        ('        show_counts=not args.no_counts,',
         '        show_counts=not args.no_counts,\n        warnings_exit_2=args.warnings_exit_2,', 1),
    ],
    'app.py': [
        ('        show_counts: bool = True,',
         '        show_counts: bool = True,\n        warnings_exit_2: bool = False,', 1),
        ('        self.show_counts = show_counts',
         '        self.warnings_exit_2 = warnings_exit_2\n        self.show_counts = show_counts', 1),
        ('        self.steps.finish(failed=code != 0)\n        if code == 0:\n            self.phase = Phase.done\n            self.bar.set(100)\n            self.headline = "Completed"\n            if self.auto_exit > 0 and not self._showing_log and self._dialog is None:\n                self.close_at = self.finished_at + self.auto_exit\n        else:\n            self.phase = Phase.failed\n            self.headline = "Stopped" if code == STOPPED_BY_USER else f"Failed (exit code {code})"\n        self.logo.phase = self.bar.phase = self.phase',
         '        warned = self.warnings_exit_2 and code == 2\n        self.steps.finish(failed=code != 0 and not warned)\n        if code == 0 or warned:\n            self.phase = Phase.warnings if warned else Phase.done\n            self.percent = 100\n            self.headline = "Completed with warnings" if warned else "Completed"\n            if not warned and self.auto_exit > 0 and not self._showing_log and self._dialog is None:\n                self.close_at = self.finished_at + self.auto_exit\n        else:\n            self.phase = Phase.failed\n            self.headline = "Stopped" if code == STOPPED_BY_USER else f"Failed (exit code {code})"\n        self.bar.finish(self.phase, self.percent)\n        self.logo.phase = self.phase\n        self.logo.tick(self.finished_at, self.bar.shown)', 1),
        ('(Phase.done, Phase.failed)',
         '(Phase.done, Phase.warnings, Phase.failed)', 3),
        ('{Phase.done: "ok", Phase.failed: "fail"}',
         '{Phase.done: "ok", Phase.warnings: "warning_title", Phase.failed: "fail"}', 1),
        ('{Phase.done: "✓ ", Phase.failed: "✗ "}',
         '{Phase.done: "✓ ", Phase.warnings: "⚠ ", Phase.failed: "✗ "}', 1),
        ('if self.phase is not Phase.failed:',
         'if self.phase not in (Phase.failed, Phase.warnings):', 1),
        ('        shown = list(self.problems) or [parse(line) for line in self._tail(6)]\n        rows: list[urwid.Widget] = [urwid.Text(("failure_title", " Last problems "))]\n        rows += [urwid.Text([("failure_box", " "), *line.markup], wrap="ellipsis") for line in shown]\n        box = urwid.AttrMap(urwid.Pile(rows), "failure_box")',
         '        warned = self.phase is Phase.warnings\n        shown = ([line for line in self.problems if line.severity is Severity.warning]\n                 if warned else list(self.problems) or [parse(line) for line in self._tail(6)])\n        title_attr, box_attr = ("warning_title", "warning_box") if warned else ("failure_title", "failure_box")\n        rows: list[urwid.Widget] = [urwid.Text((title_attr, " Warnings " if warned else " Last problems "))]\n        rows += [urwid.Text([(box_attr, " "), *line.markup], wrap="ellipsis") for line in shown]\n        if warned and not shown:\n            rows.append(urwid.Text((box_attr, " See log for details")))\n        box = urwid.AttrMap(urwid.Pile(rows), box_attr)', 1),
        ('        if self.phase is Phase.failed:\n            return keys',
         '        if self.phase in (Phase.failed, Phase.warnings):\n            return keys', 1),
        ('        print(f"{red}✗ {self.title or \'Command\'}: {self.headline.lower()} after {took}{reset}")\n        for line in list(self.problems)[-5:]:',
         '        warned = self.phase is Phase.warnings\n        color, icon = ("\\033[33m", "⚠") if warned else (red, "✗")\n        print(f"{color}{icon} {self.title or \'Command\'}: {self.headline.lower()} after {took}{reset}")\n        problems = [line for line in self.problems if not warned or line.severity is Severity.warning]\n        for line in problems[-5:]:', 1),
    ],
}


EDITS['app.py'].extend([
    ('"Completed with warnings"', '"Завершено с предупреждениями"', 1),
    ('"Completed"', '"Успешно завершено"', 1),
    ('Failed (exit code {code})', 'Ошибка (код {code})', 1),
    ('"Stopped" if code', '"Остановлено" if code', 1),
    ('("L", "show log"), ("Q", "quit")', '("L", "Журнал"), ("Q", "Выход")', 1),
    ('("Enter", "close")', '("Enter", "Закрыть")', 2),
    ('("L", "log")', '("L", "Журнал")', 2),
    ('("L", "full log")', '("L", "Весь журнал")', 1),
    ('completed in {took}', 'завершено за {took}', 1),
])
EDITS['widgets.py'].append(('            if step.finished is None and phase in (Phase.running, Phase.stopping):', '            if step.name.startswith("Пропущено — ") and not step.failed:\n                icon, attr, took = (("muted", "–"), "muted", "")\n            elif step.finished is None and phase in (Phase.running, Phase.stopping):', 1))


def prepare_engine(source, target):
    """Copy the exact installed source into a private, fresh package directory."""
    source, target = Path(source), Path(target)
    target.mkdir(mode=0o700)
    for name, expected in SOURCE_HASHES.items():
        data = (source / name).read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        if name == 'app.py' and digest == ORIGINAL_APP_HASH:
            # Linux struct winsize has four unsigned shorts (8 bytes).
            old = b'rows, cols = struct.unpack("hh", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\\0" * 4))'
            new = b'rows, cols, _, _ = struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\\0" * 8))'
            if data.count(old) != 1:
                raise ValueError('Unsupported terminal compatibility source')
            data = data.replace(old, new)
            digest = hashlib.sha256(data).hexdigest()
        if digest != expected:
            raise ValueError('Unsupported cli_progress 3.0.6 source: ' + name)
        if name in EDITS:
            text = data.decode('utf-8')
            for old, new, count in EDITS[name]:
                if text.count(old) != count:
                    raise ValueError('Unexpected progress source: ' + name)
                text = text.replace(old, new)
            compile(text, name, 'exec')
            data = text.encode('utf-8')
        (target / name).write_bytes(data)


def check_dependencies():
    try:
        import urwid
        spec = importlib.util.find_spec('cli_progress')
        if not spec or not spec.origin or not hasattr(urwid, 'MainLoop'):
            raise ImportError
        with tempfile.TemporaryDirectory(prefix='autoxray-check-') as tmp:
            prepare_engine(Path(spec.origin).parent, Path(tmp) / 'cli_progress')
    except (ImportError, OSError, SyntaxError, ValueError) as exc:
        raise ValueError('Проверьте Urwid и cli_progress 3.0.6. Из корня проекта выполните '
                         'bash install.sh --tui-setup, затем bash install.sh --tui') from exc


def main():
    spec = importlib.util.find_spec('cli_progress')
    if spec is None or spec.origin is None:
        print('TUI: install the pinned cli_progress==3.0.6 in the virtual environment', file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix='autoxray-progress-') as tmp:
        try:
            prepare_engine(Path(spec.origin).parent, Path(tmp) / 'cli_progress')
        except (OSError, ValueError, SyntaxError) as exc:
            print('TUI: progress engine compatibility check failed: ' + str(exc), file=sys.stderr)
            return 1
        sys.path.insert(0, tmp)
        try:
            from cli_progress.__main__ import main as progress_main
            progress_main()
        finally:
            sys.path.remove(tmp)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
