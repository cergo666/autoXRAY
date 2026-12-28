"""Run a trusted local installer with a private event channel.

Raw output is discarded by default; optional diagnostic output is filtered
separately, never interpreted as trusted events. No shell expansion.
"""
import os
import re
import signal
import subprocess
import tempfile
import time

from tui_install_result import PREFIX, classify_result

STAGES = {
    0: 'Проверка окружения', 5: 'Установка зависимостей',
    20: 'Проверка DNS', 25: 'Настройка параметров',
    30: 'Настройка системы', 35: 'Установка CLI и шаблонов',
    45: 'Подготовка дополнительных компонентов', 50: 'Установка Xray',
    65: 'Настройка Nginx и TLS', 78: 'Настройка состояния',
    82: 'Настройка Telegram Proxy', 88: 'Настройка WARP',
    94: 'Применение конфигурации', 95: 'Настройка OxiDNS', 97: 'Настройка Telegram Bot',
    99: 'Вывод результата',
}
SKIPPED = {45: 'Пропущено — Fail2ban SSH', 82: 'Пропущено — Telegram Proxy',
           88: 'Пропущено — WARP', 95: 'Пропущено — OxiDNS', 97: 'Пропущено — Telegram Bot'}
EVENTS = {f'####{n}####Установка autoXRAY####{label}####'.encode(): (n, label)
          for stages in (STAGES, SKIPPED) for n, label in stages.items()}
MAX_EVENTS = 65536


# Diagnostics are explicitly opt-in: filters reduce accidental disclosure but
# cannot identify every possible secret in output from external programs.
MAX_DIAGNOSTIC_BYTES = 4 * 1024 * 1024
MAX_DIAGNOSTIC_LINE = 16384
ANSI = re.compile(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-_])')
PRIVATE_URI = re.compile(r'(?i)\b(?:vless|vmess|trojan|ss|ssr|hysteria2|hy2|tuic|tg|wireguard)://\S+')
HTTP_URI = re.compile(r'(?i)\bhttps?://\S+')
UUID = re.compile(r'(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b')
BOT_TOKEN = re.compile(r'\b\d{5,}:[A-Za-z0-9_-]{20,}\b')
SECRET_FIELD = re.compile(r'(?i)\b(?:password|passwd|secret|token|private[_ -]?key|authorization|api[_ -]?key)\b[\"\']?\s*[:=]')


def diagnostic_line(raw):
    text = ANSI.sub('', raw.decode('utf-8', errors='replace'))
    text = ''.join(c if c.isprintable() else ' ' for c in text)
    if SECRET_FIELD.search(text) or 'PRIVATE KEY-----' in text:
        return '[diagnostic] [sensitive line omitted]'
    text = PRIVATE_URI.sub('[private link omitted]', text)
    # Keep HTTP origins (useful for download failures), not credentials,
    # subscription paths, query strings or fragments.
    def origin(match):
        from urllib.parse import urlsplit
        try:
            u = urlsplit(match.group())
            host = u.hostname
            return f'{u.scheme}://{host}/[path omitted]' if host else '[URL omitted]'
        except ValueError:
            return '[URL omitted]'
    text = HTTP_URI.sub(origin, text)
    text = BOT_TOKEN.sub('[token omitted]', UUID.sub('[UUID omitted]', text))
    # Hiddify searches for progress markers anywhere in a line.
    return '[diagnostic] ' + text.replace('#', '＃')


class DiagnosticStream:
    """Bounded nonblocking pipe reader, independent of the event descriptor."""
    def __init__(self, stream, emit):
        self.fd = stream.fileno()
        os.set_blocking(self.fd, False)
        self.emit = emit
        self.pending = bytearray()
        self.total = 0
        self.long_line = False
        self.capped = False
        self.pem = False

    def _line(self):
        raw = bytes(self.pending)
        self.pending.clear()
        if self.long_line:
            self.emit('[diagnostic] [oversized line omitted]')
            self.long_line = False
            return
        if b'-----BEGIN ' in raw and b'PRIVATE KEY-----' in raw:
            self.pem = b'-----END ' not in raw
            self.emit('[diagnostic] [private key omitted]')
            return
        if self.pem:
            if b'-----END ' in raw and b'PRIVATE KEY-----' in raw:
                self.pem = False
            return
        if raw:
            self.emit(diagnostic_line(raw))

    def drain(self, *, final=False):
        # Never wait for EOF: a daemon may inherit the pipe after installer exit.
        for _ in range(16 if final else 1):
            try:
                chunk = os.read(self.fd, 65536)
            except BlockingIOError:
                break
            if not chunk:
                break
            if self.capped:
                continue
            self.total += len(chunk)
            if self.total > MAX_DIAGNOSTIC_BYTES:
                self.pending.clear()
                self.capped = True
                self.emit('[diagnostic] [output limit reached; remaining output omitted]')
                continue
            for part in re.split(b'([\r\n])', chunk):
                if part in (b'\r', b'\n'):
                    self._line()
                elif not self.long_line:
                    if len(self.pending) + len(part) > MAX_DIAGNOSTIC_LINE:
                        self.pending.clear()
                        self.long_line = True
                    else:
                        self.pending.extend(part)
        if final and not self.capped and (self.pending or self.long_line):
            self._line()


def _signal_group(process, sig):
    try:
        os.killpg(process.pid, sig)
    except ProcessLookupError:
        return False
    return True


def _stop_group(process, grace):
    """Stop the owned process group, including children that ignore TERM."""
    deadline = time.monotonic() + grace
    if _signal_group(process, signal.SIGTERM):
        while time.monotonic() < deadline:
            process.poll()  # Reap the leader when it exits.
            if not _signal_group(process, 0):
                break
            time.sleep(min(0.05, max(0, deadline - time.monotonic())))
        else:
            _signal_group(process, signal.SIGKILL)
    process.wait()


def run_install(argv, env, *, on_progress=None, bot_deferred=False,
                cancel_requested=None, cancel_grace=1.0, on_log=None):
    """Return (status, fixed codes); invoke callback only for trusted labels.

    Use an anonymous temporary file rather than a pipe so inherited descriptors
    in long-lived descendants cannot prevent completion. pread does not move the
    writer's file offset. Raw stdout/stderr are discarded unless on_log is
    explicitly supplied; then filtered lines are streamed, never saved here.
    Cancellation is cooperative at the caller boundary; the owned process
    group is terminated and reaped. This is not transactional rollback and
    cannot stop daemons which have deliberately left that process group.
    The TUI must explicitly connect its cancellation action to this callback.
    """
    if cancel_requested is not None and cancel_requested():
        return 'failed', ('installer_cancelled',)
    try:
        events = tempfile.TemporaryFile(mode='w+b')
    except OSError:
        return 'failed', ('event_channel',)
    with events:
        fd = events.fileno()
        child_env = dict(env, AX_INSTALL_PROGRESS='1', AX_INSTALL_EVENT_FD=str(fd))
        try:
            process = subprocess.Popen(argv, env=child_env, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE if on_log is not None else subprocess.DEVNULL,
                                       stderr=subprocess.STDOUT if on_log is not None else subprocess.DEVNULL,
                                       pass_fds=(fd,), start_new_session=True)
        except (OSError, ValueError):
            return 'failed', ('installer_launch',)
        try:
            diagnostics = DiagnosticStream(process.stdout, on_log) if on_log is not None else None
            return _read_events(process, fd, on_progress, bot_deferred,
                                cancel_requested, cancel_grace, diagnostics)
        except BaseException:
            # Never leave a running child behind if the consumer fails or
            # receives KeyboardInterrupt.
            _stop_group(process, cancel_grace)
            raise
        finally:
            if process.stdout is not None:
                process.stdout.close()


def _read_events(process, fd, on_progress, bot_deferred, cancel_requested,
                 cancel_grace, diagnostics=None):
    offset, last = 0, -1
    pending = b''
    records = []
    bad = False
    while True:
        if cancel_requested is not None and cancel_requested():
            _stop_group(process, cancel_grace)
            if diagnostics is not None:
                diagnostics.drain(final=True)
            return 'failed', ('installer_cancelled',)
        rc = process.poll()
        updates = []
        if not bad:
            try:
                chunk = os.pread(fd, MAX_EVENTS + 1 - offset, offset)
                offset += len(chunk)
                if offset > MAX_EVENTS:
                    bad = True
                else:
                    pending += chunk
                    lines = pending.split(b'\n')
                    pending = lines.pop()
                    for line in lines:
                        event = EVENTS.get(line)
                        if event is not None and event[0] > last and not records:
                            last = event[0]
                            updates.append(event)
                        elif line.startswith(PREFIX.encode()) and not records:
                            records.append(line.decode('ascii'))
                        else:
                            bad = True
                            break
            except (OSError, UnicodeError):
                bad = True
        if on_progress is not None:
            for n, label in updates:
                if n == 97 and bot_deferred and label == SKIPPED[97]:
                    label = "Telegram Bot — настройка после установки"
                on_progress(n, label)
        if diagnostics is not None:
            diagnostics.drain(final=rc is not None)
        if rc is not None:
            break
        time.sleep(0.05)
    if rc != 0:
        if diagnostics is not None:
            diagnostics.emit(f'[diagnostic] Installer exit code: {rc}')
        return classify_result(rc, ())
    if bad or pending or last != 99:
        return 'failed', ('result_protocol',)
    return classify_result(rc, records, bot_deferred=bot_deferred)
