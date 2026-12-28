#!/usr/bin/env bash
# Real Telegram dispatcher, settings rendering and state locks. No host services.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export AX_DRY=1 AX_ETC="$tmp"
AX_UNIT_TEST=1 source ./autoxray
OX_DIR="$tmp"
OX_EXTERNAL_CONFIG="$tmp/external.yaml"
OX_PROFILE_FILE="$tmp/custom.json"
export MODULE_CONFIRM_DIR="$tmp/confirm"
BOT_TOKEN_FILE="$tmp/token"
echo dummy >"$BOT_TOKEN_FILE"
echo '{"bot":{"enabled":true,"admins":[123,456]},"oxidns":{"mode":"managed","enabled":true,"token":"fixture"}}' >"$STATE"
tg_send() { echo "$2" >"$tmp/reply"; echo "${3:-}" >"$tmp/kb"; }
tg_edit() { tg_send "$1" "$3" "${4:-}"; }
tg_answer() { :; }
systemctl() { [[ $1 == is-active ]]; }
systemd-run() { echo "${*: -1}" >>"$tmp/jobs"; }
ox_restart_checked() {
  echo "$1" >>"$tmp/restarts"
  if [[ $1 == oxidns.service ]]; then
    check_yaml || return 1
    ! grep -q 'size: 8192' "$OX_EXTERNAL_CONFIG"
    return
  fi
  [[ ! -e $tmp/bad ]] || ! grep -q 'size: 8192' "$OX_DIR/config.yaml"
}
button() { jq -er --arg label "$1" '[.inline_keyboard[][]|select(.text|contains($label))|.callback_data][0] // empty' "$tmp/kb"; }
click() { bot_callback 123 77 cb "$1"; }
ox_config >"$OX_DIR/config.yaml"
[[ $(ox_current) == 3-4096-2 ]]
for invalid in 0-4096-1 1-4096-2 2-1-1 01-1024-1 '1-1024-1;id' 31-16384-5; do
  if ox_valid "$invalid"; then exit 1; fi
done
click mod:view:oxidns
click "$(button 'Настройки DNS')"
jq -e 'all(.inline_keyboard[][]; (.callback_data|utf8bytelength)<=64)' "$tmp/kb" >/dev/null
if button 'Применить' || button 'Свой DoH'; then exit 1; fi
click "$(button Google)"
if button '×2'; then exit 1; fi
click "$(button Quad9)"
click "$(button '×2')"
click "$(button 8192)"
click "$(button 'Применить')"
grep -q 'Cloudflare + Quad9 Secure' "$tmp/reply"
yes=$(button 'Подтвердить')
[[ ! -e $tmp/jobs && ! -e $tmp/restarts ]]
export DRY=0
click "$yes"
click "$yes"
[[ $(wc -l <"$tmp/jobs") == 1 ]]
op=$(cat "$tmp/jobs")
[[ $op == dns-*-5-8192-2 ]]
if bot_module_apply 987 oxidns "$op"; then exit 1; fi
cp "$STATE" "$tmp/original"
cp "$OX_DIR/config.yaml" "$tmp/before"
touch "$tmp/bad"
if bot_module_apply 123 oxidns "$op"; then exit 1; fi
cmp "$STATE" "$tmp/original"
cmp "$OX_DIR/config.yaml" "$tmp/before"
[[ $(wc -l <"$tmp/restarts") == 2 ]]
rm "$tmp/bad"
other="dns-$(ox_revision)-8-1024-1"
bot_module_apply 123 oxidns "$op"
[[ $(ox_current) == 5-8192-2 && $(st '.oxidns.token') == fixture ]]
grep -q 'dns.quad9.net' "$OX_DIR/config.yaml"
if bot_module_apply 456 oxidns "$other"; then exit 1; fi
if bot_module_apply 123 oxidns "$op"; then exit 1; fi
echo '# hand edited' >>"$OX_DIR/config.yaml"
if bot_module_apply 123 oxidns "dns-$(ox_revision)-8-1024-1"; then exit 1; fi
grep -q 'hand edited' "$OX_DIR/config.yaml"
st_edit '.oxidns.mode="external" | del(.oxidns.settings)'
ox_config 3-4096-2 external >"$OX_EXTERNAL_CONFIG"
chmod 0640 "$OX_EXTERNAL_CONFIG"
# The Docker fresh suite runs this as root with a distinct reader and group.
if [[ ${AX_TEST_OX_GROUP:-0} == 1 ]]; then
  chmod 0711 "$tmp"
  chown 0:65533 "$OX_EXTERNAL_CONFIG"
fi
metadata=$(stat -c '%u:%g:%a' "$OX_EXTERNAL_CONFIG")
check_yaml() {
  [[ $(stat -c '%u:%g:%a' "$OX_EXTERNAL_CONFIG") == "$metadata" ]] || return 1
  if [[ ${AX_TEST_OX_GROUP:-0} == 1 ]]; then
    setpriv --reuid=65534 --regid=65533 --clear-groups cat "$OX_EXTERNAL_CONFIG" >/dev/null || return 1
    if setpriv --reuid=65534 --regid=65534 --clear-groups cat "$OX_EXTERNAL_CONFIG" 2>/dev/null; then return 1; fi
  fi
}
check_yaml
if ox_current; then exit 1; fi
if bot_module_apply 123 oxidns "dns-$(ox_revision)-8-1024-1"; then exit 1; fi
locked ox_settings_permission allow-settings
bot_module_apply 123 oxidns "dns-$(ox_revision)-8-1024-1"
grep -q 'dns.adguard-dns.com' "$OX_EXTERNAL_CONFIG"
grep -q 'json_api: true' "$OX_EXTERNAL_CONFIG"
grep -q 'level: info' "$OX_EXTERNAL_CONFIG"
[[ $(tail -1 "$tmp/restarts") == oxidns.service ]]
check_yaml
cp "$OX_EXTERNAL_CONFIG" "$tmp/saved.yaml"
cp "$STATE" "$tmp/saved.state"
rc=0
bot_module_apply 123 oxidns "dns-$(ox_revision)-8-8192-1" || rc=$?
[[ $rc == 78 ]]
check_yaml
cmp "$tmp/saved.yaml" "$OX_EXTERNAL_CONFIG"
cmp "$tmp/saved.state" "$STATE"
# Ownership errors must prevent publication, even before the first restart.
(
  chown() { return 1; }
  cp "$tmp/restarts" "$tmp/saved.restarts"
  if bot_module_apply 123 oxidns "dns-$(ox_revision)-8-4096-1"; then exit 1; fi
  cmp "$tmp/saved.restarts" "$tmp/restarts"
  cmp "$tmp/saved.yaml" "$OX_EXTERNAL_CONFIG"
  cmp "$tmp/saved.state" "$STATE"
  check_yaml
)
echo 'OxiDNS: external YAML ownership, mode and rollback passed'
locked ox_settings_permission deny-settings
if ox_current; then exit 1; fi
st_edit '.oxidns.enabled=false'
if ox_current; then exit 1; fi
(
  stat() { echo 0:600; }
  echo '{"url":"https://dns.example.com/dns-query","ip":"192.0.2.1"}' >"$OX_PROFILE_FILE"
  ox_config 16-4096-1 >"$tmp/profile"
  grep -q 'dns.example.com' "$tmp/profile"
  echo '{"url":"http://bad","ip":"999.0.0.1"}' >"$OX_PROFILE_FILE"
  if ox_custom; then exit 1; fi
)
echo 'OxiDNS settings: Telegram, single use, rollback, stale edits, external service and custom profile passed'
