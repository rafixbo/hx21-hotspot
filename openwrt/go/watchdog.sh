#!/bin/sh
# Hotspot Go watchdog — cron every 2 min. Restarts only what's dead.
# Log: /tmp/hotspot-watchdog.log (RAM, rotate at 100 KB). Max 5 restarts/hour.
LOG="/tmp/hotspot-watchdog.log"
RESTARTS="/tmp/hotspot-restarts"
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 102400 ] && : > "$LOG"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
budget() {
  _now=$(date +%s); _h=$((_now - 3600))
  touch "$RESTARTS" 2>/dev/null
  awk -v h="$_h" '$1 > h' "$RESTARTS" > "$RESTARTS.tmp" 2>/dev/null && mv "$RESTARTS.tmp" "$RESTARTS"
  _n=$(wc -l < "$RESTARTS" 2>/dev/null || echo 0)
  [ "$_n" -ge 5 ] && return 1
  echo "$_now" >> "$RESTARTS"; return 0
}
pgrep hotspotd >/dev/null 2>&1 || { budget && { log "hotspotd dead — restarting"; /etc/init.d/hotspotd restart; }; }
pgrep opennds >/dev/null 2>&1 || { budget && { log "opennds dead — restarting"; /etc/init.d/opennds restart; }; }
pgrep dnsmasq >/dev/null 2>&1 || { budget && { log "dnsmasq dead — restarting"; /etc/init.d/dnsmasq restart; }; }
[ -d /sys/class/net/br-hotspot ] || { log "br-hotspot missing — network restart"; /etc/init.d/network restart; sleep 3; /etc/init.d/opennds restart; }
[ -f /tmp/ndslog/vouchers.txt ] || { cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null; log "live voucher roll restored"; }
# Low RAM: MemAvailable < 15 MB -> restart opennds + drop caches
_mem=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 999999)
[ "$_mem" -lt 15360 ] && { log "low RAM ($_mem kB) — restarting opennds, dropping caches"; /etc/init.d/opennds restart; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; }
# Wi-Fi: reload only if iwinfo exists and no Wi-Fi interfaces are up
if command -v iwinfo >/dev/null 2>&1; then
  iwinfo 2>/dev/null | grep -q "ESSID" || { log "no wifi interfaces — wifi reload"; wifi reload 2>/dev/null; }
fi
exit 0
