#!/usr/bin/env bash
# Проверки установщика и Telegram-диспетчера с локальными заглушками.
# shellcheck disable=SC1091
set -euo pipefail
cd "$(dirname "$0")/.."
FIXTURE=$(mktemp -d)
trap 'rm -rf -- "$FIXTURE"' EXIT
export AX_DRY=1 AX_ETC="$FIXTURE/state" AX_F2B_FIXTURE="$FIXTURE"
mkdir -p "$AX_ETC" "$FIXTURE/bin"
export PATH="$FIXTURE/bin:$PATH"
printf '%s\n' '{"bot":{"enabled":true,"admins":[10001,10002]},"users":[]}' >"$AX_ETC/state.json"
printf '%s\n' test-token >"$AX_ETC/bot.token"
AX_UNIT_TEST=1 source ./autoxray
F2B_RUN_DIR="$FIXTURE/run"

cat >"$FIXTURE/bin/curl" <<'SH'
#!/bin/sh
touch "$AX_F2B_FIXTURE/unexpected-curl"
exit 1
SH
cat >"$FIXTURE/bin/fail2ban-client" <<'SH'
#!/bin/bash
set -euo pipefail
cd "$AX_F2B_FIXTURE"
printf '%s\n' "$*" >>client.log
[[ -e installed && ! -e unavailable ]] || exit 1
configured_ports() {
  if [[ -f override-ports ]]; then cat override-ports; else sed -n 's/^port = //p' "$AX_F2B_JAIL"; fi
}
case $* in
  '-t') [[ ! -e invalid-config ]] ;;
  '-d')
    [[ ! -e invalid-config ]]
    printf "['multi-set', 'sshd', 'action', 'nftables', [['port', '%s']]]\n" "$(configured_ports)" ;;
  'get dbfile') printf 'Current database file is:\n\140- %s\n' "$AX_F2B_FIXTURE/db" ;;
  'get sshd action nftables port') [[ -e active ]]; cat live-ports ;;
  'reload')
    [[ ! -e invalid-config ]] ;;
  'reload --restart --if-exists sshd')
    [[ ! -e /proc/$$/fd/8 ]]
    configured_ports >live-ports
    if [[ -e reload-fails-once ]]; then rm reload-fails-once; exit 1; fi
    touch active ;;
  'status autoxray-404')
    [[ -e active && -f ${AX_F2B_WEB_JAIL:-/dev/null} ]] || exit 1
    printf 'Status for the jail: autoxray-404\n  Currently failed: 0\n  Total failed: 5\n  Currently banned: 1\n  Total banned: 1\n' ;;
  'status autoxray-sni')
    [[ -e active && -f ${AX_F2B_WEB_JAIL:-/dev/null} ]] || exit 1
    printf 'Status for the jail: autoxray-sni\n  Currently failed: 0\n  Total failed: 1\n  Currently banned: 1\n  Total banned: 1\n' ;;
  'status autoxray-scanner')
    [[ -e active && -f ${AX_F2B_WEB_JAIL:-/dev/null} ]] || exit 1
    printf 'Status for the jail: autoxray-scanner\n  Currently failed: 0\n  Total failed: 1\n  Currently banned: 1\n  Total banned: 1\n' ;;
  'ping')
    [[ -e active ]] || exit 1
    printf 'Server replied: pong\n' ;;
  'get autoxray-404 banip') [[ -f bans-404 ]] && tr '\n' ' ' <bans-404 || true ;;
  'get autoxray-sni banip') [[ -f bans-sni ]] && tr '\n' ' ' <bans-sni || true ;;
  'get autoxray-scanner banip') [[ -f bans-scan ]] && tr '\n' ' ' <bans-scan || true ;;
  'set autoxray-scanner banip '*)
    [[ $# == 4 ]] || exit 1
    printf '%s\n' "$4" >>bans-scan ;;
  'status sshd')
    [[ -e active ]] || exit 1
    tb=29; [[ -f total_banned ]] && tb=$(cat total_banned)
    tf=19; [[ -f total_failed ]] && tf=$(cat total_failed)
    printf 'Status for the jail: sshd\n  Currently failed: 1\n  Total failed: %s\n  Currently banned: %s\n  Total banned: %s\n' "$tf" "$(wc -l <bans)" "$tb" ;;
  'get sshd banip') tr '\n' ' ' <bans ;;
  'get sshd ignoreip')
    printf 'These IP addresses/networks are ignored:\n|- 127.0.0.1/8\n|- ::1\n'
    [[ -f ignoreips ]] && while IFS= read -r i; do [[ -n $i ]] && printf '`- %s\n' "$i"; done <ignoreips || true ;;
  'set sshd addignoreip '*)
    [[ $# == 4 ]] || exit 1
    printf '%s\n' "$4" >>ignoreips ;;
  'set sshd delignoreip '*)
    [[ $# == 4 ]] || exit 1
    if [[ -f ignoreips ]]; then grep -Fxv -- "$4" ignoreips >ignoreips.next || true; mv -- ignoreips.next ignoreips; fi ;;
  'set sshd banip '*)
    [[ $# == 4 ]] || exit 1
    grep -Fxq -- "$4" bans || printf '%s\n' "$4" >>bans
    tb=29; [[ -f total_banned ]] && tb=$(cat total_banned); echo $((tb + 1)) >total_banned
    echo 1 ;;
  'unban --all')
    : >bans
    echo 1 ;;
  'get sshd banned '*)
    if [[ -e bad-reply ]]; then printf '%s\n' 'unexpected response'; exit 0; fi
    if grep -Fxq -- "$4" bans; then echo 1; else echo 0; fi ;;
  'set sshd unbanip '*)
    [[ $# == 4 ]] || exit 1
    printf '%s\n' "$4" >>unbans
    [[ ! -e unban-error ]] || exit 1
    if [[ ! -e still-banned ]]; then grep -Fxv -- "$4" bans >bans.next || true; mv -- bans.next bans; fi
    [[ ! -e unban-late-error ]] || exit 124
    [[ ! -e unavailable-after-unban ]] || touch unavailable
    echo 1 ;;
  *) exit 1 ;;
esac
SH
cat >"$FIXTURE/bin/apt-get" <<'SH'
#!/bin/bash
set -euo pipefail
[[ $* == 'install -y --no-install-recommends fail2ban nftables python3-systemd' && $DEBIAN_FRONTEND == noninteractive ]]
[[ ! -e /proc/$$/fd/8 ]]
cd "$AX_F2B_FIXTURE"
printf '%s\n' "$*" >>apt.log
[[ ! -e apt-fails ]]
touch installed
SH
cat >"$FIXTURE/bin/sshd" <<'SH'
#!/bin/bash
[[ $* == -T ]] && cat "$AX_F2B_FIXTURE/sshd-config"
SH
cat >"$FIXTURE/bin/nft" <<'SH'
#!/bin/bash
[[ $* == 'list tables' && ! -e $AX_F2B_FIXTURE/nft-error ]]
SH
cat >"$FIXTURE/bin/systemctl" <<'SH'
#!/bin/bash
set -euo pipefail
cd "$AX_F2B_FIXTURE"
printf '%s\n' "$*" >>systemctl.log
case $* in
  'is-active --quiet ssh.socket') [[ -f socket-listen ]] ;;
  'show --property=Listen --value ssh.socket') cat socket-listen ;;
  'restart fail2ban.service')
    [[ ! -e /proc/$$/fd/8 && ! -e restart-fails ]]
    sed -n 's/^port = //p' "$AX_F2B_JAIL" >live-ports
    touch active ;;
  'is-active --quiet fail2ban.service') [[ -e active ]] ;;
  'enable fail2ban.service') [[ ! -e /proc/$$/fd/8 ]]; touch enabled ;;
  'disable --now fail2ban.service') [[ ! -e /proc/$$/fd/8 ]]; rm -f active enabled ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FIXTURE/bin/"*

# Управляем наличием пакета, чтобы тест также запускался на сервере с Fail2ban.
command() {
  if [[ $* == '-v fail2ban-client' && ! -e $FIXTURE/installed ]]; then return 1; fi
  builtin command "$@"
}

assert_contains() {
  [[ $1 == *"$2"* ]] || { printf 'FAIL: expected %q in %q\n' "$2" "$1" >&2; exit 1; }
}

env -u AX_FAIL2BAN bash ./autoxray setup-fail2ban --install </dev/null
AX_FAIL2BAN=n bash ./autoxray setup-fail2ban --install </dev/null
printf '\n' | env -u AX_FAIL2BAN script -qec 'bash ./autoxray setup-fail2ban --install' /dev/null >"$FIXTURE/prompt.log"
grep -Fq 'Включить защиту SSH (Fail2ban)? [y/N]' "$FIXTURE/prompt.log"
if AX_FAIL2BAN=y bash ./autoxray setup-fail2ban --install </dev/null >"$FIXTURE/opt-in.log" 2>&1; then
  echo 'FAIL: opted-in setup bypassed the root guard'; exit 1
fi
grep -Fq 'Для установки Fail2ban нужны root права' "$FIXTURE/opt-in.log"
[[ ! -e $FIXTURE/client.log && ! -e $FIXTURE/apt.log && ! -e $FIXTURE/systemctl.log ]]
printf 'OK: installer setup requires opt-in and noninteractive default leaves Fail2ban alone\n'

printf 'port 22\nlistenaddress [::]:2222\nlistenaddress 127.0.0.1:4444\nlistenaddress 0.0.0.0:2222\n' >"$FIXTURE/sshd-config"
[[ $(f2b_ssh_ports) == 2222,4444 ]]
printf '[::]:2022 (Stream)\n0.0.0.0:2022 (Stream)\n127.0.0.1:8022 (Stream)\n' >"$FIXTURE/socket-listen"
[[ $(f2b_ssh_ports) == 2022,8022 ]]
printf '[::]:65536 (Stream)\n' >"$FIXTURE/socket-listen"
if f2b_ssh_ports >/dev/null; then echo 'FAIL: invalid socket port accepted'; exit 1; fi
rm -- "$FIXTURE/socket-listen"
printf 'OK: actual SSH listen addresses, socket activation and invalid port rejection\n'

etc="$FIXTURE/etc"
jail="$etc/jail.d/90-autoxray-sshd.local"
server="$etc/fail2ban.d/90-autoxray.local"
export AX_F2B_JAIL="$jail"
touch "$FIXTURE/apt-fails"
if setup_fail2ban "$etc" >"$FIXTURE/setup.log" 2>&1; then echo 'FAIL: apt error ignored'; exit 1; fi
[[ ! -e $jail && ! -e $server && -d $etc/.autoxray-setup ]]
rm -- "$FIXTURE/apt-fails"
: >"$FIXTURE/bans"
( setup_fail2ban "$etc" ) 8>"$FIXTURE/test.lock" >"$FIXTURE/setup.log"
for setting in 'port = 2222,4444' 'maxretry = 3' 'findtime = 10m' 'bantime = 24h' 'bantime.increment = true' 'bantime.maxtime = 30d' \
    'backend = systemd' 'mode = aggressive' 'banaction = nftables[type=multiport,blocktype="tcp flags syn / syn,ack reject"]'; do grep -Fxq -- "$setting" "$jail"; done
grep -Fxq 'dbpurgeage = 2678400' "$server"
[[ $(stat -c %a "$jail") == 600 && -e $FIXTURE/enabled && ! -e $etc/.autoxray-setup ]]
printf 'OK: clean installation, exact policy, no inherited setup lock and retry after apt error\n'

touch "$FIXTURE/db"
setup_fail2ban "$etc" >/dev/null
if grep -q '^reload ' "$FIXTURE/client.log"; then echo 'FAIL: unchanged jail reloaded'; exit 1; fi
printf '[::]:2022 (Stream)\n127.0.0.1:8022 (Stream)\n' >"$FIXTURE/socket-listen"
printf '9999\n' >"$FIXTURE/override-ports"
if setup_fail2ban "$etc" >"$FIXTURE/override.log" 2>&1; then echo 'FAIL: local port override ignored'; exit 1; fi
grep -Fxq 'port = 2222,4444' "$jail"
[[ $(cat "$FIXTURE/live-ports") == 2222,4444 ]]
if grep -q '^reload ' "$FIXTURE/client.log"; then echo 'FAIL: overriding policy reloaded'; exit 1; fi
rm -- "$FIXTURE/override-ports"

touch "$FIXTURE/reload-fails-once"
if setup_fail2ban "$etc" >"$FIXTURE/reload.log" 2>&1; then echo 'FAIL: reload error ignored'; exit 1; fi
grep -Fxq 'port = 2222,4444' "$jail"
[[ $(cat "$FIXTURE/live-ports") == 2222,4444 ]]
( setup_fail2ban "$etc" ) 8>"$FIXTURE/test.lock" >/dev/null
grep -Fxq 'port = 2022,8022' "$jail"
[[ $(cat "$FIXTURE/live-ports") == 2022,8022 && $(stat -c %a "$jail") == 600 ]]
printf '2222,4444\n' >"$FIXTURE/live-ports"
setup_fail2ban "$etc" >/dev/null
[[ $(cat "$FIXTURE/live-ports") == 2022,8022 ]]
rm -- "$FIXTURE/socket-listen"
printf 'OK: managed port changes and interrupted reload recovered, overrides preserved\n'

printf '# local policy\n' >>"$jail"
before=$(sha256sum <"$jail")
apt_before=$(sha256sum <"$FIXTURE/apt.log")
systemctl_before=$(sha256sum <"$FIXTURE/systemctl.log")
setup_fail2ban "$etc" >/dev/null
rm -- "$FIXTURE/active"
if setup_fail2ban "$etc" >"$FIXTURE/inactive.log" 2>&1; then echo 'FAIL: inactive jail accepted'; exit 1; fi
[[ $(sha256sum <"$jail") == "$before" && $(sha256sum <"$FIXTURE/apt.log") == "$apt_before" ]]
[[ $(sha256sum <"$FIXTURE/systemctl.log") == "$systemctl_before" ]]
rm -- "$FIXTURE/installed" "$FIXTURE/enabled"
if setup_fail2ban "$etc" >"$FIXTURE/leftovers.log" 2>&1; then echo 'FAIL: residual policy overwritten'; exit 1; fi
[[ $(sha256sum <"$jail") == "$before" && $(sha256sum <"$FIXTURE/apt.log") == "$apt_before" ]]
printf 'OK: installed, inactive and residual custom configuration preserved\n'

etc="$FIXTURE/bad-etc"
jail="$etc/jail.d/90-autoxray-sshd.local"
server="$etc/fail2ban.d/90-autoxray.local"
export AX_F2B_JAIL="$jail"
touch "$FIXTURE/invalid-config"
if setup_fail2ban "$etc" >"$FIXTURE/invalid.log" 2>&1; then echo 'FAIL: invalid config accepted'; exit 1; fi
[[ ! -e $jail && ! -e $server && -e $FIXTURE/installed && ! -e $FIXTURE/enabled ]]
rm -- "$FIXTURE/invalid-config"
touch "$FIXTURE/restart-fails"
if setup_fail2ban "$etc" >"$FIXTURE/restart.log" 2>&1; then echo 'FAIL: start error ignored'; exit 1; fi
grep -Fq 'Не удалось запустить Fail2ban' "$FIXTURE/restart.log"
[[ ! -e $jail && ! -e $server && ! -e $FIXTURE/enabled ]]
grep -Fxq 'disable --now fail2ban.service' "$FIXTURE/systemctl.log"
rm -- "$FIXTURE/restart-fails"

printf '# admin policy\n' >"$jail"
if setup_fail2ban "$etc" >"$FIXTURE/custom.log" 2>&1; then echo 'FAIL: custom policy overwritten during retry'; exit 1; fi
grep -Fxq '# admin policy' "$jail"
rm -- "$jail"
ln -- "$etc/.autoxray-setup/jail" "$jail"
setup_fail2ban "$etc" >"$FIXTURE/retry.log"
grep -Fxq 'port = 2222,4444' "$jail"
[[ -f $server && -e $FIXTURE/enabled && ! -e $etc/.autoxray-setup ]]
printf 'OK: recovery after package install, service failures and interrupted file publication; admin policy preserved\n'

touch "$FIXTURE/active"
printf '198.51.100.%s\n' {1..12} >"$FIXTURE/bans"
printf '%s\n' '2001:db8::1' >>"$FIXTURE/bans"
TG_MSG='' TG_KB=''
tg_send() { TG_MSG=$2; TG_KB=${3:-}; }
tg_edit() { tg_send "$1" "$3" "${4:-}"; }
tg_answer() { :; }

message() {
  bot_handle_update "$(jq -nc --argjson uid "$1" --argjson chat "$2" --arg type "$3" --arg text "$4" \
    '{message:{from:{id:$uid},chat:{id:$chat,type:$type},text:$text}}')"
}
callback() {
  bot_handle_update "$(jq -nc --argjson uid "$1" --argjson chat "$2" --arg type "$3" --arg data "$4" \
    '{callback_query:{id:"cb",from:{id:$uid},data:$data,message:{message_id:1,chat:{id:$chat,type:$type}}}}')"
}
confirm_data() { jq -er '.inline_keyboard[0][0].callback_data' <<<"$TG_KB"; }
cancel_data() { jq -er '.inline_keyboard[0][1].callback_data' <<<"$TG_KB"; }

: >"$FIXTURE/client.log"
message 10003 10003 private /fail2ban
message 10001 -123 group '/unban 198.51.100.1'
[[ ! -s $FIXTURE/client.log ]]
message 10001 10001 private /fail2ban
assert_contains "$TG_MSG" 'Банов сейчас / всего: 13 / 29'
assert_contains "$TG_MSG" '<code>198.51.100.10</code>'
[[ $TG_MSG != *'<code>198.51.100.11</code>'* ]]
jq -e '[.inline_keyboard[][] | .callback_data] | index("f2b:p:1")' <<<"$TG_KB" >/dev/null
callback 10001 10001 private 'f2b:p:99999'
assert_contains "$TG_MSG" '<code>2001:db8::1</code>'
jq -e '[.inline_keyboard[][] | .callback_data] | index("f2b:ask:2001:db8::1")' <<<"$TG_KB" >/dev/null
printf 'OK: private admin reports and pagination with IPv4 and IPv6\n'

for value in '198.51.100.1;id' '--all' '198.51.100.1/24' '2001:db8::1%eth0' '999.1.2.3'; do
  message 10001 10001 private "/unban $value"
  assert_contains "$TG_MSG" 'Укажите один IPv4 или IPv6'
done
callback 10001 10001 private 'f2b:do:198.51.100.1'
assert_contains "$TG_MSG" 'Подтверждение недействительно'
callback 10001 10001 private 'f2b:ask:2001:0DB8:0000:0000:0000:0000:0000:0001'
assert_contains "$TG_MSG" 'Разблокировать <code>2001:db8::1</code>'
token=$(confirm_data)
callback 10002 10002 private "$token"
callback 10003 10003 private "$token"
callback 10001 -123 group "$token"
[[ ! -e $FIXTURE/unbans ]]
callback 10001 10001 private "$token" 2>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'разблокирован в jail sshd'
[[ $(cat "$FIXTURE/unbans") == 2001:db8::1 ]]
grep -Fq 'jail=sshd action=unban admin=10001 ip=2001:db8::1 result=unbanned' "$FIXTURE/audit.log"
printf '%s\n' '2001:db8::1' >>"$FIXTURE/bans"
callback 10001 10001 private "$token"
[[ $(wc -l <"$FIXTURE/unbans") -eq 1 ]]
printf 'OK: validation, per-admin confirmation, audit and replay rejected after re-ban\n'

message 10001 10001 private '/unban 198.51.100.1'
token=$(confirm_data); cancel=$(cancel_data)
callback 10001 10001 private "$cancel"
callback 10001 10001 private "$token"
message 10001 10001 private '/unban 198.51.100.1'
token=$(confirm_data)
sed -i 's/ [0-9]*$/ 0/' "$F2B_RUN_DIR/fail2ban-confirm/10001"
callback 10001 10001 private "$token"
[[ $(wc -l <"$FIXTURE/unbans") -eq 1 ]]
printf 'OK: canceled and expired confirmations do not unban\n'

touch "$FIXTURE/bad-reply"
message 10001 10001 private '/unban 198.51.100.2'
assert_contains "$TG_MSG" 'недоступен'
rm -- "$FIXTURE/bad-reply"
message 10001 10001 private '/unban 198.51.100.2'
touch "$FIXTURE/unban-error"
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'вернул ошибку'
rm -- "$FIXTURE/unban-error"
message 10001 10001 private '/unban 198.51.100.2'
touch "$FIXTURE/unavailable-after-unban"
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'не удалось проверить'
grep -Fq 'result=unverified' "$FIXTURE/audit.log"
[[ ! -e $FIXTURE/unexpected-curl ]]
printf 'OK: backend errors and unknown state reported without false success\n'

rm -- "$FIXTURE/unavailable-after-unban" "$FIXTURE/unavailable"
message 10001 10001 private '/unban 198.51.100.3'
touch "$FIXTURE/unban-late-error"
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'больше не заблокирован в jail sshd'
grep -Fq 'ip=198.51.100.3 result=confirmed_clear' "$FIXTURE/audit.log"
if grep -Fxq '198.51.100.3' "$FIXTURE/bans"; then echo 'FAIL: ban remains after verified unban'; exit 1; fi
printf 'OK: ban status verified when unban succeeded before a client timeout\n'

# --- Extended Fail2ban stats, whitelist, and bot management ---
rm -f "$FIXTURE/unban-late-error"
export F2B_STATS="$AX_ETC/fail2ban-stats.json"
export F2B_IGNORE_FILE="$FIXTURE/91-autoxray-ignoreip.local"
printf '198.51.100.20\n' >"$FIXTURE/bans"
echo 30 >"$FIXTURE/total_banned"
echo 20 >"$FIXTURE/total_failed"
f2b_stats_collect
jq -e '.initialized == true and .totals.bans == 30 and .totals.failed == 20' "$F2B_STATS" >/dev/null

# Simulate new ban + notification enabled (interval=0 for immediate)
st_edit '.fail2ban.notify = true | .fail2ban.notify_interval = 0'
printf '198.51.100.21\n' >>"$FIXTURE/bans"
echo 31 >"$FIXTURE/total_banned"
echo 23 >"$FIXTURE/total_failed"
f2b_stats_collect
jq -e '.totals.bans == 31 and .totals.failed == 23 and .ips["198.51.100.21"].bans == 1' "$F2B_STATS" >/dev/null
assert_contains "$TG_MSG" '198.51.100.21'

# Rate-limiting (notify_interval=60): suppress within 60m, then flush when aged
TG_MSG=''
st_edit '.fail2ban.notify_interval = 60'
printf '198.51.100.22\n' >>"$FIXTURE/bans"
echo 32 >"$FIXTURE/total_banned"
echo 26 >"$FIXTURE/total_failed"
f2b_stats_collect
[[ -z $TG_MSG ]] || { echo "FAIL: rate-limit did not suppress: $TG_MSG"; exit 1; }
jq -e '(.pending_notify | length) == 1' "$F2B_STATS" >/dev/null
jq '.last_notified_at = 1' "$F2B_STATS" >"$F2B_STATS.tmp" && mv "$F2B_STATS.tmp" "$F2B_STATS"
f2b_stats_collect
assert_contains "$TG_MSG" '198.51.100.22'
jq -e '(.pending_notify | length) == 0' "$F2B_STATS" >/dev/null

# Forensic enrichment + HTML report + bot f2b:rep
export AX_F2B_JOURNAL_FILE="$FIXTURE/ssh.log"
export AX_IPINFO_FAKE="$FIXTURE/ipinfo.tsv"
export AX_REPORT_WEB="$FIXTURE/web"
export REPORT_WEB="$FIXTURE/web"
mkdir -p "$REPORT_WEB"
cat >"$AX_F2B_JOURNAL_FILE" <<'LOG'
2026-12-17T08:00:01+00:00 host sshd[10]: Invalid user admin from 198.51.100.22 port 55123
2026-12-17T08:00:02+00:00 host sshd[10]: Failed password for invalid user admin from 198.51.100.22 port 55123 ssh2
2026-12-17T08:00:03+00:00 host sshd[11]: kex_exchange_identification: banner: SSH-2.0-libssh_0.10.6 from 198.51.100.22 port 55123
2026-12-17T08:01:00+00:00 host sshd[12]: Did not receive identification string from 198.51.100.21 port 44444
LOG
printf '198.51.100.22\tNL\t24940\tHETZNER\tscanner.example\n' >"$AX_IPINFO_FAKE"
enr_json=$(f2b_enrich_ips 198.51.100.22 198.51.100.21)
jq -e '.["198.51.100.22"].reason == "Перебор паролей" and (.["198.51.100.22"].users | index("admin") != null) and .["198.51.100.22"].client == "SSH-2.0-libssh_0.10.6" and .["198.51.100.21"].reason == "Сканер / без приветствия SSH"' <<<"$enr_json" >/dev/null
export TPL_DIR="$PWD/templates"
TG_DOC=''
tg_document() { TG_DOC="$2"; }
st_edit '.domain = "vpn.test"'
callback 10001 10001 private 'f2b:rep'
[[ -s $TG_DOC ]]
grep -Fq 'HETZNER' "$TG_DOC"
grep -Fq 'Перебор паролей' "$TG_DOC"
grep -Fq 'admin' "$TG_DOC"
grep -Fq 'SSH-2.0-libssh_0.10.6' "$TG_DOC"
printf 'OK: forensic enrichment, notify rate-limiting, and HTML report\n'

# Simulate fail2ban restart (counter reset to 1)
echo 1 >"$FIXTURE/total_banned"
echo 3 >"$FIXTURE/total_failed"
f2b_stats_collect
jq -e '.totals.bans == 33 and .totals.failed == 29' "$F2B_STATS" >/dev/null

# Bot stats view and period switch
callback 10001 10001 private 'f2b:stats:7'
assert_contains "$TG_MSG" 'Статистика Fail2ban'
assert_contains "$TG_MSG" '198.51.100.21'

# Bot whitelist add/view/del + loopback protection
message 10001 10001 private '/f2b ignore add 203.0.113.0/24'
assert_contains "$TG_MSG" 'Добавить <code>203.0.113.0/24</code>'
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'добавлен в белый список'
grep -Fq '203.0.113.0/24' "$F2B_IGNORE_FILE"
callback 10001 10001 private 'f2b:ign'
assert_contains "$TG_MSG" '203.0.113.0/24'
callback 10001 10001 private 'f2b:askigndel:127.0.0.1/8'
assert_contains "$TG_MSG" 'нельзя удалить'
callback 10001 10001 private 'f2b:askigndel:203.0.113.0/24'
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'удалён из белого списка'

# Bot /ban and unban-all + manage view
message 10001 10001 private '/ban 198.51.100.99'
assert_contains "$TG_MSG" 'Заблокировать <code>198.51.100.99</code>'
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'заблокирован в jail sshd'
grep -Fxq '198.51.100.99' "$FIXTURE/bans"

callback 10001 10001 private 'f2b:mgr'
assert_contains "$TG_MSG" 'Управление Fail2ban'
callback 10001 10001 private 'f2b:ntf:off'
assert_contains "$TG_MSG" 'выключены'
callback 10001 10001 private 'f2b:askall'
callback 10001 10001 private "$(confirm_data)" 2>>"$FIXTURE/audit.log"
assert_contains "$TG_MSG" 'Все IP разблокированы'
[[ ! -s $FIXTURE/bans ]]
printf 'OK: persistent Fail2ban stats, restart resilience, whitelist, /ban, unban-all and bot UI\n'

# Web jails (404 + SNI/Host), multi-jail collection, and accurate SSH attempt count
export AX_F2B_WEB_JAIL="$FIXTURE/92-autoxray-web.local"
export AX_F2B_SSHD_JAIL="$FIXTURE/90-autoxray-sshd.local"
export AX_F2B_FILTER_DIR="$FIXTURE/filter.d"
export AX_F2B_404_LOG="$FIXTURE/autoxray-404.log"
export AX_F2B_SNI_LOG="$FIXTURE/autoxray-sni.log"
export AX_F2B_SCAN_LOG="$FIXTURE/autoxray-scanner.log"
export F2B_WEB_JAIL="$AX_F2B_WEB_JAIL"
export F2B_SSHD_JAIL="$AX_F2B_SSHD_JAIL"
export F2B_FILTER_DIR="$AX_F2B_FILTER_DIR"
export F2B_404_LOG="$AX_F2B_404_LOG"
export F2B_SNI_LOG="$AX_F2B_SNI_LOG"
export F2B_SCAN_LOG="$AX_F2B_SCAN_LOG"
f2b_setup_web_jails
grep -Fq 'maxretry = 5' "$F2B_WEB_JAIL"
grep -Fq 'maxretry = 1' "$F2B_WEB_JAIL"
grep -Fq '[autoxray-scanner]' "$F2B_WEB_JAIL"
grep -Fq 'backend = auto' "$F2B_WEB_JAIL"
grep -Fq 'favicon\.ico' "$F2B_FILTER_DIR/autoxray-404.conf"
# Verify failregex matches Fail2ban-stripped log lines (without leading ISO8601 timestamp)
python3 - "$F2B_FILTER_DIR/autoxray-sni.conf" "$F2B_FILTER_DIR/autoxray-404.conf" "$F2B_FILTER_DIR/autoxray-scanner.conf" <<'PY'
import re, sys
def load_rx(p):
    for line in open(p):
        if line.startswith("failregex = "):
            return line[len("failregex = "):].strip().replace("<HOST>", r"(?P<host>\S+)")
    raise AssertionError("no failregex in " + p)
sni_rx = re.compile(load_rx(sys.argv[1]))
f404_rx = re.compile(load_rx(sys.argv[2]))
scan_rx = re.compile(load_rx(sys.argv[3]))
assert sni_rx.match('ip=129.227.46.131 status=444 host="2.26.68.146" req="GET /114.exe HTTP/1.1" ua="Linksys"')
assert sni_rx.match(r'ip=66.228.53.204 status=400 host="_" req="\x16\x03\x01\x00{" ua="-"')
assert f404_rx.match('ip=203.0.113.44 status=404 host="vpn.test" req="GET /.env HTTP/1.1" ua="masscan/1.3"')
assert not f404_rx.match('ip=203.0.113.44 status=404 host="vpn.test" req="GET /favicon.ico HTTP/1.1" ua="Mozilla"')
assert scan_rx.match('ip=216.180.246.24 status=444 host="vpn.test" req="GET /admin/index.html HTTP/1.1" ua="Mozilla/5.0 (compatible; GenomeCrawlerd/1.0; +https://www.nokia.com/genomecrawler)"')
assert scan_rx.match('ip=130.226.254.28 status=444 host="vpn.test" req="GET / HTTP/1.1" ua="research-scanner (+https://github.com/Deckris/favicon-internet-scanner)"')
assert scan_rx.match('ip=198.51.100.88 status=444 host="vpn.test" req="GET /.env HTTP/1.1" ua="Mozilla/5.0"')
PY
cat >"$F2B_404_LOG" <<'LOG'
2026-12-17T09:00:01+00:00 ip=203.0.113.44 status=404 host="vpn.test" req="GET /.env HTTP/1.1" ua="masscan/1.3"
2026-12-17T09:00:02+00:00 ip=203.0.113.44 status=404 host="vpn.test" req="GET /wp-login.php HTTP/1.1" ua="masscan/1.3"
2026-12-17T09:00:05+00:00 ip=203.0.113.77 status=404 host="vpn.test" req="GET /nonexistent HTTP/1.1" ua="Mozilla/5.0"
LOG
cat >"$F2B_SNI_LOG" <<'LOG'
2026-12-17T09:01:00+00:00 ip=203.0.113.55 status=444 host="evil.scanner.com" req="GET / HTTP/1.1" ua="Go-http-client/2.0"
LOG
cat >"$F2B_SCAN_LOG" <<'LOG'
2026-12-17T09:02:00+00:00 ip=216.180.246.24 status=444 host="vpn.test" req="GET /admin/index.html HTTP/1.1" ua="Mozilla/5.0 (compatible; GenomeCrawlerd/1.0; +https://www.nokia.com/genomecrawler)"
LOG
printf '{"203.0.113.77": "scan1.shadowserver.io."}\n' >"$FIXTURE/ptr-map.json"
AX_F2B_PTR_MAP="$FIXTURE/ptr-map.json" AX_F2B_PTR_CACHE="$FIXTURE/ptr-cache.json" f2b_scan_ptr_check
grep -Fq '203.0.113.77' "$FIXTURE/bans-scan"
grep -Fq 'PTR:Shadowserver' "$F2B_SCAN_LOG"
printf '203.0.113.44\n' >"$FIXTURE/bans-404"
printf '203.0.113.55\n' >"$FIXTURE/bans-sni"
printf '216.180.246.24\n' >>"$FIXTURE/bans-scan"
enr_web=$(f2b_enrich_ips 198.51.100.22 203.0.113.44 203.0.113.55 216.180.246.24 203.0.113.77)
jq -e '.["198.51.100.22"].attempts == 3 and .["203.0.113.44"].jail == "autoxray-404" and (.["203.0.113.44"].paths | index("/.env") != null) and .["203.0.113.44"].client == "masscan/1.3" and .["203.0.113.55"].jail == "autoxray-sni" and .["203.0.113.55"].host == "evil.scanner.com" and .["203.0.113.55"].client == "Go-http-client/2.0" and .["216.180.246.24"].jail == "autoxray-scanner" and .["216.180.246.24"].reason == "Сканер: GenomeCrawlerd (Nokia)" and .["203.0.113.77"].jail == "autoxray-scanner" and .["203.0.113.77"].reason == "Сканер (PTR): Shadowserver"' <<<"$enr_web" >/dev/null
TG_DOC=''
callback 10001 10001 private 'f2b:rep'
[[ -s $TG_DOC ]]
grep -Fq 'masscan/1.3' "$TG_DOC"
grep -Fq '/.env' "$TG_DOC"
grep -Fq 'evil.scanner.com' "$TG_DOC"
grep -Fq 'Go-http-client/2.0' "$TG_DOC"
grep -Fq 'GenomeCrawlerd' "$TG_DOC"
grep -Fq 'Shadowserver' "$TG_DOC"
printf '[autoxray-404]\nenabled = true\n' >"$F2B_WEB_JAIL"
f2b_sync_web_jails
grep -Fq '[autoxray-scanner]' "$F2B_WEB_JAIL"
grep -Fq 'bantime = 24h' "$F2B_SSHD_JAIL"
printf '{"first":{"198.51.100.99":{"last":9999999999}}}\n' >"$IPS"
jq '.users = [{"name":"first","uuid":"u","hy2":"p","enabled":true,"limit":0,"expire":0}]' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
f2b_autowhitelist_first_user
grep -Fxq '198.51.100.99' "$FIXTURE/ignoreips"
f2b_disable_web_jails
[[ ! -e $F2B_WEB_JAIL ]]
printf 'OK: web jails (404 + SNI + scanner + PTR + auto-sync + first-user whitelist), multi-jail enrichment, and HTML report\n'
