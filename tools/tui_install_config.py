"""Translate the TUI v4 configuration into the existing installer interface.

Pure function: no subprocesses, filesystem writes, network or secret logging.
Bot enrollment runs separately after the core installer succeeds.
"""
import re
from urllib.parse import urlsplit

FINGERPRINTS = ('chrome', 'firefox', 'safari', 'ios', 'android', 'edge', '360', 'qq')


def bot_credentials(config):
    if not config.get('bot_now', False):
        if config.get('bot_token') or config.get('bot_admin'):
            raise ValueError('Отключите ввод данных бота и очистите поля')
        return None
    if config['bot_now'] is not True or config.get('bot') is not True:
        raise ValueError('Сначала включите Telegram Bot')
    token, admin = config.get('bot_token'), config.get('bot_admin')
    if not isinstance(token, str) or not re.fullmatch(r'[1-9][0-9]{0,15}:[A-Za-z0-9_-]{20,128}', token):
        raise ValueError('Проверьте формат токена от @BotFather')
    if (not isinstance(admin, str) or not re.fullmatch(r'[1-9][0-9]{0,15}', admin)
            or int(admin) >= 2**52):
        raise ValueError('Введите положительный числовой Telegram ID без пробелов')
    return token, admin


def build_request(config):
    """Return (installer arguments, environment overrides, deferred_bot_setup).

    Arguments are individual values, not a shell command. The caller must not
    log them: Bridge URLs contain credentials. Do not execute this request until
    the output protection and installer result handling are in place.
    """
    if type(config.get('oxidns', False)) is not bool:
        raise ValueError('Некорректный переключатель OxiDNS')
    domain = config['domain']
    user = config['user']
    mode = config['mode']
    fp = config['fp']
    warp = config['warp']
    scan = config['scan']
    links = config['links']
    if not isinstance(domain, str) or len(domain) > 253 or '.' not in domain or not all(
        re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', label)
        for label in domain.split('.')
    ):
        raise ValueError('Некорректный домен')
    if not isinstance(user, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,24}', user):
        raise ValueError('Некорректное имя пользователя')
    if mode not in ('direct', 'bridge') or fp not in FINGERPRINTS:
        raise ValueError('Некорректный режим или fingerprint')
    if warp not in ('n', 'y', 'ru') or scan not in ('1', '2', '3'):
        raise ValueError('Некорректные настройки WARP')
    for key in ('night', 'proxy', 'bot', 'f2b', 'migrate'):
        if type(config[key]) is not bool:
            raise ValueError('Некорректный переключатель: ' + key)
    if not isinstance(links, (list, tuple)) or (mode == 'bridge') != bool(links):
        raise ValueError('Несогласованный режим и список Bridge-узлов')
    for link in links:
        if not isinstance(link, str) or not link.startswith('vless://') or any(
            ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in link
        ):
            raise ValueError('Некорректная VLESS-ссылка')
        try:
            parsed = urlsplit(link)
            valid = bool(parsed.hostname and parsed.username and parsed.port)
        except ValueError:
            valid = False
        if not valid:
            raise ValueError('Некорректная VLESS-ссылка')
    yn = lambda flag: 'y' if flag else 'n'
    warp = 'n' if mode == 'bridge' else warp
    env = {
        'AX_INSTALL_PROGRESS': '1',
        'AX_USER': user,
        'AX_FP': fp,
        'AX_TG': yn(config['proxy']),
        'AX_OXIDNS': yn(config.get('oxidns', False)),
        'AX_FAIL2BAN': yn(config['f2b']),
        'AX_MIGRATE': yn(config['migrate']),
        'AX_WARP': warp,
        'AX_WARP_SCAN': scan if warp != 'n' else '1',
        'AX_WARP_NIGHT': yn(config['night'] and warp != 'n'),
        # Never enroll a bot via inherited credentials in this prototype.
        'AX_NO_BOT': '1',
        'AX_BOT_TOKEN': '',
        'AX_BOT_ADMIN': '',
    }
    return [domain, *links], env, bot_credentials(config) is None and config['bot']
