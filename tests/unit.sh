#!/bin/bash
# Юнит-тесты чистых функций autoxray (без установки Xray, nginx, сети).
# Запуск: bash tests/unit.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

ok_test() { PASS=$((PASS + 1)); echo "  ✅ $1"; }
fail_test() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }

# Зависимости
command -v jq >/dev/null 2>&1 || { echo "jq не установлен — тесты не могут работать"; exit 1; }

# Подключаем autoxray, но не запускаем main (защита AX_UNIT_TEST)
AX_UNIT_TEST=1 source "$SCRIPT_DIR/autoxray"

# -------------------------------------------------------- route_norm
echo "== route_norm: домены, IPv4, IPv6 =="

check_route() { local desc="$1" input="$2" expected="$3"; local r; r=$(route_norm "$input" 2>/dev/null); local rc=$?; if [[ $rc -eq 0 && "$r" == "$expected" ]]; then ok_test "$desc → $r"; else fail_test "$desc (ожидалось '$expected', получено '$r', код $rc)"; fi; }
check_route_fail() { local desc="$1" input="$2"; local r; r=$(route_norm "$input" 2>/dev/null); local rc=$?; if [[ $rc -ne 0 ]]; then ok_test "$desc → ошибка"; else fail_test "$desc (должен быть ошибкой, получено '$r')"; fi; }

check_route "example.com" "example.com" "example.com"
check_route "HTTPS URL" "  HTTPs://Sub.DOMAIN.Path/Page  " "sub.domain.path"
check_route "IPv4" "1.2.3.4" "1.2.3.4"
check_route "IPv4 сеть /8" "10.0.0.0/8" "10.0.0.0/8"
check_route "IPv6" "2001:db8::1" "2001:db8::1"
check_route "IPv6 сеть /32" "2001:db8::/32" "2001:db8::/32"
check_route "punycode" "xn--p1ai" "xn--p1ai"
check_route_fail "недомен" "недомен"
check_route_fail "плохой IPv4" "1.2.3.999"

# -------------------------------------------------------- valid_trust
echo "== valid_trust: IP и сети =="

check_valid() { local desc="$1" input="$2"; if valid_trust "$input" 2>/dev/null; then ok_test "$desc валиден"; else fail_test "$desc должен быть валидным"; fi; }
check_valid_fail() { local desc="$1" input="$2"; if valid_trust "$input" 2>/dev/null; then fail_test "$desc не должен быть валидным"; else ok_test "$desc → ошибка"; fi; }

check_valid "IPv4" "1.2.3.4"
check_valid "IPv4 /8" "10.0.0.0/8"
check_valid "IPv4 /32" "255.255.255.255/32"
check_valid_fail "IPv4 /7" "1.2.3.4/7"
check_valid_fail "IPv4 /33" "1.2.3.4/33"
check_valid "IPv6" "2001:db8::1"
check_valid "IPv6 /32" "2001:db8::/32"
check_valid "IPv6 /128" "2001:db8::/128"
check_valid_fail "IPv6 /7" "2001:db8::/7"
check_valid_fail "IPv6 /129" "2001:db8::/129"
check_valid_fail "чепуха" "not.an.ip"

# -------------------------------------------------------- ip62hexa
echo "== ip62hexa: сокращение :: =="

check_hex() { local desc="$1" input="$2" expected="$3"; local h; h=$(ip62hexa "$input"); if [[ "$h" == "$expected" ]]; then ok_test "$desc → $h"; else fail_test "$desc (ожидалось '$expected', получено '$h')"; fi; }

check_hex "::1" "::1" "00000000000000000000000000000001"
check_hex "2001:db8::1" "2001:db8::1" "20010db8000000000000000000000001"
check_hex "fe80::1 prefix" "fe80::1" "fe800000000000000000000000000001"
h32=$(ip62hexa "2001:db8:85a3::8a2e:370:7334"); [[ ${#h32} -eq 32 ]] && ok_test "длина 32 hex → ${#h32}" || fail_test "длина ${#h32}"

# -------------------------------------------------------- ip_in
echo "== ip_in: IPv4 и IPv6 в списках =="

check_ipin() { local desc="$1" ip="$2" ip_list="$3"; if ip_in "$ip" "$ip_list"; then ok_test "$desc"; else fail_test "$desc"; fi; }
check_ipin_fail() { local desc="$1" ip="$2" ip_list="$3"; if ip_in "$ip" "$ip_list" 2>/dev/null; then fail_test "$desc не должен совпадать"; else ok_test "$desc → не в списке"; fi; }

check_ipin "IPv4 в сети /8" "10.0.0.5" "10.0.0.0/8 192.168.0.0/16"
check_ipin_fail "IPv4 не в сети" "192.168.1.1" "10.0.0.0/8"
check_ipin "IPv6 в сети /32" "2001:db8::42" "2001:db8::/32"
check_ipin_fail "IPv6 другая сеть" "2001:db9::1" "2001:db8::/32"
check_ipin "IPv6 точное совпадение" "::1" "::1 2001:db8::/32"
check_ipin "IPv6 в сети /48" "2001:db8:1234::1" "2001:db8:1234::/48"

# -------------------------------------------------------- ver_gt
echo "== ver_gt: сравнение версий =="

check_ver() { local desc="$1" a="$2" b="$3"; if ver_gt "$a" "$b"; then ok_test "$desc"; else fail_test "$desc"; fi; }
check_ver_fail() { local desc="$1" a="$2" b="$3"; if ver_gt "$a" "$b" 2>/dev/null; then fail_test "$desc не должен быть больше"; else ok_test "$desc → не больше"; fi; }

check_ver "26.10.31 > 26.10.30" "26.10.31" "26.10.30"
check_ver_fail "равные версии" "1.2.3" "1.2.3"
check_ver "v1.0.0 > 0.9.9" "v1.0.0" "0.9.9"
check_ver_fail "1.0 не больше 1.0.1" "1.0" "1.0.1"

# -------------------------------------------------------- days_left
echo "== days_left =="

now_ts=1700000000
date() { printf '%s\n' "$now_ts"; }
dl=$(days_left $((now_ts + 86400))); [[ "$dl" == "1" ]] && ok_test "завтра → $dl" || fail_test "завтра → $dl ($dl)"
dl=$(days_left "$now_ts"); [[ "$dl" == "0" ]] && ok_test "сейчас → $dl" || fail_test "сейчас → $dl ($dl)"
unset -f date

# -------------------------------------------------------- parse_vless
echo "== parse_vless: vless:// ссылки =="

j=$(parse_vless "vless://f47ac10b-58cc-4372-a567-0e02b2c3d479@example.com:443?security=tls&type=xhttp&path=/xh#Мой узел" 2>/dev/null) || { fail_test "parse_vless не вернул JSON"; j="{}"; }
name=$(jq -r '.name' <<<"$j"); [[ "$name" == "Мой узел" ]] && ok_test "имя узла → $name" || fail_test "имя узла → $name (получено: $name)"
uuid=$(jq -r '.uuid' <<<"$j"); [[ "$uuid" == "f47ac10b-58cc-4372-a567-0e02b2c3d479" ]] && ok_test "UUID → $uuid" || fail_test "UUID → $uuid (получено: $uuid)"
addr=$(jq -r '.addr' <<<"$j"); [[ "$addr" == "example.com" ]] && ok_test "адрес → $addr" || fail_test "адрес → $addr (получено: $addr)"
port=$(jq -r '.port' <<<"$j"); [[ "$port" == "443" ]] && ok_test "порт → $port" || fail_test "порт → $port (получено: $port)"
sec=$(jq -r '.security' <<<"$j"); [[ "$sec" == "tls" ]] && ok_test "security → $sec" || fail_test "security → $sec (получено: $sec)"
parse_vless "not-a-vless-url" 2>/dev/null && fail_test "не vless ссылка должна быть ошибкой" || ok_test "не vless → ошибка"

# -------------------------------------------------------- urldecode
echo "== urldecode =="

d=$(urldecode "hello%20world"); [[ "$d" == "hello world" ]] && ok_test "urldecode → $d" || fail_test "urldecode → $d"
d=$(urldecode "%D0%9F%D1%80%D0%B8%D0%B2%D0%B5%D1%82"); [[ "$d" == "Привет" ]] && ok_test "urldecode UTF-8 → $d" || fail_test "urldecode UTF-8 → $d"

# -------------------------------------------------------- hop_range
echo "== hop_range (из state, если есть) =="
if [[ -f /etc/autoxray/state.json ]]; then
  r=$(hop_range); ok_test "hop_range → $r"
else
  echo "  ⏭ state.json нет, пропускаем hop_range"
fi

# -------------------------------------------------------- next_reset_ts
echo "== next_reset_ts =="

nr=$(next_reset_ts monthly); [[ $nr -gt $(date +%s) ]] && ok_test "monthly → $nr" || fail_test "monthly"
nr=$(next_reset_ts weekly); [[ $nr -gt $(date +%s) ]] && ok_test "weekly → $nr" || fail_test "weekly"
nr=$(next_reset_ts never); [[ "$nr" == "0" ]] && ok_test "never → $nr" || fail_test "never → $nr"

# -------------------------------------------------------- report_parse (фильтрация шума и IPv6)
echo "== report_parse: фильтрация DNS/DoH/NTP/проверок сети и IPv6 =="

rp_log=$(cat <<'LOG'
2026/12/16 10:00:01.0 from 10.0.0.1:1001 accepted udp:8.8.8.8:53 [in >> direct] email: u1
2026/12/16 10:00:02.0 from 10.0.0.1:1002 accepted tcp:dns.google:443 [in >> direct] email: u1
2026/12/16 10:00:03.0 from 10.0.0.1:1003 accepted tcp:cloudflare-dns.com:443 [in >> direct] email: u1
2026/12/16 10:00:04.0 from 10.0.0.1:1004 accepted tcp:1.1.1.1:853 [in >> direct] email: u1
2026/12/16 10:00:05.0 from 10.0.0.1:1005 accepted udp:[2606:4700:4700::1111]:443 [in >> direct] email: u1
2026/12/16 10:00:06.0 from 10.0.0.1:1006 accepted udp:pool.ntp.org:123 [in >> direct] email: u1
2026/12/16 10:00:07.0 from 10.0.0.1:1007 accepted tcp:connectivitycheck.gstatic.com:80 [in >> direct] email: u1
2026/12/16 10:00:08.0 from 10.0.0.1:1008 accepted tcp:example.com:443 [in >> direct] email: u1
2026/12/16 10:00:09.0 from [2001:db8::9]:55555 accepted tcp:[2001:db8::5]:443 [in >> block-bt] email: u1
2026/12/16 10:00:10.0 from 10.0.0.1:1010 accepted tcp:telemetry.example.net:443 [in >> direct] email: u1
LOG
)

rp_flt=$(report_parse 1 "telemetry.example.net" 1 <<<"$rp_log")
[[ $rp_flt == *"example.com"* ]] && ok_test "example.com сохранён" || fail_test "example.com пропал"
[[ $rp_flt == *"2001:db8::5"$'\t'"443"$'\t'"block-bt"* ]] && ok_test "IPv6 host/port и block-bt разобраны" || fail_test "IPv6/block-bt: $rp_flt"
[[ $rp_flt != *"dns.google"* && $rp_flt != *"1.1.1.1"* && $rp_flt != *"8.8.8.8"* && $rp_flt != *"pool.ntp.org"* && $rp_flt != *"connectivitycheck.gstatic.com"* && $rp_flt != *"telemetry.example.net"* ]] \
  && ok_test "DNS/DoH/NTP/проверки сети/extra отфильтрованы" || fail_test "шум остался: $rp_flt"
[[ $rp_flt == *$'\t'"-1"$'\t\t\t\t\t'"8"$'\t\t'* ]] && ok_test "счётчик скрытых строк = 8" || fail_test "счётчик скрытых строк: $rp_flt"

rp_raw=$(report_parse 0 "" 0 <<<"$rp_log")
[[ $rp_raw == *"dns.google"* && $rp_raw == *"8.8.8.8"* ]] && ok_test "flt=0 сохраняет весь трафик" || fail_test "flt=0 сломан"

rp_empty=$(mktemp)
echo '{}' >"$rp_empty"
rp_json=$(jq -Rn --slurpfile old "$rp_empty" "$REPORT_MERGE_JQ" <<<"$rp_flt")
rm -f "$rp_empty"
jq -e '.total == 2 and .blocked == 1 and .filtered == 8 and .out["block-bt"] == 1 and .hd["example.com"].f == "10:00:08.0" and .hd["example.com"].h["10"] == 1 and .hd["example.com"].s["10.0.0.1"].n == 1' <<<"$rp_json" >/dev/null \
  && ok_test "REPORT_MERGE_JQ: total=2, blocked=1 (block-bt), filtered=8, hd" || fail_test "REPORT_MERGE_JQ: $rp_json"
rp_gg=$(report_parse 1 "" 1 <<<'2026/12/18 10:00:00.0 from 10.0.0.1:1111 accepted tcp:www.google.com:443 [in >> direct] email: u1')
[[ $rp_gg != *"www.google.com"* && $rp_gg == *$'\t'"-1"$'\t\t\t\t\t'"1"$'\t\t'* ]] \
  && ok_test "report_parse: www.google.com отфильтрован по умолчанию" || fail_test "www.google.com filter: $rp_gg"
rp_dbdir=$(mktemp -d)
REPORT_DATA="$rp_dbdir"
report_db_ingest <<<"$rp_flt"
rp_db_cnt=$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT SUM(cnt) FROM visits WHERE host=\"example.com\"").fetchone()[0])' "$REPORT_DATA/reports.db")
[[ $rp_db_cnt == "1" ]] && ok_test "report_db_ingest: запись в SQLite reports.db" || fail_test "report_db_ingest: $rp_db_cnt"
rp_db_meta=$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT SUM(filtered) FROM daily_meta WHERE user=\"u1\"").fetchone()[0])' "$REPORT_DATA/reports.db")
[[ $rp_db_meta == "8" ]] && ok_test "report_db_ingest: запись счётчика filtered в daily_meta" || fail_test "report_db_ingest meta: $rp_db_meta"

# Проверка report_ingest -> только SQLite (без суточных JSON), report_data, миграция legacy JSON, prune и purge
rp_st_bak="${STATE:-}"
STATE="$rp_dbdir/state.json"
cat >"$STATE" <<'JSON'
{"reports":{"keep_days":30,"filter_noise":true,"noise_exclude":["telemetry.example.net"]},"users":[{"name":"u1","enabled":true,"report":true},{"name":"u2","enabled":true,"report":false}]}
JSON
rp_log_file="$rp_dbdir/acc.log"
printf '%s\n' "$rp_log" >"$rp_log_file"
printf '2026/12/18 10:00:08.0 from 10.0.0.2:1111 accepted tcp:hidden.example.com:443 [in >> direct] email: u2\n' >>"$rp_log_file"
rm -f "$REPORT_DATA/reports.db"
report_ingest "$rp_log_file"
[[ -s $REPORT_DATA/reports.db && ! -e $REPORT_DATA/u1 ]] \
  && ok_test "report_ingest: пишет только в SQLite reports.db без создания суточных JSON" || fail_test "report_ingest created JSON or missed db"
rp_u2_cnt=$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM visits WHERE user=\"u2\"").fetchone()[0])' "$REPORT_DATA/reports.db")
[[ $rp_u2_cnt == "0" ]] && ok_test "report_ingest: пропускает пользователей с выключенным отчётом" || fail_test "report_ingest u2=$rp_u2_cnt"

rp_exp=$(report_data u1)
jq -e 'length == 1 and .[0].total == 2 and .[0].blocked == 1 and .[0].filtered == 8 and (.[0].hours | length == 24) and .[0].hosts["example.com"] == 1 and .[0].hd["example.com"].s["10.0.0.1"].n == 1 and .[0].hs["10"]["10.0.0.1"].n == 1' <<<"$rp_exp" >/dev/null \
  && ok_test "report_data: экспорт дня из SQLite в формате report.html" || fail_test "report_data export: $rp_exp"

# Миграция legacy JSON: старый день -> legacy_days; день уже в visits -> не дублируется
mkdir -p "$REPORT_DATA/u1"
echo '{"date":"2026-12-01","total":5,"blocked":1,"filtered":2,"hours":[0,0,0,0,0,0,0,0,0,0,5,0,0,0,0,0,0,0,0,0,0,0,0,0],"hosts":{"legacy.test":5},"ports":{"443":5},"out":{"direct":5},"src":{"10.0.0.9":{"n":5,"first":"10:00:00","last":"10:01:00","hosts":{"legacy.test":5}}}}' >"$REPORT_DATA/u1/2026-12-01.json"
echo '{"date":"2026-12-16","total":99,"hosts":{"dup.test":99}}' >"$REPORT_DATA/u1/2026-12-16.json"
rp_exp2=$(report_data u1)
[[ ! -e $REPORT_DATA/u1/2026-12-01.json && ! -e $REPORT_DATA/u1/2026-12-16.json ]] \
  && ok_test "report_db_migrate_json: мигрировал и удалил старые JSON" || fail_test "report_db_migrate_json left json"
jq -e 'length == 2 and (map(select(.date == "2026-12-01"))[0].hosts["legacy.test"] == 5) and (map(select(.date == "2026-12-16"))[0].total == 2)' <<<"$rp_exp2" >/dev/null \
  && ok_test "report_db_migrate_json: без двойного учёта уже существующих в visits дат" || fail_test "report_db_migrate_json data: $rp_exp2"

report_db_prune "2026-12-10"
rp_exp3=$(report_data u1)
jq -e 'length == 1 and .[0].date == "2026-12-16"' <<<"$rp_exp3" >/dev/null \
  && ok_test "report_db_prune: удаляет старые дни из visits и legacy_days" || fail_test "report_db_prune: $rp_exp3"

report_db_purge_user u1
rp_left=$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM visits WHERE user=\"u1\"").fetchone()[0] + c.execute("SELECT COUNT(*) FROM daily_meta WHERE user=\"u1\"").fetchone()[0])' "$REPORT_DATA/reports.db")
[[ $rp_left == "0" ]] && ok_test "report_db_purge_user: удаляет данные пользователя из reports.db" || fail_test "report_db_purge_user: $rp_left"
STATE="$rp_st_bak"
rm -rf "$rp_dbdir"

rp_err=$(mktemp)
cat >"$rp_err" <<'ERR'
2026/12/17 10:00:01.100000 [Info] [1001] proxy/vless/inbound: received request for tcp:142.250.185.14:443
2026/12/17 10:00:01.110000 [Info] [1001] app/dispatcher: sniffed domain: youtube.com
2026/12/17 10:00:02.200000 [Info] [1002] proxy/vless/inbound: received request for tcp:104.16.249.249:443
2026/12/17 10:00:02.210000 [Info] [1002] app/dispatcher: sniffed domain: cloudflare-dns.com
ERR
rp_acc=$(cat <<'ACC'
2026/12/17 10:00:01.120000 from 10.0.0.1:1001 accepted tcp:142.250.185.14:443 [in >> direct] email: u1
2026/12/17 10:00:02.220000 from 10.0.0.1:1002 accepted tcp:104.16.249.249:443 [in >> direct] email: u1
ACC
)
rp_sniff=$(report_parse 1 "" 1 "$rp_err" <<<"$rp_acc")
rm -f "$rp_err"
[[ $rp_sniff == *$'\t'"youtube.com"$'\t'"443"* ]] && ok_test "sniffing: IP заменён на домен youtube.com" || fail_test "sniffing youtube.com: $rp_sniff"
[[ $rp_sniff != *"cloudflare-dns.com"* && $rp_sniff == *$'\t'"-1"$'\t\t\t\t\t'"1"$'\t\t'* ]] \
  && ok_test "sniffing: DoH IP распознан как cloudflare-dns.com и отфильтрован" || fail_test "sniffing DoH: $rp_sniff"

# -------------------------------------------------------- XRAY_JQ + per-user + argo + dash
echo "== XRAY_JQ (детализация block-* и права пользователя) + Argo + Dashboard =="
ut_dir=$(mktemp -d)
export AX_ETC="$ut_dir" AX_REPORT_WEB="$ut_dir/web" STATE="$ut_dir/state.json" TRAFFIC="$ut_dir/traffic.json" BANS="$ut_dir/bans.json" TPL_DIR="$PWD/templates" REPORT_WEB="$ut_dir/web" LOCK="$ut_dir/.lock"
mkdir -p "$ut_dir/web"
cat >"$TRAFFIC" <<<'{}'
cat >"$BANS" <<<'[]'
cat >"$STATE" <<'JSON'
{
  "mode": "direct",
  "domain": "vpn.test",
  "fingerprint": "chrome",
  "paths": {"xhttp": "xh1", "auth": "/auth"},
  "socks": {"user": "u", "pass": "p"},
  "warp": {"registered": true, "enabled": true, "secretKey": "k", "address": ["172.16.0.2/32"], "peerPublicKey": "pk", "endpoint": "162.159.192.1:2408", "reserved": [0,0,0]},
  "argo": {"mode": "host", "host": "cdn.vpn.test"},
  "users": [
    {"name": "u1", "uuid": "11111111-1111-1111-1111-111111111111", "hy2": "pw1", "enabled": true, "limit": 0, "expire": 0, "torrent": "warp", "ads": false, "all_warp": true}
  ]
}
JSON
xcfg=$(render_xray_json "$STATE")
jq -e '([.outbounds[].tag] | index("block-ads") != null and index("block-spy") != null and index("block-ipcheck") != null)
  and (.policy.levels["0"].statsUserOnline == true)
  and any(.routing.rules[]; .protocol == ["bittorrent"] and .outboundTag == "warp" and .user == ["u1"])
  and any(.routing.rules[]; .outboundTag == "direct" and .user == ["u1"] and (.domain | index("geosite:category-ads") != null))
  and any(.routing.rules[]; .outboundTag == "warp" and .user == ["u1"] and (.domain == null) and (.protocol == null))' <<<"$xcfg" >/dev/null \
  && ok_test "XRAY_JQ: block-ads/spy/ipcheck и per-user torrent/ads/warp_all" || fail_test "XRAY_JQ per-user"
sub_u1=$(sub_json u1)
jq -e 'any(.[]; .remarks == "☁️ Cloudflare CDN (XHTTP)" and .outbounds[0].settings.vnext[0].address == "cdn.vpn.test")
  and (.[0].routing.rules | map(select(.protocol == ["bittorrent"])) | length == 0)' <<<"$sub_u1" >/dev/null \
  && ok_test "sub_json: профиль Argo CDN и убран клиентский bittorrent direct" || fail_test "sub_json argo/prefs"
jq '(.users[0].hide) = ["argo"]' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
sub_u1_hidden=$(sub_json u1)
jq -e 'all(.[]; .remarks != "☁️ Cloudflare CDN (XHTTP)")' <<<"$sub_u1_hidden" >/dev/null \
  && ok_test "sub_json: --hide argo убирает профиль Argo CDN" || fail_test "sub_json hide argo"
dash_build >/dev/null
dtok=$(dash_token)
[[ -s "$ut_dir/web/$dtok/index.html" ]] && grep -Fq 'vpn.test' "$ut_dir/web/$dtok/index.html" \
  && ok_test "dash_build: HTML-дашборд собран" || fail_test "dash_build"
printf '3.19.0\n' >"$AX_ETC/.latest"
printf 'line 1\r\n\r\n\r\nline 2\r\nline 3\r\n' >"$AX_ETC/.latest-notes"
rn=$(release_notes 3.19.0)
[[ $rn == $'line 1\n\n\nline 2\nline 3' ]] && [[ -z $(release_notes 3.18.0) ]] \
  && ok_test "release_notes: кэш по версии и пусто при несовпадении" || fail_test "release_notes"
rns=$(printf 'first line\r\n\r\nsecond line\r\nthird line that is very long\r\n' | release_notes_short 35 10)
[[ $rns == $'first line\n\nsecond line\nthird line…' ]] \
  && ok_test "release_notes_short: убирает CR и обрезает по лимиту" || fail_test "release_notes_short"
cat >"$AX_ETC/.latest-releases.json" <<'JSON'
[
  {"tag":"3.19.3","body":"### Новое\n- **Фикс**: всё работает"},
  {"tag":"3.19.2","body":"### Исправлено\n- Старый баг"},
  {"tag":"3.19.0","body":"### Старое\n- Не должно попасть"}
]
JSON
rn_multi=$(release_notes 3.19.3 --from 3.19.0)
[[ $rn_multi == *"## v3.19.3"* && $rn_multi == *"## v3.19.2"* && $rn_multi != *"3.19.0"* ]] \
  && ok_test "release_notes: несколько пропущенных версий из .latest-releases.json" || fail_test "release_notes multi"
rn_tg=$(printf '### Заголовок\n- **Фича**: `cmd`\n' | release_notes_tg)
[[ $rn_tg == *'<b>Заголовок</b>'* && $rn_tg == *'• <b>Фича</b>: <code>cmd</code>'* ]] \
  && ok_test "release_notes_tg: форматирование HTML" || fail_test "release_notes_tg"
rn_cli=$(printf '### Заголовок\n- **Фича**: `cmd`\n' | release_notes_cli)
[[ $rn_cli != *'###'* && $rn_cli != *'**'* && $rn_cli == *'Фича'* ]] \
  && ok_test "release_notes_cli: чистое форматирование для терминала" || fail_test "release_notes_cli"
jq '.fail2ban.report_token = "f2btok123456789012345" | .dashboard.token = "dashtok12345678901234" | .reports.token = "reptok123456789012345"' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
mkdir -p "$REPORT_WEB/f2btok123456789012345" "$REPORT_WEB/dashtok12345678901234" "$REPORT_WEB/stale123456789012345"
report_build_all >/dev/null
[[ -d $REPORT_WEB/f2btok123456789012345 && -d $REPORT_WEB/dashtok12345678901234 && ! -d $REPORT_WEB/stale123456789012345 ]] \
  && ok_test "report_build_all: сохраняет каталоги Fail2ban и дашборда" || fail_test "report_build_all keep"
(
  cat >"$ut_dir/fake_curl" <<'SH'
#!/usr/bin/env bash
url="${*: -1}"
if [[ $url == "https://github.com/test/repo/raw/v1/file" ]]; then exit 28; fi
if [[ $url == "https://gh-proxy.org/https://github.com/test/repo/raw/v1/file" ]]; then printf 'MIRROR-OK\n'; exit 0; fi
exit 1
SH
  chmod +x "$ut_dir/fake_curl"
  CURL="$ut_dir/fake_curl"
  out=$(gh_curl "https://github.com/test/repo/raw/v1/file")
  [[ $out == "MIRROR-OK" ]]
) && ok_test "gh_curl: автоматический переход на зеркало при таймауте GitHub" || fail_test "gh_curl mirror"
rm -rf "$ut_dir"

echo
echo "================================"
echo "  ✅ пройдено: $PASS"
echo "  ❌ провалено: $FAIL"
echo "================================"
[[ $FAIL -eq 0 ]]
