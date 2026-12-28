"""Explicit local-checkout installation for clean test servers only.

No network fetching of autoXRAY source or sudo escalation. Diagnostic logs
are opt-in and filtered, but may still contain sensitive data.
The ordinary Bash installer retains its original interface and behavior.
"""
import argparse
import json
import os
import re
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from tui_install_config import build_request, bot_credentials
from tui_install_runner import run_install

ROOT = Path(__file__).resolve().parents[1]
WORKER = Path(__file__).resolve()
EXISTING = ('/etc/autoxray/state.json', '/usr/local/etc/xray/config.json',
            '/usr/local/bin/autoxray', '/opt/hiddify-manager',
            '/etc/x-ui', '/etc/telemt', '/etc/tproxy-server',
            '/usr/local/bin/xray', '/etc/nginx/nginx.conf')
SOURCE_FILES = ('install.sh', 'autoxray', 'templates/sub.html',
                'templates/nginx.conf', 'templates/report.html',
                'templates/fail2ban_report.html', 'templates/dashboard.html',
                'templates/gen_page.sh', 'templates/server_rules.py',
                'components/telegram/install.sh', 'components/telegram/update.sh',
                'components/telegram/uninstall.sh', 'components/telegram/artifacts.sh')


# Conservative clean-server policy: any bind on these ports (IPv4 or IPv6)
# is considered a conflict, even if an address-specific bind might coexist.
BASE_PORTS = {'tcp': {80, 443, 3333, 10085, 10443}, 'udp': {443, 10443}}
PROXY_PORTS = {'tcp': {8080, 8081, 9000, 9091}, 'udp': {9000}}
CONFLICT_UNITS = frozenset(('xray.service', 'v2ray.service', 'sing-box.service',
    'nginx.service', 'apache2.service', 'haproxy.service', 'caddy.service',
    'x-ui.service', '3x-ui.service', 'marzban.service', 'telemt.service',
    'tproxy-server.service', 'rpxy-l4.service'))


class PreflightError(ValueError):
    """Fixed, non-secret diagnostic suitable for the TUI."""


def probe(command, name):
    try:
        return subprocess.run(command, check=True, capture_output=True, text=True,
                              encoding='utf-8', errors='strict', timeout=10,
                              env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin',
                                   'LC_ALL': 'C', 'SYSTEMD_COLORS': '0'}).stdout
    except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
        raise PreflightError('Не удалось проверить ' + name + '; установка отменена.') from exc


def occupied_ports(output, *, proxy=False):
    wanted = {proto: ports | (PROXY_PORTS[proto] if proxy else set())
              for proto, ports in BASE_PORTS.items()}
    found = set()
    for line in output.splitlines():
        if not line.strip():
            continue
        columns = line.split()
        if len(columns) < 6 or columns[0] not in wanted:
            raise PreflightError('Не удалось разобрать список сокетов ss; установка отменена.')
        port = columns[4].rsplit(':', 1)[-1]
        if not port.isascii() or not port.isdecimal() or not 0 <= int(port) <= 65535:
            raise PreflightError('Не удалось разобрать адрес сокета ss; установка отменена.')
        if int(port) in wanted[columns[0]]:
            found.add((columns[0], int(port)))
    return sorted(found)


def conflicting_units(output):
    found = set()
    for line in output.splitlines():
        if not line.strip():
            continue
        unit = line.split()[0]
        if unit in CONFLICT_UNITS or (unit.startswith('hiddify') and
                re.fullmatch(r'hiddify[-A-Za-z0-9_.@]*\.service', unit)):
            found.add(unit)
    return sorted(found)


def preflight(*, proxy=False):
    if os.geteuid() != 0:
        raise PreflightError('Для реальной установки нужны права root')
    if any(os.path.lexists(p) for p in EXISTING):
        raise PreflightError('Режим тестовой установки требует чистый сервер: обнаружены файлы существующей установки')
    if not all((ROOT / name).is_file() for name in SOURCE_FILES):
        raise PreflightError('Неполная локальная копия autoXRAY')
    sockets = probe(['/usr/bin/ss', '-H', '-lntu'], 'занятость портов (ss)')
    occupied = occupied_ports(sockets, proxy=proxy)
    installed = probe(['/usr/bin/systemctl', 'list-unit-files', '--type=service',
                       '--no-legend', '--no-pager'], 'установленные службы systemd')
    running = probe(['/usr/bin/systemctl', 'list-units', '--type=service',
                     '--state=active,activating,reloading', '--plain', '--no-legend',
                     '--no-pager'], 'активные службы systemd')
    units = conflicting_units(installed + '\n' + running)
    conflicts = []
    if occupied:
        conflicts.append('заняты порты: ' + ', '.join(f'{port}/{proto.upper()}' for proto, port in occupied))
    if units:
        conflicts.append('найдены службы: ' + ', '.join(units))
    if conflicts:
        raise PreflightError('Установка отменена до изменения системы: ' + '; '.join(conflicts))


def live_request(config):
    args, overrides, deferred = build_request(config)
    preflight(proxy=config['proxy'])
    if config['migrate']:
        raise ValueError('Миграция в режиме тестовой установки отключена')
    # Do not inherit AX_*, AUTOXRAY_*, shell startup hooks, or test overrides.
    env = dict(PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
               HOME='/root', LANG='C.UTF-8', LC_ALL='C.UTF-8',
               DEBIAN_FRONTEND='noninteractive', AUTOXRAY_SRC=str(ROOT))
    env.update(overrides)
    return ['/bin/bash', str(ROOT / 'install.sh'), '--plain', *args], env, deferred


def enroll_bot(credentials, env):
    # The existing CLI reads the token via read -s and calls getMe before
    # activating the bot. Never forward its output into diagnostic logs.
    token, admin = credentials
    clean = {k: env[k] for k in ('PATH', 'HOME', 'LANG', 'LC_ALL')}
    try:
        for argv, data in [
            (['/usr/local/bin/autoxray', 'bot', 'setup', '--admin', admin],
             (token + '\n').encode('ascii')),
            (['/usr/bin/systemctl', 'is-active', '--quiet', 'autoxray-bot'], None),
        ]:
            subprocess.run(argv, input=data, env=clean, check=True, timeout=90,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        state = json.loads(Path('/etc/autoxray/state.json').read_text(encoding='utf-8'))
        return state['bot']['enabled'] is True and int(admin) in state['bot']['admins']
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError):
        return False


def run_live(config, *, on_progress=None, cancel_requested=None, on_log=None):
    argv, env, deferred = live_request(config)
    if on_log is not None:
        env['AX_INSTALL_DIAGNOSTICS'] = '1'
    credentials = bot_credentials(config)
    def report(n, label):
        if on_progress and (not credentials or n < 97):
            on_progress(n, label)
    status, codes = run_install(argv, env, on_progress=report, bot_deferred=deferred,
                                cancel_requested=cancel_requested, cancel_grace=5.0, on_log=on_log)
    if credentials and status in ('completed', 'warnings'):
        if cancel_requested and cancel_requested():
            return 'failed', ('installer_cancelled',)
        if on_progress:
            on_progress(97, 'Настройка Telegram Bot')
        if not enroll_bot(credentials, env):
            status, codes = 'warnings', (*codes, 'bot_setup')
        if on_progress:
            on_progress(99, 'Вывод результата')
    return status, codes


def warning_help(code, *, warp):
    """Explain validated warning codes using fixed text, not installer output."""
    messages = {
        'web_page': 'Сайт-маскировка не сгенерирован; используется заглушка.',
        'warp_depth': 'Не удалось настроить глубину сканирования WARP. Проверьте autoxray warp status.',
        'warp_nightly': 'Не удалось настроить ночную проверку WARP. Проверьте autoxray warp status.',
        'warp_connect': 'WARP не подключён; повторите позже: autoxray warp ' + ('ru on' if warp == 'ru' else 'on'),
        'cron_setup': 'Не удалось настроить задачи cron. Проверьте autoxray doctor.',
        'oxidns_setup': 'Проверьте OxiDNS: autoxray modules status oxidns',
        'bot_setup': 'Бот не настроен; повторите: autoxray bot setup.',
        'bot_deferred': 'Настройка Telegram-бота отложена; выполните autoxray bot setup.',
        'fail2ban_unavailable': 'Fail2ban не активен; существующая настройка сохранена.',
        'status_report': 'Не удалось вывести состояние; выполните autoxray status.',
        'user_link': 'Не удалось вывести ссылки; выполните autoxray user link ИМЯ.',
    }
    return messages.get(code, 'Проверьте autoxray doctor.')


def worker(config_file, *, diagnostic_logs=False):
    cancelled = False
    def cancel(_signum, _frame):
        nonlocal cancelled
        cancelled = True
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    previous = {sig: signal.signal(sig, cancel) for sig in signals}
    try:
        with open(config_file, encoding='utf-8') as stream:
            config = json.load(stream)
        os.unlink(config_file)
        def progress(n, label):
            print(f'####{n}####Установка autoXRAY####{label}####', flush=True)
            print(f'[INSTALL] {label}', flush=True)
        status, codes = run_live(config, on_progress=progress,
                                 cancel_requested=lambda: cancelled,
                                 on_log=(lambda line: print(line, flush=True)) if diagnostic_logs else None)
    except PreflightError as exc:
        print('[INSTALL] ' + str(exc), flush=True)
        status, codes = 'failed', ('installer_preflight',)
    except (OSError, ValueError, KeyError, TypeError):
        status, codes = 'failed', ('installer_preflight',)
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if cancelled:
        status, codes = 'failed', ('installer_cancelled',)
    if status == 'warnings':
        for code in codes:
            print('WARNING: [INSTALL] ' + code + ': ' + warning_help(code, warp=config['warp']), flush=True)
    if status in ('completed', 'warnings'):
        print('####100####autoXRAY####Проверка завершена####', flush=True)
        return 2 if status == 'warnings' else 0
    print('[INSTALL] Installation failed: ' + ', '.join(codes), flush=True)
    return 1


def print_post_install_help():
    """Restore the original installer guidance without printing actual secrets."""
    print("""Проверить состояние: autoxray status
Ссылки пользователя: autoxray user link ИМЯ

Куда вставлять подписку:
  iOS / macOS — Happ, v2rayTun
  Android — Happ, v2rayTun, v2rayNG
  Windows — Happ, v2rayN, winLoadXRAY
  Локальные порты клиента из исходной инструкции: SOCKS5 10808 и 2080, HTTP 10809 (проверьте настройки своего приложения).

Управление через терминал:
  autoxray                                  меню
  autoxray user add ИМЯ --limit 50 --days 30  новый пользователь
  autoxray stats                            трафик
  autoxray doctor                           диагностика
  autoxray bot setup                        настройка Telegram-бота
  autoxray firewall                         файрвол (по желанию)
  autoxray dns url                           личная ссылка установленного DoH
  autoxray modules                          состояние модулей

После настройки бота, в личном чате администратора:
  /help, /status, /users, /link ИМЯ, /add ИМЯ 50 30, /stats, /doctor, /modules

Документация: https://github.com/cergo666/autoXRAY""")


def launch_live(config, logo, *, diagnostic_logs=False):
    live_request(config)
    # The real config contains credentials; keep it private and short-lived.
    with tempfile.TemporaryDirectory(prefix='autoxray-install-') as tmp:
        path = Path(tmp) / 'config.json'
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(config, stream)
        command = [sys.executable, str(WORKER.with_name('tui_progress.py')),
                   '--warnings-exit-2', '--title', 'autoXRAY',
                   '--subtitle', 'Мастер установки · Тестовая VPS', '--logo', str(logo),
                   '--auto-exit', '0', '--', sys.executable, str(WORKER)]
        if diagnostic_logs:
            command.append('--diagnostic-logs')
        command.append(str(path))
        rc = subprocess.call(command)
    if rc in (0, 2):
        print_post_install_help()
        if config['bot'] and not config.get('bot_now'):
            print('Настроить Telegram Bot отдельно: autoxray bot setup')
    else:
        print('Установка не завершена. Отмена не откатывает изменения системы.')
    return rc


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('config_file')
    parser.add_argument('--diagnostic-logs', action='store_true')
    opts = parser.parse_args()
    raise SystemExit(worker(opts.config_file, diagnostic_logs=opts.diagnostic_logs))
