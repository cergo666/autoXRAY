#!/bin/bash
# Общие функции e2e-тестов (выполняются внутри контейнера autoxray-test).
# shellcheck disable=SC2034

GRN='\033[1;32m'; RED='\033[1;31m'; YEL='\033[1;33m'; NC='\033[0m'
PASS=0; FAIL=0

step()  { echo -e "\n${YEL}▶ $*${NC}"; }
pass()  { PASS=$((PASS + 1)); echo -e "  ${GRN}✔${NC} $*"; }
fail()  { FAIL=$((FAIL + 1)); echo -e "  ${RED}✘ $*${NC}"; }
check() { local msg=$1; shift; if "$@" >/dev/null 2>&1; then pass "$msg"; else fail "$msg"; fi; }
finish() {
    echo -e "\n=== итог: ${GRN}$PASS ok${NC}, ${RED}$FAIL fail${NC} ==="
    [ "$FAIL" -eq 0 ]
}

# wait_for <команда...> — до 10 с ждёт, пока команда не выполнится успешно (вместо фиксированных sleep)
wait_for() { local _; for _ in $(seq 1 40); do "$@" >/dev/null 2>&1 && return 0; sleep 0.25; done; return 1; }
not_user() { ! jq -e --arg n "$1" '.users[] | select(.name == $n)' /etc/autoxray/state.json >/dev/null; }

# Статус пользователя (active|limit|expired|disabled) из машиночитаемого списка
ustatus() { autoxray user list --plain | awk -F'\t' -v n="$1" '$1 == n {print $2}'; }

# Локальный CA и сертификат для домена (доверяем CA на уровне системы — клиент Xray проверяет TLS по-настоящему)
setup_tls() { # домен [каталог общего CA]
    local domain=$1 ca=${2:-/tmp/ca}
    mkdir -p "$ca" /var/lib/xray/cert
    if [ ! -f "$ca/ca.pem" ]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=autoxray-test-ca" \
            -keyout "$ca/ca.key" -out "$ca/ca.pem" 2>/dev/null
    fi
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$domain" \
        -keyout /var/lib/xray/cert/privkey.pem -out /tmp/srv.csr 2>/dev/null
    printf 'subjectAltName=DNS:%s\n' "$domain" > /tmp/san.cnf
    openssl x509 -req -in /tmp/srv.csr -CA "$ca/ca.pem" -CAkey "$ca/ca.key" -CAcreateserial -days 30 -extfile /tmp/san.cnf \
        -out /var/lib/xray/cert/fullchain.pem 2>/dev/null
    cp "$ca/ca.pem" /usr/local/share/ca-certificates/autoxray-test-ca.crt
    update-ca-certificates >/dev/null 2>&1
    chmod 644 /var/lib/xray/cert/*.pem
}

# Установка CLI и шаблонов из каталога репозитория так же, как это делает install.sh
install_cli() {
    install -m 755 /opt/autoxray/autoxray /usr/local/bin/autoxray
    mkdir -p /usr/local/share/autoxray/telegram
    install -m 644 /opt/autoxray/templates/sub.html /opt/autoxray/templates/nginx.conf /opt/autoxray/templates/report.html /opt/autoxray/templates/fail2ban_report.html /opt/autoxray/templates/dashboard.html /opt/autoxray/templates/gen_page.sh /opt/autoxray/templates/server_rules.py /usr/local/share/autoxray/
}

# Профиль i из подписки пользователя -> клиентский конфиг, адрес сервера заменён на $2 (DNS в тесте не нужен)
client_cfg() { # токен индекс адрес
    # Xray 26.10 проверяет TLS по своим встроенным корням, а не по системным: тестовый CA добавляется как доверенный.
    # Адрес сервера подменяется во всех исходящих профиля (у «Авто» их три).
    jq --argjson i "$2" --arg a "$3" '.[$i] | .outbounds |= map(if (.tag | startswith("proxy")) then
          (.settings |= (if .vnext then .vnext[0].address = $a else .address = $a end))
          | .streamSettings.tlsSettings.certificates = [{usage: "verify", certificateFile: "/tmp/ca/ca.pem"}] else . end)' \
        "/var/www/$DOMAIN/$1.json"
}

# Запуск клиентского Xray на socks 10808, ждём порт
client_start() { # конфиг-файл
    client_stop
    nohup setsid xray run -c "$1" >/tmp/client.out 2>&1 &
    echo $! > /run/xray-client.pid
    for _ in $(seq 1 30); do ss -ltn 2>/dev/null | grep -q '127.0.0.1:10808' && return 0; sleep 0.2; done
    echo "клиент не поднялся:"; tail -n 20 /tmp/client.out; return 1
}
client_stop() { [ -f /run/xray-client.pid ] && kill "$(cat /run/xray-client.pid)" 2>/dev/null; rm -f /run/xray-client.pid; sleep 0.3; }

# Запрос к «внешнему» серверу через клиентский прокси
via_proxy() { # файл — с тремя попытками: клиент Xray может «прогреваться» первые секунды
    local i
    for i in 1 2 3; do
        curl -fsS --max-time 12 --socks5-hostname 127.0.0.1:10808 "http://93.184.216.34:8080/${1:-ok.txt}" && return 0
        sleep 1
    done
    return 1
}

# Внешняя «цель»: адрес из публичный адрес, не RU и не private на lo и простой http-сервер
start_target() {
    # A public-looking address is intentionally bound to lo so geo rules see
    # non-private traffic, without depending on a real external server.
    if ! ip -4 addr show dev lo | grep -Fq '93.184.216.34/32'; then
        ip addr add 93.184.216.34/32 dev lo || {
            echo "target: cannot assign test IP to lo" >&2
            return 1
        }
    fi
    # Python HTTPServer does reverse DNS in server_bind() before listen().
    # Without a hosts entry the fake public test IP can stall in isolated CI.
    if ! grep -Eq '^[[:space:]]*93[.]184[.]216[.]34[[:space:]]' /etc/hosts; then
        printf '93.184.216.34 ax-e2e-target.test\n' >> /etc/hosts || return 1
    fi
    mkdir -p /srv/target
    printf 'TARGET-OK\n' > /srv/target/ok.txt

    # Keep the server PID and run it directly in the background. The old
    # nested `(cd ... && nohup ... &)` could obscure startup failures.
    (
        cd /srv/target || exit 1
        exec python3 -u - <<'PYTHON'
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

class Handler(SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/generate_204":
            self.send_response(204)
            self.end_headers()
        else:
            super().do_GET()

ThreadingHTTPServer(("93.184.216.34", 8080), Handler).serve_forever()
PYTHON
    ) >/tmp/target.out 2>&1 &
    local target_pid i
    target_pid=$!

    # Readiness, not process existence: allow slow CI containers up to ~30s.
    for i in $(seq 1 120); do
        if curl -fsS --noproxy '*' --connect-timeout 1 --max-time 2 \
            http://93.184.216.34:8080/ok.txt 2>/dev/null | grep -qx 'TARGET-OK'; then
            return 0
        fi
        kill -0 "$target_pid" 2>/dev/null || break
        sleep 0.25
    done

    echo "target: HTTP server did not become ready (pid=$target_pid)" >&2
    echo "--- target log ---" >&2
    tail -n 40 /tmp/target.out >&2 || true
    echo "--- target process ---" >&2
    ps -p "$target_pid" -o pid,stat,wchan:24,etime,args >&2 || true
    echo "--- listeners on 8080 ---" >&2
    ss -ltnp 2>&1 | grep -E '(^State|:8080)' >&2 || true
    return 1
}
