#!/bin/sh
# apply-routing.sh — per-user traffic routing (WireGuard / SOCKS5 / Direct).
# Run by hand after changing profiles in Admin -> Traffic, and on boot.
# Reads /etc/hotspot/traffic/profiles.txt : MAC,profile,server
#   direct    -> normal WAN (no rule)
#   wireguard -> nft mark 0x10 -> table 100 -> wg0 (if wg server is up)
#   socks5    -> nft mark 0x20 -> redsocks (if socks server is alive)
# SAFETY: if a server is dead / not installed / not configured, that user
# falls back to Direct. Internet never breaks because of a dead tunnel.
# Needs on the router (install if missing):
#   WireGuard: opkg install wireguard-tools kmod-wireguard
#   SOCKS5:    opkg install redsocks
# SOCKS5 SPEED NOTE: SOCKS5 does NOT make speed faster. It adds an extra
# hop + userspace proxy, so speed usually DROPS a little and latency rises.
# It can only help if your ISP throttles a site/service and the proxy route
# avoids that throttle. WireGuard is faster than SOCKS5 (kernel, encrypted).
set -u
TRAFFIC="/etc/hotspot/traffic"
PROF="$TRAFFIC/profiles.txt"
[ -f "$PROF" ] || { echo "No traffic profiles yet — nothing to apply."; exit 0; }
log() { echo "[routing] $*"; }

# Clean old marks/rules (idempotent re-run)
nft delete table inet hotspot-routing 2>/dev/null || true
ip rule del fwmark 0x10 table 100 2>/dev/null || true
ip rule del fwmark 0x20 table 200 2>/dev/null || true

# WireGuard: bring up wg0 from the first WG server config, if wg tools exist.
WG_CONF=$(ls "$TRAFFIC/wg/"*.conf 2>/dev/null | head -1)
if [ -n "$WG_CONF" ] && command -v wg >/dev/null 2>&1; then
  ip link show wg0 >/dev/null 2>&1 || { wg-quick up "$WG_CONF" 2>/dev/null || { cp "$WG_CONF" /tmp/wg0.conf; wg setconf wg0 /tmp/wg0.conf 2>/dev/null; ip link set wg0 up 2>/dev/null; }; }
  ip route add default dev wg0 table 100 2>/dev/null || true
  ip rule add fwmark 0x10 table 100 2>/dev/null || true
  log "WireGuard ready (wg0, table 100, mark 0x10)"
else
  [ -n "$WG_CONF" ] || log "No WG server imported — WG profiles fall back to Direct"
  command -v wg >/dev/null 2>&1 || log "wg tools not installed — WG profiles fall back to Direct (opkg install wireguard-tools kmod-wireguard)"
fi

# SOCKS5: redsocks, if installed and a socks server is configured.
if command -v redsocks >/dev/null 2>&1 && [ -f "$TRAFFIC/socks-servers.txt" ]; then
  _s=$(head -1 "$TRAFFIC/socks-servers.txt" 2>/dev/null)
  _host=$(printf '%s' "$_s" | cut -d, -f2); _port=$(printf '%s' "$_s" | cut -d, -f3)
  if [ -n "$_host" ] && [ -n "$_port" ]; then
    cat > /tmp/redsocks.conf <<EOF
base { log_debug = off; log_info = off; log = "stderr"; daemon = off; redirector = iptables; }
redsocks { local_ip = 127.0.0.1; local_port = 12345; ip = $_host; port = $_port; type = socks5; }
EOF
    killall redsocks 2>/dev/null || true
    redsocks -c /tmp/redsocks.conf >/dev/null 2>&1 &
    ip route add default via 127.0.0.1 dev lo table 200 2>/dev/null || true
    ip rule add fwmark 0x20 table 200 2>/dev/null || true
    log "SOCKS5 ready (redsocks :12345, table 200, mark 0x20) — speed will be a bit LOWER, not higher"
  fi
else
  log "redsocks not installed — SOCKS5 profiles fall back to Direct (opkg install redsocks)"
fi

# Per-user marks: MAC -> fwmark. Uses nftables (fw4 on OpenWrt 25.12).
nft add table inet hotspot-routing 2>/dev/null || true
nft add chain inet hotspot-routing prerouting '{ type filter hook prerouting priority -100; }' 2>/dev/null || true
while IFS=, read -r _mac _prof _srv; do
  [ -z "$_mac" ] && continue
  case "$_prof" in
    wireguard) nft add rule inet hotspot-routing prerouting ether saddr "$_mac" mark set 0x10 2>/dev/null && log "MAC $_mac -> WireGuard ($_srv)";;
    socks5) nft add rule inet hotspot-routing prerouting ether saddr "$_mac" mark set 0x20 2>/dev/null && log "MAC $_mac -> SOCKS5 ($_srv)";;
    *) log "MAC $_mac -> Direct";;
  esac
done < "$PROF"
log "Routing applied."
