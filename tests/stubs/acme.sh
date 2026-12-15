#!/bin/bash
# Заглушка acme.sh: сохраняет сертификат тестового CA в каталоге домена.
cert_dir="$HOME/.acme.sh/${DOMAIN:?}_ecc"
case $1 in
  --list)
      [[ ! -f "$cert_dir/$DOMAIN.conf" ]] || printf '%s\n' "$DOMAIN" ;;
  --issue)
      if [[ -f "$cert_dir/$DOMAIN.conf" && " $* " != *' --force '* ]]; then
          exit 2
      fi
      mkdir -p "$cert_dir" &&
          cp /var/lib/xray/cert/fullchain.pem "$cert_dir/fullchain.cer" &&
          cp /var/lib/xray/cert/privkey.pem "$cert_dir/$DOMAIN.key" &&
          touch "$cert_dir/$DOMAIN.conf" || exit 1 ;;
  --install-cert)
      while [ $# -gt 0 ]; do
        case $1 in
          --fullchain-file) cp "$cert_dir/fullchain.cer" "$2" || exit 1; shift ;;
          --key-file) cp "$cert_dir/$DOMAIN.key" "$2" || exit 1; shift ;;
          --reloadcmd) reload=$2; shift ;;
        esac; shift
      done
      # При первой установке конфигурация Xray с портом 443 появится после autoxray render.
      bash -c "$reload" ;;
esac
exit 0
