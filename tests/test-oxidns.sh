#!/usr/bin/env bash
# Real state, locks and nginx template, no system service or external request.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export AX_DRY=1 AX_ETC="$tmp" AX_TEMPLATES="$PWD/templates"
export AX_NGINX_CONF="$tmp/server.conf" AX_NGINX_MAP="$tmp/sub.map"
AX_UNIT_TEST=1 source ./autoxray
printf '%s\n' '{"domain":"vpn.example.com","web":"/var/www/example","users":[],"paths":{"xhttp":"x","auth":"/a"}}' >"$STATE"
command() { if [[ $* == '-v nginx' ]]; then return 1; else builtin command "$@"; fi; }
svc() { [[ ! -e $tmp/fail ]]; }
systemctl() { echo "$*" >>"$tmp/calls"; }
# Exercise the release selector and integrity check with a local archive.
(
  mkdir "$tmp/release" "$tmp/fetch"
  echo fixture >"$tmp/release/oxidns"
  tar -C "$tmp/release" -czf "$tmp/archive" oxidns
  digest=$(sha256sum "$tmp/archive" | cut -d' ' -f1)
  uname() { echo x86_64; }
  export CURL=mock_download
  mock_download() {
    if [[ ${*: -1} == */v1.7.1 ]]; then
      printf '{"assets":[{"name":"oxidns-x86_64-unknown-linux-musl.tar.gz","digest":"sha256:%s"}]}' "$digest"
    else
      cp "$tmp/archive" "${*: -1}"
    fi
  }
  ox_fetch "$tmp/fetch"
  cmp "$tmp/release/oxidns" "$tmp/fetch/oxidns"
  printf x >>"$tmp/archive"
  if ox_fetch "$tmp/fetch"; then exit 1; fi
  digest=''
  if ox_fetch "$tmp/fetch"; then exit 1; fi
)
(
  export CURL=mock_doh
  mock_doh() { printf '\022\064\201\200\000\001\000\001\000\000\000\000'; }
  ox_probe
  mock_doh() { printf '\022\064\201\202\000\001\000\000\000\000\000\000'; }
  if ox_probe; then exit 1; fi
)
ox_install_files() { echo installed >>"$tmp/installed"; }
ox_remove_files() { touch "$tmp/removed"; }
ox_start() { echo started >>"$tmp/calls"; }
[[ $(cmd_modules status oxidns) == 'oxidns: not_installed' ]]
if (cmd_modules install oxidns --yes) 2>/dev/null; then exit 1; fi
render_nginx
! grep -qE '8053|OXIDNS|oxidns.inc' "$NGX_CONF" || exit 1
cp "$NGX_CONF" "$tmp/plain"
touch "$tmp/fail"
if ox_apply install 2>/dev/null; then exit 1; fi
[[ -f $tmp/removed && $(ox_status) == not_installed ]]
cmp "$tmp/plain" "$NGX_CONF"
rm "$tmp/fail"
ox_apply install
url=$(ox_url)
[[ $url =~ ^https://vpn\.example\.com/resolve/[a-f0-9]{48}$ ]]
[[ $(stat -c %a "$NGX_CONF") == 600 ]]
grep -Fq "location = /resolve/${url##*/} {" "$NGX_CONF"
grep -Fq 'proxy_pass http://127.0.0.1:8053/dns-query;' "$NGX_CONF"
cp "$NGX_CONF" "$tmp/published"
rm "$NGX_CONF"
render_nginx
cmp "$NGX_CONF" "$tmp/published"
if ox_apply install 2>/dev/null; then exit 1; fi
[[ $(wc -l <"$tmp/installed") == 2 ]]
ox_apply disable
cmp "$tmp/plain" "$NGX_CONF"
if (ox_url) >/dev/null 2>&1; then exit 1; fi
[[ $(module_remote_actions oxidns) == enable ]]
ox_apply enable
[[ $(ox_url) == "$url" ]]
cmp "$NGX_CONF" "$tmp/published"
ox_apply rotate
[[ $(ox_url) != "$url" ]]
cp "$NGX_CONF" "$tmp/published"
st_edit '.oxidns.token="bad; return 200;"'
if render_nginx 2>/dev/null; then exit 1; fi
cmp "$NGX_CONF" "$tmp/published"
st_edit 'del(.oxidns)'
# No user-selected path or unmanaged service modification on external adoption.
OX_INCLUDE="$tmp/oxidns.inc"
printf 'location = /resolve/%048d {\n}\n' 42 >"$OX_INCLUDE"
# Use explicit modes regardless of the developer or CI umask.
chmod 0644 "$OX_INCLUDE"
stat() { if [[ $* == "-c %u $OX_INCLUDE" ]]; then echo 0; else builtin command stat "$@"; fi; }
ox_probe() { return 0; }
ox_health() { echo active; }
ox_apply adopt
[[ $(ox_url) == "https://vpn.example.com/resolve/$(printf '%048d' 42)" ]]
if ox_apply rotate; then exit 1; fi
grep -Fq 'include /etc/nginx/oxidns.inc;' "$NGX_CONF"
: >"$tmp/calls"
ox_apply disable
ox_apply enable
[[ ! -s $tmp/calls ]]
chmod 0664 "$OX_INCLUDE"
if render_nginx 2>/dev/null; then exit 1; fi
chmod 666 "$OX_INCLUDE"
if render_nginx 2>/dev/null; then exit 1; fi
ox_config >"$tmp/config.yaml"
[[ $(grep -c 'listen: "127.0.0.1:' "$tmp/config.yaml") == 3 ]]
grep -q 'concurrent: 2' "$tmp/config.yaml"
ox_unit | grep -q 'DynamicUser=yes'
echo 'OxiDNS: publish, rollback, stable URL, resume and external adoption passed'
