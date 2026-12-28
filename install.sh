#!/bin/bash
# autoXRAY — установщик: selfsteal VLESS RAW/XHTTP + Hysteria2 + Web Proxy Telegram
# с несколькими пользователями (CLI `autoxray`) и опциональным WARP.
#
# Запуск:  bash -c "$(curl -L https://github.com/cergo666/autoXRAY/releases/latest/download/install.sh)" -- домен.com
# Мост RU -> EU: добавьте vless:// ссылки EU-серверов после домена (XHTTP/RAW TLS):
#          ... -- домен.com "vless://..." "vless://..."
# Автоматизация: AX_TG=y|n AX_OXIDNS=y|n AX_FP=1..8 AX_USER=имя AX_WARP=n|y|ru AX_FAIL2BAN=y|n bash install.sh домен.com
# Отладка из локальной копии репозитория: AUTOXRAY_SRC=/путь/к/репозиторию

GRN='\033[1;32m'
RED='\033[1;31m'
YEL='\033[1;33m'
CYAN='\033[1;36m'
MAG='\033[1;35m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

AX_RELEASE="3.23.0"
AX_REF_DEFAULT="main"   # при выпуске релиза заменяется на тег (см. .github/workflows/release.yml)
AX_REF="${AUTOXRAY_REF:-$AX_REF_DEFAULT}"
RAW="${AUTOXRAY_RAW:-https://raw.githubusercontent.com/cergo666/autoXRAY}/$AX_REF"
SUMS_URL="${AX_SUMS_BASE:-https://github.com/cergo666/autoXRAY/releases/download}/$AX_REF/FILES.sha256"
XRAY_VERSION="${AX_XRAY_VERSION:-v26.10.31}"

die() { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

INSTALL_UI=auto
case ${1:-} in
    --tui|--tui-setup)
        action=$1
        shift
        [[ -n ${BASH_SOURCE[0]:-} ]] || die "Для TUI нужна локальная копия проекта."
        root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
        [[ -f $root/tools/tui_installer.py ]] || die "Нет tools/tui_installer.py. Запустите из полной копии проекта."
        venv="${HOME:?}/.local/share/autoxray/tui-3.0.6"
        if (( EUID == 0 )); then venv=/root/.local/share/autoxray/tui-3.0.6; fi
        if [[ $action == --tui-setup ]]; then
            [[ $# -eq 0 ]] || die "Использование: bash install.sh --tui-setup"
            umask 077
            python3 -m venv "$venv" || die "Установите python3 и python3-venv, затем повторите настройку."
            "$venv/bin/python" -m pip install --only-binary=:all: --require-hashes -r "$root/tools/tui-requirements.txt" || die "Не удалось установить зависимости TUI."
            (cd "$root/tools" && "$venv/bin/python" -B -c 'from tui_progress import check_dependencies; check_dependencies()') || die "Проверка TUI не пройдена."
            echo "Готово. Для предпросмотра выполните bash install.sh --tui"
            exit 0
        fi
        py=python3
        if [[ -x $venv/bin/python ]]; then py=$venv/bin/python; fi
        command -v "$py" >/dev/null || die "Установите python3 и python3-venv."
        exec "$py" -B "$root/tools/tui_installer.py" "$@"
        ;;
    --wizard) INSTALL_UI=wizard; shift ;;
    --plain) INSTALL_UI=plain; shift ;;
    --help|-h)
        echo "Использование: bash install.sh [--wizard|--plain] [домен [vless://узел ...]]"
        echo "Локальная копия: bash install.sh --tui-setup | --tui [--install-local]"
        exit 0 ;;
esac
if [[ $INSTALL_UI == auto ]]; then
    INSTALL_UI=plain
    if [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb && -z ${AX_TG:-}${AX_FP:-}${AX_USER:-}${AX_WARP:-} ]]; then
        INSTALL_UI=wizard
    fi
fi
[[ $INSTALL_UI != wizard || ( -t 0 && -t 1 && ${TERM:-dumb} != dumb ) ]] || die "Для мастера нужен интерактивный терминал."

# Private final report: retain exit status but do not expose credentials to
# the opt-in TUI diagnostics. Ordinary CLI output remains unchanged.
install_private_report() {
    if [[ ${AX_INSTALL_DIAGNOSTICS:-0} == 1 && ${AX_INSTALL_PROGRESS:-0} == 1 && -n ${AX_INSTALL_EVENT_FD:-} ]]; then
        "$@" >/dev/null 2>&1
    else
        "$@"
    fi
}

# Opt-in progress protocol for a frontend; ordinary stdout remains unchanged by default.
# A dedicated descriptor is optional for compatibility with the stdout protocol.
install_event() {
    if [[ -n ${AX_INSTALL_EVENT_FD:-} ]]; then
        [[ $AX_INSTALL_EVENT_FD =~ ^[1-9][0-9]*$ && $AX_INSTALL_EVENT_FD != 1 && $AX_INSTALL_EVENT_FD != 2 ]] || return 1
        printf '%s\n' "$1" >&"$AX_INSTALL_EVENT_FD"
    else
        printf '%s\n' "$1"
    fi
}

install_progress() {
    if [[ ${AX_INSTALL_PROGRESS:-0} == 1 ]]; then
        install_event "####$1####Установка autoXRAY####$2####" || die "Канал событий установки недоступен."
    fi
    return 0
}

# Terminal result is separate from percentages. Only fixed diagnostic codes
# enter this record; do not include raw command output or user-supplied values.
INSTALL_WARNINGS=()
install_warning() {
    INSTALL_WARNINGS+=("$1")
    if [[ -n ${2:-} ]]; then echo -e "${YEL}$2${NC}"; fi
    return 0
}

install_result() {
    [[ ${AX_INSTALL_PROGRESS:-0} == 1 ]] || return 0
    if (( ${#INSTALL_WARNINGS[@]} )); then
        local IFS=,
        install_event "AX_INSTALL_RESULT=warnings:${INSTALL_WARNINGS[*]}"
    else
        install_event 'AX_INSTALL_RESULT=completed'
    fi
}

# Probe each service separately: systemctl is-active with multiple units
# can succeed when only one unit is active.
install_core_healthy() {
    systemctl is-active --quiet xray && systemctl is-active --quiet nginx
}

if [[ ${AX_INSTALL_PROGRESS:-0} == 1 && -n ${AX_INSTALL_EVENT_FD:-} ]]; then
    [[ $AX_INSTALL_EVENT_FD =~ ^[1-9][0-9]*$ && $AX_INSTALL_EVENT_FD != 1 && $AX_INSTALL_EVENT_FD != 2 ]] || die "Некорректный канал событий установки."
fi
install_progress 0 "Проверка окружения"


[[ $EUID -eq 0 ]] || die "Скрипту нужны root права!"
. /etc/os-release 2>/dev/null
[[ "$ID" =~ ^(debian|ubuntu)$ ]] || die "Поддерживаются только Debian и Ubuntu!"

install_stage() {
    printf '\n %b▌ %s%b  %s\n' "$BOLD$CYAN" "$1" "$NC" "$2"
}

# Самодостаточное меню: к моменту первого экрана пакеты ещё не устанавливались.
install_menu() {
    local var=$1 title=$2 current=$3 key rest i count
    shift 3; count=$#
    local items=("$@")
    printf '\n %b%s%b  %b↑↓ · Enter · цифра · q%b\n' "$BOLD" "$title" "$NC" "$DIM" "$NC"
    while :; do
        for ((i = 0; i < count; i++)); do
            if ((i == current)); then printf '\033[2K  %b› %s%b\n' '\033[7m' "${items[i]}" "$NC"
            else printf '\033[2K    %d. %s\n' "$((i + 1))" "${items[i]}"; fi
        done
        IFS= read -rsn1 key || die "Установка отменена."
        case $key in
            '') printf -v "$var" '%s' "$current"; return ;;
            q) die "Установка отменена." ;;
            $'\033')
                IFS= read -rsn2 -t 0.3 rest
                case $rest in
                    '[A') current=$(( (current + count - 1) % count )) ;;
                    '[B') current=$(( (current + 1) % count )) ;;
                    '') die "Установка отменена." ;;
                esac ;;
            [1-9]) if ((key <= count)); then printf -v "$var" '%s' "$((key - 1))"; return; fi ;;
        esac
        printf '\033[%dA' "$count"
    done
}

if [[ $INSTALL_UI == wizard ]]; then
    printf '%b\n' "${CYAN}  ╭──────────────────────────────────────────╮${NC}"
    printf '%b  │%b  %-40s%b│%b\n' "$CYAN" "$BOLD" "autoXRAY $AX_RELEASE" "$CYAN" "$NC"
    printf '%b\n' "${CYAN}  ╰──────────────────────────────────────────╯${NC}"
    printf '    Мастер установки · %s %s · %s\n' "$ID" "${VERSION_ID:-}" "$AX_REF"
else
    echo -e "${CYAN}${BOLD}  autoXRAY $AX_RELEASE${NC}  ${DIM}· $ID ${VERSION_ID:-} · $AX_REF${NC}"
fi
DOMAIN=${1:-}
if [[ $# -gt 0 ]]; then shift; fi
VLESS_URLS=("$@")
AX_STATE=/etc/autoxray/state.json
EXISTING_MODE=
if [[ -f $AX_STATE ]] && command -v jq >/dev/null; then
    EXISTING_MODE=$(jq -er '.mode // "direct"' "$AX_STATE") || die "Не удалось прочитать существующую установку."
    if [[ $INSTALL_UI == wizard && -z $DOMAIN ]]; then DOMAIN=$(jq -r '.domain // empty' "$AX_STATE"); fi
fi
if [[ $INSTALL_UI == wizard && -z $DOMAIN ]]; then
    read -r -p " Домен сервера: " DOMAIN || die "Установка отменена."
fi
[[ -n "$DOMAIN" ]] || die "Домен не задан. Пример: bash install.sh vpn.example.com"
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "Недопустимое имя домена: $DOMAIN"

INIT_MODE=direct
INIT_NODES=()
if [[ $INSTALL_UI == wizard && -z $EXISTING_MODE && ${#VLESS_URLS[@]} -eq 0 ]]; then
    install_menu choice "Режим работы" 0 "Direct · сервер для клиентов" "RU → EU · российский вход и EU-выходы"
    if ((choice == 1)); then
        while :; do
            read -rs -p " VLESS-ссылка EU (Enter завершает список): " link || die "Установка отменена."
            printf '\n'
            [[ -n $link ]] || break
            [[ $link == vless://* ]] || die "Ссылка EU должна начинаться с vless://."
            VLESS_URLS+=("$link")
        done
        (("${#VLESS_URLS[@]}" > 0)) || die "Для режима RU → EU нужен хотя бы один EU-узел."
    fi
fi
if ((${#VLESS_URLS[@]} > 0)); then
    INIT_MODE=bridge
    for u in "${VLESS_URLS[@]}"; do
        [[ "$u" == vless://* ]] || die "Неверная ссылка EU (ожидается vless://...)."
        INIT_NODES+=(--node "$u")
    done
fi
INIT_MODE=${EXISTING_MODE:-$INIT_MODE}
if [[ -n $EXISTING_MODE && $(jq -r .domain "$AX_STATE") != "$DOMAIN" ]]; then
    die "На сервере уже настроен другой домен. Проверьте $AX_STATE."
fi

GH_MIRRORS=("https://gh-proxy.org/" "https://gh-proxy.com/")
gh_curl() {
    local url=$1; shift
    curl -fsSL "$@" "$url" && return 0
    if [[ $url == https://github.com/* || $url == https://raw.githubusercontent.com/* ]]; then
        local m
        for m in "${GH_MIRRORS[@]}"; do
            curl -fsSL "$@" "${m}${url}" && return 0
        done
        if [[ $url =~ ^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/(.+)$ ]]; then
            curl -fsSL "$@" "https://cdn.jsdelivr.net/gh/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}@${BASH_REMATCH[3]}/${BASH_REMATCH[4]}" && return 0
        fi
    fi
    return 1
}

# fetch <путь в репозитории> — печатает файл в stdout (локальная копия или raw.githubusercontent + зеркала)
fetch() {
    if [[ -n "$AUTOXRAY_SRC" ]]; then cat "$AUTOXRAY_SRC/$1"; else gh_curl "$RAW/$1" --retry 2; fi
}

# ask <ПЕРЕМЕННАЯ> <вопрос> <по умолчанию> — если переменная уже задана в окружении, не спрашиваем
ask() {
    local var=$1 prompt=$2 def=$3 val
    if [[ -n "${!var}" ]]; then return; fi
    if ! read -r -p "$(echo -e "${YEL}${prompt}${NC} ")" val && [[ $INSTALL_UI == wizard ]]; then
        die "Установка отменена."
    fi
    printf -v "$var" '%s' "${val:-$def}"
}

# ==========================================
# Вопросы
# ==========================================
install_options() {
    if [[ $INSTALL_UI == wizard ]]; then
        if [[ -z $AX_TG ]]; then
            install_menu choice "Telegram Web Proxy" 0 "Установить" "Пропустить"
            AX_TG=y; [[ $choice == 1 ]] && AX_TG=n
        fi
        if [[ -z $AX_OXIDNS ]]; then
            install_menu choice "OxiDNS · личный DoH через HTTPS 443 (x86_64)" 0 "Пропустить" "Установить"
            AX_OXIDNS=n; [[ $choice == 1 ]] && AX_OXIDNS=y
        fi
        if [[ -z $AX_FP ]]; then
            install_menu choice "TLS fingerprint" 1 Chrome Firefox Safari iOS Android Edge 360 QQ
            AX_FP=$((choice + 1))
        fi
        if [[ $INIT_MODE == direct && -z $AX_WARP ]]; then
            install_menu choice "Выход Cloudflare WARP" 0 "Выключен" "Только выбранные домены" "Российские сайты на сервере"
            warp_choices=(n y ru); AX_WARP=${warp_choices[choice]}
        fi
    fi
    if [[ -t 0 && -z $AX_OXIDNS && -z $AX_TG ]]; then
        ask AX_OXIDNS "Установить OxiDNS с личным DoH на 443 (x86_64)? (y/N)" n
    fi
    AX_OXIDNS=${AX_OXIDNS:-n}
    [[ $AX_OXIDNS =~ ^[YyNn]$ ]] || die 'AX_OXIDNS: укажите y или n.'
    ask AX_TG "Устанавливать Web Proxy для Telegram? (y/n, по умолчанию y):" y
    [[ "$AX_TG" =~ ^[Yy]$ ]] && INSTALL_MTP=true || INSTALL_MTP=false

    if [ -z "$AX_FP" ]; then
        echo -e "\n${YEL}Выберите TLS fingerprint для маскировки трафика:${NC}"
        echo "1) chrome    3) safari   5) android   7) 360"
        echo "2) firefox   4) ios      6) edge      8) qq"
        read -r -p "Введите номер [1-8] (по умолчанию 2 - firefox): " AX_FP
    fi
    case $AX_FP in
        1) fpBro="chrome" ;;   3) fpBro="safari" ;;  5) fpBro="android" ;; 7) fpBro="360" ;;
        2) fpBro="firefox" ;;  4) fpBro="ios" ;;     6) fpBro="edge" ;;    8) fpBro="qq" ;;
        chrome|firefox|safari|ios|android|edge|360|qq) fpBro=$AX_FP ;;
        *) fpBro="firefox" ;;
    esac

    ask AX_USER "Имя первого пользователя (латиница, цифры, _ -; по умолчанию main):" main
    [[ "$AX_USER" =~ ^[A-Za-z0-9_-]{1,24}$ ]] || die "Недопустимое имя пользователя: $AX_USER"

    WARP_MODE=off
    if [ "$INIT_MODE" = direct ]; then
        if [ -z "$AX_WARP" ]; then
            echo -e "\n${BOLD}${YEL}Cloudflare WARP${NC}"
            echo "  Часть трафика сервер сможет выпускать не напрямую, а через сеть Cloudflare."
            echo "  Это касается только того, что дошло до сервера. Что клиент отправит на сервер, решает его маршрутизация."
            echo -e "  ${CYAN}n${NC}   не нужен"
            echo -e "  ${CYAN}y${NC}   включить, нужные сайты вы добавите сами: ${DIM}autoxray warp add сайт.com${NC}"
            echo -e "  ${CYAN}ru${NC}  включить и пускать через WARP российские сайты, которые дошли до сервера"
            echo -e "      ${DIM}Клиенты с маршрутизацией (подписка) российские сайты на сервер не шлют, они открываются напрямую.${NC}"
            echo -e "      ${DIM}Чтобы такой клиент слал их на сервер: autoxray user set имя --ru server${NC}"
            echo -e "      ${DIM}Клиенты без маршрутизации (ссылка vless:// в роутере) отправляют на сервер всё, что вы им настроили.${NC}"
        fi
        ask AX_WARP "Ваш выбор [n]:" n
        case $AX_WARP in y|Y) WARP_MODE=on ;; ru|RU) WARP_MODE=ru ;; esac
    fi

    WARP_DEPTH=quick
    WARP_NIGHTLY=on
    if [ "$WARP_MODE" != off ]; then
        if [[ $INSTALL_UI == wizard && -z $AX_WARP_SCAN ]]; then
            install_menu choice "Глубина поиска WARP" 0 "Быстрая" "Подробная" "Все IPv4-адреса"
            AX_WARP_SCAN=$((choice + 1))
        fi
        if [ -z "$AX_WARP_SCAN" ]; then
            echo -e "\n${BOLD}${YEL}Поиск самого быстрого адреса WARP${NC}"
            echo "  У Cloudflare тысячи адресов WARP, от выбранного зависит задержка. Скорость меряется через туннель на российских сайтах (yandex.ru, vk.ru, rutube.ru)."
            echo -e "  ${CYAN}1${NC}  быстро: по одному адресу из каждого диапазона, около 15 адресов, несколько секунд"
            echo -e "  ${CYAN}2${NC}  подробно: по 20 адресов из диапазона, около 280, 1-3 минуты"
            echo -e "  ${CYAN}3${NC}  все адреса диапазонов, около 3500, может занять десятки минут"
            echo "  После замера скорости три самых быстрых проверяются на стабильность (серия запросов с паузой), это ещё 2-3 минуты."
        fi
        ask AX_WARP_SCAN "Ваш выбор [1]:" 1
        case $AX_WARP_SCAN in 2|more) WARP_DEPTH="more" ;; 3|all) WARP_DEPTH="all" ;; esac
        if [ -z "$AX_WARP_NIGHT" ]; then
            echo -e "\n  Каждую ночь можно перепроверять 15 лучших адресов. Если все медленнее 300 мс, пересканируется весь выбранный набор,"
            echo "  и запомнится новый лучший адрес (Xray при этом перезапускается, только если адрес заметно лучше текущего)."
        fi
        ask AX_WARP_NIGHT "Включить ночную проверку? (Y/n) [Y]:" Y
        [[ "$AX_WARP_NIGHT" =~ ^[Nn]$ ]] && WARP_NIGHTLY=off
    fi

    if [[ $INSTALL_UI == wizard ]]; then
        install_stage "План" "Проверьте параметры установки"
        printf '   Домен          %s\n   Режим          %s\n   Первый клиент  %s\n   Fingerprint    %s\n   Telegram       %s\n   WARP           %s\n' \
            "$DOMAIN" "$INIT_MODE" "$AX_USER" "$fpBro" "$AX_TG" "$WARP_MODE"
        echo "   OxiDNS         $AX_OXIDNS"
        if [[ -n $EXISTING_MODE ]]; then
            echo "   Используются параметры и пользователи существующей установки."
        elif [[ $INIT_MODE == bridge ]]; then
            printf '   EU-узлов       %d\n' "${#VLESS_URLS[@]}"
        fi
        DNS_PREVIEW=$(timeout 5 getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u | paste -sd ' ' -)
        printf '   DNS A          %s\n' "${DNS_PREVIEW:-адрес не найден}"
        if command -v ss >/dev/null; then
            PORT_PREVIEW=$(ss -H -ltnu '( sport = :80 or sport = :443 )' 2>/dev/null)
            if [[ -n $PORT_PREVIEW ]]; then
                echo "   Локальные слушатели на 80/443"
                printf '%s\n' "$PORT_PREVIEW" | sed 's/^/     /'
            else
                echo "   Локальных слушателей на 80/443 нет."
            fi
        fi
        install_menu choice "Применить этот план?" 0 "Начать установку" "Отмена"
        [[ $choice == 0 ]] || die "Установка отменена."
    fi

}

[[ $INSTALL_UI != wizard ]] || install_options

# ==========================================
# Пакеты и nginx
# ==========================================
install_progress 5 "Установка зависимостей"
KEYRING_PKG=$([ "$ID" = "ubuntu" ] && echo "ubuntu-keyring" || echo "debian-archive-keyring")

install_stage "1/6" "Системные пакеты и nginx"
echo -e "${YEL}Подготовка официального репозитория Nginx для $ID ($VERSION_CODENAME)...${NC}"
apt-get update || die "apt-get update не выполнен"
apt-get install -y curl iproute2 gnupg2 ca-certificates lsb-release "$KEYRING_PKG" jq dnsutils openssl wget tar socat cron gettext-base qrencode util-linux git openssh-client python3 \
    || die "Не удалось установить зависимости"

NGINX_KEY_TMP=$(mktemp)
curl -fsSL --retry 2 https://nginx.org/keys/nginx_signing.key -o "$NGINX_KEY_TMP" \
    || die "Не удалось получить ключ nginx.org"
NGINX_KEY_FINGERPRINT="573BFD6B3D8FBC641079A6ABABF5BD827BD9BF62"
gpg --show-keys --with-colons "$NGINX_KEY_TMP" 2>/dev/null \
    | awk -F: '$1 == "fpr" { print toupper($10) }' \
    | grep -qx "$NGINX_KEY_FINGERPRINT" \
    || die "Отпечаток ключа nginx.org не совпал с опубликованным: ключ не установлен."
gpg --batch --dearmor --yes -o /usr/share/keyrings/nginx-archive-keyring.gpg "$NGINX_KEY_TMP" </dev/null \
    || die "Не удалось преобразовать ключ nginx.org"
rm -f "$NGINX_KEY_TMP"

echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/$ID $VERSION_CODENAME nginx" \
    | tee /etc/apt/sources.list.d/nginx.list >/dev/null

echo -e "Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n" \
    | tee /etc/apt/preferences.d/99nginx >/dev/null

apt-get update
apt-get install -y nginx || die "Не удалось установить nginx"
systemctl enable --now nginx
systemctl enable --now cron

# ==========================================
# Проверка DNS
# ==========================================
install_progress 20 "Проверка DNS"
LOCAL_IPS=$(hostname -I)
DNS_IPS=$(dig +short "$DOMAIN" | grep -E '^[0-9]+\.')
MATCH=false
for ip in $DNS_IPS; do [[ " $LOCAL_IPS " == *" $ip "* ]] && MATCH=true; done

if [ "$MATCH" != true ]; then
    # VPS за NAT: сравним с внешним адресом
    EXT_IP=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null)
    for ip in $DNS_IPS; do [[ -n "$EXT_IP" && "$ip" == "$EXT_IP" ]] && MATCH=true; done
fi

if [ "$MATCH" != true ]; then
    echo -e "${RED}❌ Внимание: A-запись $DOMAIN (${DNS_IPS:-нет}) не совпадает с IP сервера ($LOCAL_IPS).${NC}"
    echo -e "${YEL}Укажите в DNS одну A-запись для вашего домена — IP этого сервера.${NC}"
    read -r -p "Продолжить на ваш страх и риск? (y/N): " choice
    [[ "$choice" =~ ^[Yy]$ ]] || die "Выполнение скрипта прервано."
fi

# ==========================================
install_progress 25 "Настройка параметров"
# Ядро: BBR, лимиты
# ==========================================
[[ $INSTALL_UI != plain ]] || install_options
install_progress 30 "Настройка системы"
cat <<EOF > /etc/sysctl.d/999-autoXRAY.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_mtu_probing=1
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
EOF
sysctl --system >/dev/null 2>&1
echo -e "${GRN}BBR, TCP буферы и MTU Probing активированы${NC}"

cat <<EOF > /etc/security/limits.d/99-autoXRAY.conf
*       soft    nofile  1048576
*       hard    nofile  1048576
root    soft    nofile  1048576
root    hard    nofile  1048576
EOF
ulimit -n 65535
echo -e "${GRN}Лимиты применены. Текущий ulimit -n: $(ulimit -n) ${NC}"

# ==========================================
# CLI autoxray, шаблоны, сайт-маскировка
# ==========================================
install_stage "2/6" "autoXRAY и шаблоны"
install_progress 35 "Установка CLI и шаблонов"
echo -e "${YEL}Устанавливаем autoxray...${NC}"
RELEASE_FILES=(autoxray templates/sub.html templates/nginx.conf templates/report.html templates/fail2ban_report.html templates/dashboard.html templates/gen_page.sh templates/server_rules.py
               components/telegram/install.sh components/telegram/update.sh components/telegram/uninstall.sh components/telegram/artifacts.sh)
STAGE=$(mktemp -d)
for t in "${RELEASE_FILES[@]}"; do
    mkdir -p "$STAGE/$(dirname "$t")"
    fetch "$t" > "$STAGE/$t" || die "Не удалось получить $t"
done

# Релиз с тегом (vX.Y.Z) сверяется с контрольными суммами, опубликованными вместе с ним. Источник main и локальная копия не проверяются.
if [[ -z "$AUTOXRAY_SRC" && "$AX_REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    SUMS=$(gh_curl "$SUMS_URL" --retry 2) || die "Не удалось получить контрольные суммы релиза ($SUMS_URL). Файлы не установлены."
    for t in "${RELEASE_FILES[@]}"; do
        [[ $(printf '%s\n' "$SUMS" | awk -v f="$t" '$2 == f || $2 == "*" f {n++} END {print n+0}') == 1 ]] || die "Манифест релиза не содержит единственную сумму $t."
    done
    (cd "$STAGE" && printf '%s\n' "$SUMS" | sha256sum -c --quiet) \
        || die "Контрольные суммы файлов релиза $AX_REF не совпали: установка остановлена."
    echo -e "${GRN}Контрольные суммы релиза $AX_REF совпали${NC}"
else
    echo -e "${YEL}Контрольные суммы не проверяются (источник: ${AUTOXRAY_SRC:-$AX_REF}).${NC}"
fi

install -m 755 "$STAGE/autoxray" /usr/local/bin/autoxray
mkdir -p /usr/local/share/autoxray/telegram
install -m 644 "$STAGE"/templates/* /usr/local/share/autoxray/
install -m 755 "$STAGE"/components/telegram/*.sh /usr/local/share/autoxray/telegram/

WEB_PATH="/var/www/$DOMAIN"
mkdir -p "$WEB_PATH"

AX_STATE=/etc/autoxray/state.json
REUSE=false
if [ -f "$AX_STATE" ]; then
    [ "$(jq -r .domain "$AX_STATE")" = "$DOMAIN" ] \
        || die "Уже установлено для домена $(jq -r .domain "$AX_STATE"). Для другого домена сначала сохраните и удалите $AX_STATE (autoxray backup)."
    REUSE=true
    echo -e "${GRN}Найдена прежняя установка: пользователи и пути сохраняются.${NC}"
    AUTH_PATH=$(jq -r .paths.auth "$AX_STATE")
    path_xhttp=$(jq -r .paths.xhttp "$AX_STATE")
    AX_USER=$(jq -r '.users[0].name' "$AX_STATE")
elif [ "$INIT_MODE" = direct ] && [ -f /usr/local/etc/xray/config.json ] \
        && jq -e '.inbounds[]? | select(.tag == "vsRAWtlsVISION")' /usr/local/etc/xray/config.json >/dev/null 2>&1; then
    echo -e "${YEL}Найдена установка autoXRAY 2.${NC}"
    ask AX_MIGRATE "Перенести её (UUID, ключи, ссылку подписки) в autoXRAY 3? (y/n, по умолчанию y):" y
    if [[ "$AX_MIGRATE" =~ ^[Yy]$ ]]; then
        autoxray migrate "$AX_USER" || die "Перенос не удался"
        REUSE=true
        [ "$(jq -r .domain "$AX_STATE")" = "$DOMAIN" ] || die "Домен в старой установке ($(jq -r .domain "$AX_STATE")) отличается от $DOMAIN."
        AUTH_PATH=$(jq -r .paths.auth "$AX_STATE")
        path_xhttp=$(jq -r .paths.xhttp "$AX_STATE")
    fi
fi
if [ "$REUSE" != true ]; then
    if [[ ${AX_FAIL2BAN:-} =~ ^[Nn]$ ]]; then
        install_progress 45 "Пропущено — Fail2ban SSH"
    else
        install_progress 45 "Подготовка дополнительных компонентов"
    fi
    autoxray modules bootstrap fail2ban || die "Не удалось подготовить защиту SSH."
    AUTH_PATHS=(
        "/api/v1/authenticate" "/api/auth/login" "/auth/session" "/v2/login"
        "/api/v1/session" "/gateway/auth" "/sso/authenticate" "/api/v2/token"
    )
    AUTH_PATH=${AUTH_PATHS[$RANDOM % ${#AUTH_PATHS[@]}]}
    path_xhttp=$(openssl rand -base64 15 | tr -dc 'a-z0-9' | head -c 6)
fi
[ "$(jq -r '.mode // "direct"' "$AX_STATE" 2>/dev/null)" = bridge ] && INIT_MODE=bridge

bash "$STAGE/templates/gen_page.sh" "$WEB_PATH" "$AUTH_PATH" || install_warning web_page "Сайт-маскировка не сгенерирована, используется заглушка."
[ -f "$WEB_PATH/index.html" ] || echo "<!DOCTYPE html><html><head><meta charset='utf-8'><title>$DOMAIN</title></head><body><h1>Server Ready</h1></body></html>" > "$WEB_PATH/index.html"

# ==========================================
# Xray
# ==========================================
# Установщик Xray закреплён на commit и SHA-256 проверяется перед запуском.
install_stage "3/6" "Ядро Xray"
install_progress 50 "Установка Xray"
XRAY_INSTALLER=$(mktemp)
XRAY_INSTALLER_URL="${AX_XRAY_INSTALLER:-https://raw.githubusercontent.com/XTLS/Xray-install/04e6f3bd9534811ed901a48c47b2c042dd64eb3a/install-release.sh}"
XRAY_INSTALLER_SHA256="${AX_XRAY_INSTALLER_SHA256:-934ecb26ded1089f849ac238d5170f1159fe4b6ca300d4f1e67730bd41fe58cf}"
gh_curl "$XRAY_INSTALLER_URL" --retry 2 -o "$XRAY_INSTALLER" && [ -s "$XRAY_INSTALLER" ] \
    || die "Не удалось скачать установщик Xray (GitHub недоступен?)"
printf '%s  %s\n' "$XRAY_INSTALLER_SHA256" "$XRAY_INSTALLER" | sha256sum -c --quiet - \
    || die "SHA-256 установщика Xray не совпал; выполнение остановлено."
[[ -z "$TERM" || "$TERM" == dumb ]] && export TERM=xterm
bash "$XRAY_INSTALLER" install --version "$XRAY_VERSION" || die "Не удалось установить Xray $XRAY_VERSION"
rm -f "$XRAY_INSTALLER"
command -v xray >/dev/null || die "Xray не найден после установки"

# ==========================================
# ACME.SH (сертификат)
# ==========================================
install_stage "4/6" "Сертификат HTTPS"
install_progress 65 "Настройка Nginx и TLS"
CONFIG_PATH="/etc/nginx/conf.d/default.conf"
mkdir -p /var/www/html

cat <<EOF > "$CONFIG_PATH"
server {
    listen 80 default_server;
    server_name _;

    location /.well-known/acme-challenge/ {
        root /var/www/html;
        allow all;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
systemctl reload nginx

mkdir -p /var/lib/xray/cert/
ACME_BIN="$HOME/.acme.sh/acme.sh"

if [ ! -f "$ACME_BIN" ]; then
    echo -e "${YEL}Установка проверенного выпуска acme.sh...${NC}"
    ACME_VERSION="3.1.6"
    ACME_TAG_OBJECT_SHA="c6e7807f8e2573bf8b02b71da186b4022afafa56"
    ACME_TMP=$(mktemp -d)
    ACME_REPO="$ACME_TMP/repo"
    mkdir -p "$ACME_REPO" "$ACME_TMP/source"
    git -C "$ACME_REPO" init -q \
        && git -C "$ACME_REPO" remote add origin https://github.com/acmesh-official/acme.sh.git \
        && git -C "$ACME_REPO" fetch -q --depth=1 origin "refs/tags/$ACME_VERSION:refs/tags/$ACME_VERSION" \
        || die "Не удалось получить выпуск acme.sh $ACME_VERSION"
    [[ $(git -C "$ACME_REPO" rev-parse "refs/tags/$ACME_VERSION") == "$ACME_TAG_OBJECT_SHA" ]] \
        || die "Объект тега acme.sh $ACME_VERSION не совпал с закреплённым SHA"
    cat > "$ACME_TMP/allowed_signers" <<'SIGNERS'
github@neilpang.com namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBTjI0HBJn3uhfT2DsNcFybfAZi3ADbIacMpz1BItKdB
SIGNERS
    git -C "$ACME_REPO" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$ACME_TMP/allowed_signers" verify-tag "$ACME_VERSION" \
        || die "Подпись выпуска acme.sh $ACME_VERSION не прошла проверку"
    git -C "$ACME_REPO" archive "$ACME_VERSION" | tar -x -C "$ACME_TMP/source" \
        || die "Не удалось распаковать проверенный выпуск acme.sh"
    (cd "$ACME_TMP/source" && sh ./acme.sh --install -m "mail@$DOMAIN" --auto-upgrade 0) \
        || die "Не удалось установить проверенный выпуск acme.sh"
    rm -rf "$ACME_TMP"
fi
[ -f "$ACME_BIN" ] || die "Не удалось установить acme.sh!"

ACME_CERT_DIR="${CERT_HOME:-${LE_CONFIG_HOME:-${ACME_BIN%/*}}}/${DOMAIN}_ecc"
acme_cert_ready() {
    [[ -s "$ACME_CERT_DIR/$DOMAIN.key" ]] &&
        openssl x509 -in "$ACME_CERT_DIR/fullchain.cer" -noout -checkend 0 >/dev/null 2>&1
}

if acme_cert_ready; then
    echo -e "${GRN}Сертификат для $DOMAIN уже существует в acme.sh.${NC}"
else
    ACME_ISSUE_ARGS=(--issue -d "$DOMAIN" -w /var/www/html --keylength ec-256)
    if [[ -f "$ACME_CERT_DIR/$DOMAIN.conf" ]]; then
        # Сохранённое время продления может помешать выпуску, даже если файлов уже нет.
        echo -e "${YEL}В acme.sh нет пригодного ECC-сертификата для $DOMAIN. Повторяем выпуск.${NC}"
        ACME_ISSUE_ARGS+=(--force)
    fi
    "$ACME_BIN" --register-account -m "mail@$DOMAIN" --server zerossl
    echo -e "\n${YEL}Выпуск сертификата (сначала ZeroSSL, затем Let's Encrypt)...${NC}"
    if ! "$ACME_BIN" "${ACME_ISSUE_ARGS[@]}" --server zerossl; then
        echo -e "${YEL}ZeroSSL не ответил, пробуем через Let's Encrypt...${NC}"
        "$ACME_BIN" "${ACME_ISSUE_ARGS[@]}" --server letsencrypt \
            || die "Не удалось выпустить сертификат через acme.sh"
    fi
    acme_cert_ready || die "acme.sh не сохранил действующий ECC-сертификат и ключ для $DOMAIN"
fi

# Закрытый ключ читает только root и группа, под которой работает xray (раньше было 644 для всех)
XRAY_USER=$(systemctl show xray -p User --value 2>/dev/null); XRAY_USER=${XRAY_USER:-nobody}
XRAY_GROUP=$(id -gn "$XRAY_USER" 2>/dev/null)
if [ -n "$XRAY_GROUP" ]; then
    CERT_FIX="chown root:$XRAY_GROUP /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem; chmod 640 /var/lib/xray/cert/privkey.pem; chmod 644 /var/lib/xray/cert/fullchain.pem"
else
    die "Не удалось определить группу службы Xray; права закрытого ключа не изменены."
fi

"$ACME_BIN" --install-cert -d "$DOMAIN" --ecc \
    --fullchain-file /var/lib/xray/cert/fullchain.pem \
    --key-file /var/lib/xray/cert/privkey.pem \
    --reloadcmd "$CERT_FIX; systemctl reload nginx; systemctl restart xray" \
    || die "acme.sh не смог установить сертификат"
bash -c "$CERT_FIX"

echo -e "\n${GRN}✅ Сертификат настроен, acme.sh обновляет его через cron${NC}\n"

# ==========================================
# Состояние autoxray (первый пользователь, пути, ключи)
# ==========================================
install_progress 78 "Настройка состояния"
if [ "$REUSE" != true ]; then
    autoxray init --domain "$DOMAIN" --fp "$fpBro" --xhttp-path "$path_xhttp" --auth-path "$AUTH_PATH" \
        --web "$WEB_PATH" --user "$AX_USER" --xray-version "$XRAY_VERSION" --mode "$INIT_MODE" "${INIT_NODES[@]}" \
        || die "autoxray init не выполнен"
fi

# ==========================================
# Telegram Web Proxy
# ==========================================
install_stage "5/6" "Службы, WARP и подписки"
# The default AX_TG=y must not resume a proxy explicitly paused by the admin.
if [[ $REUSE == true && $INSTALL_MTP == true ]]; then
    proxy_status=$(autoxray modules status telegram-proxy) || die "Не удалось определить состояние Telegram Proxy."
    if [[ $proxy_status == 'telegram-proxy: configured_disabled' ]]; then
        INSTALL_MTP=false
        echo "Telegram Proxy остаётся на паузе. Для включения: autoxray modules enable telegram-proxy --yes"
    fi
fi
if [[ $INSTALL_MTP != true ]]; then
    install_progress 82 "Пропущено — Telegram Proxy"
else
    install_progress 82 "Настройка Telegram Proxy"
fi
if [ "$INSTALL_MTP" = true ]; then
    echo -e "\n\n${GRN}Устанавливаем Telegram Web Proxy ${NC}"
    autoxray modules provision telegram-proxy --yes || die "Не удалось настроить Telegram Web Proxy."
else
    echo -e "\n\n${YEL}Установка Telegram Web Proxy пропущена.${NC}"
fi

# ==========================================
# WARP, конфиг Xray, подписки, учёт трафика
# ==========================================
if [[ $WARP_MODE == off ]]; then
    install_progress 88 "Пропущено — WARP"
else
    install_progress 88 "Настройка WARP"
fi
if [ "$WARP_MODE" != off ]; then
    autoxray warp depth "$WARP_DEPTH" || install_warning warp_depth "Не удалось настроить глубину сканирования WARP."
    autoxray warp nightly "$WARP_NIGHTLY" || install_warning warp_nightly "Не удалось настроить ночную проверку WARP."
fi
case $WARP_MODE in
    on) autoxray warp on || install_warning warp_connect "WARP не подключён — повторите позже: autoxray warp on" ;;
    ru) autoxray warp ru on || install_warning warp_connect "WARP не подключён — повторите позже: autoxray warp ru on" ;;
esac

install_progress 94 "Применение конфигурации"
autoxray render || die "Не удалось применить конфигурацию Xray (autoxray render)"

if [[ $AX_OXIDNS =~ ^[Yy]$ ]]; then
    install_progress 95 "Настройка OxiDNS"
    case $(autoxray modules status oxidns) in
        'oxidns: not_installed')
            autoxray modules install oxidns --yes || install_warning oxidns_setup "OxiDNS не установлен. Проверьте autoxray modules status oxidns." ;;
        'oxidns: configured_disabled') echo 'OxiDNS остаётся выключенным.' ;;
        'oxidns: configured_enabled') echo 'Настройки OxiDNS сохранены.' ;;
        *) install_warning oxidns_setup "Не удалось определить состояние OxiDNS." ;;
    esac
else
    install_progress 95 "Пропущено — OxiDNS"
fi
autoxray setup-cron || install_warning cron_setup "Не удалось настроить задачи cron."

# ==========================================
# Telegram-бот администратора (по желанию)
# ==========================================
if [[ -z $AX_BOT_TOKEN && ( ! -t 0 || -n $AX_NO_BOT ) ]]; then
    install_progress 97 "Пропущено — Telegram Bot"
else
    install_progress 97 "Настройка Telegram Bot"
fi
if [ -n "$AX_BOT_TOKEN" ]; then
    autoxray modules provision telegram-bot --yes || install_warning bot_setup "Бот не настроен, повторите: autoxray bot setup"
elif [ -t 0 ] && [ -z "$AX_NO_BOT" ]; then
    read -r -p "$(echo -e "\n${YEL}Настроить Telegram-бота для управления сервером сейчас? (y/N):${NC} ")" want_bot
    if [[ "$want_bot" =~ ^[Yy]$ ]]; then autoxray modules provision telegram-bot --yes || install_warning bot_setup "Бот не настроен, повторите: autoxray bot setup"; fi
fi

# ==========================================
# Итог
# ==========================================
install_stage "6/6" "Проверка результата"
autoxray selfcheck || die "Установка выполнена, но итоговая проверка служб или подписки завершилась ошибкой. Выполните autoxray doctor."
if [[ ${AX_INSTALL_PROGRESS:-0} == 1 ]]; then
    install_core_healthy || die "Xray или Nginx не запущен после установки."
    # Reinstallation deliberately preserves the existing Fail2ban policy.
    if [[ $REUSE == true && ${AX_FAIL2BAN:-} =~ ^[Yy]$ ]]; then
        [[ $(autoxray modules health fail2ban 2>/dev/null) == "fail2ban: active" ]] \
            || install_warning fail2ban_unavailable "Fail2ban не активен; существующая настройка сохранена."
    fi
fi
install_progress 99 "Вывод результата"
echo -e "\n${BOLD}${MAG}🎉 Установка завершена${NC}"
install_private_report autoxray status || install_warning status_report "Не удалось вывести состояние autoXRAY."

echo -e "\n${BOLD}${YEL}Первый пользователь «$AX_USER»${NC}"
install_private_report autoxray user link "$AX_USER" || install_warning user_link "Не удалось вывести ссылки пользователя."
if [[ $INSTALL_UI == wizard ]]; then install_private_report autoxray user qr "$AX_USER"; fi

echo -e "${BOLD}${MAG}▌📱 Куда вставить подписку${NC}"
echo -e "  iOS / macOS ${DIM}—${NC} Happ, v2rayTun"
echo -e "  Android     ${DIM}—${NC} Happ, v2rayTun, v2rayNG"
echo -e "  Windows     ${DIM}—${NC} Happ, v2rayN, winLoadXRAY"
echo -e "  ${DIM}Внутри клиента открыт socks5 на 10808 и 2080, http на 10809.${NC}"

echo -e "\n${BOLD}${MAG}▌🧰 Управление${NC}  ${CYAN}autoxray${NC} ${DIM}(меню)${NC}"
echo -e "  ${CYAN}autoxray user add <имя> --limit 50 --days 30${NC}   ${DIM}новый пользователь${NC}"
echo -e "  ${CYAN}autoxray stats${NC}                                 ${DIM}трафик${NC}"
echo -e "  ${CYAN}autoxray doctor${NC}                                ${DIM}диагностика${NC}"
echo -e "  ${CYAN}autoxray bot setup${NC}                             ${DIM}Telegram-бот для управления${NC}"
echo -e "  ${CYAN}autoxray firewall${NC}                              ${DIM}файрвол (по желанию)${NC}"
echo -e "\n${DIM}Документация и релизы: https://github.com/cergo666/autoXRAY${NC}\n"

install_result
