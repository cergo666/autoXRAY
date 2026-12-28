#!/usr/bin/env bash
# Real keyboard/dispatcher, temporary state, no host services or Telegram traffic.
set -euo pipefail
cd "$(dirname "$0")/.."
export AX_DRY=1
AX_UNIT_TEST=1 source ./autoxray
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
STATE="$tmp/state"
MODULE_CONFIRM_DIR="$tmp/tickets"
BOT_TOKEN_FILE="$tmp/token"
echo fixture >"$BOT_TOKEN_FILE"
echo '{"bot":{"enabled":true,"admins":[123,456]},"telegram":{"enabled":true,"link":"tg://webproxy?server=test&secret=fixture"}}' >"$STATE"
tg_send() { printf '%s\n' "$2" >"$tmp/reply"; printf '%s\n' "${3:-}" >"$tmp/kb"; }
tg_edit() { tg_send "$1" "$3" "${4:-}"; }
tg_answer() { :; }
systemd-run() { printf '%s\n' "$*" >>"$tmp/jobs"; }
f2b_client() { return 1; }
export DRY=0
echo active >"$tmp/active"
systemctl() {
  case $1 in
    is-active) [[ $(cat "$tmp/active") == active ]] ;;
    show) cat "$tmp/active" ;;
    enable) echo active >"$tmp/active" ;;
    disable) echo inactive >"$tmp/active" ;;
    *) return 1 ;;
  esac
}
callback() { bot_callback 123 77 cb "$1"; }
button() { jq -er --arg p "$1" '[.inline_keyboard[][]|.callback_data|select(startswith($p))][0] // empty' "$tmp/kb"; }
bot_handle_update '{"message":{"from":{"id":123},"chat":{"id":123,"type":"group"},"text":"/modules"}}'
bot_handle_update '{"message":{"from":{"id":123},"chat":{"id":456,"type":"private"},"text":"/modules"}}'
bot_handle_update '{"message":{"from":{"id":789},"chat":{"id":789,"type":"private"},"text":"/modules"}}'
[[ ! -e $tmp/kb ]]
bot_handle_update '{"message":{"from":{"id":123},"chat":{"id":123,"type":"private"},"text":"/modules"}}'
button mod:view:telegram-bot >/dev/null
callback modules
button mod:view:telegram-proxy >/dev/null
jq -e 'all(.inline_keyboard[][]; (.callback_data|utf8bytelength)<=64)' "$tmp/kb" >/dev/null
callback mod:view:telegram-bot
if grep -q 'mod:ask' "$tmp/kb"; then exit 1; fi
callback mod:view:telegram-proxy
button mod:ask:telegram-proxy:disable >/dev/null
button mod:ask:telegram-proxy:update >/dev/null
if grep -q fixture "$tmp/kb" "$tmp/reply"; then exit 1; fi
callback mod:ask:telegram-proxy:disable
yes=$(button mod:yes:)
bot_module_callback 456 77 "$yes"
bot_module_callback 123 78 "$yes"
[[ ! -e $tmp/jobs ]]
callback "$yes"
callback "$yes"
[[ $(wc -l <"$tmp/jobs") == 1 ]]
grep -q 'bot-module-worker 123 telegram-proxy disable$' "$tmp/jobs"
callback mod:ask:telegram-proxy:update
yes=$(button mod:yes:)
callback "$(button mod:no:)"
callback "$yes"
callback mod:ask:telegram-proxy:update
yes=$(button mod:yes:)
sed -i 's/^[0-9]*/1/' "$MODULE_CONFIRM_DIR/123"
callback "$yes"
callback mod:ask:telegram-proxy:update
yes=$(button mod:yes:)
echo inactive >"$tmp/active"
callback "$yes"
echo active >"$tmp/active"
callback mod:ask:telegram-bot:disable
callback mod:ask:telegram-proxy:remove
callback mod:ask:ai-guardian:install
callback mod:ask:telegram-proxy:disable:extra
[[ $(wc -l <"$tmp/jobs") == 1 ]]
callback mod:ask:telegram-proxy:disable
yes=$(button mod:yes:)
mv "$BOT_TOKEN_FILE" "$tmp/hidden"
callback "$yes"
if bot_module_apply 123 telegram-proxy disable; then exit 1; fi
[[ $(wc -l <"$tmp/jobs") == 1 ]]
mv "$tmp/hidden" "$BOT_TOKEN_FILE"
# Simulate two simultaneous attempts against the same one-time ticket.
nonce=$(module_ticket issue 123 77 telegram-proxy update)
for i in 1 2; do (module_ticket take 123 77 "$nonce" >"$tmp/attempt$i" || true) & done
wait
[[ $(cat "$tmp"/attempt* | wc -l) == 1 ]]
# Preserve the secret across pause/resume, including a failed render.
state_lock_held() { return 0; }
export AX_ETC="$tmp"
render_all() { [[ ! -e $tmp/bad ]]; }
module_proxy_switch disable
[[ $(module_status telegram-proxy) == configured_disabled ]]
[[ $(module_remote_actions telegram-proxy) == enable ]]
[[ $(st '.telegram.link') == '' && $(cat "$tmp/active") == inactive ]]
module_proxy_switch enable
[[ $(st '.telegram.link') == 'tg://webproxy?server=test&secret=fixture' ]]
touch "$tmp/bad"
if module_proxy_switch disable 2>/dev/null; then exit 1; fi
[[ $(module_status telegram-proxy) == configured_enabled && $(cat "$tmp/active") == active ]]
[[ $(st '.telegram.link') == 'tg://webproxy?server=test&secret=fixture' ]]
# Remote allowlist and callback routing to the native SSH panel.
module_status() { echo active; }
bot_f2b_report() { echo "$*" > "$tmp/f2b"; }
callback mod:view:fail2ban
callback "$(button f2b:p:0)"
[[ $(cat "$tmp/f2b") == '123 0 77' ]]
module_status() { echo not_installed; }
callback mod:ask:fail2ban:install
callback "$(button mod:yes:)"
grep -q 'bot-module-worker 123 fail2ban install$' "$tmp/jobs"
(
  module_install() { echo private-output; echo "$1" >"$tmp/applied"; }
  with_update_lock() { "$@"; }
  tg_send() { echo "$2" >>"$tmp/sent"; }
  bot_module_job 123 fail2ban install
  [[ $(cat "$tmp/applied") == fail2ban ]]
  grep -q 'выполнено' "$tmp/sent"
  if grep -q private-output "$tmp/sent"; then exit 1; fi
  with_update_lock() { return 75; }
  if bot_module_job 123 fail2ban install; then exit 1; fi
  grep -q 'Другая операция' "$tmp/sent"
  if bot_module_job 123 telegram-bot disable; then exit 1; fi
)
echo 'Module menu tests passed'
