#!/usr/bin/env bash
# Запуск проверок: tests/run.sh [direct|bridge|install|supply-chain|unit|all] (по умолчанию all)
# Наборы независимы (каждый в своём контейнере), поэтому `all` запускает их параллельно и печатает журналы по очереди.
# AX_SERIAL=1 — по одному, с выводом в реальном времени.
set -euo pipefail
cd "$(dirname "$0")/.."
IMG=autoxray-test:local

run() {
  docker run --rm --cap-add NET_ADMIN -v "$PWD":/opt/autoxray:ro "$IMG" bash -c "/opt/autoxray/tests/$1"
}

suite() { # имя -> запуск набора
  case $1 in
    direct)  run e2e-direct.sh ;;
    bridge)  tests/e2e-bridge-host.sh ;;
    fresh)   run "e2e-install.sh fresh" ;;
    migrate) run "e2e-install.sh migrate" ;;
    verify)  run "e2e-install.sh verify" ;;
    supply-chain) run e2e-supply-chain.sh ;;
    unit)    PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-help.py && PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-live.py && PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-preview.py && PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-install-runner.py && PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-install-result.py && bash tests/test-install-result.sh && PYTHONDONTWRITEBYTECODE=1 python3 tests/test-tui-install-config.py && bash tests/test-install-progress.sh && bash tests/unit.sh && bash tests/test-modules.sh && bash tests/test-oxidns.sh && bash tests/test-oxidns-settings.sh && bash tests/test-module-menu.sh && bash tests/test-bot-self-update.sh && bash tests/test-fail2ban.sh && bash "$(dirname "$0")/test-server-rules.sh" ;;
  esac
}

case "${1:-all}" in
  direct)  suites=(direct) ;;
  bridge)  suites=(bridge) ;;
  install) suites=(fresh migrate verify) ;;
  supply-chain) suites=(supply-chain) ;;
  non-direct) suites=(bridge fresh migrate verify supply-chain) ;;
  unit)    suites=(unit) ;;
  all)     suites=(direct bridge fresh migrate verify supply-chain unit) ;;
  *) echo "usage: $0 [direct|bridge|install|supply-chain|non-direct|unit|all]"; exit 2 ;;
esac

if [[ ${suites[*]} != unit && ${AX_SKIP_BUILD:-0} != 1 ]]; then
  docker build -q -t "$IMG" tests/docker >/dev/null
fi

if [[ ${AX_SERIAL:-0} == 1 || ${#suites[@]} -eq 1 ]]; then
  for s in "${suites[@]}"; do suite "$s"; done
  exit 0
fi

logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
declare -A rc=() took=()
for s in "${suites[@]}"; do
  ( t=$SECONDS; r=0; suite "$s" >"$logs/$s.log" 2>&1 || r=$?; echo "$r $((SECONDS - t))" >"$logs/$s.rc" ) &
done
wait
bad=0
for s in "${suites[@]}"; do
  read -r rc[$s] took[$s] <"$logs/$s.rc"
  echo -e "\n\033[1;35m════ $s (${took[$s]} с) ════\033[0m"
  cat "$logs/$s.log"
  [[ ${rc[$s]} -eq 0 ]] || bad=1
done
echo
for s in "${suites[@]}"; do
  [[ ${rc[$s]} -eq 0 ]] && echo -e "  \033[1;32m✔\033[0m $s (${took[$s]} с)" || echo -e "  \033[1;31m✘\033[0m $s (${took[$s]} с)"
done
exit $bad
