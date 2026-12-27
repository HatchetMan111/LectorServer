#!/usr/bin/env bash
# Aktualisiert API_URL in /opt/lector/.env, wenn sich die CT-IP ändert (DHCP).
# Wird von systemd als ExecStartPre vor `docker compose up` aufgerufen.
# Nur automatisch verwaltete Werte (http://<IPv4>:<port>) werden angepasst;
# ein eigener HTTPS-/Hostname-Wert (z. B. Reverse-Proxy) bleibt unangetastet.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${LECTOR_ENV_FILE:-$APP_DIR/.env}"
[[ -f "$ENV_FILE" ]] || exit 0

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$IP" ]] || exit 0

current="$(sed -n 's/^API_URL=//p' "$ENV_FILE" | tail -n 1 | tr -d '\r')"
if [[ -z "$current" ]] || [[ "$current" =~ ^http://[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]; then
    new_url="http://${IP}:3457"
    [[ "$current" == "$new_url" ]] && exit 0
    tmp="$ENV_FILE.tmp.$$"
    awk -v new="$new_url" 'BEGIN{done=0} /^API_URL=/{print "API_URL=" new; done=1; next} {print} END{if(!done) print "API_URL=" new}' "$ENV_FILE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
    echo "API_URL aktualisiert: $new_url"
fi
