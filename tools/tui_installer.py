#!/usr/bin/env python3
"""Interactive preview or explicit local test installation."""
import argparse
import re
import sys
from tui_preview import launch_preview
from tui_live import launch_live, preflight
from tui_install_config import build_request
from pathlib import Path

FINGERPRINTS = ('chrome','firefox','safari','ios','android','edge','360','qq')

# Keep help independent of entered values: it must never echo credentials.
HELP = {
    'default': 'Перемещайтесь между параметрами стрелками или Tab.',
    'domain': 'Домен или поддомен сервера. В DNS нужна одна A-запись с IPv4 этой VPS. Домен используется для TLS и подписок. При несовпадении DNS с IP LOCAL TEST не продолжит установку; сначала исправьте DNS.',
    'user': 'Имя первого пользователя autoXRAY: 1–24 символа, латиница, цифры, _ или -. По умолчанию main; это не пользователь Linux. Добавить других: autoxray user add имя --limit 50 --days 30; в настроенном боте: /add имя 50 30.',
    'mode_direct': 'Самостоятельный сервер: клиент → VPS → сайт. Часть трафика может выходить через WARP. Состояние: autoxray status или /status в настроенном боте. Режим выбирается при установке.',
    'mode_bridge': 'Мост RU → EU: клиент → RU-сервер → зарубежный VLESS-узел → сайт. Российский трафик по правилам прямого выхода остаётся на RU-сервере. WARP недоступен. При нескольких EU-узлах доступны отдельные профили и автобалансир.',
    'nodes': 'На зарубежном сервере: autoxray user link имя --plain. Скопируйте полные VLESS XHTTP/RAW TLS ссылки по одной на строку. Поддерживаются security=tls и none, но не REALITY. Узлы: autoxray node list/add/del. Ссылки содержат секреты.',
    'warp_n': 'Без WARP (по умолчанию): сервер не использует сеть Cloudflare для выхода трафика. Маршрутизация на клиенте не меняется. Позже: autoxray warp on. Состояние в настроенном боте: /warp.',
    'warp_y': 'Часть трафика сервер выпускает через сеть Cloudflare. Нужные сайты добавляются вручную: autoxray warp add сайт.com. Это касается только трафика, дошедшего до сервера; что отправить на сервер, решает маршрутизация клиента. Включение: autoxray warp on; в боте /warp пока только показывает состояние.',
    'warp_ru': 'WARP через сеть Cloudflare, в том числе для российских сайтов, дошедших до сервера: autoxray warp ru on. Подписки по умолчанию открывают их напрямую с устройства. Чтобы отправить их на сервер: autoxray user set имя --ru server или /ru имя server в боте; обновите подписку. Для обычной VLESS-ссылки всё решают правила клиента или роутера.',
    'scan_1': 'Быстрый поиск (по умолчанию): около 15 адресов WARP, по одному из диапазона, несколько секунд. ' + 'У Cloudflare тысячи адресов; от выбора зависит задержка. Замеры через туннель на российских сайтах (yandex.ru, vk.ru, rutube.ru). Затем серия запросов с паузой к трём лучшим, ещё 2–3 минуты. Изменить: autoxray warp depth quick.',
    'scan_2': 'Подробный поиск: около 280 адресов, по 20 из диапазона, 1–3 минуты. ' + 'У Cloudflare тысячи адресов; от выбора зависит задержка. Замеры через туннель на российских сайтах (yandex.ru, vk.ru, rutube.ru). Затем серия запросов с паузой к трём лучшим, ещё 2–3 минуты. Изменить: autoxray warp depth more.',
    'scan_3': 'Все адреса диапазонов: около 3500, десятки минут. ' + 'У Cloudflare тысячи адресов; от выбора зависит задержка. Замеры через туннель на российских сайтах (yandex.ru, vk.ru, rutube.ru). Затем серия запросов с паузой к трём лучшим, ещё 2–3 минуты. Изменить: autoxray warp depth all.',
    'night': 'По умолчанию включено. Ночью перепроверяются 15 лучших адресов. Если все медленнее 300 мс, пересканируется весь выбранный набор и запоминается лучший адрес. Xray перезапускается только при смене на заметно лучший адрес. Изменить: autoxray warp nightly on или autoxray warp nightly off.',
    'bot': 'Управление сервером через Telegram. Создайте бота у @BotFather (/newbot). Для настройки после установки выполните autoxray bot setup, введите токен, отправьте боту сообщение и подтвердите администратора. /help — команды, /id — ваш ID. Не публикуйте токен.',
    'proxy': 'Web Proxy для Telegram (TeleMT / tproxy-server) на общем порту 443. Ссылка на личной странице пользователя. Не управляющий бот. Обновить: autoxray telegram update; удалить: autoxray telegram remove. Состояние модулей: /modules в боте. В обычном установщике включён по умолчанию, в тестовом TUI — нет.',
    'oxidns': 'OxiDNS Full (x86_64). Личный DoH через HTTPS 443. DNS на 127.0.0.1:5300. Cloudflare и Google. Адрес: /modules в Telegram или autoxray dns url. Системный DNS не меняется.',
    'f2b': 'Защита SSH (по умолчанию выключена): 3 ошибки за 10 минут — бан на 24 часа, повторные до 30 дней. Недавние ошибки могут сразу заблокировать повторный вход. Нужна консоль VPS; снять бан: fail2ban-client set sshd unbanip IP. В боте: /fail2ban и /unban IP с подтверждением.',
    'bot_later': 'Оставьте галочку для настройки позже через autoxray bot setup. Снимите для ввода данных сейчас.',
    'bot_token': 'Токен от @BotFather после /newbot. В Preview используйте вымышленные данные. При установке токен проверяется через getMe.',
    'bot_admin': 'Числовой ID личного аккаунта. Его можно узнать командой /id у уже настроенного бота autoXRAY. Сверьте ID перед выдачей прав.',
    'migrate': 'Перенос autoXRAY 2 в 3 с тем же доменом: UUID, ключи, пароль Hysteria2 и ссылка подписки сохраняются. Обычный установщик предлагает перенос (да по умолчанию). LOCAL TEST требует чистый сервер, миграция отключена.',
    'confirmed': 'Подтверждение реального изменения системы на тестовой VPS. Отмена установки не откатывает уже выполненные изменения.',
    'next': 'Перейти к следующему шагу мастера.',
    'back': 'Вернуться на предыдущий шаг. Введённые параметры сохраняются.',
    'exit': 'Выйти из мастера, не запуская установку.',
    'preview': 'Запустить безопасную демонстрацию. Система не изменяется.',
    'install': 'Настоящая установка из локального дерева autoXRAY. Только чистая тестовая VPS, root, свободные 80/TCP, 443/TCP и 443/UDP. Поддерживаются Debian и Ubuntu; оригинальный установщик рекомендует Debian 12/13. Нужен снапшот.',
}
for fingerprint in FINGERPRINTS:
    HELP['fp_' + fingerprint] = (
        'TLS fingerprint: имитация TLS-рукопожатия клиента ' + fingerprint +
        ' для маскировки трафика. firefox — вариант по умолчанию. '
        'Изменить позже: autoxray fingerprint ' + fingerprint +
        ', затем обновите подписки в клиентах. Не меняет правила маршрутизации.'
    )


def update_context_help(walker, target):
    """Refresh help from the focused widget, not the selected radio value."""
    widget, _ = walker.get_focus()
    target.set_text(HELP.get(getattr(widget, 'help_key', None), HELP['default']))


def validate(domain, user):
    domain = domain.strip()
    if len(domain) > 253 or '.' not in domain or not all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', x) for x in domain.split('.')):
        raise ValueError('Укажите корректный домен, например vpn.example.com')
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,24}', user):
        raise ValueError('Имя пользователя: 1–24 символа A-Z, a-z, 0-9, _ или -')
    return domain

def demo_steps(cfg):
    steps = ['Проверка окружения','Установка зависимостей','Установка Xray','Настройка Nginx и TLS']
    if cfg['mode'] == 'bridge': steps.append('Настройка Bridge')
    if cfg['warp'] != 'n': steps.append('Настройка WARP')
    for key, title in [('proxy','Telegram Proxy'),('bot','Telegram Bot'),('f2b','Fail2ban')]:
        if cfg[key]: steps.append('Установка '+title)
    if cfg.get('oxidns'): steps.append('Установка OxiDNS')
    return steps + ['Проверка служб']

def summary(cfg):
    bridge = cfg['mode'] == 'bridge'
    mode = 'Bridge — сервер-мост' if bridge else 'Direct — самостоятельный сервер'
    warp = {'n': 'Выключен', 'y': 'Включён', 'ru': 'Включён, включая российские сайты'}
    lines = [f"Домен: {cfg['domain']}", f"Пользователь: {cfg['user']}", f"Режим: {mode}"]
    if bridge:
        lines.append(f"Узлов Bridge: {len(cfg['links'])}")
    lines.append("TLS fingerprint: " + cfg['fp'])
    lines.append("WARP: " + ('Недоступен в Bridge' if bridge else warp[cfg['warp']]))
    if cfg.get('bot_now'):
        lines.append("Telegram Bot: настроить, ID администратора " + cfg['bot_admin'])
    else:
        lines.append("Telegram Bot: " + ('Настройка после установки' if cfg['bot'] else 'Пропустить'))
    for key, title in [('proxy', 'Telegram Proxy'), ('f2b', 'Fail2ban SSH')]:
        lines.append(title + (': Установить' if cfg[key] else ': Пропустить'))
    lines.append("OxiDNS: " + ("Установить · DoH через 443" if cfg.get("oxidns") else "Пропустить"))
    lines.append("Миграция: " + ('Симуляция в Preview' if cfg['migrate'] else 'Отключена'))
    return '\n'.join(lines)


def run(scenario, *, live=False, diagnostic_logs=False):
    if live:
        preflight()
    from tui_progress import check_dependencies
    check_dependencies()
    import urwid as u
    root = Path(__file__).resolve().parent
    logo = root / 'tui_logo.txt'
    if not logo.is_file(): raise SystemExit('logo.txt не найден рядом со скриптом')
    logo_lines = logo.read_text(encoding='utf-8').splitlines()
    palette = [('default','light gray','black',None,'#ddd','#000'),('title','light cyan,bold','black',None,'#8bd','#000'),('logo','light green','black',None,'#0d7','#000'),('muted','dark gray','black',None,'#888','#000'),('focus','black','light cyan',None,'#000','#8df'),('error','light red','black',None,'#f66','#000'),('ok','light green','black',None,'#0d7','#000'),('button','light cyan','black',None,'#8df','#000')]
    domain = u.Edit('Домен: ', '' if live else 'vpn.example.com')
    user = u.Edit('Первый пользователь: ', 'main')
    nodes = u.Edit('VLESS-узлы (по одному на строку):\n', multiline=True)
    def radios(options, default):
        group=[]
        return [(value,u.RadioButton(group,label,state=value==default)) for value,label in options]
    def selected(group): return next(v for v,w in group if w.state)
    mode=radios([('direct','Direct — самостоятельный сервер'),('bridge','Bridge — сервер-мост')],'direct')
    fp=radios([(x,x) for x in FINGERPRINTS],'firefox')
    warp=radios([('n','Не использовать'),('y','Включить WARP'),('ru','WARP для российских сайтов')],'n')
    scan=radios([('1','Быстро'),('2','Подробно'),('3','Все адреса')],'1')
    night=u.CheckBox('Ночная проверка WARP',True)
    proxy=u.CheckBox('Telegram Proxy (TeleMT / tproxy-server)',False)
    bot=u.CheckBox('Telegram Bot',False)
    later=u.CheckBox('Настроить после установки',True)
    token=u.Edit('Токен бота: ', mask='*')
    admin=u.Edit('Telegram ID администратора: ')
    oxidns=u.CheckBox('OxiDNS · личный DNS over HTTPS',False)
    f2b=u.CheckBox('Fail2ban SSH',False)
    migrate=u.CheckBox('Смоделировать миграцию (только Preview)', False)
    confirmed=u.CheckBox('Подтверждаю изменение системы на тестовом сервере',False)
    error=u.Text('')
    result={}
    page=0
    titles=['Сервер','Сеть','Модули','Подтверждение']
    def field(w, help_key):
        mapped = u.AttrMap(w,None,'focus')
        mapped.help_key = help_key
        return mapped
    def radio_fields(group, prefix):
        return [field(w, prefix + value) for value,w in group]
    def nav_button(label, callback, help_key):
        button = u.Padding(field(u.Button(label, callback), help_key), align='left', width=len(label)+4)
        button.help_key = help_key
        return button
    def text(s, attr=None): return u.Text((attr,s) if attr else s)
    def config():
        d=validate(domain.edit_text,user.edit_text)
        m=selected(mode)
        links=[x.strip() for x in nodes.edit_text.splitlines() if x.strip()] if m=='bridge' else []
        if m=='bridge' and (not links or any(not x.startswith('vless://') or any(c.isspace() for c in x) for x in links)):
            raise ValueError('Для Bridge нужны VLESS-ссылки без пробелов')
        w=selected(warp) if m=='direct' else 'n'
        cfg = dict(domain=d,user=user.edit_text,mode=m,links=links,fp=selected(fp),warp=w,scan=selected(scan),night=night.state,proxy=proxy.state,bot=bot.state,f2b=f2b.state,oxidns=oxidns.state,migrate=migrate.state)
        if bot.state and not later.state:
            cfg.update(bot_now=True, bot_token=token.edit_text, bot_admin=admin.edit_text)
        return cfg
    def quit_demo(*_): raise u.ExitMainLoop()
    def back(*_):
        nonlocal page
        if page==0: quit_demo()
        confirmed.set_state(False)
        page-=1; show()
    def forward(*_):
        nonlocal page
        try:
            if page in (0,2,3):
                cfg=config()
                build_request(cfg if page else dict(cfg, bot_now=False, bot_token='', bot_admin=''))
        except ValueError as exc:
            error.set_text(('error',str(exc))); return
        if page==3:
            if live and not confirmed.state:
                error.set_text(('error','Подтвердите реальную установку.')); return
            result.update(cfg); raise u.ExitMainLoop()
        page+=1; show()
    def items():
        if page==0:
            rows=[text('Debian 12/13 (рекомендуется) или Ubuntu; root, свободные 80/TCP, 443/TCP и 443/UDP.','muted'),u.Divider(),field(domain,'domain'),field(user,'user'),u.Divider(),text('Режим работы','title')]+radio_fields(mode,'mode_')
            if selected(mode)=='bridge': rows += [field(nodes,'nodes')]
            return rows+([u.Divider(),field(migrate,'migrate')] if not live else [u.Divider(),text('LOCAL TEST: только чистая система, миграция отключена.','muted')])
        if page==1:
            rows=[text('TLS fingerprint','title')]+radio_fields(fp,'fp_')
            if selected(mode)=='direct':
                rows += [u.Divider(),text('Cloudflare WARP','title')]+radio_fields(warp,'warp_')
                if selected(warp)!='n': rows += [text('Глубина сканирования','title')]+radio_fields(scan,'scan_')+[field(night,'night')]
            return rows
        if page==2:
            rows = [text('Необязательные компоненты. Space / Enter — выбрать.','muted'),u.Divider(),field(bot,'bot'),text('   Управление сервером через Telegram','muted')]
            if bot.state:
                rows.append(field(later, 'bot_later'))
                if not later.state:
                    if not live:
                        rows.append(text('Preview без сети. Используйте вымышленные данные.', 'title'))
                    rows.extend([field(token, 'bot_token'), field(admin, 'bot_admin')])
            return rows+[u.Divider(),field(proxy,'proxy'),text('   Отдельный прокси для Telegram','muted'),u.Divider(),field(oxidns,'oxidns'),text('   DoH через HTTPS 443 · Cloudflare + Google','muted'),u.Divider(),field(f2b,'f2b'),text('   Защита SSH; недавние ошибки входа могут вызвать бан','muted'),u.Divider(),text('[ ] AI Guardian — недоступен','muted'),text('[ ] AI Assistant [BETA] — недоступен','muted')]
        cfg=config()
        return [text(summary(cfg)),u.Divider(),text('LOCAL TEST: реальная установка изменит систему. Отмена не откатывает изменения.' if live else 'PREVIEW: реальная установка не выполняется.','error' if live else 'ok')]+([text('Диагностика: вывод может содержать секреты. Не публикуйте лог.','error')] if diagnostic_logs else [])+([field(confirmed,'confirmed')] if live else [])
    walker=u.SimpleFocusListWalker([])
    form=u.ListBox(walker)
    header=u.Pile([])
    help_text = u.Text(HELP['default'])
    help_panel = u.Padding(u.Pile([
        u.Text(('title', 'Описание параметра')),
        help_text,
    ]), align='center', width=76)
    # The walker emits modified on focus changes, including keyboard navigation
    # and mouse clicks; do not require the option to be selected first.
    def refresh_help(*_):
        update_context_help(walker, help_text)
    u.connect_signal(walker, 'modified', refresh_help)
    footer = u.Text([
        ('focus', ' ↑ ↓ '), ('muted', ' / '), ('focus', ' Tab '),
        ('muted', ' навигация   '),
        ('focus', ' Space '), ('muted', ' / '), ('focus', ' Enter '),
        ('muted', ' выбор   '),
        ('focus', ' Esc '), ('muted', ' назад'),
    ], align='center')
    frame=u.Frame(u.Padding(form,align='center',width= min(76, __import__('shutil').get_terminal_size((80,24)).columns)),header=header,footer=u.Pile([u.Divider('─'),help_panel,u.Divider('─'),footer]))
    def show(focus_widget=None):
        error.set_text('')
        # Logo stays in header only when there is enough vertical space.
        import shutil
        cols,rows=shutil.get_terminal_size((80,24))
        frame.body.width = help_panel.width = min(76, cols)
        art=logo_lines if rows>=len(logo_lines)+23 and cols>=max(map(len,logo_lines),default=0) else ['AUTO XRAY']
        header.contents=[(u.Text(('logo',line),align='center',wrap='clip'),header.options()) for line in art]+[(u.Text(('title',f'autoXRAY  ·  Шаг {page+1}/4  ·  {titles[page]}'),align='center'),header.options()),(u.Divider('─'),header.options())]
        walker[:]=items()+[u.Divider(),error,
                           nav_button('Далее' if page<3 else ('Начать установку' if live else 'Запустить проверку'),
                                      forward, 'next' if page<3 else ('install' if live else 'preview')),
                           nav_button('Назад' if page else 'Выход',back,'back' if page else 'exit')]
        for i,w in enumerate(walker):
            if (focus_widget is not None and getattr(w,'original_widget',None) is focus_widget) or (focus_widget is None and w.selectable()):
                walker.set_focus(i); break
        refresh_help()
    def refresh(widget,state):
        if state: loop.set_alarm_in(0, lambda *_: show(widget))
    for _,w in mode+warp: u.connect_signal(w,'change',refresh)
    def bot_changed(widget, state):
        if (widget is bot and not state) or (widget is later and state):
            token.set_edit_text('')
            admin.set_edit_text('')
        loop.set_alarm_in(0, lambda *_: show(widget))
    for widget in (bot, later):
        u.connect_signal(widget, 'change', bot_changed)
    def keys(key):
        if key=='esc': back()
        elif key in ('tab','shift tab'): frame.keypress(loop.screen.get_cols_rows(),'down' if key=='tab' else 'up')
        elif key=='window resize': show()
    loop=u.MainLoop(u.AttrMap(frame,'default'),palette,unhandled_input=keys)
    loop.screen.set_terminal_properties(colors=256)
    show(); loop.run()
    if not result: return 0
    return launch_live(result, logo, diagnostic_logs=diagnostic_logs) if live else launch_preview(result, logo, scenario=scenario)

if __name__=='__main__':
    if '--self-test' in sys.argv:
        assert validate('vpn.example.com','main')=='vpn.example.com'
        for d,u in [('bad domain','main'),('a..b','main'),('a.b','bad user')]:
            try: validate(d,u)
            except ValueError: pass
            else: raise AssertionError((d,u))
        cfg=dict(mode='direct',warp='n',proxy=False,bot=False,f2b=False)
        assert len(demo_steps(cfg))==5
        cfg.update(mode='bridge',warp='y',proxy=True,bot=True,f2b=True)
        assert len(demo_steps(cfg))==10
        print('Validation and demo stage tests passed')
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        modes = parser.add_mutually_exclusive_group()
        modes.add_argument('--scenario', choices=('completed', 'warnings', 'failed'), default='completed')
        modes.add_argument('--install-local', action='store_true', help='real installation on a clean test server')
        parser.add_argument('--diagnostic-logs', action='store_true', help='opt-in filtered terminal output for local tests; may contain secrets')
        opts = parser.parse_args()
        if opts.diagnostic_logs and not opts.install_local:
            parser.error('--diagnostic-logs requires --install-local')
        try:
            raise SystemExit(run(opts.scenario, live=opts.install_local, diagnostic_logs=opts.diagnostic_logs))
        except (ValueError, OSError) as exc:
            print('TUI: ' + str(exc), file=sys.stderr)
            raise SystemExit(1)
