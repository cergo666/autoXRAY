#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Source only the pure helper, never the privileged installer.
source /dev/stdin <<< "$(sed -n '/^install_event() {$/,/^}$/p; /^install_progress() {$/,/^}$/p' install.sh)"
unset AX_INSTALL_PROGRESS AX_INSTALL_EVENT_FD
[[ -z $(install_progress 25 'Настройка параметров') ]]
[[ -z $(AX_INSTALL_PROGRESS=0 install_progress 25 'Настройка параметров') ]]
[[ $(AX_INSTALL_PROGRESS=1 install_progress 25 'Настройка параметров') == '####25####Установка autoXRAY####Настройка параметров####' ]]
for fd in 0 1 2 01 bad; do
    if AX_INSTALL_EVENT_FD=$fd install_event 'test' >/dev/null 2>&1; then exit 1; fi
done
# Milestones must be strictly increasing and cannot claim successful completion.
awk '/^[[:space:]]*install_progress [0-9]+ / && !/Пропущено/ { if (n && $2 <= last) exit 1; last=$2; n++ } END { if (n < 10 || last != 99) exit 1 }' install.sh
echo 'Installer progress tests passed'
