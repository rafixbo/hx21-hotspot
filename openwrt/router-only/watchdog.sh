#!/bin/sh
# HX21 Hotspot watchdog — ANTI-CRASH. Runs from cron every 2 minutes.
#   */2 * * * * /usr/bin/hotspot-watchdog.sh >/dev/null 2>&1
# Checks, in order, and restarts ONLY what is actually dead:
#   opennds, uhttpd, dnsmasq, br-hotspot, live voucher roll, low RAM.
# Anti-loop: max 5 restarts per hour — after that it logs and stops
# restarting, so a broken config cannot reboot-loop the router.
# Log: /tmp/hotspot-watchdog.log (RAM, rotated at 100 KB)
set -u
LOG="/tmp/hotspot-watchdog.log"
COUNT_FILE="/tmp/hotspot-restarts"
HOUR=$(date +%Y%m%d%H)
log() { printf '%s [watchdog] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }
# Rotate log
[ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 102400 ] && mv "$LOG" "$LOG.old" 2>/dev/null
# Restart budget: file holds "YYYYMMDDHH count"
_restarts=0
if [ -f "$COUNT_FILE" ]; then
  _h=$(cut -d' ' -f1 "$COUNT_FILE" 2>/dev/null); _c=$(cut -d' ' -f2 "$COUNT_FILE" 2>/dev/null)
  [ "$_h" = "$HOUR" ] && _restarts=${_c:-0}
fi
can_restart() {
  if [ "$_restarts" -ge 5 ]; then log "restart budget used up this hour ($_restarts/5) — NOT restarting, manual check needed"; return 1; fi
  _restarts=$((_restarts+1)); printf '%s %s\n' "$HOUR" "$_restarts" > "$COUNT_FILE"
  return 0
}
restart_svc() {
  # $1 = name, $2 = init script
  can_restart || return 1
  log "restarting $1 (was dead)"
  "/etc/init.d/$2" restart >/dev/null 2>&1 || service "$2" restart >/dev/null 2>&1 || true
  sleep 2
}
# 1. OpenNDS — the portal itself. If it dies, no one can log in.
if ! pgrep opennds >/dev/null 2>&1; then
  restart_svc opennds opennds
elif ! ndsctl status >/dev/null 2>&1; then
  log "opennds process alive but ndsctl status failed — restarting"
  restart_svc opennds opennds
fi
# 2. uhttpd — Admin panel. LuCI on :80 is a different instance; this checks any uhttpd.
if ! pgrep uhttpd >/dev/null 2>&1; then
  restart_svc uhttpd uhttpd
fi
# 3. dnsmasq — DHCP/DNS for hotspot clients. Without it, phones get no IP.
if ! pgrep dnsmasq >/dev/null 2>&1; then
  restart_svc dnsmasq dnsmasq
fi
# 4. Hotspot bridge — if br-hotspot is gone, network is broken.
if ! ip link show br-hotspot >/dev/null 2>&1; then
  log "br-hotspot missing — restarting network"
  can_restart && { /etc/init.d/network restart >/dev/null 2>&1; sleep 3; /etc/init.d/opennds restart >/dev/null 2>&1; }
fi
# 5. Live voucher roll — if /tmp was cleared, restore from master (flash).
if [ -s /etc/hotspot/vouchers.txt ] && [ ! -s /tmp/ndslog/vouchers.txt ]; then
  log "live voucher roll missing — restoring from /etc/hotspot/vouchers.txt"
  mkdir -p /tmp/ndslog; cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null
fi
# 6. Low RAM guard — HX21 has 256 MB. If <15 MB free, OpenNDS is the usual
#    leak suspect: restart it once, drop caches, log it. Never kill Wi-Fi.
if [ -f /proc/meminfo ]; then
  _free=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 999999)
  if [ "$_free" -lt 15360 ]; then
    log "LOW RAM: ${_free} kB free — restarting opennds, dropping caches"
    can_restart && { /etc/init.d/opennds restart >/dev/null 2>&1; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true; }
  fi
fi
# 7. Wi-Fi — only if iwinfo exists. If the hotspot radio is down, reload Wi-Fi.
if command -v iwinfo >/dev/null 2>&1; then
  if ! iwinfo 2>/dev/null | grep -q "Shopno-Hotspot"; then
    # SSID not broadcasting — check if wifi is up at all before reloading
    if ! iw dev 2>/dev/null | grep -q Interface; then
      log "no Wi-Fi interfaces — reloading wifi"
      can_restart && wifi reload >/dev/null 2>&1 || wifi >/dev/null 2>&1 || true
    fi
  fi
fi
exit 0
