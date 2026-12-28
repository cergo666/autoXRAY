#!/bin/bash
# e2e самого install.sh (с заглушками apt/acme/Xray-install): fresh | migrate
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

scenario=${1:-fresh}
export DOMAIN=vpn.test
WEB=/var/www/$DOMAIN
echo "127.0.0.1 $DOMAIN" >> /etc/hosts
export PATH=/opt/autoxray/tests/stubs:$PATH
# Хеш скрипта, который тестовая заглушка XTLS/Xray-install записывает в -o.
AX_XRAY_INSTALLER_SHA256=$(printf '%s\n' 'echo "[stub] xray уже установлен в образе"' | sha256sum | cut -d' ' -f1)
export AX_XRAY_INSTALLER_SHA256

if [ "$scenario" = verify ]; then
    step "install.sh: контрольные суммы релиза"
    export PATH=/opt/autoxray/tests/stubs:$PATH
    rm -rf /tmp/rel/v9.9.9; mkdir -p /tmp/rel/v9.9.9; cp -R /opt/autoxray/autoxray /opt/autoxray/templates /opt/autoxray/components /tmp/rel/v9.9.9/
    (cd /tmp/rel/v9.9.9 && files=$(sed -n '/^RELEASE_FILES=(/,/)/p' autoxray | tr -d '()' | sed 's/^RELEASE_FILES=//' | tr ' ' '\n' | grep -E '^[A-Za-z0-9_./-]+$') && sha256sum $files > FILES.sha256)
    sed -i '/templates\/sub.html/d' /tmp/rel/v9.9.9/FILES.sha256
    AX_INSTALL_PROGRESS=1 AX_TG=n AX_FP=2 AX_USER=anna AX_WARP=n AUTOXRAY_REF=v9.9.9 AUTOXRAY_RAW=file:///tmp/rel AX_SUMS_BASE=file:///tmp/rel \
        bash /opt/autoxray/install.sh vpn.test </dev/null >/tmp/install-missing-sum.log 2>&1 \
        && fail "неполный манифест принят" || { grep -q 'Манифест релиза' /tmp/install-missing-sum.log && pass "неполный манифест отклонён" || fail "неполный манифест: другая ошибка"; }
    if grep -q '^AX_INSTALL_RESULT=' /tmp/install-missing-sum.log; then
        fail "ошибочная установка сообщила об успехе"
    else
        pass "при ошибке итоговая запись отсутствует"
    fi
    (cd /tmp/rel/v9.9.9 && files=$(sed -n '/^RELEASE_FILES=(/,/)/p' autoxray | tr -d '()' | sed 's/^RELEASE_FILES=//' | tr ' ' '\n' | grep -E '^[A-Za-z0-9_./-]+$') && sha256sum $files > FILES.sha256)
    echo '<!-- подмена -->' >> /tmp/rel/v9.9.9/templates/sub.html
    AX_TG=n AX_FP=2 AX_USER=anna AX_WARP=n AUTOXRAY_REF=v9.9.9 AUTOXRAY_RAW=file:///tmp/rel AX_SUMS_BASE=file:///tmp/rel \
        bash /opt/autoxray/install.sh vpn.test </dev/null >/tmp/install-tamper.log 2>&1 && fail "install.sh принял подменённый файл" \
        || { grep -q 'не совпали' /tmp/install-tamper.log && pass "install.sh с подменённым файлом остановился" || { fail "install.sh: другая причина"; tail -n 8 /tmp/install-tamper.log; }; }
    [ ! -e /usr/local/bin/autoxray ] && pass "при несовпадении сумм ничего не установлено" || fail "autoxray установлен несмотря на подмену"
    finish; exit
fi

step "Окружение: сертификат (его «выпустит» заглушка acme.sh), цель"
mkdir -p /var/lib/xray/cert /root/.acme.sh
setup_tls "$DOMAIN"
cp /opt/autoxray/tests/stubs/acme.sh /root/.acme.sh/acme.sh
if [ "$scenario" = fresh ]; then
    step "Незавершённый выпуск acme.sh: запись есть, fullchain отсутствует"
    mkdir -p "/root/.acme.sh/${DOMAIN}_ecc"
    printf "Le_Domain='%s'\nLe_NextRenewTime='2147483647'\n" "$DOMAIN" > "/root/.acme.sh/${DOMAIN}_ecc/$DOMAIN.conf"
    cp /var/lib/xray/cert/privkey.pem "/root/.acme.sh/${DOMAIN}_ecc/$DOMAIN.key"
fi
start_target

mkdir -p /etc/fail2ban
printf '[sshd]\nenabled = true\nbantime = 5h\n' >/etc/fail2ban/jail.local
fail2ban_before=$(sha256sum </etc/fail2ban/jail.local)
export AX_TEST_F2B_STATUS_LOG=/tmp/install-fail2ban-status.log
: >"$AX_TEST_F2B_STATUS_LOG"

run_install() {
    local event_fd=''
    [[ ${4:-0} != 1 ]] || event_fd=3
    AX_INSTALL_PROGRESS=${4:-0} AX_INSTALL_EVENT_FD=$event_fd AX_TG=${5:-n} AX_FP=${1:-2} AX_USER=anna AX_WARP=n AX_MIGRATE=${2:-y} AX_FAIL2BAN=${3:-} AUTOXRAY_SRC=/opt/autoxray \
        bash /opt/autoxray/install.sh "$DOMAIN" </dev/null >/tmp/install.log 2>&1 3>/tmp/install.events
}

if [ "$scenario" = migrate ]; then
    step "Подготовка «старой» установки autoXRAY 2"
    mkdir -p "$WEB" /usr/local/etc/xray
    export xray_uuid_vrv=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee xray_shortIds_vrv=0123456789abcdef path_xhttp=xp1234 socksUser=su1 socksPasw=sp1 path_subpage=OldSubToken1234567890
    envsubst < /opt/autoxray/tests/fixtures/v2-config.json.tpl > /usr/local/etc/xray/config.json
    printf 'server {\n    location = /OldSubToken1234567890.json {\n        try_files $uri =404;\n    }\n}\n' > /etc/nginx/conf.d/default.conf
    echo '[{"outbounds":[{"streamSettings":{"tlsSettings":{"fingerprint":"edge"}}}]}]' > "$WEB/OldSubToken1234567890.json"
fi

step "install.sh $scenario"
run_install 2 y "" 1 && pass "install.sh завершился успешно" || { fail "install.sh упал"; tail -n 25 /tmp/install.log; finish; exit 1; }
tail -n 12 /tmp/install.log | sed 's/\x1b\[[0-9;]*m//g'
grep -qF '\033' /tmp/install.log && fail "в выводе установщика остались «сырые» escape-последовательности" || pass "вывод установщика без «сырых» escape-кодов"

step "Результат установки"
# The container uses stub systemctl but actually starts Xray and Nginx.
[ "$(grep -c '^AX_INSTALL_RESULT=' /tmp/install.events)" = 1 ] && grep -qx 'AX_INSTALL_RESULT=completed' /tmp/install.events \
    && pass "итоговая запись подтверждает успех" || fail "нет единственной успешной итоговой записи"
if grep -Eq '^(####[0-9]+####|AX_INSTALL_RESULT=)' /tmp/install.log || ! grep -qx '####99####Установка autoXRAY####Вывод результата####' /tmp/install.events; then
    fail "события не изолированы от stdout/stderr"
else
    pass "события передаются через отдельный дескриптор"
fi

for skipped in '82:Telegram Proxy' '88:WARP' '97:Telegram Bot'; do
    check "пропущен этап ${skipped#*:}" grep -Fxq "####${skipped%%:*}####Установка autoXRAY####Пропущено — ${skipped#*:}####" /tmp/install.events
done

check "state.json создан" test -s /etc/autoxray/state.json
check "autoxray в PATH" autoxray version
check "xray -test" xray run -test -c /usr/local/etc/xray/config.json
check "nginx -t" nginx -t
check "xray и nginx запущены" bash -c 'pgrep -x xray && pgrep -x nginx'
check "cron: учёт трафика, лимит IP, гео-данные" bash -c 'grep -q collect /etc/cron.d/autoxray && grep -q ipwatch /etc/cron.d/autoxray && grep -q geo-update /etc/cron.d/autoxray'
[ ! -s "$AX_TEST_F2B_STATUS_LOG" ] && pass "установщик пропустил Fail2ban по умолчанию" || fail "установщик обратился к Fail2ban без явного выбора"
[ "$(stat -c %a /var/lib/xray/cert/privkey.pem)" = 640 ] && pass "ключ TLS: права 640" || fail "права ключа: $(stat -c %a /var/lib/xray/cert/privkey.pem)"
TOKEN=$(jq -r '.users[0].token' /etc/autoxray/state.json)
check "подписка отдаётся (три протокола и «Авто»)" bash -c "curl -fsS --max-time 8 https://$DOMAIN/$TOKEN.json | jq -e 'length == 4'"
check "страница пользователя" curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN.html" -o /dev/null

if [ "$scenario" = migrate ]; then
    [ "$TOKEN" = OldSubToken1234567890 ] && pass "ссылка подписки осталась прежней" || fail "токен изменился: $TOKEN"
    [ "$(jq -r '.users[0].uuid' /etc/autoxray/state.json)" = aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee ] && pass "UUID сохранён" || fail "UUID изменился"
    [ "$(jq -r .fingerprint /etc/autoxray/state.json)" = edge ] && pass "fingerprint взят из старой подписки" || fail "fingerprint"
    [ "$(jq -r '.inbounds[] | select(.tag=="Hysteria2") | .settings.clients[0].auth' /usr/local/etc/xray/config.json)" = 0123456789abcdef ] && pass "пароль Hysteria2 сохранён" || fail "пароль Hysteria2"
    check "бэкап старого config.json" test -s /etc/autoxray/config.v2.json.bak
fi

step "Трафик через установленный сервер (RAW Vision)"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN.json" -o "$WEB/sub-copy.json"
jq '.[1] | .outbounds[0].settings.vnext[0].address = "127.0.0.1" | .outbounds[0].streamSettings.tlsSettings.certificates = [{usage: "verify", certificateFile: "/tmp/ca/ca.pem"}]' "$WEB/sub-copy.json" > /tmp/cl.json
client_start /tmp/cl.json && via_proxy ok.txt >/dev/null && pass "трафик идёт" || fail "трафик не идёт"
client_stop

step "Повторный запуск install.sh сохраняет пользователей"
uuid_before=$(jq -r '.users[0].uuid' /etc/autoxray/state.json)
fail2ban_status_before=$(sha256sum <"$AX_TEST_F2B_STATUS_LOG")
run_install 1 y y && pass "повторный install.sh успешен" || { fail "повторный install.sh упал"; tail -n 15 /tmp/install.log; }
grep -qF "Сертификат для $DOMAIN уже существует" /tmp/install.log && pass "действующий сертификат переиспользован" || fail "повторный выпуск сертификата"
if grep -q '^AX_INSTALL_RESULT=' /tmp/install.log; then
    fail "обычный режим вывел итоговую запись TUI"
else
    pass "обычный режим без итоговой записи TUI"
fi
[ "$uuid_before" = "$(jq -r '.users[0].uuid' /etc/autoxray/state.json)" ] && pass "UUID не изменился при повторном запуске" || fail "UUID изменился"
[ "$(sha256sum </etc/fail2ban/jail.local)" = "$fail2ban_before" ] && pass "существующие настройки Fail2ban сохранены" || fail "конфигурация Fail2ban изменилась"
[ "$(sha256sum <"$AX_TEST_F2B_STATUS_LOG")" = "$fail2ban_status_before" ] && pass "повторная установка пропустила Fail2ban" || fail "Fail2ban проверен повторно"

if [[ $scenario == fresh ]]; then
    step "Повторная установка с AX_TG=y сохраняет паузу Telegram Proxy"
    state=/etc/autoxray/state.json
    paused='tg://webproxy?server=vpn.test&secret=fixture'
    jq --arg link "$paused" '.telegram = {enabled:false, link:"", paused_link:$link}' "$state" > /tmp/paused.json || exit 1
    cat /tmp/paused.json > "$state" || exit 1
    run_install 1 y n 1 y && grep -qx 'AX_INSTALL_RESULT=completed' /tmp/install.events &&
        grep -qx '####82####Установка autoXRAY####Пропущено — Telegram Proxy####' /tmp/install.events &&
        jq -e --arg link "$paused" '.telegram == {enabled:false, link:"", paused_link:$link}' "$state" >/dev/null &&
        pass "Переустановка завершена, пауза и ссылка сохранены" || fail "Нарушена переустановка с прокси на паузе"

    check "OxiDNS: внешний YAML 0640 доступен группе после замены и отката" \
        env AX_TEST_OX_GROUP=1 bash /opt/autoxray/tests/test-oxidns-settings.sh

    step "OxiDNS: запрос через Xray и nginx после повторного render"
    # Local HTTP fixture only. No public resolver or release downloads.
    python3 - <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/dns-query?dns=test':
            self.send_error(404)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'doh-ok')
    def do_POST(self):
        if self.path != '/dns-query' or self.rfile.read(int(self.headers.get('Content-Length', 0))) != b'test':
            self.send_error(400)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'doh-post-ok')
HTTPServer(('127.0.0.1', 8053), Handler).serve_forever()
PY
    doh_pid=$!
    jq --arg key "$(openssl rand -hex 24)" '.oxidns={mode:"managed",enabled:true,token:$key}' "$state" > /tmp/with-dns.json || exit 1
    cat /tmp/with-dns.json > "$state" || exit 1
    check "OxiDNS: render" autoxray render
    url=$(autoxray dns url)
    check "OxiDNS: повторный render" autoxray render
    if [[ $url == "https://$DOMAIN/resolve/"* && $url == "$(autoxray dns url)" ]] &&
        [[ $(curl -fsS --retry 4 --retry-all-errors --retry-delay 1 --max-time 5 "$url?dns=test") == doh-ok ]] &&
        [[ $(curl -fsS --max-time 5 -H 'Content-Type: application/dns-message' --data-binary test "$url") == doh-post-ok ]]; then
        pass "OxiDNS: адрес сохранён, GET и POST дошли до локального backend"
    else
        fail "OxiDNS: ошибка маршрута DoH"
    fi
    kill "$doh_pid" 2>/dev/null || true
    wait "$doh_pid" 2>/dev/null || true
fi

finish
