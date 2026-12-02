#!/bin/sh
# CLIENT-READY installer — ONE command, no LuCI, no CLI knowledge after this.
# Client does ONLY this (Termux, SSH into the router):
#   cd /tmp/hotspot-go && sh client-install.sh
# Or, if the router has internet, one line from anywhere:
#   wget -O /tmp/client-install.sh <link>/client-install.sh && sh /tmp/client-install.sh
# This script does EVERYTHING else:
#   1. Preflight safety checks (stops safely if anything is missing)
#   2. Auto-installs ALL packages (opkg on 24.10, apk on 25.12 — auto-detected)
#      opennds (must), wireguard-tools + kmod-wireguard (optional),
#      redsocks (optional), jq, ca-certificates, wget, unzip
#   3. Runs install.sh (AP auto-on, free subnet, free admin port, FAS, watchdog)
#   4. Auto-generates 10 starter vouchers (1 Day — 10 Mbps)
#   5. Prints a simple Bangla+English summary — Admin URL, SSID, password.
# After this, the client NEVER opens CLI or LuCI again — everything is in
# the Admin panel (Wi-Fi, vouchers, MAC, Traffic, payments, settings).
set -u
echo "=============================================="
echo "  HX21 Hotspot — Client Installer (Go)"
echo "  One command. No LuCI. No CLI knowledge."
echo "=============================================="
[ "$(id -u)" = "0" ] || { echo "Run as root on the router (ssh root@192.168.1.1)."; exit 1; }

# --- 0. Find the install files (same folder as this script, or download) ---
cd "$(dirname "$0")" 2>/dev/null || true
if [ ! -f ./install.sh ] || [ ! -f ./hotspotd ]; then
  echo "install.sh / hotspotd not found in this folder."
  echo "Download the full hx21-hotspot-go.zip first, unzip it, then run this file."
  echo "Example (router with internet):"
  echo "  cd /tmp && wget <link>/hx21-hotspot-go.zip -O go.zip && unzip -o go.zip && cd hx21-hotspot-go && sh client-install.sh"
  exit 1
fi

# --- 1. Package manager auto-detect + auto-install ALL packages ---
if command -v apk >/dev/null 2>&1; then
  PKG="apk"; echo "[packages] Using apk (OpenWrt 25.12)"
  apk update || true
  # opennds = must-have. Others = optional (install best-effort).
  apk add opennds || { echo "ERROR: opennds install failed — check internet."; exit 1; }
  apk add wireguard-tools kmod-wireguard redsocks jq ca-certificates wget unzip file 2>/dev/null || true
elif command -v opkg >/dev/null 2>&1; then
  PKG="opkg"; echo "[packages] Using opkg (OpenWrt 24.10 and older)"
  opkg update || true
  opkg install opennds || { echo "ERROR: opennds install failed — check internet."; exit 1; }
  opkg install wireguard-tools kmod-wireguard redsocks jq ca-certificates wget unzip file 2>/dev/null || true
else
  echo "ERROR: no apk / opkg found — this is not OpenWrt."
  exit 1
fi
echo "[packages] Done. opennds installed; WG/redsocks installed if available."
echo "  (If WG/redsocks failed, Traffic profiles still work — they fall back to Direct.)"

# --- 1b. Free cached RAM + package cache first (live routers are tight) ---
sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
rm -rf /var/cache/apk/* /tmp/*.apk 2>/dev/null || true
apk cache clean 2>/dev/null || true
echo "[ram] Freed caches. Free RAM now: $(awk '/MemAvailable/{print $2/1024 " MB"}' /proc/meminfo 2>/dev/null)"

# --- 2. Preflight first (install.sh does it again, but show it early) ---
echo ""
echo "[preflight] Checking — install will stop safely if anything fails…"
CHECK_ONLY=1 sh install.sh || { echo "STOPPED at preflight. Fix the failed check(s) above, then run this again."; exit 1; }

# --- 3. Main install ---
echo ""
echo "[install] Installing hotspot…"
sh install.sh || { echo "Install failed — see the error above."; exit 1; }

# --- 4. Auto-generate 10 starter vouchers (1 Day — 10 Mbps) ---
# Format: CODE,DOWN,UP,DATA,DUR,FIRST — same as Go + shell versions.
echo ""
echo "[vouchers] Generating 10 starter vouchers (1 Day — 10 Mbps, ৳30)…"
mkdir -p /etc/hotspot /tmp/ndslog
touch /etc/hotspot/vouchers.txt
# No 'od' on BusyBox routers — the old od-based generator made every
# code SL-2222-2222 and looped forever on the duplicate. tr is BusyBox
# built-in and works: pull 8 chars from the allowed alphabet directly.
_i=0
while [ "$_i" -lt 10 ]; do
  _c=$(tr -cd '23456789ABCDEFGHJKLMNPQRSTUVWXYZ' < /dev/urandom | head -c 8)
  [ ${#_c} -lt 8 ] && continue
  _code="SL-$(printf '%s' "$_c" | cut -c1-4)-$(printf '%s' "$_c" | cut -c5-8)"
  grep -q "^$_code," /etc/hotspot/vouchers.txt 2>/dev/null && continue
  printf '%s,10240,5120,0,86400,0\n' "$_code" >> /etc/hotspot/vouchers.txt
  echo "  $_code"
  _i=$((_i+1))
done
# Remove any broken SL-2222-2222 row the old generator left behind.
sed -i '/^SL-2222-2222,/d' /etc/hotspot/vouchers.txt 2>/dev/null || true
cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null || true
/etc/init.d/hotspotd restart 2>/dev/null || true

# --- 5. Client-ready summary (Bangla + English) ---
_LAN=$(uci get network.lan.ipaddr 2>/dev/null || echo "192.168.1.1")
_PORT=$(cat /etc/hotspot/admin.port 2>/dev/null || echo "8080")
_SSID=$(uci show wireless 2>/dev/null | grep "ssid='Shopno" | head -1 | cut -d"'" -f2)
[ -z "$_SSID" ] && _SSID="Shopno-Hotspot"
echo ""
echo "=============================================="
echo "  ✅ READY TO USE — ar kichu korte hobe na"
echo "=============================================="
echo "Wi-Fi (Hotspot) : $_SSID — join korun, voucher din"
echo "Admin panel     : http://$_LAN:$_PORT/"
echo "Admin login     : admin / admin123  (Settings e giye password bodlan!)"
echo "Vouchers        : 10 ta ready — Admin -> Vouchers e dekhun"
echo ""
echo "Client er jonno shudhu eitukui:"
echo "  1. Phone diye '$_SSID' Wi-Fi te join korun"
echo "  2. Voucher code din — internet cholbe"
echo "  3. Shob kichu Admin panel thekei — Wi-Fi, voucher, MAC, Traffic, payment"
echo "  Kono CLI / LuCI lagbe na ar."
echo "=============================================="
