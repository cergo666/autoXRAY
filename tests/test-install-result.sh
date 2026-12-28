#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Source only the isolated helpers; never execute the installer on the host.
source /dev/stdin <<< "$(sed -n '/^install_event() {$/,/^}$/p; /^install_warning() {$/,/^}$/p; /^install_result() {$/,/^}$/p; /^install_core_healthy() {$/,/^}$/p' install.sh)"
# Used by helpers loaded dynamically from install.sh.
# shellcheck disable=SC2034
INSTALL_WARNINGS=()
# shellcheck disable=SC2034
YEL='' NC=''
unset AX_INSTALL_PROGRESS AX_INSTALL_EVENT_FD
[[ -z $(install_result) ]]
[[ $(AX_INSTALL_PROGRESS=1 install_result) == 'AX_INSTALL_RESULT=completed' ]]
install_warning warp_connect >/dev/null
install_warning bot_setup >/dev/null
[[ $(AX_INSTALL_PROGRESS=1 install_result) == 'AX_INSTALL_RESULT=warnings:warp_connect,bot_setup' ]]
[[ -z $(install_result) ]]
# Simulate independent service failures with no systemctl calls to the host.
failed=''
systemctl() { [[ ${*: -1} != "$failed" ]]; }
install_core_healthy
for failed in xray nginx; do
    if install_core_healthy; then exit 1; fi
done
echo 'Installer result tests passed'
