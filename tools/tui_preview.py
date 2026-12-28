"""Exercise the complete frontend/runner protocol using a harmless fixture.

No installer execution, root requirement, network, or persistent raw log.
Only fixed codes and stage labels leave the worker. Real execution stays disabled.
"""
import argparse
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from tui_install_config import build_request
from tui_install_runner import SKIPPED, STAGES, run_install

SCENARIOS = ('completed', 'warnings', 'failed')
WORKER = Path(__file__).resolve()


def fixture(scenario, delay):
    fd = int(os.environ['AX_INSTALL_EVENT_FD'])
    def emit(line):
        os.write(fd, (line + '\n').encode())
    # Deliberately noisy: these strings must never reach cli_progress.
    print('PRIVATE-FIXTURE-STDOUT')
    print('PRIVATE-FIXTURE-STDERR', file=sys.stderr)
    print('AX_INSTALL_RESULT=completed')
    for n, label in STAGES.items():
        if ((n == 45 and os.environ['AX_FAIL2BAN'] == 'n') or
                (n == 82 and os.environ['AX_TG'] == 'n') or
                (n == 88 and os.environ['AX_WARP'] == 'n') or
                (n == 95 and os.environ['AX_OXIDNS'] == 'n') or
                (n == 97 and os.environ['AX_NO_BOT'] == '1')):
            label = SKIPPED[n]
        emit(f'####{n}####Установка autoXRAY####{label}####')
        if scenario == 'failed' and n == 50:
            return 1
        time.sleep(delay)
    emit('AX_INSTALL_RESULT=' + ('warnings:warp_connect' if scenario == 'warnings' else 'completed'))
    return 0


def run_preview(config, scenario='completed', *, delay=0.25, on_progress=None,
                cancel_requested=None):
    if scenario not in SCENARIOS:
        raise ValueError('Unknown preview scenario')
    args, overrides, deferred = build_request(config)
    # Fixture does not need actual domain, username or Bridge credentials.
    del args
    env = dict(overrides, AX_USER='fixture', PYTHONIOENCODING='utf-8')
    if config.get('bot_now'):
        env['AX_NO_BOT'] = '0'  # fixture only, no API calls
    return run_install([sys.executable, str(WORKER), 'fixture', scenario, str(delay)],
                       env, on_progress=on_progress, bot_deferred=deferred,
                       cancel_requested=cancel_requested)


def worker(config_file, scenario):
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
            print(f'####{n}####Проверка autoXRAY####{label}####', flush=True)
            print(f'[PREVIEW] {label}', flush=True)
        status, codes = run_preview(config, scenario, on_progress=progress,
                                    cancel_requested=lambda: cancelled)
    except (OSError, ValueError, KeyError, TypeError):
        status, codes = 'failed', ('preview_config',)
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if cancelled:
        status, codes = 'failed', ('installer_cancelled',)
    if status == 'completed':
        print('####100####autoXRAY####Проверка завершена####', flush=True)
        return 0
    if status == 'warnings':
        print('WARNING: [PREVIEW] ' + ', '.join(codes), flush=True)
        print('####100####autoXRAY####Проверка завершена####', flush=True)
        return 2  # Explicit warning exit code for our progress engine.
    print('[PREVIEW] Installation failed: ' + ', '.join(codes), flush=True)
    return 1


def launch_preview(config, logo, *, scenario='completed'):
    build_request(config)
    if scenario not in SCENARIOS:
        raise ValueError('Unknown preview scenario')
    # cli_progress accepts a child argv, not a Python callback. A private,
    # short-lived file transports only synthetic configuration. Real credentials
    # are not needed even in that file.
    with tempfile.TemporaryDirectory(prefix='autoxray-preview-') as tmp:
        path = Path(tmp) / 'config.json'
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            safe_config = dict(config, domain='vpn.example.com', user='fixture',
                               links=['vless://00000000-0000-4000-8000-000000000001@example.com:443'] * len(config['links']))
            if config.get('bot_now'):
                safe_config.update(bot_token='1:' + 'x' * 32, bot_admin='1')
            json.dump(safe_config, stream)
        command = [sys.executable, str(WORKER.with_name('tui_progress.py')),
                   '--warnings-exit-2', '--title', 'autoXRAY',
                   '--subtitle', 'Мастер установки · Проверка', '--logo', str(logo),
                   '--auto-exit', '0', '--', sys.executable, str(WORKER),
                   'worker', str(path), scenario]
        rc = subprocess.call(command)
        if rc == 2:
            print('PREVIEW: завершено с предупреждениями; коды предупреждений доступны в L до выхода.')
        elif rc != 0:
            print('PREVIEW: проверка не завершилась успешно.')
        return rc


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('fixture', 'worker'))
    parser.add_argument('first')
    parser.add_argument('second')
    opts = parser.parse_args()
    if opts.mode == 'fixture':
        raise SystemExit(fixture(opts.first, float(opts.second)))
    raise SystemExit(worker(opts.first, opts.second))
