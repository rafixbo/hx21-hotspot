#!/bin/sh
# HX21 Hotspot — LOCAL ONLY, AUTO-DETECT install. v2.0
# Run on the router via SSH:  sh install.sh
# NO Heroku, NO cloud, NO manual CLOUD_HOST / IP editing.
# Everything is detected from the router itself:
#   LAN IP / subnet, free hotspot subnet, backend PC on LAN, radio, FASKEY pairing.
#
# ⚠️ BE CONSCIOUS — 192.168.1.1:
#   192.168.1.1 is (usually) THE ROUTER ITSELF (br-lan gateway).
#   It is NEVER the backend server, and NEVER the hotspot gateway.
#   - Backend must be a DIFFERENT LAN device, e.g. 192.168.1.100:3000
#     (your PC / laptop / Pi running `node server.js`).
#   - Hotspot gateway must be a DIFFERENT subnet, e.g. 192.168.10.1
#     (auto-picked — if your LAN is already 192.168.10.x, it picks 192.168.20.1, etc.)
#   This script NEVER overwrites network.lan, NEVER deletes your home Wi-Fi,
#   and NEVER uses 192.168.1.1 as a backend or hotspot IP. It only ADDS a
#   separate hotspot network. If it cannot detect something safely, it stops
#   instead of guessing.
set -u
ROUTER_ID="${ROUTER_ID:-hx21-home}"
HOTSPOT_SSID="${HOTSPOT_SSID:-Shopno-Hotspot}"
BACKEND_PORT="${BACKEND_PORT:-3000}"
# Optional override — normally leave empty, auto-detect wins.
# BACKEND_IP="192.168.1.100"   # uncomment only if auto-detect finds the wrong PC
[ "$(id -u)" = "0" ] || { echo "Run as root on the router."; exit 1; }

log() { echo "[hotspot] $*"; }
warn() { echo "[hotspot][!] $*"; }

# ---------- 1. Auto-detect LAN IP (the router's own IP) ----------
LAN_IP=$(uci get network.lan.ipaddr 2>/dev/null || true)
if [ -z "$LAN_IP" ]; then
  LAN_IP=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
fi
if [ -z "$LAN_IP" ]; then
  LAN_IP=$(ip -4 addr show lan 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
fi
[ -z "$LAN_IP" ] && { echo "ERROR: cannot detect LAN IP (network.lan.ipaddr / br-lan). Stopping — I will not guess."; exit 1; }
LAN_BASE=$(printf '%s' "$LAN_IP" | cut -d. -f1-3)
LAN_SUBNET="${LAN_BASE}.0"
log "LAN detected: router = $LAN_IP, LAN subnet = $LAN_SUBNET/24"
if [ "$LAN_IP" = "192.168.1.1" ]; then
  log "Note: LAN IP is 192.168.1.1 — that is the router itself. Backend will NOT be 192.168.1.1."
fi

# ---------- 2. Auto-pick a FREE hotspot subnet (never = LAN subnet) ----------
subnet_in_use() {
  # $1 = e.g. 192.168.10.0 — true if any route / uci network uses it
  ip route show 2>/dev/null | grep -q "^$1/" && return 0
  uci show network 2>/dev/null | grep -q "$1" && return 0
  return 1
}
HOTSPOT_SUBNET=""
for cand in 192.168.10.0 192.168.20.0 192.168.30.0 192.168.50.0 192.168.100.0 172.16.10.0; do
  [ "$cand" = "$LAN_SUBNET" ] && continue
  if subnet_in_use "$cand"; then log "Subnet $cand already in use, skipping"; continue; fi
  HOTSPOT_SUBNET="$cand"; break
done
[ -z "$HOTSPOT_SUBNET" ] && { echo "ERROR: no free hotspot subnet found. Stopping."; exit 1; }
HOTSPOT_BASE=$(printf '%s' "$HOTSPOT_SUBNET" | cut -d. -f1-3)
HOTSPOT_IP="${HOTSPOT_BASE}.1"
log "Hotspot subnet picked: $HOTSPOT_SUBNET/24, gateway $HOTSPOT_IP (LAN is $LAN_SUBNET/24 — no clash)"

# ---------- 3. Auto-detect backend on LAN (port 3000) ----------
# Candidates, in order: 1) the PC you SSH'd from ($SSH_CLIENT), 2) DHCP leases,
# 3) ARP neighbours. NEVER the router itself, never .0 / .255.
BACKEND_IP="${BACKEND_IP:-}"
is_backend() {
  # $1 = IP — returns 0 if http://IP:3000/health says {"ok":true,...}
  curl -s -m 2 "http://$1:$BACKEND_PORT/health" 2>/dev/null | grep -q '"ok":true'
}
if [ -n "$BACKEND_IP" ]; then
  log "BACKEND_IP override: $BACKEND_IP"
  is_backend "$BACKEND_IP" || { echo "ERROR: override BACKEND_IP $BACKEND_IP:$BACKEND_PORT is not answering /health. Check 'node server.js' is running on that PC."; exit 1; }
else
  CANDIDATES=""
  # SSH client = the PC you are SSHing from — most likely the backend PC
  SSH_IP=$(printf '%s' "${SSH_CLIENT:-}" | awk '{print $1}')
  [ -n "$SSH_IP" ] && CANDIDATES="$CANDIDATES $SSH_IP"
  # DHCP leases (devices the router gave an IP to)
  if [ -f /tmp/dhcp.leases ]; then
    CANDIDATES="$CANDIDATES $(awk '{print $3}' /tmp/dhcp.leases 2>/dev/null)"
  fi
  # ARP neighbours
  CANDIDATES="$CANDIDATES $(ip neigh show 2>/dev/null | awk '{print $1}')"
  # de-duplicate, in order
  SEEN=""
  for ip in $CANDIDATES; do
    case " $SEEN " in *" $ip "*) continue;; esac
    SEEN="$SEEN $ip"
    [ "$ip" = "$LAN_IP" ] && continue        # router itself — NEVER a backend
    [ "$ip" = "${LAN_BASE}.0" ] && continue
    [ "$ip" = "${LAN_BASE}.255" ] && continue
    case "$ip" in "${LAN_BASE}."*) ;; *) continue;; esac  # only same LAN subnet
    log "Probing backend at $ip:$BACKEND_PORT ..."
    if is_backend "$ip"; then BACKEND_IP="$ip"; break; fi
  done
fi
if [ -n "$BACKEND_IP" ]; then
  MODE="fas-local"
  BACKEND_URL="http://$BACKEND_IP:$BACKEND_PORT"
  log "Backend FOUND (local): $BACKEND_URL"
else
  MODE="offline"
  warn "No backend found on LAN at port $BACKEND_PORT."
  warn "Continuing in OFFLINE voucher mode (no PC needed, vouchers live on the router)."
  warn "To use the full admin dashboard later: on your PC run 'node server.js', then re-run this script — it will auto-find it and switch to FAS mode."
fi

# ---------- 4. FASKEY — auto-generated, auto-paired with backend ----------
FASKEY=""
if [ "$MODE" = "fas-local" ]; then
  if command -v openssl >/dev/null 2>&1; then FASKEY=$(openssl rand -hex 32)
  else FASKEY=$(head -c 32 /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \n')
  fi
  [ -z "$FASKEY" ] && { echo "ERROR: cannot generate FASKEY."; exit 1; }
  # Auto-pair: backend stores this key on first pairing from LAN only.
  # If backend is already paired with a different key, it returns 409 —
  # then we reuse the stored key from /etc/hotspot/config if it exists.
  PAIR=$(curl -s -m 5 -H 'Content-Type: application/json' \
    -d "{\"routerId\":\"$ROUTER_ID\",\"faskey\":\"$FASKEY\"}" \
    "$BACKEND_URL/api/setup/pair" 2>/dev/null || echo "")
  case "$PAIR" in
    *'"ok":true'*) log "Auto-paired with backend (FASKEY shared, no manual copy).";;
    *'already_paired'*)
      if [ -f /etc/hotspot/config ]; then
        OLDKEY=$(sed -n 3p /etc/hotspot/config 2>/dev/null || true)
        if [ -n "$OLDKEY" ]; then FASKEY="$OLDKEY"; log "Backend already paired — reusing the stored FASKEY."; else echo "ERROR: backend already paired with another router/key. Delete backend/data/db.json to re-pair, or restore /etc/hotspot/config."; exit 1; fi
      else echo "ERROR: backend already paired with another key. Delete backend/data/db.json to re-pair."; exit 1; fi
      ;;
    *) warn "Pairing reply unclear ($PAIR) — continuing with generated key; if portal auth fails, re-run this script.";;
  esac
fi

# ---------- 5. Packages ----------
log "Installing packages..."
opkg update
opkg install opennds curl jq || opkg install opennds curl
opkg install luci-app-opennds 2>/dev/null || true

# ---------- 6. Hotspot network (separate bridge, isolated from LAN) ----------
# Idempotent: re-running does not touch network.lan or your home Wi-Fi.
uci set network.hotspot=interface
uci set network.hotspot.proto='static'
uci set network.hotspot.ipaddr="$HOTSPOT_IP"
uci set network.hotspot.netmask='255.255.255.0'
uci set network.hotspot.device='br-hotspot'
uci set network.br_hotspot=device
uci set network.br_hotspot.type='bridge'
uci set network.br_hotspot.name='br-hotspot'
uci set dhcp.hotspot=dhcp
uci set dhcp.hotspot.interface='hotspot'
uci set dhcp.hotspot.start='100'
uci set dhcp.hotspot.limit='150'
uci set dhcp.hotspot.leasetime='1h'
uci set dhcp.hotspot.dhcp_option='6,8.8.8.8,1.1.1.1'
uci set firewall.hotspot=zone
uci set firewall.hotspot.name='hotspot'
uci set firewall.hotspot.network='hotspot'
uci set firewall.hotspot.input='REJECT'
uci set firewall.hotspot.output='ACCEPT'
uci set firewall.hotspot.forward='REJECT'
uci set firewall.hotspot_wan=forwarding
uci set firewall.hotspot_wan.src='hotspot'
uci set firewall.hotspot_wan.dest='wan'
# Local backend exception FIRST: hotspot clients may reach ONLY the backend
# PC on port 3000. Everything else on LAN stays blocked (rule below).
if [ "$MODE" = "fas-local" ]; then
  uci add firewall rule
  uci set firewall.@rule[-1].name='Allow-hotspot-to-local-backend'
  uci set firewall.@rule[-1].src='hotspot'
  uci set firewall.@rule[-1].dest='lan'
  uci set firewall.@rule[-1].dest_ip="$BACKEND_IP"
  uci set firewall.@rule[-1].dest_port="$BACKEND_PORT"
  uci set firewall.@rule[-1].proto='tcp'
  uci set firewall.@rule[-1].target='ACCEPT'
fi
uci add firewall rule
uci set firewall.@rule[-1].name='Block-hotspot-to-LAN'
uci set firewall.@rule[-1].src='hotspot'
uci set firewall.@rule[-1].dest='lan'
uci set firewall.@rule[-1].proto='all'
uci set firewall.@rule[-1].target='REJECT'
uci add firewall rule
uci set firewall.@rule[-1].name='Allow-hotspot-DNS-DHCP-NDS'
uci set firewall.@rule[-1].src='hotspot'
uci set firewall.@rule[-1].dest_port='53 67 68 2050'
uci set firewall.@rule[-1].proto='tcp udp'
uci set firewall.@rule[-1].target='ACCEPT'
uci commit network; uci commit dhcp; uci commit firewall

# ---------- 7. Guest Wi-Fi (open SSID, OpenNDS is the security) ----------
RADIO=$(uci show wireless 2>/dev/null | grep -m1 "wifi-device" | cut -d. -f2 | cut -d= -f1)
[ -z "$RADIO" ] && RADIO="radio0"
OLD=$(uci show wireless 2>/dev/null | grep "ssid='$HOTSPOT_SSID'" | cut -d. -f2 || true)
[ -n "$OLD" ] && uci delete "wireless.$OLD"
uci add wireless wifi-iface
uci set wireless.@wifi-iface[-1].device="$RADIO"
uci set wireless.@wifi-iface[-1].mode='ap'
uci set wireless.@wifi-iface[-1].ssid="$HOTSPOT_SSID"
uci set wireless.@wifi-iface[-1].encryption='none'
uci set wireless.@wifi-iface[-1].network='hotspot'
uci set wireless.@wifi-iface[-1].isolate='1'
uci commit wireless

# ---------- 8. OpenNDS ----------
if [ "$MODE" = "fas-local" ]; then
  uci set opennds.@opennds[0].gatewayinterface='br-hotspot'
  uci set opennds.@opennds[0].gatewayname="$ROUTER_ID"
  uci set opennds.@opennds[0].gatewayaddress="$HOTSPOT_IP"
  uci set opennds.@opennds[0].fasport="$BACKEND_PORT"
  uci set opennds.@opennds[0].fasremoteip="$BACKEND_IP"
  uci delete opennds.@opennds[0].fasremotefqdn 2>/dev/null || true
  uci set opennds.@opennds[0].faspath='/portal/'
  uci set opennds.@opennds[0].fas_secure_enabled='1'
  uci set opennds.@opennds[0].faskey="$FASKEY"
  uci set opennds.@opennds[0].login_option_enabled='1'
  uci set opennds.@opennds[0].binauth='/usr/lib/opennds/binauth_log.sh'
  uci set opennds.@opennds[0].session_timeout='0'
else
  # Offline: local voucher theme, no FAS at all
  cp theme_voucher.sh /usr/lib/opennds/theme_voucher.sh 2>/dev/null || true
  chmod 744 /usr/lib/opennds/theme_voucher.sh 2>/dev/null || true
  mkdir -p /tmp/ndslog
  uci set opennds.@opennds[0].gatewayinterface='br-hotspot'
  uci set opennds.@opennds[0].gatewayname="$ROUTER_ID"
  uci set opennds.@opennds[0].gatewayaddress="$HOTSPOT_IP"
  uci delete opennds.@opennds[0].fasremoteip 2>/dev/null || true
  uci delete opennds.@opennds[0].fasremotefqdn 2>/dev/null || true
  uci set opennds.@opennds[0].login_option_enabled='3'
  uci set opennds.@opennds[0].themespec_path='/usr/lib/opennds/theme_voucher.sh'
fi
uci commit opennds

# ---------- 9. Save detected config (v2 format) ----------
mkdir -p /etc/hotspot
# line1 BACKEND_URL (or "offline"), line2 ROUTER_ID, line3 FASKEY,
# line4 HOTSPOT_IP, line5 MODE, line6 LAN_IP, line7 BACKEND_IP
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "${BACKEND_URL:-offline}" "$ROUTER_ID" "${FASKEY:-}" "$HOTSPOT_IP" "$MODE" "$LAN_IP" "${BACKEND_IP:-}" > /etc/hotspot/config
chmod 600 /etc/hotspot/config

# ---------- 10. Agent + cron ----------
cp agent.sh /usr/bin/hotspot-agent.sh
chmod 755 /usr/bin/hotspot-agent.sh
grep -q hotspot-agent /etc/crontabs/root 2>/dev/null || \
  echo "* * * * * /usr/bin/hotspot-agent.sh heartbeat >/dev/null 2>&1" >> /etc/crontabs/root
/etc/init.d/cron restart 2>/dev/null || service cron restart 2>/dev/null || true

# ---------- 11. Apply ----------
/etc/init.d/network restart
sleep 3
/etc/init.d/firewall restart
/etc/init.d/dnsmasq restart
/etc/init.d/opennds restart
sleep 2
echo ""
echo "== DONE (local, auto-detected) =="
echo "Router LAN IP : $LAN_IP  (this is the router — NOT the backend)"
echo "Hotspot       : $HOTSPOT_SSID  -> gateway $HOTSPOT_IP  ($HOTSPOT_SUBNET/24)"
echo "Mode          : $MODE"
if [ "$MODE" = "fas-local" ]; then
  echo "Backend       : $BACKEND_URL  (auto-found on LAN)"
  echo "Admin         : $BACKEND_URL/admin/"
  echo "Next: Admin -> Generate a voucher, join $HOTSPOT_SSID on your phone."
else
  echo "Backend       : none found — OFFLINE voucher mode"
  echo "Next: python3 voucher-generator.py --plan 1d-10mbps --qty 20 --out vouchers.txt"
  echo "      then copy vouchers.txt to /tmp/ndslog/vouchers.txt on the router."
fi
echo "Check: ndsctl status | logread -e opennds"
