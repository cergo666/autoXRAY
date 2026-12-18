#!/bin/bash
# e2e режима «direct»: настоящие Xray и nginx в контейнере, клиент Xray ходит через сервер.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

export DOMAIN=vpn.test
WEB=/var/www/$DOMAIN
echo "127.0.0.1 $DOMAIN" >> /etc/hosts

step "Подготовка: TLS, CLI, цель за пределами сервера"
setup_tls "$DOMAIN"
install_cli
XRAY_VERSION_UNDER_TEST=$(xray version | awk 'NR == 1 {print "v" $2}')
[[ $XRAY_VERSION_UNDER_TEST =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
start_target
check "цель отвечает напрямую" curl -fsS --noproxy "*" --max-time 5 http://93.184.216.34:8080/ok.txt

step "Установка: init + сайт-маскировка + render (Xray -test и nginx -t настоящие)"
mkdir -p "$WEB"
AX_AUTH=/auth/session
bash /opt/autoxray/templates/gen_page.sh "$WEB" "$AX_AUTH" >/dev/null
check "gen_page создал index.html" test -s "$WEB/index.html"
autoxray init --domain "$DOMAIN" --fp chrome --xhttp-path xh7k2m --auth-path "$AX_AUTH" --web "$WEB" --user alice --xray-version "$XRAY_VERSION_UNDER_TEST" \
    || fail "init"
autoxray user add bob --limit 0.000001 || fail "user add bob"
check "render без ошибок" autoxray render
check "xray -test принимает конфиг" xray run -test -c /usr/local/etc/xray/config.json
check "nginx -t принимает конфиг" nginx -t
check "xray запущен" pgrep -x xray
check "nginx запущен" pgrep -x nginx
ss -ltn | grep -q ':443 ' && pass "443/tcp слушается" || fail "443/tcp не слушается"
ss -lun | grep -q ':443 ' && pass "443/udp (Hysteria2) слушается" || fail "443/udp не слушается"

step "Сайт-маскировка и подписка через 443 (xray fallback -> nginx)"
TOKEN_A=$(jq -r '.users[] | select(.name=="alice").token' /etc/autoxray/state.json)
TOKEN_B=$(jq -r '.users[] | select(.name=="bob").token' /etc/autoxray/state.json)
check "главная страница сайта-маскировки" curl -fsS --max-time 8 "https://$DOMAIN/" -o /dev/null
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' -X POST "https://$DOMAIN$AX_AUTH"); [ "$code" = 401 ] && pass "форма входа отвечает 401" || fail "форма входа: $code"
curl -sS --max-time 8 -D /tmp/h.txt -o /tmp/sub.json "https://$DOMAIN/$TOKEN_A.json"
check "подписка alice — валидный JSON: 3 протокола и «Авто»" jq -e 'length == 4 and (.[3].remarks | test("Авто"))' /tmp/sub.json
grep -qi '^subscription-userinfo: upload=0; download=0' /tmp/h.txt && pass "заголовок subscription-userinfo" || { fail "нет subscription-userinfo"; cat /tmp/h.txt; }
check "страница alice (html)" curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.html" -o /dev/null
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/ZZZZZZZZZZZZZZZZZZZZZZZZ.json"); [ "$code" = 404 ] && pass "чужой токен -> 404" || fail "чужой токен: $code"

for spec in "0 XHTTP stream-up" "1 RAW Vision" "2 Hysteria2"; do
    idx=${spec%% *}; name=${spec#* }
    step "Трафик через сервер: $name (alice)"
    client_cfg "$TOKEN_A" "$idx" 127.0.0.1 > /tmp/client-$idx.json
    if client_start /tmp/client-$idx.json; then
        out=$(via_proxy ok.txt 2>/tmp/via.err)
        [ "$out" = "TARGET-OK" ] && pass "$name: запрос дошёл до цели" || { fail "$name: ответ '$out'"; tail -n 8 /tmp/client.out; tail -n 8 /var/log/xray/server.out; }
    else
        fail "$name: клиент не стартовал"
    fi
done
client_stop

step "Учёт трафика: collect читает статистику настоящего Xray"
autoxray collect
up=$(jq '.alice.up // 0' /etc/autoxray/traffic.json); down=$(jq '.alice.down // 0' /etc/autoxray/traffic.json)
[ "$((up + down))" -gt 0 ] && pass "alice: ↑$up ↓$down байт учтено" || { fail "трафик alice не учтён"; cat /etc/autoxray/traffic.json; }
autoxray stats
grep -q "\"/$TOKEN_A.json\" \"upload=0; download=0" /etc/nginx/autoxray-userinfo.map && pass "только трафик изменился: nginx не перечитывается чаще раза в час" || fail "map переписан из-за счётчиков"
AX_USERINFO_EVERY=0 autoxray collect >/dev/null
grep -q "\"/$TOKEN_A.json\" \"upload=0; download=0" /etc/nginx/autoxray-userinfo.map && fail "map не обновился по истечении интервала" || pass "по истечении интервала трафик в заголовке обновляется"

step "Лимит: bob с лимитом ~1 КБ"
client_cfg "$TOKEN_B" 1 127.0.0.1 > /tmp/client-b.json
client_start /tmp/client-b.json && via_proxy ok.txt >/dev/null && pass "bob: первый запрос проходит" || fail "bob: первый запрос"
curl -fsS --max-time 8 --socks5-hostname 127.0.0.1:10808 http://93.184.216.34:8080/ok.txt -o /dev/null
head -c 20000 /dev/urandom > /srv/target/big.bin; via_proxy big.bin >/dev/null
autoxray collect
[ "$(ustatus bob)" = limit ] && pass "bob переведён в limit" || { fail "bob не в limit: $(ustatus bob)"; autoxray user list; }
[ "$(jq '[.inbounds[0].settings.clients[].email] | index("bob")' /usr/local/etc/xray/config.json)" = null ] && pass "bob удалён из конфига Xray" || fail "bob остался в конфиге"
client_stop; client_start /tmp/client-b.json
via_proxy ok.txt >/dev/null 2>&1 && fail "bob всё ещё проходит после лимита" || pass "bob после лимита не проходит"
client_stop
client_start /tmp/client-0.json; via_proxy ok.txt >/dev/null 2>&1 && pass "alice продолжает работать" || fail "alice сломалась после рестарта"
client_stop

step "Управление: reset, rotate, del"
autoxray user set bob --limit 0 --reset-traffic && [ "$(ustatus bob)" = active ] && pass "bob снова active" || fail "bob не восстановился"
old_uuid=$(jq -r '.users[] | select(.name=="alice").uuid' /etc/autoxray/state.json)
autoxray user rotate alice >/dev/null
new_uuid=$(jq -r '.users[] | select(.name=="alice").uuid' /etc/autoxray/state.json)
[ "$old_uuid" != "$new_uuid" ] && pass "rotate сменил UUID" || fail "rotate не сменил UUID"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/$TOKEN_A.json"); [ "$code" = 404 ] && pass "старая ссылка alice мертва" || fail "старая ссылка жива: $code"
autoxray user del bob >/dev/null && pass "bob удалён" || fail "del bob"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/$TOKEN_B.json"); [ "$code" = 404 ] && pass "ссылка bob мертва" || fail "ссылка bob жива: $code"

step "Сроки: --days 0 и истечение срока закрывает доступ без ручных команд"
autoxray user add zed --days 0 >/dev/null && [ "$(ustatus zed)" = active ] && [ "$(jq '.users[] | select(.name=="zed") | .expire' /etc/autoxray/state.json)" = 0 ] \
  && pass "user add --days 0: бессрочный, а не истёкший" || fail "user add --days 0: $(ustatus zed)"
autoxray user add exp1 --days 1 >/dev/null
jq '(.users[] | select(.name == "exp1") | .expire) = (now | floor) - 5' /etc/autoxray/state.json > /tmp/st.json && cp /tmp/st.json /etc/autoxray/state.json && chmod 600 /etc/autoxray/state.json
autoxray collect >/dev/null 2>&1
[ "$(jq '[.inbounds[0].settings.clients[].email] | index("exp1")' /usr/local/etc/xray/config.json)" = null ] && pass "collect убирает из Xray пользователя с истёкшим сроком" || fail "истёкший exp1 остался в конфиге Xray"
xpid=$(cat /run/xray-server.pid); autoxray collect >/dev/null 2>&1
[ "$xpid" = "$(cat /run/xray-server.pid)" ] && pass "collect без изменений не перезапускает Xray" || fail "collect перезапустил Xray без причины"
autoxray user del zed >/dev/null; autoxray user del exp1 >/dev/null
check "без активных пользователей конфиг не меняется от render к render (постоянные заглушки)" bash -c '
  d=/tmp/axdummy; rm -rf $d; mkdir -p $d
  export AX_ETC=$d/etc AX_DRY=1 AX_XRAY_CFG=$d/x.json AX_NGINX_MAP=$d/map AX_NGINX_CONF=$d/n.conf AX_WEB=$d/web AX_REPORT_WEB=$d/rep
  autoxray init --domain d.test --user u1 >/dev/null && autoxray user set u1 --disable >/dev/null 2>&1
  a=$(md5sum < $d/x.json); autoxray render >/dev/null 2>&1; [ "$a" = "$(md5sum < $d/x.json)" ] && jq -e ".inbounds[0].settings.clients | length == 1" $d/x.json'

step "Режим российских сайтов у каждого пользователя"
autoxray user add carl --ru server >/dev/null && pass "carl создан с --ru server" || fail "user add carl"
TOKEN_C=$(jq -r '.users[] | select(.name=="carl").token' /etc/autoxray/state.json)
TOKEN_A=$(jq -r '.users[] | select(.name=="alice").token' /etc/autoxray/state.json)
has_ru_direct() { jq -e '.[0].routing.rules | map(.ip // [] | index("geoip:ru")) | any(. != null)' "$WEB/$1.json" >/dev/null; }
has_ru_direct "$TOKEN_A" && pass "alice (ru direct): российские сайты в подписке идут напрямую" || fail "alice: нет direct для RU"
has_ru_direct "$TOKEN_C" && fail "carl (ru server): в подписке остался direct для RU" || pass "carl (ru server): российские сайты уходят на сервер"
autoxray user set carl --ru direct >/dev/null; has_ru_direct "$TOKEN_C" && pass "carl переключён в direct" || fail "carl не переключился"
autoxray user list --plain | awk -F'\t' '$1=="carl" && $7=="direct"' | grep -q . && pass "plain-вывод содержит режим RU" || fail "plain без режима RU"
autoxray user link alice --plain | head -n1 | grep -q 'для моста' && fail "в названии XHTTP осталась приписка «для моста»" || pass "название XHTTP без приписки «для моста»"
autoxray user del carl >/dev/null

step "Лимит IP: второй адрес блокируется, первый продолжает работать"
check "ipwatch_parse: tcp:, IPv6, пропуск блокировок и строк без email" bash -c '
  source <(sed -n "/^ipwatch_parse()/,/^}/p" /opt/autoxray/autoxray)
  out=$(printf "%s\n" \
    "x from 1.2.3.4:5 accepted tcp:a:1 [i >> d] email: u1" \
    "x from tcp:5.6.7.8:9 accepted tcp:a:1 [i >> d] email: u1" \
    "x from [2001:db8::1]:77 accepted tcp:a:1 [i >> d] email: u2" \
    "x from 9.9.9.9:1 accepted tcp:a:1 [i -> block] email: u1" \
    "x from 7.7.7.7:1 accepted tcp:a:1 [socks >> d]" | ipwatch_parse | tr "\n" ";")
  [ "$out" = "u1 1.2.3.4;u1 5.6.7.8;u2 2001:db8::1;" ]'
autoxray user add dan --ips 1 >/dev/null || fail "user add dan"
TOKEN_D=$(jq -r '.users[] | select(.name=="dan").token' /etc/autoxray/state.json)
[ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = warning ] && pass "лог доступа включился вместе с лимитом IP" || fail "лог доступа не включён"
client_cfg "$TOKEN_D" 1 127.0.0.1 > /tmp/d1.json
jq '.outbounds[0].sendThrough = "127.0.0.2"' /tmp/d1.json > /tmp/d2.json
: > /var/log/xray/access.log
client_start /tmp/d1.json && via_proxy ok.txt >/dev/null && pass "dan: первый IP (127.0.0.1) работает" || fail "dan: первый IP"
client_start /tmp/d2.json && via_proxy ok.txt >/dev/null && pass "dan: второй IP (127.0.0.2) до проверки проходит" || fail "dan: второй IP до проверки"
autoxray ipwatch | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'лишний IP 127.0.0.2' && pass "ipwatch заблокировал лишний IP" || fail "ipwatch не заблокировал"
jq -e '.routing.rules[] | select(.user == ["dan"] and .source == ["127.0.0.2"] and .outboundTag == "block")' /usr/local/etc/xray/config.json >/dev/null && pass "правило user+source в конфиге Xray" || fail "нет правила блокировки"
check "xray -test с правилом блокировки" xray run -test -c /usr/local/etc/xray/config.json
client_start /tmp/d2.json; curl -fsS --max-time 8 --socks5-hostname 127.0.0.1:10808 http://93.184.216.34:8080/ok.txt >/dev/null 2>&1 && fail "заблокированный IP всё ещё проходит" || pass "заблокированный IP не проходит"
client_start /tmp/d1.json && via_proxy ok.txt >/dev/null && pass "dan: первый IP продолжает работать" || fail "dan: первый IP сломался"
autoxray ips dan | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'заблокирован' && pass "autoxray ips показывает блокировку" || fail "ips без блокировки"
autoxray unban dan >/dev/null && client_start /tmp/d2.json && via_proxy ok.txt >/dev/null && pass "после unban второй IP снова проходит" || fail "unban"
check "ip_in и valid_trust: адрес, сеть IPv4, IPv6, мусор" bash -c '
  source <(sed -n "/^ip2int()/,/^}/p; /^valid_trust()/,/^}/p; /^ip_in()/,/^}/p" /opt/autoxray/autoxray)
  ip_in 10.1.2.3 "1.1.1.1 10.1.2.0/24" && ! ip_in 10.1.3.3 "1.1.1.1 10.1.2.0/24" && ip_in 1.1.1.1 "1.1.1.1" && ip_in 2001:db8::1 "2001:db8::1" \
  && valid_trust 1.2.3.4 && valid_trust 10.0.0.0/8 && valid_trust 2001:db8::1 && ! valid_trust 1.2.3.999 && ! valid_trust abc && ! valid_trust 1.2.3.4/4'
autoxray user set dan --trust 999.1.1.1 >/dev/null 2>&1 && fail "--trust принял неверный адрес" || pass "--trust отклоняет неверный адрес"
autoxray user set dan --trust 127.0.0.2 >/dev/null && autoxray unban dan >/dev/null
: > /var/log/xray/access.log
client_start /tmp/d1.json && via_proxy ok.txt >/dev/null; autoxray ipwatch >/dev/null     # слот занят адресом 127.0.0.1
client_start /tmp/d2.json && via_proxy ok.txt >/dev/null
autoxray ipwatch | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'лишний IP' && fail "доверенный адрес заблокирован как лишний" || pass "доверенный адрес не блокируется и не считается в лимите"
autoxray ips dan | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'доверенные.*127.0.0.2' && pass "ips показывает доверенные адреса" || fail "ips без доверенных"
autoxray user set dan --untrust all >/dev/null; [ "$(jq -c '.users[] | select(.name=="dan") | .ip_trust' /etc/autoxray/state.json)" = "[]" ] && pass "--untrust all очищает список" || fail "--untrust"
client_stop
autoxray user set dan --ips 0 >/dev/null; [ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = none ] && pass "без лимитов лог доступа снова выключен" || fail "лог доступа остался включён"
jq --argjson t "$(( $(date +%s) + 600 ))" '. + [{user: "dan", ip: "10.9.9.9", until: $t}]' /etc/autoxray/bans.json > /tmp/b.json && cp /tmp/b.json /etc/autoxray/bans.json
autoxray user del dan >/dev/null
jq -e 'map(select(.user == "dan")) | length == 0' /etc/autoxray/bans.json >/dev/null && pass "user del снимает блокировки удалённого" || fail "блокировки dan остались после удаления"

step "Отчёты о посещениях: сбор, агрегация, html, доступ по секретному адресу"
check "report_parse чистит имена хостов (защита от внедрения html)" bash -c '
  source <(sed -n "/^report_parse()/,/^}/p" /opt/autoxray/autoxray)
  out=$(printf "%s\n" "2026/10/16 10:00:00.1 from 1.2.3.4:5 accepted tcp:<script>alert(1)</script>.evil.com:443 [i >> direct] email: u1" | report_parse)
  case "$out" in *"<"*|*">"*|*"("*) exit 1 ;; esac; [ -n "$out" ]'
autoxray user add erin --report on >/tmp/erin.out 2>&1 && pass "erin создан с отчётом" || { fail "user add erin --report on"; cat /tmp/erin.out; }
RT=$(jq -r '.reports.token' /etc/autoxray/state.json); [ ${#RT} = 32 ] && pass "выдан секретный токен отчётов" || fail "токен отчётов: '$RT'"
grep -q "location ^~ /r/" /etc/nginx/conf.d/default.conf && pass "nginx: блок отчётов добавлен" || fail "в nginx нет блока отчётов"
EURL=$(autoxray report url erin); ET=$(jq -r '.users[] | select(.name=="erin") | .report_token' /etc/autoxray/state.json)
[ ${#ET} = 32 ] && [ "$EURL" = "https://$DOMAIN/r/$ET/" ] && [ "$ET" != "$RT" ] && pass "у erin своя ссылка на отчёт, отдельная от списка" || fail "ссылка erin: $EURL"
check "nginx -t с блоком отчётов" nginx -t
[ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = info ] && pass "лог доступа и info (для доменов) включён ради отчёта" || fail "лог доступа не включён"
TOKEN_E=$(jq -r '.users[] | select(.name=="erin").token' /etc/autoxray/state.json)
for _ in 1 2 3 4 5 6 7 8 9 10; do   # nginx -s reload асинхронный: воркеры подхватывают конфиг не мгновенно
  code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/r/$ET/"); [ "$code" = 200 ] && break; sleep 0.5
done
[ "$code" = 200 ] && pass "страница отчёта открывается по секретному адресу" || fail "страница отчёта: $code"
curl -fsS --max-time 8 "https://$DOMAIN/r/$RT/" | grep -q "\.\./$ET/" && pass "список отчётов администратора ведёт на страницу erin" || fail "список отчётов"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/r/"); [ "$code" = 404 ] && pass "без токена /r/ даёт 404" || fail "/r/: $code"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/r/$RT/erin/"); [ "$code" = 404 ] && pass "по токену списка нельзя открыть отчёт по имени" || fail "/r/<список>/erin/: $code"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/r/ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ/"); [ "$code" = 404 ] && pass "чужой токен отчётов даёт 404" || fail "чужой токен отчётов: $code"
client_cfg "$TOKEN_E" 1 127.0.0.1 > /tmp/e1.json
: > /var/log/xray/access.log
client_start /tmp/e1.json
curl -sS -o /dev/null --max-time 15 --socks5-hostname 127.0.0.1:10808 http://example.com/ || true
for _ in 1 2; do via_proxy ok.txt >/dev/null; done
client_stop
autoxray ipwatch
[ -s /etc/autoxray/reports/reports.db ] && [ "$(stat -c %a /etc/autoxray/reports/reports.db)" = 600 ] && [ ! -e /etc/autoxray/reports/erin ] \
  && pass "данные отчёта записаны в SQLite reports.db (600) без суточных JSON" \
  || fail "ожидался reports.db (600) без каталога /etc/autoxray/reports/erin"
ERIN_DAYS=$(bash -c 'AX_UNIT_TEST=1 source /usr/local/bin/autoxray; report_data erin')
jq -e 'length >= 1 and .[0].total >= 2 and (.[0].hosts | has("93.184.216.34")) and (.[0].src | has("127.0.0.1")) and (.[0].out.direct >= 2) and (.[0].hours | length == 24)' <<<"$ERIN_DAYS" >/dev/null \
  && pass "агрегаты: адрес назначения, IP клиента, выход, часы" || { fail "агрегаты не сошлись"; echo "$ERIN_DAYS"; }
jq -e '.[0].hosts | has("example.com")' <<<"$ERIN_DAYS" >/dev/null \
  && pass "в отчёте виден домен, который запросил клиент" || { fail "домен example.com не попал в отчёт"; jq -c '.[0].hosts' <<<"$ERIN_DAYS"; }
printf '93.184.216.34\tUS\t15133\tEDGECAST NETWORKS\tptr.example.net\n127.0.0.1\tZZ\t1\tNEVER\tnever.example\n' > /tmp/ipf.tsv
AX_IPINFO_FAKE=/tmp/ipf.tsv autoxray report build erin >/dev/null
curl -fsS --max-time 8 "https://$DOMAIN/r/$ET/" -o /tmp/report.html
grep -o 'id="hosts">.\{0,600\}' /tmp/report.html | grep -q '93.184.216.34' && pass "отчёт показывает данные и без JavaScript (сводка собрана на сервере)" || fail "статическая сводка пуста"
grep -o 'id="hosts">.\{0,900\}' /tmp/report.html | grep -q 'EDGECAST NETWORKS' && pass "у IP-адреса в отчёте страна, AS и обратная запись" || fail "нет сведений об адресе"
jq -e 'has("93.184.216.34") and (has("127.0.0.1") | not)' /etc/autoxray/ipinfo.json >/dev/null && [ "$(stat -c %a /etc/autoxray/ipinfo.json)" = 600 ] && pass "кэш сведений об адресах (600), частные адреса не опрашиваются" || fail "кэш ipinfo"
grep -q 'var ICONS = true' /tmp/report.html && pass "иконки сайтов включены по умолчанию" || fail "ICONS"
autoxray report icons off >/dev/null; autoxray report build erin >/dev/null; curl -fsS --max-time 8 "https://$DOMAIN/r/$ET/" | grep -q 'var ICONS = false' && pass "report icons off: страница без обращений к сторонним сайтам" || fail "icons off"
autoxray report icons on >/dev/null
autoxray report summary erin | grep -q 'EDGECAST NETWORKS' && autoxray report summary erin | grep -q 'Куда ходил' && pass "report summary: текстовая сводка с описанием адресов" || fail "report summary"
grep -q '93.184.216.34' /tmp/report.html && ! grep -q '</script>.evil' /tmp/report.html && pass "html отчёта содержит данные и безопасен" || fail "html отчёта"
[ "$(stat -c %a /etc/autoxray/reports)" = 700 ] && pass "данные отчётов закрыты (700)" || fail "права данных отчётов"
mkdir -p /etc/autoxray/reports/erin
echo '{"date":"2000-01-01","total":1,"hosts":{"old.test":1},"hours":[]}' > /etc/autoxray/reports/erin/2000-01-01.json
python3 -c 'import sqlite3; c=sqlite3.connect("/etc/autoxray/reports/reports.db"); c.execute("INSERT OR REPLACE INTO visits VALUES (\"erin\",\"2000-01-01\",0,\"127.0.0.1\",\"old.test\",\"443\",\"direct\",1,\"00:00:00\",\"00:00:00\")"); c.commit()'
autoxray report keep 7 >/dev/null
OLD_DB_CNT=$(python3 -c 'import sqlite3; c=sqlite3.connect("/etc/autoxray/reports/reports.db"); print(c.execute("SELECT COUNT(*) FROM visits WHERE user=\"erin\" AND date=\"2000-01-01\"").fetchone()[0])')
[ ! -e /etc/autoxray/reports/erin/2000-01-01.json ] && [ "$OLD_DB_CNT" = 0 ] && pass "старые дни удаляются по сроку хранения" || fail "retention не сработал ($OLD_DB_CNT)"
autoxray user set erin --report off >/dev/null 2>&1
[ ! -d "/var/lib/autoxray/reports/$ET" ] && pass "после выключения папка отчёта удалена" || fail "папка отчёта осталась"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/r/$ET/"); [ "$code" = 404 ] && break; sleep 0.5
done
[ "$code" = 404 ] && pass "после выключения адрес отчёта не отдаётся" || fail "адрес отчёта: $code"
[ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = none ] && pass "лог доступа снова выключен" || fail "лог доступа остался"
autoxray report purge erin >/dev/null
PURGE_DB_CNT=$(python3 -c 'import sqlite3; c=sqlite3.connect("/etc/autoxray/reports/reports.db"); print(c.execute("SELECT COUNT(*) FROM visits WHERE user=\"erin\"").fetchone()[0])')
[ ! -d /etc/autoxray/reports/erin ] && [ "$PURGE_DB_CNT" = 0 ] && pass "purge удаляет накопленные данные" || fail "purge ($PURGE_DB_CNT)"
autoxray user del erin >/dev/null

step "WARP: регистрация (заглушка Cloudflare API) + настоящий xray -test с wireguard-outbound"
cat > /tmp/fakecurl <<'FC'
#!/bin/bash
if [[ "$*" == *"-X POST"* ]]; then echo '{"result":{"id":"dev-1","token":"tok","config":{"client_id":"AbCd"}}}'
else echo '{"result":{"config":{"client_id":"AbCd","peers":[{"public_key":"bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="}],"interface":{"addresses":{"v4":"172.16.0.2","v6":"2606:4700:110:8a36::2"}}}}}'; fi
FC
chmod +x /tmp/fakecurl
# без --force WARP обязан отказаться включаться, если профиль не отвечает (здесь профиль «ненастоящий»)
AX_CURL=/tmp/fakecurl AX_WARP_CANDIDATES="162.159.192.1:2408" autoxray warp ru on >/tmp/warp-on.out 2>&1 && fail "warp ru on включился без рабочего WARP" || pass "warp ru on отказывается включаться без рабочего WARP"
[ "$(jq -r '.warp.enabled' /etc/autoxray/state.json)" = false ] && pass "RU через WARP не включён после отказа" || fail "WARP включён несмотря на отказ"
check "warp debug --quick отрабатывает и сообщает о проблеме" bash -c 'AX_WARP_CANDIDATES="162.159.192.1:2408" autoxray warp debug --quick; [ $? -eq 1 ]'
autoxray warp ru on --force && pass "warp ru on --force" || fail "warp ru on --force"
check "xray -test с wireguard-outbound и RU-правилами" xray run -test -c /usr/local/etc/xray/config.json
jq -e '.outbounds[] | select(.tag=="warp" and .protocol=="wireguard")' /usr/local/etc/xray/config.json >/dev/null && pass "outbound warp в конфиге" || fail "нет outbound warp"
TOKEN_A=$(jq -r '.users[] | select(.name=="alice").token' /etc/autoxray/state.json)
has_ru_direct "$TOKEN_A" && pass "warp ru on не меняет подписку пользователя в режиме direct" || fail "warp ru on изменил подписку"
autoxray user set alice --ru server >/dev/null
has_ru_direct "$TOKEN_A" && fail "alice с --ru server: RU остался direct" || pass "alice с --ru server: российские сайты идут на сервер"
client_cfg "$TOKEN_A" 1 127.0.0.1 > /tmp/client-w.json
client_start /tmp/client-w.json && via_proxy ok.txt >/dev/null && pass "трафик идёт при включённом WARP (не-RU напрямую)" || fail "трафик сломан при WARP"
client_stop
autoxray warp ru off >/dev/null && check "warp ru off + xray -test" xray run -test -c /usr/local/etc/xray/config.json
autoxray warp off >/dev/null && check "warp off + xray -test" xray run -test -c /usr/local/etc/xray/config.json

step "Журналы принадлежат пользователю службы, а не root"
mkdir -p /var/log/xray
(umask 077; : > /var/log/xray/access.log; : > /var/log/xray/error.log)
chown root:root /var/log/xray /var/log/xray/access.log /var/log/xray/error.log
chmod 700 /var/log/xray; chmod 600 /var/log/xray/access.log /var/log/xray/error.log
id nobody >/dev/null 2>&1 || fail "в образе нет пользователя nobody"
AX_XRAY_USER=nobody autoxray ipwatch >/dev/null
oa=$(stat -c '%U:%a' /var/log/xray/access.log); oe=$(stat -c '%U:%a' /var/log/xray/error.log); od=$(stat -c '%U:%a' /var/log/xray)
[[ $oa == nobody:600 && $oe == nobody:600 && $od == nobody:700 ]] && pass "журналы отданы пользователю службы (600), каталог 700" || fail "права журналов: dir=$od access=$oa error=$oe"
AX_XRAY_USER=root autoxray ipwatch >/dev/null
[[ $(stat -c %U /var/log/xray/access.log) == root ]] && pass "в контейнере (Xray от root) владелец возвращается root" || fail "владелец не вернулся"

step "Логи: без лимитов очищаются, при превышении размера обнуляются"
echo junk > /var/log/xray/access.log; echo junk > /var/log/xray/error.log
autoxray ipwatch; { [ ! -s /var/log/xray/access.log ] && [ ! -s /var/log/xray/error.log ]; } && pass "без лимитов IP логи очищаются" || fail "логи не очищены"
autoxray user add eve --ips 1 >/dev/null
head -c 5000 /dev/urandom | base64 > /var/log/xray/error.log
AX_LOG_MAX=1000 autoxray ipwatch; [ ! -s /var/log/xray/error.log ] && pass "превышение размера обнуляет лог" || fail "большой лог не обнулён"
autoxray user del eve >/dev/null

step "WARP: сканер endpoint'ов (ранжирование, кандидаты, отказ без ответа)"
check "warp_rank: сортировка и фильтры по узлам" bash -c '
  source <(sed -n "/^warp_rank()/,/^}/p" /opt/autoxray/autoxray)
  tsv=$(printf "120\ta:1\tFRA\tDE\t3\n40\tb:1\tDME\tRU\t3\n80\tc:1\tAMS\tNL\t2\n")
  [ "$(printf "%s\n" "$tsv" | warp_rank "" "" | cut -f2 | tr "\n" " ")" = "b:1 c:1 a:1 " ] &&
  [ "$(printf "%s\n" "$tsv" | warp_rank "" "DME" | cut -f2 | tr "\n" " ")" = "c:1 a:1 " ] &&
  [ "$(printf "%s\n" "$tsv" | warp_rank "FRA,AMS" "" | cut -f2 | tr "\n" " ")" = "c:1 a:1 " ]'
[ "$(autoxray warp candidates quick | grep -cE "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:2408$")" -ge 14 ] && pass "кандидаты: по адресу из каждого диапазона Cloudflare" || fail "кандидаты quick"
[ "$(autoxray warp candidates ports | wc -l)" = 9 ] && pass "кандидаты: запасные порты 500, 1701, 4500" || fail "кандидаты ports"
AX_WARP_CANDIDATES="162.159.192.1:2408 188.114.97.1:2408" autoxray warp scan >/tmp/scan.out 2>&1 && fail "scan «нашёл» рабочий endpoint с поддельным профилем" || pass "scan честно сообщает, что ни один endpoint не ответил"

step "WARP: глубина сканирования и ночная проверка (поддельные результаты замера)"
autoxray warp stable off >/dev/null   # здесь проверяется выбор по скорости; выбор по стабильности ниже
[ "$(autoxray warp candidates more | wc -l)" -ge 270 ] && pass "глубина more: около 280 адресов" || fail "candidates more: $(autoxray warp candidates more | wc -l)"
[ "$(autoxray warp candidates all | wc -l)" -ge 3550 ] && pass "глубина all: все адреса диапазонов (около 3500)" || fail "candidates all: $(autoxray warp candidates all | wc -l)"
printf '120\t1.1.1.1:2408\tFRA\tDE\t3\t3\t30\t100,120,140\n250\t2.2.2.2:2408\tAMS\tNL\t3\t3\t35\t200,250,300\n10040\t9.9.9.9:2408\tDME\tRU\t0\t3\t40\t-,-,-\n' > /tmp/fake1.tsv
AX_WARP_FAKE_RESULTS=/tmp/fake1.tsv autoxray warp scan 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > /tmp/scan-fake.out
grep -q 'yandex' /tmp/scan-fake.out && grep -q '1.1.1.1:2408' /tmp/scan-fake.out && grep -q 'Допущено 2 из 3' /tmp/scan-fake.out && pass "таблица: отклик по российским сайтам и число допущенных" || { fail "таблица сканера"; cat /tmp/scan-fake.out; }
AX_WARP_FAKE_RESULTS=/tmp/fake1.tsv autoxray warp scan --exclude-colo FRA 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -q '2.2.2.2' && pass "scan --exclude-colo учитывает фильтр" || fail "фильтр по узлам"
autoxray warp nightly on >/dev/null; autoxray warp threshold 300 >/dev/null
autoxray warp on --force >/dev/null 2>&1
AX_WARP_FAKE_RESULTS=/tmp/fake1.tsv autoxray warp rescan now >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "1.1.1.1:2408" ] && pass "ночная проверка: выбран самый быстрый (1.1.1.1:2408)" || fail "rescan: endpoint $(jq -r .warp.endpoint /etc/autoxray/state.json)"
[ "$(jq '.warp.top | length' /etc/autoxray/state.json)" = 2 ] && pass "в топе только допустимые endpoint" || fail "топ не сохранён"
grep -q 'режим full' /etc/autoxray/warp-rescan.log && pass "без сохранённого топа сделан полный проход" || fail "лог: $(tail -n1 /etc/autoxray/warp-rescan.log)"
check "xray -test после смены endpoint" xray run -test -c /usr/local/etc/xray/config.json
printf '90\t3.3.3.3:2408\tAMS\tNL\t3\t3\t30\t80,90,100\n' > /tmp/fake2.tsv
AX_WARP_FAKE_RESULTS=/tmp/fake2.tsv autoxray warp rescan now >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "3.3.3.3:2408" ] && grep -q 'режим top' /etc/autoxray/warp-rescan.log && pass "топ быстрее порога: берётся лучший из топа, полный проход не нужен" || fail "rescan по топу: $(tail -n1 /etc/autoxray/warp-rescan.log)"
printf '100\t3.3.3.3:2408\tAMS\tNL\t3\t3\t30\t90,100,110\n95\t4.4.4.4:2408\tFRA\tDE\t3\t3\t30\t90,95,100\n' > /tmp/fake3.tsv
AX_WARP_FAKE_RESULTS=/tmp/fake3.tsv autoxray warp rescan now >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "3.3.3.3:2408" ] && pass "небольшой выигрыш не меняет endpoint (без лишнего перезапуска Xray)" || fail "гистерезис: $(jq -r .warp.endpoint /etc/autoxray/state.json)"
printf '450\t5.5.5.5:2408\tFRA\tDE\t3\t3\t30\t400,450,500\n' > /tmp/fake4.tsv
AX_WARP_FAKE_RESULTS=/tmp/fake4.tsv autoxray warp rescan now >/dev/null 2>&1
grep -q 'режим full' <(tail -n1 /etc/autoxray/warp-rescan.log) && pass "все медленнее порога: выполнен полный проход" || fail "порог: $(tail -n1 /etc/autoxray/warp-rescan.log)"
autoxray warp nightly off >/dev/null; before=$(jq -r .warp.endpoint /etc/autoxray/state.json)
AX_WARP_FAKE_RESULTS=/tmp/fake2.tsv autoxray warp rescan >/dev/null 2>&1
[ "$before" = "$(jq -r .warp.endpoint /etc/autoxray/state.json)" ] && pass "при выключенной ночной проверке cron ничего не меняет" || fail "rescan сработал при nightly off"
autoxray warp off >/dev/null

step "WARP: сначала скорость, затем стабильность среди лучших (поддельные замеры)"
autoxray warp stable on >/dev/null; autoxray warp stable top 3 >/dev/null
printf '120\tA.A.A.A:2408\tFRA\tDE\t3\t3\t30\t100,120,140\n250\tB.B.B.B:2408\tAMS\tNL\t3\t3\t35\t200,250,300\n300\tC.C.C.C:2408\tARN\tSE\t3\t3\t35\t280,300,320\n' | sed 's/A\.A\.A\.A/1.1.1.1/; s/B\.B\.B\.B/2.2.2.2/; s/C\.C\.C\.C/3.3.3.3/' > /tmp/sc1.tsv
printf '1.1.1.1:2408\t6\t8\t2\t130\t900\t1\n2.2.2.2:2408\t8\t8\t0\t260\t500\t0\n3.3.3.3:2408\t8\t8\t0\t310\t600\t0\n' > /tmp/sk1.tsv
AX_WARP_FAKE_RESULTS=/tmp/sc1.tsv AX_WARP_FAKE_SOAK=/tmp/sk1.tsv autoxray warp scan --apply >/tmp/sc.out 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "2.2.2.2:2408" ] && pass "самый быстрый (1.1.1.1) с провалами отвергнут, выбран быстрый и стабильный (2.2.2.2)" || { fail "выбор по стабильности: $(jq -r .warp.endpoint /etc/autoxray/state.json)"; sed 's/\x1b\[[0-9;]*m//g' /tmp/sc.out | tail -n 8; }
sed 's/\x1b\[[0-9;]*m//g' /tmp/sc.out | grep -q 'Самый стабильный из быстрых' && pass "в выводе видна проверка стабильности" || fail "нет вывода про стабильность"
printf '250\t2.2.2.2:2408\tAMS\tNL\t3\t3\t35\t200,250,300\n240\t4.4.4.4:2408\tFRA\tDE\t3\t3\t30\t200,240,280\n' > /tmp/sc2.tsv
printf '2.2.2.2:2408\t8\t8\t0\t260\t500\t0\n4.4.4.4:2408\t8\t8\t0\t250\t450\t0\n' > /tmp/sk2.tsv
AX_WARP_FAKE_RESULTS=/tmp/sc2.tsv AX_WARP_FAKE_SOAK=/tmp/sk2.tsv autoxray warp scan --apply >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "2.2.2.2:2408" ] && pass "текущий стабильный endpoint не меняется ради выигрыша меньше 10%" || fail "гистерезис по стабильности: $(jq -r .warp.endpoint /etc/autoxray/state.json)"
printf '2.2.2.2:2408\t5\t8\t3\t260\t900\t2\n5.5.5.5:2408\t8\t8\t0\t400\t700\t0\n' > /tmp/sk3.tsv
printf '250\t2.2.2.2:2408\tAMS\tNL\t3\t3\t35\t200,250,300\n280\t5.5.5.5:2408\tFRA\tDE\t3\t3\t30\t250,280,310\n' > /tmp/sc3.tsv
autoxray warp on --force >/dev/null 2>&1; autoxray warp nightly on >/dev/null
AX_WARP_FAKE_RESULTS=/tmp/sc3.tsv AX_WARP_FAKE_SOAK=/tmp/sk3.tsv autoxray warp rescan now >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "5.5.5.5:2408" ] && pass "ночная проверка уходит с нестабильного текущего на стабильный, хотя он медленнее" || fail "rescan по стабильности: $(jq -r .warp.endpoint /etc/autoxray/state.json); $(tail -n1 /etc/autoxray/warp-rescan.log)"
printf '5.5.5.5:2408\t0\t8\t8\t0\t0\t0\n1.1.1.1:2408\t0\t8\t8\t0\t0\t0\n' > /tmp/sk4.tsv
AX_WARP_FAKE_RESULTS=/tmp/sc1.tsv AX_WARP_FAKE_SOAK=/tmp/sk4.tsv autoxray warp scan --apply >/dev/null 2>&1 && fail "scan подтвердил непроверенный endpoint"
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "5.5.5.5:2408" ] && pass "если повторную проверку никто не прошёл, активный endpoint сохранён" || fail "изменился endpoint: $(jq -r .warp.endpoint /etc/autoxray/state.json)"
printf '70\t1.1.1.1:2408\tDME\tRU\t1\t3\t30\t70,-,-\t200,000,000\treachable\n90\t2.2.2.2:2408\tFRA\tDE\t3\t3\t30\t80,90,100\t200,200,200\treachable\n10000\t[2606:4700:d0::1]:2408\t?\t?\t0\t0\t-\t-\t-\ttrace_failed\n' >/tmp/scan-json.tsv
AX_WARP_FAKE_RESULTS=/tmp/scan-json.tsv autoxray warp scan --json >/tmp/scan.json
jq -e '.version == 1 and .best == "2.2.2.2:2408" and .results[0].sites[1].status == "request_failed" and .results[2].status == "trace_failed" and .results[2].port == 2408' /tmp/scan.json >/dev/null &&
  pass "скан JSON ставит 3/3 выше 1/3 и показывает этапы отказа" || fail "warp scan --json"
AX_WARP_FAKE_RESULTS=/tmp/scan-json.tsv AX_WARP_FAKE_SOAK=/tmp/sk1.tsv autoxray warp scan --apply --exclude-colo DME >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "2.2.2.2:2408" ] && pass "повторная проверка не возвращает исключённые адреса" || fail "фильтр при повторной проверке"

autoxray warp stable off >/dev/null
AX_WARP_FAKE_RESULTS=/tmp/sc1.tsv AX_WARP_FAKE_SOAK=/tmp/sk1.tsv autoxray warp scan --apply >/dev/null 2>&1
[ "$(jq -r .warp.endpoint /etc/autoxray/state.json)" = "1.1.1.1:2408" ] && pass "warp stable off: выбор только по скорости" || fail "stable off"
autoxray warp stable on >/dev/null; autoxray warp nightly off >/dev/null; autoxray warp off >/dev/null

step "WARP через MASQUE: регистрация (подмена API Cloudflare), конфиг Xray, откат при неработающем туннеле"
EPUB=$(openssl ecparam -genkey -name prime256v1 2>/dev/null | openssl pkey -pubout -outform DER 2>/dev/null | base64 -w0)
jq -n --arg k "$EPUB" '{id: "dev-m1", token: "tok-m1", config: {interface: {addresses: {v4: "172.16.0.2", v6: "2606:4700:110:8a36::2"}}, peers: [{public_key: $k, endpoint: {v4: "162.159.198.2:443", v6: "[2606:4700:103::2]:443"}}]}}' > /tmp/masque-enrolled.json
cat > /tmp/fakemasque <<'FM'
#!/bin/bash
if [[ "$*" == *"-X PATCH"* ]]; then cat /tmp/masque-enrolled.json
elif [[ "$*" == *"-X POST"* ]]; then echo '{"id":"dev-m1","token":"tok-m1"}'
else echo '{}'; fi
FM
chmod +x /tmp/fakemasque
[ "$(jq -r '.warp.registered // false' /etc/autoxray/state.json)" = true ] || AX_CURL=/tmp/fakecurl autoxray warp register >/dev/null 2>&1
AX_CURL=/tmp/fakemasque AX_WARP_TRACE_TIMEOUT=2 AX_WARP_TRACE_GAP=1 autoxray warp transport masque >/tmp/masque1.out 2>&1 && fail "MASQUE включился без работающего туннеля" || pass "MASQUE без работающего туннеля не остаётся включённым"
[ "$(jq -r '.warp.transport // "wireguard"' /etc/autoxray/state.json)" = wireguard ] && grep -q 'возвращён' <(sed 's/\x1b\[[0-9;]*m//g' /tmp/masque1.out) && pass "после неудачной проверки транспорт возвращён на WireGuard" || { fail "откат MASQUE"; sed 's/\x1b\[[0-9;]*m//g' /tmp/masque1.out | tail -n 4; }
jq -e '.warp.masque.endpoint == "162.159.198.2" and .warp.masque.address == ["172.16.0.2","2606:4700:110:8a36::2"] and (.warp.masque.privateKey | startswith("-----BEGIN PRIVATE KEY-----")) and (.warp.masque.deviceId == "dev-m1")' /etc/autoxray/state.json >/dev/null && pass "регистрация MASQUE: ключ ECDSA, адреса и точка сохранены отдельно от WireGuard" || fail "данные MASQUE: $(jq -c '.warp.masque | del(.privateKey, .deviceToken)' /etc/autoxray/state.json)"
AX_CURL=/tmp/fakemasque autoxray warp transport masque --force >/tmp/masque2.out 2>&1 && pass "warp transport masque --force включает режим без проверки" || { fail "transport masque --force"; tail -n 5 /tmp/masque2.out; }
jq -e '.outbounds[] | select(.tag == "warp") | .protocol == "masque" and .settings.address == "162.159.198.2" and .settings.port == 443 and .streamSettings.network == "masque" and .streamSettings.tlsSettings.serverName == "consumer-masque.cloudflareclient.com" and (.streamSettings.masqueSettings.warp.address | length) == 2' /usr/local/etc/xray/config.json >/dev/null && pass "исходящее warp в конфиге Xray: masque, SNI Cloudflare, ключ и адреса" || fail "outbound masque: $(jq -c '.outbounds[] | select(.tag == "warp")' /usr/local/etc/xray/config.json | cut -c1-200)"
check "xray -test принимает конфиг с MASQUE" xray run -test -c /usr/local/etc/xray/config.json
AX_CURL=/tmp/fakemasque autoxray warp transport masque-h2 --force >/tmp/masque-h2.out 2>&1 &&
  jq -e 'any(.outbounds[]; .tag == "warp" and .streamSettings.tlsSettings.alpn == ["h2"])' /usr/local/etc/xray/config.json >/dev/null &&
  xray run -test -c /usr/local/etc/xray/config.json >/dev/null 2>&1 && pass "Xray принимает MASQUE с ALPN h2" || fail "MASQUE HTTP/2"
autoxray warp scan >/dev/null 2>&1 && fail "scan в режиме MASQUE выполнился" || pass "в режиме MASQUE перебор адресов WireGuard отключён"
autoxray warp status | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'masque' && pass "warp status показывает транспорт" || fail "status транспорта"
autoxray warp transport wireguard >/dev/null 2>&1; jq -e '.outbounds[] | select(.tag == "warp") | .protocol == "wireguard"' /usr/local/etc/xray/config.json >/dev/null && pass "возврат на WireGuard" || fail "возврат на WireGuard"

step "Холодный старт WARP: keepalive, прогрев, coldtest, временный подробный лог"
check "warp_hs_stats разбирает журнал рукопожатий" bash -c '
  source <(sed -n "/^warp_hs_stats()/,/^}/p" /opt/autoxray/autoxray)
  printf "%s\n" "2026/10/16 07:24:57.914107 [Debug] peer(x) - Sending handshake initiation" \
    "2026/10/16 07:25:02.916630 [Debug] peer(x) - Sending handshake initiation" \
    "2026/10/16 07:25:03.100000 [Debug] peer(x) - Received handshake response" > /tmp/hs.log
  [ "$(warp_hs_stats /tmp/hs.log)" = "2 1 5186" ]'
export AX_WARM_TIMEOUT=3
autoxray warp on --force >/dev/null 2>&1
[ "$(jq '.outbounds[] | select(.tag == "warp") | .settings.peers[0].keepAlive' /usr/local/etc/xray/config.json)" = 25 ] && pass "в конфиге WARP включён keepAlive 25 с" || fail "keepAlive не в конфиге"
autoxray warp keepalive 0 >/dev/null && [ "$(jq '.outbounds[] | select(.tag == "warp") | .settings.peers[0].keepAlive' /usr/local/etc/xray/config.json)" = 0 ] && pass "warp keepalive 0 выключает его" || fail "keepalive 0"
autoxray warp keepalive 25 >/dev/null
for _ in $(seq 1 60); do pgrep -f '[a]utoxray warp keepalive' >/dev/null || break; sleep 0.25; done   # фоновый прогрев после перезапуска Xray
rm -f /etc/autoxray/.warp-warm
for _ in 1 2 3; do autoxray warp warm; done
read -r _t _s _m _k < /etc/autoxray/.warp-warm
[ "$_s" = fail ] && [ "$_k" = 3 ] && pass "прогрев считает подряд неудачные проверки (профиль ненастоящий)" || fail "прогрев: $(cat /etc/autoxray/.warp-warm)"
autoxray warp keepwarm off >/dev/null; rm -f /etc/autoxray/.warp-warm; autoxray warp warm; [ ! -e /etc/autoxray/.warp-warm ] && pass "keepwarm off: прогрев не выполняется" || fail "прогрев при keepwarm off"
autoxray warp keepwarm on >/dev/null
autoxray warp coldtest --timeout 2 --site example.com > /tmp/cold.out 2>&1; cold_rc=$?; sed -i 's/\x1b\[[0-9;]*m//g' /tmp/cold.out
[ "$cold_rc" = 0 ] && pass "coldtest завершается без ошибок оболочки" || { fail "coldtest rc=$cold_rc"; tail -n 3 /tmp/cold.out; }
grep -q 'ошибка через [0-9]* мс' /tmp/cold.out && grep -q 'Через рабочий Xray сервера' /tmp/cold.out && grep -q 'Адреса сайта' /tmp/cold.out && grep -q 'Маршрут на сервере' /tmp/cold.out && pass "coldtest: настоящая ошибка и время, путь через рабочий Xray, адреса сайта" || { fail "разделы coldtest"; cat /tmp/cold.out; }
grep -q 'Холодный старт WARP' /tmp/cold.out && grep -q 'отправлено: [1-9]' /tmp/cold.out && pass "coldtest: keepalive запускает рукопожатие сразу, в отчёте счётчики" || { fail "coldtest"; cat /tmp/cold.out; }
grep -q 'не состоялось: endpoint недоступен' /tmp/cold.out && pass "coldtest: вывод для недоступного endpoint" || { fail "вердикт coldtest"; tail -n 6 /tmp/cold.out; }
check "warp_soak_rank: меньше провалов, потом повторов рукопожатия, потом быстрее" bash -c '
  source <(sed -n "/^warp_soak_rank()/,/^}/p" /opt/autoxray/autoxray)
  t=$(printf "a:1\t6\t8\t2\t300\t900\t1\nb:1\t8\t8\t0\t700\t1200\t0\nc:1\t8\t8\t0\t400\t800\t0\nd:1\t8\t8\t0\t350\t800\t2\n")
  [ "$(printf "%s\n" "$t" | warp_soak_rank | cut -f1 | tr "\n" " ")" = "c:1 b:1 d:1 a:1 " ]'
autoxray warp soak --rounds 2 --gap 1 --idle 0 --timeout 2 162.159.192.1:2408 > /tmp/soak.out 2>&1; soak_rc=$?; sed -i 's/\x1b\[[0-9;]*m//g' /tmp/soak.out
[ "$soak_rc" = 0 ] && grep -q 'Стабильность WARP' /tmp/soak.out && grep -q '0 из 2' /tmp/soak.out && grep -q 'Безупречных нет' /tmp/soak.out && pass "warp soak: таблица стабильности и вывод для недоступного endpoint" || { fail "warp soak (rc=$soak_rc)"; cat /tmp/soak.out; }
ep_before=$(jq -r .warp.endpoint /etc/autoxray/state.json)
autoxray warp soak --apply --rounds 1 --gap 0 --idle 0 --timeout 1 162.159.192.1:2408 >/dev/null 2>&1 && fail "soak --apply применил endpoint, который не ответил ни разу" \
  || { [ "$ep_before" = "$(jq -r .warp.endpoint /etc/autoxray/state.json)" ] && pass "soak --apply не меняет endpoint, если никто не ответил" || fail "soak --apply сменил endpoint"; }
old_key=$(jq -r .warp.secretKey /etc/autoxray/state.json); old_ep=$(jq -r .warp.endpoint /etc/autoxray/state.json); old_dom=$(jq -c .warp.domains /etc/autoxray/state.json)
AX_CURL=/tmp/fakecurl autoxray warp renew >/tmp/renew.out 2>&1
[ "$old_key" != "$(jq -r .warp.secretKey /etc/autoxray/state.json)" ] && [ "$old_ep" = "$(jq -r .warp.endpoint /etc/autoxray/state.json)" ] && [ "$old_dom" = "$(jq -c .warp.domains /etc/autoxray/state.json)" ] && pass "warp renew: новый ключ, endpoint и домены сохранены" || { fail "warp renew"; cat /tmp/renew.out; }
check "xray -test после warp renew" xray run -test -c /usr/local/etc/xray/config.json
autoxray warp warmhosts example.com >/dev/null && [ "$(jq -c '.warp.warm_hosts' /etc/autoxray/state.json)" = '["example.com"]' ] && pass "warmhosts сохраняет список сайтов для прогрева" || fail "warmhosts"
AX_WARM_TIMEOUT=3 autoxray warp warm; autoxray warp warmhosts off >/dev/null; [ "$(jq -c '.warp.warm_hosts' /etc/autoxray/state.json)" = '[]' ] && pass "warmhosts off очищает список" || fail "warmhosts off"
autoxray warp off >/dev/null
autoxray debug on 5 >/dev/null 2>&1
[ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = debug ] && [ "$(jq -r .log.dnsLog /usr/local/etc/xray/config.json)" = true ] && pass "debug on: уровень debug и журнал DNS" || fail "debug on"
autoxray debug status | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'включён' && pass "debug status показывает оставшееся время" || fail "debug status"
jq '.debug.until = 1' /etc/autoxray/state.json > /tmp/st.json && cp /tmp/st.json /etc/autoxray/state.json && chmod 600 /etc/autoxray/state.json
autoxray ipwatch >/dev/null 2>&1
{ [ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = none ] && [ "$(jq '.debug // "нет"' /etc/autoxray/state.json)" = '"нет"' ]; } && pass "подробный лог выключился сам по истечении времени" || fail "debug не выключился сам"
autoxray debug on 5 >/dev/null 2>&1; autoxray debug off >/dev/null 2>&1; [ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = none ] && pass "debug off возвращает обычный режим" || fail "debug off"

step "Версии: баннер обновления и список версий ядра (поддельный GitHub API)"
ORIG_VER=$(autoxray version | awk '{print $2}')
TEST_MAJOR=$((10#${ORIG_VER%%.*} + 1))
BANNER_VER="$TEST_MAJOR.0.0"
mkdir -p /tmp/api/repos/cergo666/autoXRAY/releases /tmp/api/repos/XTLS/Xray-core
printf '{"tag_name":"v%s"}\n' "$BANNER_VER" > /tmp/api/repos/cergo666/autoXRAY/releases/latest
echo '[{"tag_name":"v99.1.0","prerelease":false,"draft":false},{"tag_name":"v100.0.0","prerelease":true,"draft":false},{"tag_name":"v26.9.9","prerelease":false,"draft":false}]' > /tmp/api/repos/XTLS/Xray-core/releases
rm -f /etc/autoxray/.latest
AX_API=file:///tmp/api autoxray status 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -Fq "Доступна версия $BANNER_VER" && pass "баннер: доступна новая версия autoxray" || fail "баннера обновления нет"
AX_API=file:///tmp/api autoxray core list 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > /tmp/core.out
grep -q 'v99.1.0' /tmp/core.out && grep -q 'v100.0.0.*пререлиз' /tmp/core.out && ! grep -q 'v99.1.0.*пререлиз' /tmp/core.out && pass "core list: новее текущей, пререлиз помечен" || { fail "core list"; cat /tmp/core.out; }
grep -q 'лучше не обновлять без необходимости' /tmp/core.out && pass "предупреждение об обновлении ядра" || fail "нет предупреждения"
printf 'no\n' | autoxray core update v26.10.21 >/tmp/core-up.out 2>&1; grep -q 'Отменено' /tmp/core-up.out && pass "core update без подтверждения отменяется" || { fail "core update не спросил"; cat /tmp/core-up.out; }

step "core update: переживает ошибку первого запуска, чинит права и запускает Xray как xray"
mkdir -p /tmp/ax-api/repos/XTLS/Xray-core; printf '[]\n' > /tmp/ax-api/repos/XTLS/Xray-core/releases
cat > /tmp/xray-installer-permissions-test.sh <<'INSTALLER'
#!/bin/bash
chmod 600 /usr/local/bin/xray
chown root:root /usr/local/etc/xray /var/lib/xray /var/lib/xray/cert
chmod 700 /usr/local/etc/xray /var/lib/xray /var/lib/xray/cert
chown root:root /usr/local/etc/xray/config.json /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem
chmod 600 /usr/local/etc/xray/config.json /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem
systemctl restart xray >/dev/null 2>&1 || true
exit 23
INSTALLER
fake_installer_sha=$(sha256sum /tmp/xray-installer-permissions-test.sh | cut -d' ' -f1)
if AX_XRAY_USER=xray AX_API=file:///tmp/ax-api AX_XRAY_INSTALLER=file:///tmp/xray-installer-permissions-test.sh AX_XRAY_INSTALLER_SHA256="$fake_installer_sha" \
    autoxray core update "$XRAY_VERSION_UNDER_TEST" --yes >/tmp/core-update-permissions.log 2>&1; then
    grep -q 'Установщик сообщил об ошибке запуска до исправления прав' /tmp/core-update-permissions.log \
      && pass "ошибка установщика восстановлена после проверки версии и прав" || fail "нет сообщения о восстановленном старте"
    [ "$(stat -c '%U:%G:%a' /usr/local/bin/xray)" = root:root:755 ] \
      && pass "бинарник Xray восстановлен как root:root 755" || fail "права бинарника: $(stat -c '%U:%G:%a' /usr/local/bin/xray)"
    [ "$(stat -c '%U:%G:%a' /usr/local/etc/xray)" = root:xray:750 ] \
      && [ "$(stat -c '%U:%G:%a' /usr/local/etc/xray/config.json)" = root:xray:640 ] \
      && pass "каталог конфига и config.json доступны группе xray с закрытыми правами" || fail "права конфига не восстановлены"
    [ "$(stat -c '%U:%G:%a' /var/lib/xray/cert/privkey.pem)" = root:xray:640 ] \
      && pass "ключ сертификата восстановлен как root:xray 640" || fail "права ключа не восстановлены"
    runuser -u xray -- /usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json >/dev/null 2>&1 \
      && pass "конфиг проходит проверку от имени xray" || fail "xray не может проверить конфиг после обновления"
    ss -ltn | grep -q ':443 ' && pass "Xray запущен после восстановления прав" || fail "Xray не слушает 443 после core update"
else
    fail "core update не восстановил службу после отказа первого запуска"
    tail -n 20 /tmp/core-update-permissions.log
fi
# Несовпадение версии после работы установщика должно вернуть сохранённый бинарник и запустить службу.
core_before=$(sha256sum /usr/local/bin/xray | cut -d' ' -f1)
if AX_XRAY_USER=xray AX_API=file:///tmp/ax-api AX_XRAY_INSTALLER=file:///tmp/xray-installer-permissions-test.sh AX_XRAY_INSTALLER_SHA256="$fake_installer_sha" \
    autoxray core update v1.2.3 --yes >/tmp/core-update-rollback.log 2>&1; then
    fail "core update принял неверную версию"
elif [ "$(sha256sum /usr/local/bin/xray | cut -d' ' -f1)" = "$core_before" ] && ss -ltn | grep -q ':443 '; then
    pass "неудачное core update восстановило локальную копию и запустило Xray"
else
    fail "не удалось восстановить ядро после ошибки установки"
    tail -n 10 /tmp/core-update-rollback.log
fi
rm -f /tmp/xray-installer-permissions-test.sh

step "Выбор пользователя без терминала (нумерованный список)"
out=$(bash -c 'source <(sed -n "/^choose()/,/^}/p; /^CHOICE=/p" /opt/autoxray/autoxray); choose "T" "a" "b" "c" <<<2; echo "rc=$? CHOICE=$CHOICE"')
echo "$out" | grep -q 'rc=0 CHOICE=1' && pass "choose: пункт 2 -> индекс 1" || fail "choose: $out"

step "Диагностика, гео-данные, файрвол (dry-run), интерфейс"
autoxray doctor > /tmp/doctor.out 2>&1 && pass "doctor: критичных проблем нет" || { fail "doctor нашёл проблемы"; sed "s/\x1b\[[0-9;]*m//g" /tmp/doctor.out; }
check "конфиг без списка geosite, которого нет в гео-данных (win-spy), собирается и остальные правила на месте" bash -c '
  d=/tmp/axgeo; rm -rf $d; mkdir -p $d/bin $d/geo; printf "CATEGORY-ADS PRIVATE CATEGORY-RU YANDEX VK CATEGORY-IP-GEO-DETECT" > $d/geo/geosite.dat
  printf "#!/bin/sh\nexit 0\n" > $d/bin/xray; chmod +x $d/bin/xray
  export PATH=$d/bin:$PATH XRAY_LOCATION_ASSET=$d/geo AX_ETC=$d/etc AX_DRY=1 AX_XRAY_CFG=$d/x.json AX_NGINX_MAP=$d/map AX_NGINX_CONF=$d/n.conf AX_WEB=$d/web AX_REPORT_WEB=$d/rep
  autoxray init --domain g.test --user u1 >/dev/null && autoxray render >/dev/null 2>&1
  jq -e "[.routing.rules[] | .domain? // empty] | flatten | (index(\"geosite:win-spy\") == null) and (index(\"geosite:category-ads\") != null)" $d/x.json'
check "firewall --dry-run" autoxray firewall --dry-run
printf '%s\n' '[ -n "$TERM" ] && [ "$TERM" != dumb ] || { echo "нет TERM" >&2; exit 2; }' '[ "$1" = update-geodata ] && touch /tmp/geo.called' > /tmp/fake-installer.sh
fake_geo_installer_sha=$(sha256sum /tmp/fake-installer.sh | cut -d' ' -f1)
rm -f /tmp/geo.called
env -u TERM AX_XRAY_INSTALLER=file:///tmp/fake-installer.sh AX_XRAY_INSTALLER_SHA256="$fake_geo_installer_sha" autoxray geo-update --quiet && [ -e /tmp/geo.called ] && pass "geo-update из cron (без TERM) вызывает проверенный установщик" || fail "geo-update без TERM"
rm -f /tmp/geo.called
AX_XRAY_INSTALLER=file:///tmp/fake-installer.sh AX_XRAY_INSTALLER_SHA256="$(printf '%064d' 0)" \
    autoxray geo-update --quiet >/tmp/geo-bad-hash.out 2>&1 && fail "geo-update запустил установщик с неверной контрольной суммой" \
    || { [ ! -e /tmp/geo.called ] && pass "установщик Xray с неверным SHA-256 не запускается" || fail "ошибка SHA-256 обработана некорректно"; }
AX_XRAY_INSTALLER=file:///nonexistent/install.sh autoxray geo-update >/dev/null 2>&1 && fail "geo-update «успешен» без скачанного установщика" || pass "geo-update сообщает об ошибке, если установщик не скачался"
check "status/stats/user list печатаются" bash -c 'autoxray status && autoxray stats && autoxray user list'
[ "$(autoxray user list | sed "s/\x1b\[[0-9;]*m//g" | grep -c "активен")" -ge 1 ] && pass "список пользователей с русскими статусами" || fail "список пользователей"
check "help" bash -c 'autoxray help | grep -q doctor'

step "Универсальная подписка (base64 со ссылками)"
TOKEN_A=$(jq -r '.users[] | select(.name=="alice").token' /etc/autoxray/state.json)
curl -sS --max-time 8 -D /tmp/h2.txt -o /tmp/sub.txt "https://$DOMAIN/$TOKEN_A.txt"
base64 -d < /tmp/sub.txt > /tmp/sub.links 2>/dev/null
[ "$(wc -l < /tmp/sub.links)" -ge 3 ] && grep -q '^vless://' /tmp/sub.links && grep -q '^hy2://' /tmp/sub.links && pass "подписка .txt: base64 со ссылками vless и hy2" || { fail "подписка .txt"; head -c 300 /tmp/sub.links; }
grep -qi '^subscription-userinfo:' /tmp/h2.txt && pass "у .txt есть subscription-userinfo" || fail "нет subscription-userinfo у .txt"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.html" | grep -q "$TOKEN_A.txt" && pass "на личной странице есть универсальная подписка" || fail "страница без .txt"
autoxray user qr alice links >/dev/null 2>&1 && pass "user qr links" || fail "user qr links"

step "Подписки Clash/Mihomo и sing-box"
curl -sS --max-time 8 -D /tmp/h3.txt -o /tmp/sub.yaml "https://$DOMAIN/$TOKEN_A.yaml"; curl -sS --max-time 8 -o /tmp/sub.sing "https://$DOMAIN/$TOKEN_A.sing"
jq -e '(.proxies | length) == 3 and ([.proxies[].type] | sort) == ["hysteria2","vless","vless"] and (.proxies[] | select(.network == "xhttp") | ."xhttp-opts".mode) == "stream-up" and ([."proxy-groups"[].name] | index("🧭 Авто") != null)' /tmp/sub.yaml >/dev/null && pass "Clash: XHTTP, Vision и Hysteria2" || { fail "Clash-подписка"; head -c 400 /tmp/sub.yaml; }
# у alice режим RU мог быть переключён выше: правила Clash обязаны совпадать с JSON-подпиской
jq -e '.rules | .[0] == "GEOIP,private,DIRECT,no-resolve" and .[-1] == "MATCH,autoXRAY"' /tmp/sub.yaml >/dev/null \
  && { has_ru_direct "$TOKEN_A" && jq -e '.rules | index("GEOIP,RU,DIRECT") != null' /tmp/sub.yaml >/dev/null || { ! has_ru_direct "$TOKEN_A" && jq -e '.rules | index("GEOIP,RU,DIRECT") == null' /tmp/sub.yaml >/dev/null; }; } \
  && pass "Clash: правила маршрутизации RU совпадают с основной подпиской" || fail "Clash: правила"
jq -e '([.outbounds[].type] | index("vless") != null) and ([.outbounds[].type] | index("hysteria2") != null) and ([.outbounds[].type] | index("urltest") != null) and (.outbounds | map(select(.type == "vless" and has("transport"))) | length == 0)' /tmp/sub.sing >/dev/null && pass "sing-box: Vision и Hysteria2, без XHTTP" || { fail "sing-box-подписка"; head -c 400 /tmp/sub.sing; }
grep -qi '^subscription-userinfo:' /tmp/h3.txt && grep -qi 'text/yaml' /tmp/h3.txt && pass "заголовки подписки Clash (userinfo, тип)" || fail "заголовки Clash"
python3 -c "import yaml" 2>/dev/null && { python3 -c "import yaml,sys; yaml.safe_load(open('/tmp/sub.yaml'))" && pass "Clash-подписка разбирается как YAML" || fail "Clash: не YAML"; } || true
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.html" | grep -q "$TOKEN_A.yaml" && pass "на личной странице есть ссылки Clash и sing-box" || fail "страница без Clash"
autoxray user qr alice clash >/dev/null 2>&1 && autoxray user qr alice sing >/dev/null 2>&1 && pass "user qr clash и sing" || fail "user qr clash/sing"

step "Профиль «Авто»: клиент сам выбирает рабочий протокол"
client_cfg "$TOKEN_A" 3 127.0.0.1 > /tmp/client-auto.json
check "клиентский Xray принимает конфиг «Авто» (xray -test)" xray run -test -c /tmp/client-auto.json
jq -e '.routing.balancers[0].strategy.type == "leastPing" and (.burstObservatory.subjectSelector == ["proxy-"]) and ([.outbounds[].tag] | index("proxy-hy2") != null)' /tmp/client-auto.json >/dev/null && pass "в «Авто» балансировщик leastPing и замеры burstObservatory" || fail "структура «Авто»"
client_start /tmp/client-auto.json && via_proxy ok.txt >/dev/null && pass "«Авто»: трафик идёт" || fail "«Авто»: трафик не идёт"
client_stop
# первый (запасной) профиль сломан: после первых замеров трафик должен уйти на рабочие
jq '(.outbounds[] | select(.tag == "proxy-xhttp") | .settings.vnext[0].address) = "127.0.0.9" | (.outbounds[] | select(.tag == "proxy-xhttp") | .settings.vnext[0].port) = 9' /tmp/client-auto.json > /tmp/client-auto-bad.json
client_start /tmp/client-auto-bad.json
ok_auto=0; for _ in $(seq 1 12); do curl -fsS --max-time 6 --socks5-hostname 127.0.0.1:10808 http://93.184.216.34:8080/ok.txt 2>/dev/null | grep -q TARGET-OK && { ok_auto=1; break; }; sleep 2; done
[ $ok_auto = 1 ] && pass "«Авто»: первый профиль не отвечает, клиент перешёл на рабочий" || fail "«Авто» не ушёл с неработающего профиля"
client_stop

step "Одна ссылка для любого приложения (формат по User-Agent)"
ua_get() { curl -fsS --max-time 8 -A "$1" -D /tmp/hu.txt "https://$DOMAIN/$TOKEN_A"; }
ua_get "Happ/2.3.1" | jq -e 'type == "array" and (.[0].outbounds | length) > 0' >/dev/null && pass "Happ получает Xray JSON" || fail "Happ: не JSON"
grep -qi '^routing:' /tmp/hu.txt && pass "Happ получает и заголовок маршрутизации" || fail "у одной ссылки нет заголовка routing"
ua_get "v2RayTun/5.20 (Android)" | jq -e 'type == "array"' >/dev/null && pass "v2RayTun получает Xray JSON" || fail "v2RayTun"
ua_get "ClashMetaForAndroid/2.11" | jq -e '.proxies | length > 0' >/dev/null && pass "Clash Meta получает Clash" || fail "Clash Meta"
ua_get "FlClash/v0.8.80 clash-verge Platform/android" | jq -e '."proxy-groups" | length > 0' >/dev/null && pass "FlClash получает Clash" || fail "FlClash"
ua_get "SFA/1.11.4 (Android 14; sing-box 1.11.4)" | jq -e '.outbounds and .route' >/dev/null && pass "sing-box (SFA) получает sing-box" || fail "SFA"
ua_get "singbox/1.12.9" | jq -e '[.outbounds[] | select(.type == "vless" or .type == "hysteria2")] | length > 0' >/dev/null && pass "NetShift (User-Agent singbox/<версия>) получает sing-box" || fail "NetShift"
ua_get "HiddifyNext/2.5.7 (android) like ClashMeta v2ray sing-box" | base64 -d 2>/dev/null | grep -q '^vless://' && pass "Hiddify получает список ссылок (в нём есть XHTTP)" || fail "Hiddify"
ua_get "v2rayNG/1.9.40" | base64 -d 2>/dev/null | grep -q '^hy2://' && pass "v2rayNG получает список ссылок" || fail "v2rayNG"
ua_get "SomeNewApp/1.0" | base64 -d 2>/dev/null | grep -q '^vless://' && pass "неизвестное приложение получает список ссылок" || fail "неизвестное приложение"
ua_get "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)" | grep -q '<html' && pass "браузер получает личную страницу" || fail "браузер"
code=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' -A Happ/2 "https://$DOMAIN/ZZZZZZZZZZZZZZZZZZZZZZZZ"); [ "$code" = 404 ] && pass "одна ссылка с чужим токеном -> 404" || fail "чужой токен одной ссылки: $code"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.html" | grep -q "https://$DOMAIN/$TOKEN_A<" && pass "на личной странице одна ссылка" || fail "одна ссылка на странице"
autoxray user link alice | sed 's/\x1b\[[0-9;]*m//g' | grep -q "https://$DOMAIN/$TOKEN_A\$" && pass "user link показывает одну ссылку" || fail "user link без одной ссылки"
autoxray user qr alice sub >/dev/null 2>&1 && autoxray user qr alice json >/dev/null 2>&1 && pass "user qr sub и json" || fail "user qr sub/json"

step "Заголовки для Happ: страница, пароль на локальный прокси, объявления, поддержка"
curl -fsS --max-time 8 -D /tmp/hh.txt -o /dev/null "https://$DOMAIN/$TOKEN_A.json"
grep -qi "^profile-web-page-url: https://$DOMAIN/$TOKEN_A.html" /tmp/hh.txt && pass "profile-web-page-url ведёт на личную страницу" || { fail "profile-web-page-url"; cat /tmp/hh.txt; }
grep -qi '^socks-auth-mode: auto' /tmp/hh.txt && grep -qi '^http-auth-mode: auto' /tmp/hh.txt && pass "Happ: пароль на локальный SOCKS и HTTP" || fail "socks-auth-mode"
grep -qi '^announce:' /tmp/hh.txt && fail "объявление без настройки" || pass "без объявления заголовка announce нет"
grep -qi '^support-url:' /tmp/hh.txt && fail "support-url без настройки" || pass "без настройки кнопки поддержки нет"
hdr() { curl -fsS --max-time 8 -D - -o /dev/null "https://$DOMAIN/$1" | tr -d '\r' | awk -v h="$2" 'tolower($1) == h":" {sub(/^[^:]*: /, ""); print}'; }
ann() { local v; v=$(hdr "$1" announce); v=${v#base64:}; [ -n "$v" ] && printf '%s' "$v" | base64 -d; }
autoxray sub announce "Плановые работы в субботу" >/dev/null
wait_for bash -c "[ \"\$(curl -fsS --max-time 8 -D - -o /dev/null https://$DOMAIN/$TOKEN_A.yaml | tr -d '\r' | grep -ci '^announce: base64:')\" = 1 ]"
[ "$(ann "$TOKEN_A.yaml")" = "Плановые работы в субботу" ] && pass "sub announce: общий текст в base64" || fail "sub announce: '$(ann "$TOKEN_A.yaml")'"
autoxray sub announce "$(printf 'x%.0s' $(seq 1 201))" >/dev/null 2>&1 && fail "принято объявление длиннее 200" || pass "объявление длиннее 200 символов отклоняется"
jq '.alice.down = ((.alice.down // 0) + 5000)' /etc/autoxray/traffic.json > /tmp/tr.json && cat /tmp/tr.json > /etc/autoxray/traffic.json
autoxray user set alice --limit 0.000001 >/dev/null
wait_for bash -c "curl -fsS --max-time 8 -D - -o /dev/null https://$DOMAIN/$TOKEN_A.json | grep -qi '^announce: base64:4puU'"
[ "$(ann "$TOKEN_A.json")" = "⛔ Трафик закончился" ] && pass "у исчерпавшего лимит своё объявление вместо общего" || fail "объявление о лимите: '$(ann "$TOKEN_A.json")'"
TOKEN_B=$(jq -r '.users[] | select(.name != "alice") | .token' /etc/autoxray/state.json | head -n1)
[ -z "$TOKEN_B" ] || { [ "$(ann "$TOKEN_B.json")" = "Плановые работы в субботу" ] && pass "у остальных общее объявление" || fail "общее объявление у других"; }
autoxray sub warn off >/dev/null
wait_for bash -c "! curl -fsS --max-time 8 -D - -o /dev/null https://$DOMAIN/$TOKEN_A.json | grep -qi '^announce: base64:4puU'"
[ "$(ann "$TOKEN_A.json")" = "Плановые работы в субботу" ] && pass "sub warn off: предупреждений нет" || fail "sub warn off"
autoxray sub warn on >/dev/null; autoxray user set alice --limit 0 >/dev/null; autoxray sub announce off >/dev/null
wait_for bash -c "! curl -fsS --max-time 8 -D - -o /dev/null https://$DOMAIN/$TOKEN_A.json | grep -qi '^announce:'" && pass "sub announce off убирает заголовок" || fail "announce остался"
autoxray sub support @autoxray_help >/dev/null
wait_for bash -c "curl -fsS --max-time 8 -D - -o /dev/null https://$DOMAIN/$TOKEN_A.txt | grep -qi '^support-url: https://t.me/autoxray_help'" && pass "sub support @имя: кнопка поддержки" || fail "support-url"
autoxray sub support 'https://x.test/"; return 200' >/dev/null 2>&1 && fail "support принял опасный адрес" || pass "sub support отклоняет кавычки и пробелы"
autoxray sub support off >/dev/null; check "nginx -t после настроек подписки" nginx -t
autoxray sub | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'Предупреждения' && pass "sub показывает новые настройки" || fail "sub status"
lp=$(jq -r '.users[] | select(.name == "alice") | .lpass' /etc/autoxray/state.json)
[ ${#lp} = 16 ] && curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.sing" | jq -e --arg p "$lp" '.inbounds[0].users == [{username: "ax", password: $p}]' >/dev/null && pass "sing-box: локальный прокси с паролем" || fail "sing-box mixed без пароля"

step "Устройства по HWID и их лимит"
dev_get() { curl -s --max-time 8 -o /dev/null -w '%{http_code}' -A "Happ/2.3.1" -H "X-HWID: $1" -H "X-Device-OS: Android" -H "X-Ver-OS: 14" -H "X-Device-Model: ${2:-Pixel 8}" "https://$DOMAIN/$TOKEN_A"; }
autoxray user set alice --devices 1 >/dev/null
[ "$(dev_get dev-one)" = 200 ] && pass "первое устройство получает подписку" || fail "первое устройство"
autoxray collect >/dev/null 2>&1
jq -e '.alice["dev-one"] | .ok and .model == "Pixel 8" and .os == "Android"' /etc/autoxray/devices.json >/dev/null && pass "устройство записано: модель, ОС" || { fail "devices.json"; cat /etc/autoxray/devices.json; }
grep -q "\"$TOKEN_A:dev-one\" 0;" /etc/nginx/autoxray-devices.map && grep -q "\"~^$TOKEN_A:.\" 1;" /etc/nginx/autoxray-devices.map && pass "map: известное разрешено, остальные запрещены" || { fail "devices map"; cat /etc/nginx/autoxray-devices.map; }
wait_for bash -c "[ \"\$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' -H 'X-HWID: dev-two' https://$DOMAIN/$TOKEN_A.json)\" = 403 ]" && pass "второе устройство сверх лимита получает 403" || fail "лимит устройств не сработал"
[ "$(dev_get dev-one)" = 200 ] && pass "первое устройство по-прежнему получает подписку" || fail "первое устройство после лимита"
[ "$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' "https://$DOMAIN/$TOKEN_A.txt")" = 200 ] && pass "приложение без HWID не ограничивается" || fail "без HWID"
dev_get dev-two "Galaxy S24" >/dev/null; autoxray collect >/dev/null 2>&1
jq -e '.alice["dev-two"].ok == false' /etc/autoxray/devices.json >/dev/null && pass "отклонённое устройство записано как не допущенное" || fail "отклонённое устройство"
autoxray user devices alice | sed 's/\x1b\[[0-9;]*m//g' > /tmp/dev.out
grep -q 'Pixel 8' /tmp/dev.out && grep -q 'Galaxy S24.*не допущено\|не допущено.*Galaxy S24' /tmp/dev.out && pass "user devices: список с отклонёнными" || { fail "user devices"; cat /tmp/dev.out; }
autoxray user devices alice del 1 >/dev/null
wait_for bash -c "[ \"\$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' -H 'X-HWID: dev-two' https://$DOMAIN/$TOKEN_A.json)\" = 200 ]" && pass "после удаления старого новое устройство получает подписку" || fail "место в лимите не освободилось"
autoxray collect >/dev/null 2>&1
jq -e '(.alice | keys) == ["dev-two"] and .alice["dev-two"].ok' /etc/autoxray/devices.json >/dev/null && pass "новое устройство допущено" || { fail "новое устройство"; cat /etc/autoxray/devices.json; }
autoxray user set alice --devices 0 >/dev/null
[ ! -s /etc/nginx/autoxray-devices.map ] && pass "без лимита map пустой" || fail "map без лимита"
autoxray user devices alice del all >/dev/null; jq -e 'has("alice") | not' /etc/autoxray/devices.json >/dev/null && pass "user devices del all" || fail "del all"

step "Hysteria2 меняет порты (port hopping)"
autoxray hop on 20000-20010 >/dev/null && nft list table inet autoxray_hop >/dev/null 2>&1 && pass "hop on: правила nftables стоят" || fail "hop on"
autoxray hop on 400-500 >/dev/null 2>&1 && fail "hop принял диапазон с 443" || pass "hop отклоняет неверный диапазон"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" -o /tmp/hop.json
jq -e '[.[] | .outbounds[] | select(.protocol == "hysteria") | .streamSettings.finalmask.udp[0]] | length >= 2 and all(.type == "udphop" and .settings.remotePorts == "20000-20010")' /tmp/hop.json >/dev/null && pass "Xray JSON: udphop в Hysteria2 и «Авто»" || { fail "udphop в JSON"; jq -c '.[2].outbounds[0].streamSettings' /tmp/hop.json; }
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.yaml" | jq -e '.proxies[] | select(.type == "hysteria2") | .ports == "20000-20010" and ."hop-interval" == 30' >/dev/null && pass "Clash: ports и hop-interval" || fail "Clash hop"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.sing" | jq -e '.outbounds[] | select(.type == "hysteria2") | .server_ports == ["20000:20010"]' >/dev/null && pass "sing-box: server_ports" || fail "sing-box hop"
autoxray user link alice --plain | grep -q 'hy2://.*mport=20000-20010' && pass "ссылка hy2 с mport" || fail "mport в ссылке"
jq '.[2] | .outbounds |= map(if .tag == "proxy" then .settings.address = "127.0.0.1" | .streamSettings.tlsSettings.certificates = [{usage: "verify", certificateFile: "/tmp/ca/ca.pem"}] else . end)' /tmp/hop.json > /tmp/client-hop.json
check "клиентский Xray принимает конфиг с udphop" xray run -test -c /tmp/client-hop.json
nft reset counters table inet autoxray_hop >/dev/null 2>&1
if client_start /tmp/client-hop.json; then
  out=$(via_proxy ok.txt 2>/tmp/via.err); [ "$out" = TARGET-OK ] && pass "Hysteria2 со сменой портов: трафик идёт" || { fail "трафик с udphop: $out"; tail -n 8 /tmp/client.out; }
  pk=$(nft -j list table inet autoxray_hop | jq '[.nftables[] | .rule? | select(. != null) | .expr[] | .counter? | select(. != null) | .packets] | add')
  [ "${pk:-0}" -gt 0 ] && pass "пакеты шли на порты диапазона ($pk)" || fail "счётчик перенаправления пуст"
else fail "клиент с udphop не стартовал"; fi
client_stop
# смена порта посреди работы: интервал 5 с (минимум Xray), трафик ~16 с, каждый переход виден в счётчике как новый поток
jq '.outbounds[0].streamSettings.finalmask.udp[0].settings.interval = "5"' /tmp/client-hop.json > /tmp/client-hop5.json
nft reset counters table inet autoxray_hop >/dev/null 2>&1
if client_start /tmp/client-hop5.json; then
  okn=0; for _ in $(seq 1 8); do via_proxy ok.txt 2>/dev/null | grep -q TARGET-OK && okn=$((okn + 1)); sleep 2; done
  pk=$(nft -j list table inet autoxray_hop | jq '[.nftables[] | .rule? | select(. != null) | .expr[] | .counter? | select(. != null) | .packets] | add')
  [ "$okn" = 8 ] && [ "${pk:-0}" -ge 3 ] && pass "соединение переживает смену порта (переходов: $pk, запросов: $okn/8)" || { fail "смена порта: переходов $pk, запросов $okn/8"; tail -n 8 /tmp/client.out; }
else fail "клиент с интервалом 5 с не стартовал"; fi
client_stop
autoxray hop off >/dev/null; ! nft list table inet autoxray_hop >/dev/null 2>&1 && pass "hop off: правила сняты" || fail "hop off"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e '[.[] | .outbounds[] | select(.protocol == "hysteria") | .streamSettings.finalmask.udp] | all(. == null)' >/dev/null && pass "hop off: udphop убран из подписки" || fail "udphop остался"

step "Свои маршруты, скрытие профилей, строка статуса, метки"
autoxray route add direct Example.ORG https://site.test/page 203.0.113.0/24 >/dev/null && autoxray route add proxy habr.test >/dev/null && autoxray route add block ads.test >/dev/null && pass "route add принимает домены, адреса страниц и сети" || fail "route add"
autoxray route add direct 'bad domain' >/dev/null 2>&1 && fail "route add принял мусор" || pass "route add отклоняет неверный ввод"
autoxray route add direct 999.1.1.1/8 >/dev/null 2>&1 && fail "route add принял неверный IP" || pass "route add отклоняет неверный IP"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" -o /tmp/sub2.json
jq -e '[.[0].routing.rules[] | select(.outboundTag == "direct") | (.domain // []) + (.ip // [])] | flatten | (index("domain:example.org") != null) and (index("domain:site.test") != null) and (index("203.0.113.0/24") != null)' /tmp/sub2.json >/dev/null && pass "своё direct в Xray-подписке" || fail "route direct в JSON"
jq -e '[.[0].routing.rules[] | select(.outboundTag == "proxy") | .domain[]] | index("domain:habr.test") != null' /tmp/sub2.json >/dev/null && jq -e '[.[0].routing.rules[] | select(.outboundTag == "block") | .domain[]] | index("domain:ads.test") != null' /tmp/sub2.json >/dev/null && pass "свои proxy и block в Xray-подписке" || fail "route proxy/block в JSON"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.yaml" | jq -e '.rules | (index("DOMAIN-SUFFIX,example.org,DIRECT") != null) and (index("IP-CIDR,203.0.113.0/24,DIRECT,no-resolve") != null) and (index("DOMAIN-SUFFIX,ads.test,REJECT") != null)' >/dev/null && pass "те же правила в Clash" || fail "route в Clash"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.sing" | jq -e '(.route.rules | map(select(.action == "reject") | .domain_suffix[]) | index("ads.test") != null) and (.route.rules | map(select(.outbound == "direct" and .ip_cidr != null) | .ip_cidr[]) | index("203.0.113.0/24") != null)' >/dev/null && pass "те же правила в sing-box" || fail "route в sing-box"
autoxray route preset push on >/dev/null; curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.yaml" | jq -e '.rules | index("DOMAIN-SUFFIX,push.apple.com,DIRECT") != null' >/dev/null && pass "preset push: пуш-уведомления напрямую" || fail "preset push"
autoxray route list | sed 's/\x1b\[[0-9;]*m//g' | grep -q 'example.org' && pass "route list показывает правила" || fail "route list"
autoxray route del example.org 203.0.113.0/24 habr.test ads.test >/dev/null; autoxray route preset push off >/dev/null
jq -e '(.routes.direct | length) == 1 and (.routes.proxy | length) == 0 and (.routes.block | length) == 0' /etc/autoxray/state.json >/dev/null && pass "route del убирает правила" || fail "route del: $(jq -c .routes /etc/autoxray/state.json)"
autoxray route del site.test >/dev/null

autoxray user set alice --hide hy2 >/dev/null && curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e 'length == 3 and ([.[].remarks] | map(select(test("HYSTERIA"))) | length == 0)' >/dev/null && pass "--hide hy2: профиль убран из JSON-подписки (остались XHTTP, Vision и «Авто»)" || fail "--hide hy2 в JSON"
autoxray user link alice --plain | grep -q HYSTERIA && fail "--hide hy2: ссылка осталась" || pass "--hide hy2: нет ссылки hy2 (txt, страница, QR)"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.yaml" | jq -e '(.proxies | length) == 2' >/dev/null && pass "--hide hy2: нет в Clash" || fail "--hide hy2 в Clash"
autoxray user set alice --hide xhttp >/dev/null; autoxray user set alice --hide vision >/dev/null 2>&1 && fail "скрыты все протоколы" || pass "нельзя скрыть все протоколы"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e 'length == 1' >/dev/null && pass "один оставшийся профиль без «Авто»" || fail "один профиль"
autoxray user set alice --show all >/dev/null; curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e 'length == 4' >/dev/null && pass "--show all возвращает все профили" || fail "--show all"
grep -q 'hide' <(jq -c '.users[] | select(.name == "alice")' /etc/autoxray/state.json) && ! jq -e '.users[] | select(.name == "alice") | .hide | length > 0' /etc/autoxray/state.json >/dev/null && pass "скрытое очищено" || true

autoxray sub statusnode on >/dev/null
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.txt" | base64 -d | tail -n1 | grep -q '%E2%84%B9' && pass "строка статуса в универсальной подписке" || fail "статус в txt"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e '.[-1].remarks | test("ℹ️.*(Без лимита|Осталось)")' >/dev/null && pass "строка статуса в Xray-подписке" || fail "статус в json"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.yaml" | jq -e '[.proxies[].name] | map(select(test("ℹ️"))) | length == 1' >/dev/null && pass "строка статуса в Clash" || fail "статус в Clash"
autoxray user link alice --plain | grep -q 'ℹ' && fail "строка статуса попала в список ссылок" || pass "в списке ссылок строки статуса нет"
autoxray sub statusnode off >/dev/null; curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" | jq -e 'length == 4' >/dev/null && pass "sub statusnode off убирает строку" || fail "statusnode off"

autoxray user add wk --reset weekly >/dev/null && [ "$(date -d "@$(jq '.users[] | select(.name == "wk") | .next_reset' /etc/autoxray/state.json)" +%u)" = 1 ] && pass "--reset weekly: сброс в ближайший понедельник" || fail "weekly next_reset"
jq '.wk = {up: 500, down: 500}' /etc/autoxray/traffic.json > /tmp/tr.json && cp /tmp/tr.json /etc/autoxray/traffic.json
jq '(.users[] | select(.name == "wk") | .next_reset) = 1' /etc/autoxray/state.json > /tmp/st.json && cp /tmp/st.json /etc/autoxray/state.json && chmod 600 /etc/autoxray/state.json
autoxray collect >/dev/null 2>&1
[ "$(jq '.wk // "нет"' /etc/autoxray/traffic.json)" = '"нет"' ] && [ "$(jq '.users[] | select(.name == "wk") | .next_reset > 1000000000' /etc/autoxray/state.json)" = true ] && pass "weekly: по наступлении срока трафик сброшен и назначен следующий" || fail "weekly сброс"
autoxray user del wk >/dev/null

autoxray user set alice --note "Это <b>мама</b>, оплачено до 1.12" --tags "семья, VIP, vip" >/dev/null
jq -e '.users[] | select(.name == "alice") | (.tags == ["VIP","семья","vip"] or .tags == ["vip","VIP","семья"] or (.tags | length) >= 2) and (.note | startswith("Это"))' /etc/autoxray/state.json >/dev/null && pass "заметка и метки сохранены" || fail "note/tags: $(jq -c '.users[] | select(.name=="alice") | {note,tags}' /etc/autoxray/state.json)"
autoxray user find МАМА | sed 's/\x1b\[[0-9;]*m//g' | grep -q alice && autoxray user list --tag vip | sed 's/\x1b\[[0-9;]*m//g' | grep -q alice && pass "поиск по заметке и метке (без учёта регистра, кириллица)" || fail "поиск"
autoxray user find несуществующее | grep -q 'Никого' && pass "поиск без результата" || fail "поиск пустой"
autoxray user set alice --tags 'bad|tag' >/dev/null 2>&1 && fail "метки с запрещёнными символами приняты" || pass "метки с | отклоняются"
autoxray user set alice --note "" --tags "" >/dev/null

step "Сайт-маскировка: пересоздание и свой сайт"
md5_a=$(md5sum "$WEB/index.html" | cut -d' ' -f1)
autoxray site regenerate >/dev/null && [ "$md5_a" != "$(md5sum "$WEB/index.html" | cut -d' ' -f1)" ] && pass "site regenerate даёт новый сайт" || fail "site regenerate"
mkdir -p /tmp/mysite && echo '<html><body>MYSITE-MARKER</body></html>' > /tmp/mysite/index.html
autoxray site set /tmp/mysite >/dev/null 2>&1 && curl -fsS --max-time 8 "https://$DOMAIN/" | grep -q MYSITE-MARKER && pass "site set: отдаётся свой сайт" || fail "site set"
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" >/dev/null && pass "подписки продолжают работать со своим сайтом" || fail "подписка после site set"
autoxray site status | sed 's/\x1b\[[0-9;]*m//g' | grep -q custom && pass "site status показывает режим custom" || fail "site status"
autoxray site regenerate >/dev/null

step "Server rules: изменение без потери защиты и восстановление настроек"
# Old installations without a policy should preserve the original rendering.
check "CLI status of server policy" autoxray rules status
check "Reject editing invalid domain" bash -c '! autoxray rules block "foo.com;id"'
check "Block one domain on server" autoxray rules block example.org
jq -e '.server_policy.block_domains | index("example.org") != null' /etc/autoxray/state.json >/dev/null \
    && pass "server_policy persisted" || fail "server_policy missing"
check "Xray syntax after rule insertion" xray run -test -c /usr/local/etc/xray/config.json
jq -e '[.routing.rules[] | select(.ruleTag == "ax-policy-block")][0].domain == ["domain:example.org"]' \
    /usr/local/etc/xray/config.json >/dev/null && pass "server block rule is rendered" || fail "block rule missing"
check "Disable advertising filter" autoxray rules set ads off
jq -e '[.routing.rules[] | .domain[]?] | index("geosite:category-ads") == null' \
    /usr/local/etc/xray/config.json >/dev/null && pass "ads filter removed" || fail "ads still blocked"
check "Re-enable advertising filter" autoxray rules set ads on
check "Remove domain override" autoxray rules del example.org
jq -e '.server_policy.block_domains == []' /etc/autoxray/state.json >/dev/null \
    && pass "block override removed" || fail "block override remained"
check "Xray syntax after reverting rules" xray run -test -c /usr/local/etc/xray/config.json
check "Allow one domain on server" autoxray rules allow policy-check.example.com
check "Guarded server route with private and public DNS answers" \
    python3 /opt/autoxray/tests/test-server-rules-xray.py --public-target 93.184.216.34
check "Remove the last allow override" autoxray rules del policy-check.example.com
check "Remove the extra Freedom outbound with the last allow override" \
    jq -e 'all(.outbounds[]; .tag != "ax-policy-direct")' /usr/local/etc/xray/config.json

step "Безопасное обновление: снимок, успешное обновление, откат при сбое"
export AX_TG_API=http://127.0.0.1:1
GOOD_VER="$TEST_MAJOR.0.1"
BAD_HASH_VER="$TEST_MAJOR.0.2"
MISSING_HASH_VER="$TEST_MAJOR.0.3"
NO_SUMS_VER="$TEST_MAJOR.0.4"
FAIL_CHECK_VER="$TEST_MAJOR.0.5"
FAIL_INSTALL_VER="$TEST_MAJOR.0.6"
FAIL_RENDER_VER="$TEST_MAJOR.0.7"
mk_release() { # версия [файл с переопределением функций]
  local dir="/tmp/rel/v$1"
  rm -rf "$dir"; mkdir -p "$dir"; cp -r /opt/autoxray/templates /opt/autoxray/components "$dir/"
  sed "s/^AX_VERSION=\".*\"/AX_VERSION=\"$1\"/" /opt/autoxray/autoxray >"$dir/autoxray"
  if [[ -n ${2:-} ]]; then
    awk -v hook="$2" '/^[[:space:]]*main "\$@"$/ {while ((getline line < hook) > 0) print line} {print}' \
      "$dir/autoxray" >"$dir/autoxray.with-hook" && mv "$dir/autoxray.with-hook" "$dir/autoxray"
  fi
}
export AX_SUMS_BASE=file:///tmp/rel
sums_for() { (cd "/tmp/rel/v$1" && files=$(sed -n '/^RELEASE_FILES=(/,/)/p' autoxray | tr -d '()' | sed 's/^RELEASE_FILES=//' | tr ' ' '\n' | grep -E '^[A-Za-z0-9_./-]+$') && sha256sum $files > FILES.sha256); }
mk_release "$GOOD_VER"; sums_for "$GOOD_VER"
(umask 077; jq '.bot.enabled = true' /etc/autoxray/state.json > /tmp/bot-update-state.json &&
  mv /tmp/bot-update-state.json /etc/autoxray/state.json && printf '%s\n' test-token > /etc/autoxray/bot.token)
touch /run/bot.active; : > /run/systemctl.log
AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$GOOD_VER" >/tmp/upd1.out 2>&1 && [ "$(autoxray version | awk '{print $2}')" = "$GOOD_VER" ] && pass "self-update до $GOOD_VER прошёл проверки" || { fail "self-update"; sed 's/\x1b\[[0-9;]*m//g' /tmp/upd1.out | tail -n 8; }
grep -Eq '^(try-)?restart autoxray-bot$' /run/systemctl.log && pass "self-update перезапускает работающего бота" || fail "бот не перезапущен после self-update"
ls /var/lib/autoxray/snapshots/*-v$ORIG_VER.tar.gz >/dev/null 2>&1 && pass "перед обновлением создан снимок" || fail "снимка нет"
# подмена файла в релизе: суммы не сходятся, обновление отклоняется до любых изменений
mk_release "$BAD_HASH_VER"; sums_for "$BAD_HASH_VER"; echo '<!-- подмена -->' >> "/tmp/rel/v$BAD_HASH_VER/templates/sub.html"
AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$BAD_HASH_VER" >/tmp/upd-tamper.out 2>&1 && fail "обновление с подменённым файлом прошло" || { grep -q 'не совпали' /tmp/upd-tamper.out && [ "$(autoxray version | awk '{print $2}')" = "$GOOD_VER" ] && pass "подменённый файл релиза: обновление отклонено, версия не изменилась" || fail "подмена: $(tail -n 3 /tmp/upd-tamper.out)"; }
mk_release "$MISSING_HASH_VER"; sums_for "$MISSING_HASH_VER"; sed -i '/templates\/sub.html/d' "/tmp/rel/v$MISSING_HASH_VER/FILES.sha256"
AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$MISSING_HASH_VER" >/tmp/upd-incomplete.out 2>&1 && fail "неполный манифест принят" || { grep -q 'Манифест релиза' /tmp/upd-incomplete.out && pass "неполный манифест обновления отклонён" || fail "неполный манифест: другая ошибка"; }
mk_release "$NO_SUMS_VER"; rm -f "/tmp/rel/v$NO_SUMS_VER/FILES.sha256"
AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$NO_SUMS_VER" >/tmp/upd-nosum.out 2>&1 && fail "обновление без контрольных сумм прошло" || { grep -q 'контрольные суммы' /tmp/upd-nosum.out && pass "релиз новее 3.13 без контрольных сумм не ставится" || fail "без сумм: $(tail -n 3 /tmp/upd-nosum.out)"; }
autoxray user add rollbackuser >/dev/null || fail "не удалось создать пользователя для проверки отката"
autoxray sub warn on >/dev/null
rollback_token=$(jq -r '.users[] | select(.name == "rollbackuser").token' /etc/autoxray/state.json)
client_cfg "$rollback_token" 1 127.0.0.1 >/tmp/rollback-client.json
client_start /tmp/rollback-client.json && via_proxy ok.txt >/dev/null && pass "до обновления rollbackuser подключается" || fail "до обновления rollbackuser не подключился"
client_stop

# Model an administrator changing access after the snapshot and before selfcheck fails.
cat >/tmp/rollback-selfcheck.sh <<'SH'
post_update_check() {
  "$AX_BIN" user set rollbackuser --disable >/dev/null || return 1
  "$AX_BIN" sub support @rollback_support >/dev/null || return 1
  "$AX_BIN" bot off >/dev/null || return 1
  sha256sum <"$STATE" >/tmp/rollback-live-state.sha256
  echo 401 >"$AX_ETC/bot.offset"
  jq '.observed.up = 42 | .rollbackuser.up = 42' "$TRAFFIC" >"$TRAFFIC.fixture" && mv "$TRAFFIC.fixture" "$TRAFFIC"
  return 1
}
SH
mk_release "$FAIL_CHECK_VER" /tmp/rollback-selfcheck.sh
sed -i '/^RELEASE_FILES=(/s|(autoxray |(autoxray templates/pr1-extra.html |' "/tmp/rel/v$FAIL_CHECK_VER/autoxray"
printf 'new release file\n' >"/tmp/rel/v$FAIL_CHECK_VER/templates/pr1-extra.html"
printf '\n<!-- changed by the broken release -->\n' >>"/tmp/rel/v$FAIL_CHECK_VER/templates/sub.html"
sums_for "$FAIL_CHECK_VER"
sub_md5=$(md5sum "$WEB/$TOKEN_A.html" | cut -d' ' -f1)
lock_inode=$(stat -c %i /etc/autoxray/.lock)
printf '%s\n' 400 > /etc/autoxray/bot.offset
: > /run/systemctl.log
AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$FAIL_CHECK_VER" >/tmp/upd2.out 2>&1 && fail "сломанное обновление не должно проходить" || pass "сломанное обновление отклонено"
[ "$(autoxray version | awk '{print $2}')" = "$GOOD_VER" ] && pass "после неудачи версия вернулась ($GOOD_VER)" || fail "версия после отката: $(autoxray version)"
if jq -e '.bot.enabled == false' /etc/autoxray/state.json >/dev/null && ! systemctl is-active --quiet autoxray-bot &&
   ! grep -Eq '^(try-)?restart autoxray-bot$' /run/systemctl.log; then
  pass "автооткат оставил бота выключенным после bot off во время обновления"
else
  fail "автооткат запустил выключенного бота"
fi
[ "$(sha256sum </etc/autoxray/state.json)" = "$(cat /tmp/rollback-live-state.sha256)" ] &&
  jq -e 'any(.users[]; .name == "rollbackuser" and .enabled == false)' /etc/autoxray/state.json >/dev/null &&
  pass "после автоотката сохранён state.json с отключённым пользователем" || fail "автооткат изменил актуальный state.json"
check "отключённого пользователя нет в конфиге Xray" jq -e \
  'all(.inbounds[].settings.clients[]?; .email != "rollbackuser")' /usr/local/etc/xray/config.json
if client_start /tmp/rollback-client.json; then
  if curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:10808 http://93.184.216.34:8080/ok.txt >/dev/null 2>&1; then
    fail "после автоотката Xray снова пропускает отключённого пользователя"
  else
    pass "после автоотката Xray отклоняет старые ключи отключённого пользователя"
  fi
else
  fail "после автоотката не запустился клиент для проверки старых ключей"
fi
client_stop
client_cfg "$TOKEN_A" 1 127.0.0.1 >/tmp/rollback-control.json
client_start /tmp/rollback-control.json && via_proxy ok.txt >/dev/null && pass "после автоотката активный пользователь подключается" || fail "после автоотката активный пользователь не подключился"
client_stop
disabled_announce=$(printf '⛔ Доступ отключён' | base64 -w0)
if curl -fsS --max-time 8 -D /tmp/rollback-headers -o /dev/null "https://$DOMAIN/$rollback_token.json" &&
   grep -Fqi "announce: base64:$disabled_announce" /tmp/rollback-headers &&
   grep -Fqi 'support-url: https://t.me/rollback_support' /tmp/rollback-headers &&
   grep -Fqi 'subscription-userinfo: upload=42;' /tmp/rollback-headers; then
  pass "nginx отдаёт актуальные статус доступа, счётчик и ссылку поддержки"
else
  fail "nginx отдаёт заголовки из старого снимка"
fi
curl -fsS --max-time 8 "https://$DOMAIN/$TOKEN_A.json" >/dev/null && pass "после отката подписка работает" || fail "подписка после отката"
[ "$(md5sum "$WEB/$TOKEN_A.html" | cut -d' ' -f1)" = "$sub_md5" ] && pass "после автоотката восстановлена HTML-подписка" || fail "после автоотката осталась HTML-подписка сломанного релиза"
[ ! -e /usr/local/share/autoxray/pr1-extra.html ] && pass "автооткат удалил добавленный релизом файл" || fail "автооткат оставил новый файл"
[ "$(cat /etc/autoxray/bot.offset)" = 401 ] && jq -e '.observed.up == 42' /etc/autoxray/traffic.json >/dev/null && pass "автооткат сохранил изменения рабочих данных после снимка" || fail "автооткат затёр рабочие данные"
printf 'y\n' | autoxray rollback 2 >/tmp/rb.out 2>&1; [ "$(autoxray version | awk '{print $2}')" = "$ORIG_VER" ] && pass "rollback возвращает исходную версию ($ORIG_VER)" || { fail "rollback: $(autoxray version)"; tail -n 5 /tmp/rb.out; }
# Older snapshots included the Telegram offset and the lock inode.
mkdir -p /tmp/legacy-snapshot/etc
mkdir -m 700 /tmp/legacy-snapshot/etc/autoxray
printf '1\n' >/tmp/legacy-snapshot/etc/autoxray/bot.offset
: >/tmp/legacy-snapshot/etc/autoxray/.lock
tar -C /tmp/legacy-snapshot -czf /tmp/legacy-snapshot.tar.gz etc/autoxray
if printf 'y\n' | autoxray rollback /tmp/legacy-snapshot.tar.gz >/tmp/rb-legacy.out 2>&1 &&
   [ "$(cat /etc/autoxray/bot.offset)" = 401 ] && [ "$(stat -c %i /etc/autoxray/.lock)" = "$lock_inode" ]; then
  pass "ручной откат старого снимка сохранил позицию бота и блокировку состояния"
else
  fail "откат старого снимка заменил позицию бота или блокировку"; tail -n 5 /tmp/rb-legacy.out
fi
rm -f /etc/autoxray/bot.offset   # следующий тест использует другой, локальный Telegram API

mk_release "$FAIL_INSTALL_VER"
printf '\n<!-- copied before the injected failure -->\n' >>"/tmp/rel/v$FAIL_INSTALL_VER/templates/sub.html"
sums_for "$FAIL_INSTALL_VER"
mkdir -p /tmp/ax-fail-install
cat >/tmp/ax-fail-install/install <<'SH'
#!/bin/bash
for arg; do
  if [[ $arg == */templates/nginx.conf ]]; then
    touch /tmp/ax-fail-install/triggered
    exit 1
  fi
done
exec /usr/bin/install "$@"
SH
chmod +x /tmp/ax-fail-install/install
template_before=$(sha256sum </usr/local/share/autoxray/sub.html)
if PATH="/tmp/ax-fail-install:$PATH" AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$FAIL_INSTALL_VER" >/tmp/upd-install.out 2>&1; then
  fail "ошибка копирования проигнорирована"
elif [ -e /tmp/ax-fail-install/triggered ] &&
     grep -q 'восстановлено состояние' /tmp/upd-install.out &&
     [ "$(autoxray version)" = "autoxray $ORIG_VER" ] &&
     [ "$(sha256sum </usr/local/share/autoxray/sub.html)" = "$template_before" ]; then
  pass "ошибка при частичной установке вызвала откат уже заменённого шаблона"
else
  fail "не восстановился шаблон после ошибки установки"; tail -n 8 /tmp/upd-install.out
fi

# Инъекция сбоя публикации map: прежний файл остаётся читаемым для nginx -t.
mkdir -p /tmp/ax-fail-render
cat >/tmp/ax-fail-render/mv <<'SH'
#!/bin/bash
if [[ -f /tmp/ax-fail-render/armed && ${*: -1} == /etc/nginx/autoxray-devices.map ]]; then
  touch /tmp/ax-fail-render/triggered
  echo 'injected devices map write failure' >&2
  exit 1
fi
exec /usr/bin/mv "$@"
SH
chmod +x /tmp/ax-fail-render/mv
cat >/tmp/rollback-render-failure.sh <<'SH'
post_update_check() {
  locked st_edit '(.users[] | select(.name == "alice") | .devices) = 1' || return 1
  jq '.alice = {"known-hwid": {ok: true}}' "$DEVICES" >"$DEVICES.fixture" && mv "$DEVICES.fixture" "$DEVICES" || return 1
  touch /tmp/ax-fail-render/armed
  return 1
}
SH
mk_release "$FAIL_RENDER_VER" /tmp/rollback-render-failure.sh; sums_for "$FAIL_RENDER_VER"
if PATH="/tmp/ax-fail-render:$PATH" AX_RAW_BASE=file:///tmp/rel autoxray self-update "v$FAIL_RENDER_VER" >/tmp/upd-render.out 2>&1; then
  fail "ошибка записи карты устройств проигнорирована"
elif [ -e /tmp/ax-fail-render/triggered ] && grep -q 'Откат не удался полностью' /tmp/upd-render.out &&
     [ "$(autoxray version)" = "autoxray $ORIG_VER" ] &&
     jq -e 'any(.users[]; .name == "alice" and .devices == 1)' /etc/autoxray/state.json >/dev/null; then
  pass "сбой записи карты устройств сообщён как неполный откат, версия и пользовательские данные сохранены"
else
  fail "автооткат скрыл ошибку записи карты устройств"; tail -n 8 /tmp/upd-render.out
fi
rm -f /tmp/ax-fail-render/armed
hwid_code() { [ "$(curl -sS --max-time 5 -H "X-HWID: $1" -o /dev/null -w '%{http_code}' "https://$DOMAIN/$TOKEN_A.json")" = "$2" ]; }
if autoxray render >/dev/null && wait_for hwid_code unknown-hwid 403 && hwid_code known-hwid 200; then
  pass "после повторной генерации nginx разрешает известное устройство и отклоняет незарегистрированное"
else
  fail "после повторной генерации nginx не применил лимит устройств"
fi
autoxray user set alice --devices 0 >/dev/null
autoxray user devices alice del all >/dev/null
autoxray bot remove >/dev/null

install_cli

step "Telegram-бот: команды администратора, подтверждения, уведомления (поддельный Telegram API)"
TG=/tmp/tg; rm -rf "$TG"; mkdir -p "$TG"
python3 /opt/autoxray/tests/mock_telegram.py 8081 "$TG" & MOCK=$!
wait_for bash -c 'exec 3<>/dev/tcp/127.0.0.1/8081' 
export AX_TG_API=http://127.0.0.1:8081 AX_TG_POLL=1 AX_TG_TIMEOUT=10
TOK=123456:TESTTOKENTESTTOKENTESTTOKEN12
autoxray bot setup --token "$TOK" --admin 111 >/tmp/bot-setup.out 2>&1 && pass "bot setup: токен принят, администратор добавлен" || { fail "bot setup"; sed 's/\x1b\[[0-9;]*m//g' /tmp/bot-setup.out; }
[ "$(stat -c %a /etc/autoxray/bot.token)" = 600 ] && pass "токен бота хранится с правами 600" || fail "права токена"
jq -e '.bot.enabled == true and .bot.admins == [111]' /etc/autoxray/state.json >/dev/null && pass "в настройках только admin 111" || fail "настройки бота"
grep -q 'ExecStart=.*autoxray bot run' /etc/systemd/system/autoxray-bot.service && pass "создан unit autoxray-bot.service" || fail "unit не создан"
autoxray bot run >/tmp/bot-run.out 2>&1 & BOT=$!
qn=0
tgmsg() { qn=$((qn + 1)); jq -nc --argjson i $qn --argjson f "$1" --arg t "$2" '{update_id: $i, message: {message_id: $i, from: {id: $f, first_name: "T"}, chat: {id: $f, type: "private"}, text: $t}}' >> "$TG/queue.jsonl"; }
tgcb() { qn=$((qn + 1)); jq -nc --argjson i $qn --argjson f "$1" --arg d "$2" '{update_id: $i, callback_query: {id: ("cb" + ($i | tostring)), from: {id: $f}, message: {message_id: 7, chat: {id: $f, type: "private"}}, data: $d}}' >> "$TG/queue.jsonl"; }
sent_has() { for _ in $(seq 1 150); do jq -e --arg p "$1" 'select((.payload.text // "") | test($p))' "$TG/sent.jsonl" >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }
# tg_sync — дождаться, пока бот обработает всё отправленное: обновления идут по очереди, поэтому ответ на /id
# от постороннего 333 (его бот показывает всем) означает, что предыдущие уже обработаны
tg_sync() {
  local n; n=$(jq -s '[.[] | select(.payload.chat_id == 333)] | length' "$TG/sent.jsonl" 2>/dev/null || echo 0)
  tgmsg 333 /id; wait_for bash -c "[ \$(jq -s '[.[] | select(.payload.chat_id == 333)] | length' $TG/sent.jsonl) -gt $n ]"
}
sent_method() { for _ in $(seq 1 150); do jq -e --arg m "$1" 'select(.method == $m)' "$TG/sent.jsonl" >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }

tgmsg 111 /status;  sent_has "autoXRAY" && pass "/status отвечает администратору" || fail "/status"
tgmsg 111 /help; sent_has "autoXRAY $(autoxray version | awk '{print $2}'):" && pass "справка бота показывает версию" || fail "версия в справке"
tgmsg 222 /status;  tgmsg 222 /users; tg_sync
[ "$(jq -s '[.[] | select(.method == "sendMessage" and .payload.chat_id == 222)] | length' "$TG/sent.jsonl")" = 0 ] && pass "постороннему бот не отвечает" || fail "бот ответил постороннему"
tgmsg 222 /id;      sent_has "222" && pass "/id работает у всех и показывает ID" || fail "/id"
sent_kb() { for _ in $(seq 1 150); do jq -e --arg d "$1" 'select(.method == "sendMessage") | .payload.reply_markup.inline_keyboard[][] | select(.callback_data == $d)' "$TG/sent.jsonl" >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }
tgmsg 111 /users;   sent_kb "u:alice" && pass "/users: кнопка пользователя alice" || fail "/users"
tgmsg 111 "/add frank 5 7"; sent_has "создан" && jq -e '.users[] | select(.name == "frank" and .limit == 5368709120 and .expire > 0)' /etc/autoxray/state.json >/dev/null && pass "/add создал frank с лимитом и сроком" || fail "/add frank"
tgmsg 111 "/add bad!name"; sent_has "Имя:" && ! jq -e '.users[] | select(.name == "bad!name")' /etc/autoxray/state.json >/dev/null && pass "неверное имя отклонено" || fail "проверка имени"
tgmsg 111 '/add x;touch /tmp/pwned 1'; tg_sync; [ ! -e /tmp/pwned ] && pass "внедрение команд через аргументы невозможно" || fail "ВНЕДРЕНИЕ КОМАНДЫ"
frank_is() { local _; for _ in $(seq 1 100); do [ "$(jq --arg f "$1" '.users[] | select(.name == "frank") | .[$f]' /etc/autoxray/state.json)" = "$2" ] && return 0; sleep 0.1; done; return 1; }
tgmsg 111 "/limit frank 10"; frank_is limit 10737418240 && pass "/limit меняет лимит" || fail "/limit"
tgcb 111 "u:frank:lim:50"; frank_is limit 53687091200 && pass "кнопка лимита 50 ГБ" || fail "кнопка лимита"
tgcb 111 "u:frank:tog"; frank_is enabled false && pass "кнопка отключения" || fail "кнопка отключения"
tgcb 111 "u:alice:qr"; sent_method sendPhoto && pass "QR отправляется картинкой" || fail "sendPhoto"
jq -r 'select(.method == "sendPhoto") | .payload.raw' "$TG/sent.jsonl" | tr -d '\r' | grep -a -A2 'name="chat_id"' | grep -aqx 111 && pass "QR уходит в чат администратора" || fail "QR отправлен не в тот чат"
tgcb 111 "u:alice:links"; sent_has "vless://" && pass "кнопка «Ссылки» присылает ссылки" || fail "ссылки"
tgcb 111 "u:frank:del"; tg_sync
jq -e '.users[] | select(.name == "frank")' /etc/autoxray/state.json >/dev/null && pass "удаление требует подтверждения (пользователь ещё есть)" || fail "удалился без подтверждения"
tgcb 222 "u:frank:delok"; tg_sync
jq -e '.users[] | select(.name == "frank")' /etc/autoxray/state.json >/dev/null && pass "callback постороннего игнорируется" || fail "посторонний удалил пользователя"
tgcb 111 "u:frank:delok"
wait_for not_user frank && pass "подтверждённое удаление работает" || fail "подтверждённое удаление не сработало"
! pgrep -af "TESTTOKEN" >/dev/null && pass "токен не виден в списке процессов" || fail "токен в аргументах процесса"
! grep -q TESTTOKEN /tmp/bot-run.out && pass "токен не попадает в журнал бота" || fail "токен в журнале"

# отчёт файлом и ссылкой, доверенные адреса, копия настроек
autoxray user add gina --report on >/dev/null 2>&1
tgmsg 111 "/report gina"; sent_has "Куда ходил" && pass "/report присылает текстовую сводку, читаемую прямо в чате" || fail "нет текстовой сводки"
sent_method sendDocument && jq -e 'select(.method == "sendDocument") | select(.payload.filename | test("^report-gina-.*\\.html$"))' "$TG/sent.jsonl" >/dev/null && pass "/report имя присылает html-файл" || fail "/report: файл"
sent_has "/r/" && pass "вместе с файлом приходит ссылка на отчёт" || fail "/report: ссылка"
grep -aq 'gina' /tmp/tg/last-doc.bin && grep -aq '<html' /tmp/tg/last-doc.bin && pass "присланный отчёт самодостаточный html" || fail "содержимое отчёта"
tgmsg 111 "/user gina"; sent_kb "u:gina:repsend" && sent_kb "u:gina:replink" && pass "в карточке пользователя с отчётом сразу кнопки «файлом» и «ссылка»" || fail "кнопки отчёта в карточке"
tgmsg 111 "/user alice"; sent_kb "u:alice:rep" && pass "у выключенного отчёта в карточке кнопка «включить»" || fail "кнопка включения"
tgcb 111 "u:gina:rep"; wait_for bash -c "jq -e 'select(.method == \"editMessageText\") | .payload.reply_markup.inline_keyboard[][] | select(.callback_data == \"u:gina:repsend\")' $TG/sent.jsonl" && pass "кнопка отчёта у включённого: файл, ссылка, выключить" || fail "меню отчёта"
tgcb 111 "u:gina:repsend"; tg_sync
[ "$(jq -s '[.[] | select(.method == "sendDocument")] | length' "$TG/sent.jsonl")" -ge 2 ] && pass "кнопка «Файл HTML» присылает отчёт" || fail "кнопка файла"
autoxray user set gina --report off >/dev/null 2>&1; tgmsg 111 "/report gina"; sent_has "выключен" && pass "для выключенного отчёта бот предлагает включить" || fail "/report выключенного"
autoxray user del gina >/dev/null
tgmsg 111 "/trust alice 203.0.113.0/24"; tg_sync
jq -e '.users[] | select(.name == "alice") | .ip_trust == ["203.0.113.0/24"]' /etc/autoxray/state.json >/dev/null && pass "/trust добавляет доверенную сеть" || fail "/trust"
tgmsg 111 "/trust alice nonsense"; sent_has "Пример: .*trust" && pass "/trust проверяет адрес" || fail "/trust мусор"
tgmsg 111 "/untrust alice all"; tg_sync
tgmsg 111 "/backup"; sent_has "bot backup pass" && pass "/backup без пароля бэкапов ничего не отправляет" || fail "/backup без пароля"
printf 'secret-pass-1\nsecret-pass-1\n' | autoxray bot backup pass >/dev/null 2>&1; [ "$(stat -c %a /etc/autoxray/backup.pass)" = 600 ] && pass "пароль бэкапов задан (права 600)" || fail "backup pass"
rm -f /tmp/tg/last-doc.bin; tgmsg 111 "/backup"
for _ in $(seq 1 200); do [ -s /tmp/tg/last-doc.bin ] && break; sleep 0.1; done
jq -e 'select(.method == "sendDocument") | select(.payload.filename | test("\\.tar\\.gz\\.enc$"))' "$TG/sent.jsonl" >/dev/null 2>&1 && pass "копия приходит файлом .tar.gz.enc" || fail "имя файла копии"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass pass:secret-pass-1 -in /tmp/tg/last-doc.bin 2>/dev/null | tar -tz 2>/dev/null | grep -q 'etc/autoxray/state.json' && pass "/backup присылает архив, он расшифровывается паролем и содержит state.json" || fail "копия в Telegram"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass pass:wrong -in /tmp/tg/last-doc.bin 2>/dev/null | tar -tz >/dev/null 2>&1 && fail "копия открылась неверным паролем" || pass "с неверным паролем копия не открывается"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass pass:secret-pass-1 -in /tmp/tg/last-doc.bin 2>/dev/null | tar -tz 2>/dev/null | grep -q 'backup.pass' && fail "пароль бэкапов попал в архив" || pass "пароль бэкапов в архив не попадает"
autoxray bot backup on >/dev/null; rm -f /etc/autoxray/.backup-sent
n_docs=$(jq -s '[.[] | select(.method == "sendDocument")] | length' "$TG/sent.jsonl"); autoxray collect >/dev/null 2>&1
for _ in $(seq 1 200); do [ "$(jq -s '[.[] | select(.method == "sendDocument")] | length' "$TG/sent.jsonl")" -gt "$n_docs" ] && break; sleep 0.1; done
[ "$(jq -s '[.[] | select(.method == "sendDocument")] | length' "$TG/sent.jsonl")" -gt "$n_docs" ] && pass "еженедельная копия уходит из collect" || fail "еженедельная копия"
autoxray collect >/dev/null 2>&1; sleep 1
[ "$(jq -s '[.[] | select(.method == "sendDocument")] | length' "$TG/sent.jsonl")" -le "$((n_docs + 1))" ] && pass "повторно в ту же неделю копия не отправляется" || fail "копия отправлена дважды"
autoxray bot backup off >/dev/null

# режим клиента: приглашение, привязка Telegram, свои данные, чужое недоступно
sent_to() { local i; for i in $(seq 1 100); do jq -e --argjson c "$1" --arg p "$2" 'select(.payload.chat_id == $c and ((.payload.text // "") | test($p)))' "$TG/sent.jsonl" >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }
tgmsg 111 "/invite alice"; sent_has "t.me/axtest_bot\\?start=" && pass "/invite присылает ссылку-приглашение" || fail "/invite"
CODE=$(jq -r '.users[] | select(.name == "alice") | .invite.code' /etc/autoxray/state.json); [ ${#CODE} = 16 ] && pass "код приглашения 16 символов, срок 7 дней" || fail "код: $CODE"
tgmsg 555 "/start $CODE"; sent_to 555 "подключены как.*alice" && jq -e '.users[] | select(.name == "alice") | .tg == 555 and (.invite == null)' /etc/autoxray/state.json >/dev/null && pass "клиент привязал Telegram по приглашению, код израсходован" || fail "привязка по приглашению"
sent_to 111 "alice.*привязал" && pass "администратор уведомлён о привязке" || fail "уведомление о привязке"
tgmsg 666 "/start $CODE"; sent_to 666 "недействительно" && pass "повторное использование приглашения отклоняется" || fail "повторный код"
tgmsg 555 "/me"; sent_to 555 "Использовано" && pass "клиент видит свой трафик и срок" || fail "/me клиента"
tgmsg 555 "/link"; sent_to 555 "vless://" && pass "клиент получает свои ссылки" || fail "/link клиента"
tgcb 555 "c:qr"; sent_method sendPhoto && pass "кнопка QR у клиента" || fail "QR клиента"
# устройства: клиент видит свои и удаляет; удалить чужое через u:...:devdel он не может
echo '{"alice":{"hw-a":{"os":"iOS","ver":"18","model":"iPhone 15","app":"Happ/2","ip":"1.2.3.4","first":1,"last":9999999999,"ok":true},"hw-b":{"os":"Android","ver":"14","model":"Pixel 8","app":"Happ/2","ip":"1.2.3.5","first":2,"last":9999999999,"ok":true}}}' > /etc/autoxray/devices.json
tgmsg 555 "/devices"; sent_to 555 "Устройства alice[\s\S]*iPhone 15[\s\S]*Pixel 8" && pass "клиент видит свои устройства" || fail "/devices клиента"
tgcb 555 "u:alice:devdel:1"; tg_sync; jq -e '.alice | has("hw-a")' /etc/autoxray/devices.json >/dev/null && pass "админская кнопка удаления устройства клиентом не работает" || fail "клиент удалил устройство админской кнопкой"
tgcb 555 "c:devdel:1"; tg_sync; jq -e '(.alice | keys) == ["hw-b"]' /etc/autoxray/devices.json >/dev/null && pass "клиент удаляет своё устройство" || fail "удаление устройства клиентом: $(jq -c . /etc/autoxray/devices.json)"
tgmsg 111 "/devices alice 2"; tg_sync; jq -e '.users[] | select(.name == "alice") | .devices == 2' /etc/autoxray/state.json >/dev/null && sent_has "лимит: 2" && pass "/devices имя N у администратора задаёт лимит" || fail "/devices администратора"
tgcb 111 "u:alice:devlim:0"; tg_sync; jq -e '.users[] | select(.name == "alice") | .devices == 0' /etc/autoxray/state.json >/dev/null && pass "кнопка «∞» снимает лимит устройств" || fail "devlim"
echo '{}' > /etc/autoxray/devices.json
tgmsg 555 "/users"; tgmsg 555 "/del alice"; tgmsg 555 "/add hacker"; tg_sync
[ "$(jq -s '[.[] | select(.method == "sendMessage" and .payload.chat_id == 555 and ((.payload.text // "") | test("Пользователи|создан")))] | length' "$TG/sent.jsonl")" = 0 ] && jq -e '.users[] | select(.name == "alice")' /etc/autoxray/state.json >/dev/null && ! jq -e '.users[] | select(.name == "hacker")' /etc/autoxray/state.json >/dev/null && pass "клиент не может управлять сервером (/users, /del, /add игнорируются)" || fail "клиент получил админские права"
tgcb 555 "u:alice:del"; tgcb 555 "u:alice:delok"; tg_sync; jq -e '.users[] | select(.name == "alice")' /etc/autoxray/state.json >/dev/null && pass "админские кнопки клиентом не работают" || fail "клиент удалил пользователя кнопкой"
for i in 1 2 3 4 5 6 7; do tgmsg 777 "/start AAAAAAAAAAAAAAA$i"; done; tg_sync
[ "$(jq -s '[.[] | select(.method == "sendMessage" and .payload.chat_id == 777)] | length' "$TG/sent.jsonl")" = 5 ] && pass "после пяти неверных кодов за час бот молчит" || fail "ограничение неверных кодов: $(jq -s '[.[] | select(.payload.chat_id == 777)] | length' "$TG/sent.jsonl")"
tgmsg 111 "/broadcast Завтра с 02:00 до 03:00 возможны <перебои>"; sent_has "Отправить 1 клиент" && pass "рассылка: сначала подтверждение с числом получателей" || fail "рассылка: подтверждение"
tgcb 111 "bc:ok"; sent_to 555 "Сообщение от администратора[\\s\\S]*&lt;перебои&gt;" && pass "рассылка дошла клиенту, текст экранирован" || fail "рассылка"
tgmsg 111 "/note alice Это мама, оплачено до 1.12"; tgmsg 111 "/tags alice семья,vip"; tgmsg 111 "/hide alice hy2"; tg_sync
jq -e '.users[] | select(.name == "alice") | .note == "Это мама, оплачено до 1.12" and (.tags | length) == 2 and .hide == ["hy2"]' /etc/autoxray/state.json >/dev/null && pass "/note, /tags, /hide из бота" || fail "заметки из бота: $(jq -c '.users[] | select(.name=="alice") | {note,tags,hide}' /etc/autoxray/state.json)"
tgmsg 111 "/user alice"; sent_has "Telegram привязан" && sent_has "семья" && sent_has "скрыто: hy2" && pass "карточка показывает привязку, метки, скрытое и заметку" || fail "карточка пользователя"
tgmsg 111 "/find мама"; sent_has "alice" && pass "/find по заметке" || fail "/find"
tgmsg 111 "/show alice all"; tgmsg 111 "/unlink alice"; tg_sync
jq -e '.users[] | select(.name == "alice") | (.tg == null) and ((.hide // []) | length == 0)' /etc/autoxray/state.json >/dev/null && pass "/show all и /unlink" || fail "unlink"
autoxray user set alice --note "" --tags "" >/dev/null

# уведомления: у пользователя заканчивается лимит
autoxray user add hank --limit 1 >/dev/null
autoxray collect >/dev/null 2>&1          # первая проверка запоминает статусы (hank активен)
jq '.hank = {up: 2000000000, down: 2000000000}' /etc/autoxray/traffic.json > /tmp/tr.json && cp /tmp/tr.json /etc/autoxray/traffic.json
autoxray collect >/dev/null 2>&1          # лимит превышен: приходит уведомление
sent_has "hank.*лимит" && pass "уведомление: исчерпан лимит трафика" || fail "уведомление о лимите"
# первое подключение, 80% лимита, срок заканчивается
autoxray user add kim >/dev/null; autoxray user add ivy --limit 10 >/dev/null; autoxray user add jay --days 2 >/dev/null
jq '(.users[] | select(.name == "ivy") | .tg) = 556 | (.users[] | select(.name == "jay") | .tg) = 557' /etc/autoxray/state.json > /tmp/st.json && cp /tmp/st.json /etc/autoxray/state.json && chmod 600 /etc/autoxray/state.json
jq '.kim = {up: 1000, down: 0} | .ivy = {up: 9000000000, down: 0}' /etc/autoxray/traffic.json > /tmp/tr.json && cp /tmp/tr.json /etc/autoxray/traffic.json
autoxray collect >/dev/null 2>&1
sent_has "kim.*первое подключение" && [ "$(jq '.users[] | select(.name == "kim") | .first_seen > 0' /etc/autoxray/state.json)" = true ] && pass "уведомление о первом подключении" || fail "первое подключение"
jq -e 'select((.payload.text // "") | test("alice.*первое подключение"))' "$TG/sent.jsonl" >/dev/null 2>&1 && fail "alice (давно подключалась) получила уведомление о первом подключении" || pass "о давних пользователях «первое подключение» не приходит"
sent_has "ivy.*израсходовано 8[0-9]% лимита" && pass "предупреждение: израсходовано 80% лимита" || fail "предупреждение о 80%"
sent_has "jay.*срок заканчивается" && pass "предупреждение: срок заканчивается" || fail "предупреждение о сроке"
sent_to 556 "Израсходовано 8[0-9]% трафика" && sent_to 557 "Срок доступа заканчивается" && pass "те же предупреждения получает сам клиент" || fail "предупреждения клиенту"
autoxray collect >/dev/null 2>&1; sleep 1
[ "$(jq -s '[.[] | select(.method == "sendMessage" and ((.payload.text // "") | test("ivy.*израсходовано")))] | length' "$TG/sent.jsonl")" = 1 ] && pass "предупреждение приходит один раз" || fail "предупреждение продублировано"
autoxray user del kim >/dev/null; autoxray user del ivy >/dev/null; autoxray user del jay >/dev/null

# попытки торрента через сервер (клиент без правила «торрент напрямую», как у сырой ссылки в роутере)
autoxray torrent alert on >/dev/null
TOKEN_A=$(jq -r '.users[] | select(.name=="alice").token' /etc/autoxray/state.json)
client_cfg "$TOKEN_A" 1 127.0.0.1 | jq 'del(.routing.rules[] | select(.protocol == ["bittorrent"]))' > /tmp/c-bt.json
client_start /tmp/c-bt.json
: > /var/log/xray/access.log
python3 - <<'PY'
import socket, struct
s = socket.create_connection(("127.0.0.1", 10808), timeout=8)
s.sendall(b"\x05\x01\x00"); s.recv(2)
s.sendall(b"\x05\x01\x00\x01" + socket.inet_aton("93.184.216.34") + struct.pack(">H", 8080)); s.recv(10)
s.sendall(b"\x13BitTorrent protocol" + b"\x00" * 8 + b"A" * 40)
s.settimeout(5)
try: s.recv(100)
except Exception: pass
PY
client_stop
autoxray ipwatch >/tmp/ipw.out 2>&1
sent_has "alice.*торрент" && pass "попытка торрента заблокирована, администратор уведомлён" || { fail "уведомление о торренте"; cat /tmp/ipw.out; }
autoxray torrent alert off >/dev/null; [ "$(jq -r .log.loglevel /usr/local/etc/xray/config.json)" = none ] && pass "torrent alert off: журнал доступа снова выключен" || fail "лог после torrent alert off"
autoxray bot test >/dev/null 2>&1; sent_has "Проверка уведомлений" && pass "bot test присылает уведомление администратору" || fail "bot test"
autoxray user del hank >/dev/null
touch /usr/local/bin/autoxray      # скрипт «обновили»: бот обязан сам выйти, чтобы systemd поднял его на новом коде
for _ in $(seq 1 200); do kill -0 "$BOT" 2>/dev/null || break; sleep 0.1; done
kill -0 "$BOT" 2>/dev/null && fail "бот не перезапустился после замены скрипта" || pass "бот сам выходит на перезапуск, если скрипт обновили"
grep -q 'скрипт обновлён' /tmp/bot-run.out || fail "в журнале бота нет сообщения об обновлении"
kill "$BOT" 2>/dev/null; wait "$BOT" 2>/dev/null
autoxray bot setup --token 123456:BADTOKENBADTOKENBADTOKEN99 --admin 111 >/dev/null 2>&1 && fail "bot setup принял отозванный токен" \
  || { grep -q TESTTOKEN /etc/autoxray/bot.token && pass "неудачный bot setup не трогает рабочий токен" || fail "рабочий токен потерян"; }
autoxray bot remove >/dev/null 2>&1; [ ! -e /etc/autoxray/bot.token ] && pass "bot remove удаляет токен" || fail "токен остался"
kill "$MOCK" 2>/dev/null; unset AX_TG_API AX_TG_POLL AX_TG_TIMEOUT

step "Бэкап и повторный render идемпотентен"
autoxray backup /tmp/bk.tar.gz >/dev/null && check "бэкап создан" test -s /tmp/bk.tar.gz
check "restore --check принимает резервную копию" autoxray restore --check /tmp/bk.tar.gz
cp /etc/autoxray/state.json /tmp/restore-before.json
check "restore восстанавливает и проверяет подписку" autoxray restore --yes /tmp/bk.tar.gz
check "restore сохраняет данные пользователей" cmp /tmp/restore-before.json /etc/autoxray/state.json
cat >/tmp/restore-fail-curl <<'SH'
#!/bin/bash
exit 1
SH
chmod +x /tmp/restore-fail-curl
autoxray fingerprint safari >/dev/null
cp /etc/autoxray/state.json /tmp/restore-previous.json
AX_CURL=/tmp/restore-fail-curl autoxray restore --yes /tmp/bk.tar.gz >/tmp/restore-failure.log 2>&1 &&
  fail "restore сообщил об успехе при неработающей подписке" ||
  { cmp -s /tmp/restore-previous.json /etc/autoxray/state.json && pass "restore вернул предыдущее состояние при сбое проверки" ||
    { fail "restore не вернул предыдущие файлы"; tail -n 20 /tmp/restore-failure.log; }; }

step "Проверка подписки по User-Agent и реальная передача через профили"
sub_rc=0
AX_DIAG_TARGET=http://93.184.216.34:8080/generate_204 AX_DIAG_CA=/tmp/ca/ca.pem autoxray sub check alice >/tmp/sub-check.log 2>&1 || sub_rc=$?
if [[ $sub_rc == 1 ]] || ! grep -Eq 'xhttp.* · ok' /tmp/sub-check.log || ! grep -Eq 'raw.* · ok' /tmp/sub-check.log || ! grep -Eq 'hysteria.* · ok' /tmp/sub-check.log; then
  fail "sub check: транспорт или выдача по User-Agent"; cat /tmp/sub-check.log
else pass "sub check: выдача и соединение через XHTTP, Vision и Hysteria2"; fi

md5_before=$(md5sum /usr/local/etc/xray/config.json | cut -d' ' -f1)
autoxray render
[ "$md5_before" = "$(md5sum /usr/local/etc/xray/config.json | cut -d' ' -f1)" ] && pass "повторный render ничего не меняет" || fail "render не идемпотентен (dummy-ключи?)"

finish
