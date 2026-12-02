#!/bin/sh
# HX21 Hotspot agent v2 — local auto-detect aware.
# Config /etc/hotspot/config (written by install.sh v2):
#   line1 BACKEND_URL (http://192.168.1.100:3000 or "offline")
#   line2 ROUTER_ID, line3 FASKEY, line4 HOTSPOT_IP, line5 MODE,
#   line6 LAN_IP, line7 BACKEND_IP
# In offline mode there is no backend to phone home to — exit quietly.
# In fas-local mode POST heartbeat to http://<LAN-IP>:3000/api/router/heartbeat
set -u
CFG=/etc/hotspot/config
[ -f "$CFG" ] || exit 0
BACKEND_URL=$(sed -n 1p "$CFG"); ROUTER_ID=$(sed -n 2p "$CFG"); MODE=$(sed -n 5p "$CFG")
[ "$MODE" = "offline" ] && exit 0
[ -z "$BACKEND_URL" ] || [ "$BACKEND_URL" = "offline" ] && exit 0
# Safety: never phone home to the router itself (192.168.1.1 etc.)
LAN_IP=$(sed -n 6p "$CFG")
BACKEND_IP=$(sed -n 7p "$CFG")
[ -n "$BACKEND_IP" ] && [ "$BACKEND_IP" = "$LAN_IP" ] && exit 0
URL="$BACKEND_URL/api/router/heartbeat"
UPTIME=$(cut -d' ' -f1 /proc/uptime 2>/dev/null || echo 0)
VERSION=$(grep DISTRIB_RELEASE /etc/openwrt_release 2>/dev/null | cut -d"'" -f2 || echo "?")
CLIENTS_JSON="[]"
if command -v ndsctl >/dev/null 2>&1; then
  RAW=$(ndsctl json 2>/dev/null || echo "")
  if [ -n "$RAW" ]; then
    CLIENTS_JSON=$(printf '%s' "$RAW" | jq -c '[.clients[]? | {mac: .mac, ip: .ip, downloaded: (.downloaded // 0), uploaded: (.uploaded // 0)}]' 2>/dev/null || echo "[]")
  fi
fi
COUNT=$(printf '%s' "$CLIENTS_JSON" | jq 'length' 2>/dev/null || echo 0)
BODY=$(jq -n --arg id "$ROUTER_ID" --arg up "$UPTIME" --arg ver "$VERSION" \
  --argjson clients "$COUNT" --argjson list "$CLIENTS_JSON" \
  '{routerId:$id, uptime:$up, version:$ver, clients:$clients, clientsList:$list}')
RESP=$(curl -s -m 15 -H 'Content-Type: application/json' -d "$BODY" "$URL" 2>/dev/null || echo "")
[ -z "$RESP" ] && exit 0
CMD=$(printf '%s' "$RESP" | jq -r '.command // empty' 2>/dev/null || echo "")
case "$CMD" in
  reboot) logger -t hotspot-agent "Remote reboot requested by admin"; sync; reboot;;
  backup)
    mkdir -p /tmp/hotspot-backup
    sysupgrade -b /tmp/hotspot-backup/backup-$(date +%Y%m%d-%H%M).tar.gz 2>/dev/null || \
      tar -czf /tmp/hotspot-backup/config-$(date +%Y%m%d-%H%M).tar.gz /etc/config/opennds /etc/config/wireless /etc/hotspot 2>/dev/null
    logger -t hotspot-agent "Backup created in /tmp/hotspot-backup";;
  "") ;;
  *) logger -t hotspot-agent "Unknown command from cloud: $CMD";;
esac
exit 0
