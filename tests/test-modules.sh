#!/usr/bin/env bash
# Registry and operation validation tests: no system services or network changes.
set -euo pipefail
cd "$(dirname "$0")/.."
export AX_DRY=1
AX_UNIT_TEST=1 source ./autoxray
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
STATE="$tmp/state.json"
BOT_TOKEN_FILE="$tmp/token"
printf '%s\n' '{"bot":{"enabled":true,"admins":[123]},"telegram":{"enabled":false}}' > "$STATE"
cp "$STATE" "$tmp/original"
[[ $(module_status telegram-bot) == not_configured ]]
printf 'dummy\n' > "$BOT_TOKEN_FILE"
[[ $(module_status telegram-bot) == configured_enabled ]]
[[ $(module_status telegram-proxy) == not_enabled ]]
[[ $(module_status ai-guardian) == unavailable ]]
[[ $(module_status ai-assistant) == unavailable ]]
if module_status '../../bad'; then exit 1; fi
command() { if [[ $* == '-v fail2ban-client' ]]; then return 1; else builtin command "$@"; fi; }
[[ $(module_status fail2ban) == not_installed ]]
command() { if [[ $* == '-v fail2ban-client' ]]; then return 0; else builtin command "$@"; fi; }
f2b_client() { return 0; }
[[ $(module_status fail2ban) == active ]]
f2b_client() { return 1; }
[[ $(module_status fail2ban) == sshd_unavailable ]]
[[ $(cmd_modules status ai-assistant) == 'ai-assistant: unavailable' ]]
[[ $(cmd_modules list | wc -l) == 5 ]]
if (cmd_modules install ai-assistant) 2>/dev/null; then exit 1; fi
if (cmd_modules status unknown) 2>/dev/null; then exit 1; fi
cmp "$STATE" "$tmp/original"
# Telegram must not expose the registry to non-admins.
tg_send() { printf '%s\n' "$1" >> "$tmp/sent"; }
bot_modules_show 456
[[ ! -e $tmp/sent ]]
bot_modules_show 123
[[ $(cat "$tmp/sent") == 123 ]]
# An advertised operation must be explicitly confirmed and never run in dry mode.
[[ $(cmd_modules actions fail2ban) == install ]]
[[ $(cmd_modules actions telegram-bot) == $'enable\ndisable\nprovision' ]]
if (cmd_modules install telegram-bot --yes) 2>/dev/null; then exit 1; fi
for id in ai-guardian ai-assistant; do
  [[ $(cmd_modules actions "$id") == none ]]
  if (cmd_modules install "$id" --yes) 2>/dev/null; then exit 1; fi
done
[[ $(cmd_modules actions telegram-proxy) == $'update\nprovision\nenable\ndisable' ]]
if (cmd_modules install telegram-proxy --yes) 2>/dev/null; then exit 1; fi
[[ $(cmd_modules health telegram-proxy) == 'telegram-proxy: unknown' ]]
[[ $(cmd_modules health telegram-bot) == 'telegram-bot: unknown' ]]
[[ $(cmd_modules health ai-assistant) == 'ai-assistant: unavailable' ]]
if (cmd_modules health unknown) 2>/dev/null; then exit 1; fi
if (cmd_modules actions unknown) 2>/dev/null; then exit 1; fi
with_update_lock() { touch "$tmp/unexpected-operation"; return 0; }
if (cmd_modules install fail2ban) 2>/dev/null; then exit 1; fi
if (cmd_modules install fail2ban --yes extra) 2>/dev/null; then exit 1; fi
if (cmd_modules install fail2ban --yes) 2>/dev/null; then exit 1; fi
if (cmd_modules update telegram-proxy) 2>/dev/null; then exit 1; fi
if (cmd_modules update telegram-proxy --yes extra) 2>/dev/null; then exit 1; fi
if (cmd_modules update fail2ban --yes) 2>/dev/null; then exit 1; fi
if (cmd_modules update telegram-proxy --yes) 2>/dev/null; then exit 1; fi
for action in enable disable; do
  if (cmd_modules "$action" telegram-bot) 2>/dev/null; then exit 1; fi
  if (cmd_modules "$action" telegram-bot --yes extra) 2>/dev/null; then exit 1; fi
  if (cmd_modules "$action" fail2ban --yes) 2>/dev/null; then exit 1; fi
  if (cmd_modules "$action" telegram-bot --yes) 2>/dev/null; then exit 1; fi
done
[[ ! -e $tmp/unexpected-operation ]]
# Mock systemctl for runtime probes without modifying actual services.
(
  # shellcheck disable=SC2034  # Used by sourced module_health
  DRY=0
  systemctl() { [[ $* == 'is-active --quiet telemt' || $* == 'is-active --quiet autoxray-bot' ]]; }
  [[ $(module_health telegram-bot) == active ]]
  [[ $(module_health telegram-proxy) == not_active ]]
  systemctl() { return 0; }
  [[ $(module_health telegram-proxy) == active ]]
)
cmp "$STATE" "$tmp/original"
# Lifecycle implementation: isolate state, never access real systemd or units.
(
  AX_ETC="$tmp"
  # shellcheck disable=SC2034  # Used by sourced state functions
  LOCK="$tmp/state.lock"
  STATE="$tmp/toggle.json"
  cp "$tmp/original" "$STATE"
  cp "$BOT_TOKEN_FILE" "$tmp/original-token"
  runtime=inactive
  bot_write_unit() { :; }
  svc() {
    case "$*" in
      daemon-reload) return 0 ;;
      'enable --now autoxray-bot') runtime=active ;;
      'disable --now autoxray-bot') runtime=inactive ;;
      *) return 1 ;;
    esac
  }
  systemctl() {
    [[ $* == 'show --property=ActiveState --value autoxray-bot' ]] || return 1
    printf '%s\n' "$runtime"
  }
  module_bot_set_enabled false >/dev/null
  [[ $(module_status telegram-bot) == configured_disabled && $runtime == inactive ]]
  module_bot_set_enabled true >/dev/null
  [[ $(module_status telegram-bot) == configured_enabled && $runtime == active ]]
  cmp <(jq -S . "$STATE") <(jq -S . "$tmp/original")
  cmp "$BOT_TOKEN_FILE" "$tmp/original-token"
  module_bot_set_enabled true >/dev/null # repeated operation
  svc() { return 1; }
  if module_bot_set_enabled false >/dev/null 2>&1; then exit 1; fi
  [[ $(module_status telegram-bot) == configured_disabled ]]
  svc() { return 0; }
  if module_bot_set_enabled false >/dev/null 2>&1; then exit 1; fi # still active
  systemctl() { return 1; }
  if module_bot_set_enabled true >/dev/null 2>&1; then exit 1; fi
  BOT_TOKEN_FILE="$tmp/missing-token"
  if module_bot_set_enabled true >/dev/null 2>&1; then exit 1; fi
)
# Bootstrap: no state required for skip, no host mutation, explicit opt-in.
(
  STATE="$tmp/missing-state"
  unset AX_FAIL2BAN
  cmd_modules bootstrap fail2ban </dev/null
  AX_FAIL2BAN=n cmd_modules bootstrap fail2ban </dev/null
  if (AX_FAIL2BAN=invalid cmd_modules bootstrap fail2ban) 2>/dev/null; then exit 1; fi
  if (AX_FAIL2BAN=y cmd_modules bootstrap fail2ban) 2>/dev/null; then exit 1; fi
  if (cmd_modules bootstrap ai-assistant) 2>/dev/null; then exit 1; fi
  if (cmd_modules bootstrap fail2ban extra) 2>/dev/null; then exit 1; fi
  if (cmd_modules install fail2ban --yes) 2>/dev/null; then exit 1; fi
  [[ ! -e $STATE && ! -e $tmp/unexpected-operation ]]
  cp "$tmp/original" "$STATE"
  if (cmd_modules bootstrap fail2ban) 2>/dev/null; then exit 1; fi
  cmp "$STATE" "$tmp/original"
)
# Provisioning validates arguments and never enters maintenance in dry runs.
for id in telegram-bot telegram-proxy; do
  if (cmd_modules provision "$id") 2>/dev/null; then exit 1; fi
  if (cmd_modules provision "$id" --yes extra) 2>/dev/null; then exit 1; fi
  if (cmd_modules provision "$id" --yes) 2>/dev/null; then exit 1; fi
done
if (cmd_modules provision ai-guardian --yes) 2>/dev/null; then exit 1; fi
[[ ! -e $tmp/unexpected-operation ]]
# Exercise adapters without invoking actual component installers or systemd.
(
  STATE="$tmp/proxy.json"
  printf '%s\n' '{"domain":"vpn.test","users":[],"web":"/var/www/vpn.test","socks":{"user":"u","pass":"p"},"telegram":{"enabled":false}}' > "$STATE"
  TPL_DIR="$tmp/templates"
  mkdir -p "$TPL_DIR/telegram"
  cat > "$TPL_DIR/telegram/install.sh" <<'EOF'
[[ $DOMAIN == vpn.test && $WEB_PATH == /var/www/vpn.test && $socksUser == u && $socksPasw == p ]] || exit 1
MTProto='tg://webproxy?server=vpn.test&secret=fixture'
EOF
  AX_ETC="$tmp"
  LOCK="$tmp/proxy.lock"
  module_health() { echo active; }
  render_all() {
    state_lock_held || return 1
    echo render >>"$tmp/renders"
    [[ -f $tmp/render-ok ]]
  }
  mv "$TPL_DIR/telegram/install.sh" "$tmp/working-installer"
  printf '%s\n' 'exit 1' > "$TPL_DIR/telegram/install.sh"
  if module_proxy_provision >/dev/null 2>&1; then exit 1; fi
  [[ ! -e $tmp/renders && $(module_status telegram-proxy) == not_enabled ]]
  mv "$tmp/working-installer" "$TPL_DIR/telegram/install.sh"
  # The first render fails after cmd_telegram has persisted the link.
  if module_proxy_provision >/dev/null 2>&1; then exit 1; fi
  [[ $(module_status telegram-proxy) == configured_enabled ]]
  [[ $(st '.telegram.link') == 'tg://webproxy?server=vpn.test&secret=fixture' ]]
  cp "$STATE" "$tmp/saved-proxy"
  printf '%s\n' 'exit 1' > "$TPL_DIR/telegram/install.sh"
  if module_proxy_provision >/dev/null 2>&1; then
    echo 'Retry reported success despite failed render' >&2
    exit 1
  fi
  touch "$tmp/render-ok"
  module_proxy_provision >/dev/null
  [[ $(wc -l <"$tmp/renders") -eq 3 ]]
  cmp "$STATE" "$tmp/saved-proxy"
  module_health() { printf '%s\n' not_active; }
  if module_proxy_provision >/dev/null 2>&1; then exit 1; fi
)
(
  cmd_bot() { [[ $* == 'setup --token fixture --admin 123' ]] && touch "$tmp/bot-setup"; }
  module_health() { printf '%s\n' active; }
  AX_BOT_TOKEN=fixture AX_BOT_ADMIN=123 module_bot_provision </dev/null
  [[ -e $tmp/bot-setup ]]
  rm "$tmp/bot-setup"
  if AX_BOT_TOKEN=fixture AX_BOT_ADMIN='' module_bot_provision </dev/null 2>/dev/null; then exit 1; fi
  [[ ! -e $tmp/bot-setup ]]
)
# Exercise the TUI stdin contract with real bot_setup and fake Telegram responses.
(
  AX_ETC="$tmp"
  STATE="$AX_ETC/bot-state.json"
  BOT_TOKEN_FILE="$tmp/tui.token"
  printf '{}\n' >"$STATE"
  state_lock_held() { return 0; }
  bot_write_unit() { :; }
  svc() { :; }
  tg_send() { :; }
  tg_call() {
    [[ $1 == getMe ]] || return 1
    printf '%s\n' '{"ok":true,"result":{"username":"fixture"}}'
  }
  fixture='123456:abcdefghijklmnopqrstuvwx'
  bot_setup --admin 1234 <<<"$fixture" >"$tmp/setup.log" 2>&1
  [[ $(cat "$BOT_TOKEN_FILE") == "$fixture" && $(stat -c %a "$BOT_TOKEN_FILE") == 600 ]]
  jq -e '.bot.enabled and .bot.admins == [1234]' "$STATE" >/dev/null
  tg_call() { echo '{"ok":false}'; }
  if (bot_setup --admin 1234 <<<"${fixture}X") >>"$tmp/setup.log" 2>&1; then exit 1; fi
  [[ $(cat "$BOT_TOKEN_FILE") == "$fixture" && ! -e $tmp/.bot.token.new ]]
  if grep -Fq "$fixture" "$tmp/setup.log" "$STATE"; then exit 1; fi
)
echo 'Module registry tests passed'
