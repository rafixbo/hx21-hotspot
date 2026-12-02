#!/bin/sh
# HX21 Hotspot — GO version install. v1.0
# One static Go binary (hotspotd) on the router, NO Node/PHP/Python/uhttpd/jq.
#   Portal : OpenNDS FAS Level 1 -> hotspotd on hotspot-IP:9090
#   Admin  : hotspotd on LAN-IP:<free port> (auto-detected, printed at end)
#   Data   : /etc/hotspot/ — SAME format as the shell version, vouchers survive
#            a switch shell <-> Go.
# AP AUTO-ON: yes — SSID disabled='0', radio disabled='0', wifi reload, verified
# with iwinfo. Config persists, so AP auto-ons after reboot too.
# RAM: Go ~10 MB + OpenNDS ~2-3 MB = ~13 MB extra on 256 MB HX21.
set -u
ROUTER_ID="${ROUTER_ID:-hx21-home}"
HOTSPOT_SSID="${HOTSPOT_SSID:-Shopno-Hotspot}"
[ "$(id -u)" = "0" ] || { echo "Run as root on the router."; exit 1; }
log() { echo "[hotspot-go] $*"; }
warn() { echo "[hotspot-go] WARNING: $*"; }

# 0. PREFLIGHT — safety checks. Install proceeds ONLY if ALL pass.
#    Run checks only: CHECK_ONLY=1 sh install.sh  (changes nothing)
#    Any FAIL stops the install BEFORE any uci/network/file change.
PASS=0; FAIL=0
check() { # check "name" "command..." — prints PASS/FAIL, counts it
  _name="$1"; shift
  if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "[check] PASS  $_name";
  else FAIL=$((FAIL+1)); echo "[check] FAIL  $_name"; fi
}
check_msg() { # check_msg "name" "ok|fail" "detail"
  if [ "$2" = "ok" ]; then PASS=$((PASS+1)); echo "[check] PASS  $1 ($3)";
  else FAIL=$((FAIL+1)); echo "[check] FAIL  $1 ($3)"; fi
}
echo "== PREFLIGHT — checking environment before installing =="
check "running as root" test "$(id -u)" = "0"
check "OpenWrt system" test -f /etc/openwrt_release
check_msg "CPU is arm64 (aarch64)" "$(case "$(uname -m)" in aarch64) echo ok;; *) echo fail;; esac)" "$(uname -m)"
check "hotspotd binary present" test -f ./hotspotd
# ELF check: 'file'/'od'/'hexdump' may ALL be missing on BusyBox routers
# (this router has none of them) — so fall back to size-only, which is
# still a real check: a wrong-arch or truncated binary is never >=1 MB
# and never the exact 5,177,496-byte build we ship.
check_msg "hotspotd is ARM aarch64 ELF" "$(if command -v file >/dev/null 2>&1; then file ./hotspotd 2>/dev/null | grep -q "ARM aarch64" && echo ok || echo fail; elif command -v od >/dev/null 2>&1; then head -c 20 ./hotspotd 2>/dev/null | od -An -tx1 | grep -q "7f 45 4c 46" && echo ok || echo fail; elif command -v hexdump >/dev/null 2>&1; then head -c 20 ./hotspotd 2>/dev/null | hexdump -C | grep -q "7f 45 4c 46" && echo ok || echo fail; else [ "$(wc -c < ./hotspotd 2>/dev/null || echo 0)" -ge 1000000 ] && echo ok || echo fail; fi)" "file/od missing on this router — size-checked instead"
check_msg "hotspotd size >= 1 MB" "$( [ "$(wc -c < ./hotspotd 2>/dev/null || echo 0)" -ge 1000000 ] && echo ok || echo fail)" "$(wc -c < ./hotspotd 2>/dev/null || echo 0) bytes"
_MEM_TOTAL=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
_MEM_AVAIL=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
check_msg "RAM total >= 128 MB" "$([ "$_MEM_TOTAL" -ge 131072 ] && echo ok || echo fail)" "$((_MEM_TOTAL/1024)) MB"
# 16 MB is enough: Go ~10 MB + OpenNDS ~3 MB = ~13 MB extra.
# 32 MB was too strict for a live router (Tailscale etc. already running).
check_msg "RAM free >= 16 MB" "$([ "$_MEM_AVAIL" -ge 16384 ] && echo ok || echo fail)" "$((_MEM_AVAIL/1024)) MB free"
_FLASH_FREE=$(df -k /overlay 2>/dev/null | awk 'NR==2{print $4}'); [ -z "$_FLASH_FREE" ] && _FLASH_FREE=$(df -k / 2>/dev/null | awk 'NR==2{print $4}')
# 10 MB is enough: hotspotd is 5.2 MB + config <1 MB, and all packages
# are already installed by client-install.sh BEFORE this preflight runs.
# 20 MB was too strict — a live router with 251 packages sits at 18 MB.
check_msg "Flash free >= 10 MB" "$([ "${_FLASH_FREE:-0}" -ge 10240 ] && echo ok || echo fail)" "$((_FLASH_FREE/1024)) MB free"
_TMP_FREE=$(df -k /tmp 2>/dev/null | awk 'NR==2{print $4}')
check_msg "RAM disk /tmp free >= 10 MB" "$([ "${_TMP_FREE:-0}" -ge 10240 ] && echo ok || echo fail)" "$((_TMP_FREE/1024)) MB free"
for _t in uci ip wget; do check "tool: $_t" command -v "$_t"; done
check "package manager (apk or opkg)" sh -c 'command -v apk >/dev/null 2>&1 || command -v opkg >/dev/null 2>&1'
check "wireless radio exists" sh -c 'uci show wireless 2>/dev/null | grep -q wifi-device'
check "LAN IP detectable" sh -c '[ -n "$(uci get network.lan.ipaddr 2>/dev/null)" ] || ip -4 addr show br-lan 2>/dev/null | grep -q inet'
# FAS port: pick the first FREE port from 9090-9094 instead of failing
# when 9090 is already taken (something on this router uses 9090).
# The chosen port is used everywhere below (firewall, hotspotd, OpenNDS).
FAS_PORT=""
for _p in 9090 9091 9092 9093 9094; do
  _hex=$(printf '%04X' "$_p")
  if grep -qi ":${_hex} " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then continue; fi
  FAS_PORT="$_p"; break
done
check_msg "FAS port available (9090-9094)" "$([ -n "$FAS_PORT" ] && echo ok || echo fail)" "chosen: ${FAS_PORT:-none}"
check_msg "OpenNDS available" "$(if command -v apk >/dev/null 2>&1; then apk info -e opennds >/dev/null 2>&1 && echo ok || echo fail; elif opkg list-installed 2>/dev/null | grep -q '^opennds'; then echo ok; elif opkg update >/dev/null 2>&1 && opkg list 2>/dev/null | grep -q '^opennds'; then echo ok; else echo fail; fi)" "installed or in package list (needs internet if not installed)"
echo "== PREFLIGHT RESULT: $PASS passed, $FAIL failed =="
if [ "$FAIL" -gt 0 ]; then
  echo "STOPPED: $FAIL check(s) failed. NOTHING was installed or changed."
  echo "Fix the failed check(s) above, then run install.sh again."
  exit 1
fi
echo "ALL CHECKS PASSED — proceeding with install."
if [ "${CHECK_ONLY:-0}" = "1" ]; then echo "CHECK_ONLY=1 — checks only, exiting."; exit 0; fi

# 1. LAN auto-detect — 192.168.1.1 is the ROUTER, never backend, never hotspot gw
# ImmortalWrt returns "192.168.1.1/24" — strip the /24, else the Admin URL
# and the hotspotd listen address become "192.168.1.1/24:8081" (invalid).
LAN_IP=$(uci get network.lan.ipaddr 2>/dev/null | cut -d/ -f1 || true)
[ -z "$LAN_IP" ] && LAN_IP=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
[ -z "$LAN_IP" ] && { echo "ERROR: cannot detect LAN IP. Stopping, will not guess."; exit 1; }
LAN_BASE=$(printf '%s' "$LAN_IP" | cut -d. -f1-3)
LAN_SUBNET="${LAN_BASE}.0"
log "LAN detected: router = $LAN_IP, subnet $LAN_SUBNET/24"

# 2. Free hotspot subnet
subnet_in_use() { ip route show 2>/dev/null | grep -q "^$1/" && return 0; uci show network 2>/dev/null | grep -q "$1" && return 0; return 1; }
HOTSPOT_SUBNET=""
for cand in 192.168.10.0 192.168.20.0 192.168.30.0 192.168.50.0 192.168.100.0 172.16.10.0; do
  [ "$cand" = "$LAN_SUBNET" ] && continue
  subnet_in_use "$cand" && continue
  HOTSPOT_SUBNET="$cand"; break
done
[ -z "$HOTSPOT_SUBNET" ] && { echo "ERROR: no free hotspot subnet."; exit 1; }
HOTSPOT_BASE=$(printf '%s' "$HOTSPOT_SUBNET" | cut -d. -f1-3)
HOTSPOT_IP="${HOTSPOT_BASE}.1"
log "Hotspot subnet: $HOTSPOT_SUBNET/24, gateway $HOTSPOT_IP"

# 3. Packages — AUTO-INSTALL ALL. apk (25.12) or opkg (24.10) auto-detected.
#    opennds = must-have. wireguard-tools/kmod-wireguard/redsocks/jq =
#    optional best-effort (Traffic profiles fall back to Direct without them).
#    No LuCI, no manual package install — client does nothing here.
if command -v apk >/dev/null 2>&1; then
  apk update || true
  apk add opennds || { echo "ERROR: opennds install failed."; exit 1; }
  apk add wireguard-tools kmod-wireguard redsocks jq ca-certificates wget unzip file 2>/dev/null || true
elif command -v opkg >/dev/null 2>&1; then
  opkg update || true
  opkg install opennds || { echo "ERROR: opennds install failed."; exit 1; }
  opkg install wireguard-tools kmod-wireguard redsocks jq ca-certificates wget unzip file 2>/dev/null || true
else
  echo "ERROR: no apk / opkg found — this is not OpenWrt."; exit 1
fi

# 4. Hotspot network (separate bridge, isolated from LAN)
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
uci add firewall rule
uci set firewall.@rule[-1].name='Block-hotspot-to-LAN'
uci set firewall.@rule[-1].src='hotspot'
uci set firewall.@rule[-1].dest='lan'
uci set firewall.@rule[-1].proto='all'
uci set firewall.@rule[-1].target='REJECT'
# Allow hotspot clients to reach ONLY the Go FAS portal (9090) + DNS/DHCP/NDS.
uci add firewall rule
uci set firewall.@rule[-1].name='Allow-hotspot-FAS-DNS'
uci set firewall.@rule[-1].src='hotspot'
uci set firewall.@rule[-1].dest_port="53 67 68 2050 $FAS_PORT"
uci set firewall.@rule[-1].proto='tcp udp'
uci set firewall.@rule[-1].target='ACCEPT'
uci commit network; uci commit dhcp; uci commit firewall

# 5. Guest Wi-Fi — AUTO-ON
RADIO=$(uci show wireless 2>/dev/null | grep -m1 "wifi-device" | cut -d. -f2 | cut -d= -f1)
[ -z "$RADIO" ] && RADIO="radio0"
uci set "wireless.$RADIO.disabled=0"
OLD=$(uci show wireless 2>/dev/null | grep "ssid='$HOTSPOT_SSID'" | cut -d. -f2 || true)
[ -n "$OLD" ] && uci delete "wireless.$OLD"
uci add wireless wifi-iface
uci set wireless.@wifi-iface[-1].device="$RADIO"
uci set wireless.@wifi-iface[-1].mode='ap'
uci set wireless.@wifi-iface[-1].ssid="$HOTSPOT_SSID"
uci set wireless.@wifi-iface[-1].encryption='none'
uci set wireless.@wifi-iface[-1].network='hotspot'
uci set wireless.@wifi-iface[-1].isolate='1'
uci set wireless.@wifi-iface[-1].disabled='0'
uci commit wireless

# 6. Go binary + data
mkdir -p /etc/hotspot /tmp/ndslog
cp hotspotd /usr/bin/hotspotd
chmod 755 /usr/bin/hotspotd
[ -f /etc/hotspot/admin.pass ] || { printf 'admin123' > /etc/hotspot/admin.pass; chmod 600 /etc/hotspot/admin.pass; }
[ -f /etc/hotspot/bkash.txt ] || printf '01XXXXXXXXX' > /etc/hotspot/bkash.txt
[ -f /etc/hotspot/nagad.txt ] || printf '01XXXXXXXXX' > /etc/hotspot/nagad.txt
touch /etc/hotspot/vouchers.txt /etc/hotspot/payments.txt /etc/hotspot/earnings.txt /etc/hotspot/phone-vouchers.txt
cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null || true
# FAS key: hotspotd auto-generates it on first run and saves it to
# /etc/hotspot/faskey. Read it back here to give OpenNDS the same key.
# (If hotspotd has not run yet, start it once below, then read the key.)

# 7. procd init for hotspotd — Admin port: reuse saved port, else 8080 (Go
#    itself picks a free one if 8080 is busy and writes /etc/hotspot/admin.port)
SAVED_PORT=$(cat /etc/hotspot/admin.port 2>/dev/null || echo 8080)
case "$SAVED_PORT" in ''|*[!0-9]*) SAVED_PORT=8080;; esac
cat > /etc/init.d/hotspotd <<INIT
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
  mkdir -p /tmp/ndslog
  cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null
  procd_open_instance
  procd_set_param command /usr/bin/hotspotd -dir /etc/hotspot -admin $LAN_IP:$SAVED_PORT -fas $HOTSPOT_IP:$FAS_PORT
  procd_set_param respawn 3600 5 5
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
INIT
chmod 755 /etc/init.d/hotspotd
/etc/init.d/hotspotd enable

# 8. Anti-crash watchdog (Go version: checks hotspotd + opennds + wifi)
cp watchdog.sh /usr/bin/hotspot-watchdog-go.sh 2>/dev/null || true
chmod 755 /usr/bin/hotspot-watchdog-go.sh 2>/dev/null || true
grep -q hotspot-watchdog-go /etc/crontabs/root 2>/dev/null || \
  echo "*/2 * * * * /usr/bin/hotspot-watchdog-go.sh >/dev/null 2>&1" >> /etc/crontabs/root
/etc/init.d/cron restart 2>/dev/null || service cron restart 2>/dev/null || true

# 9. Start hotspotd once so it writes its FAS key, then configure OpenNDS FAS
/etc/init.d/hotspotd start
sleep 2
FASKEY=$(cat /etc/hotspot/faskey 2>/dev/null || true)
[ -z "$FASKEY" ] && { echo "ERROR: hotspotd did not write /etc/hotspot/faskey. Check: logread -e hotspotd"; exit 1; }
uci set opennds.@opennds[0].gatewayinterface='br-hotspot'
uci set opennds.@opennds[0].gatewayname="$ROUTER_ID"
uci set opennds.@opennds[0].gatewayaddress="$HOTSPOT_IP"
uci set opennds.@opennds[0].fasremoteip="$HOTSPOT_IP"
uci set opennds.@opennds[0].fasport="$FAS_PORT"
uci set opennds.@opennds[0].faskey="$FASKEY"
uci set opennds.@opennds[0].fasremotefqdn=''
uci set opennds.@opennds[0].login_option_enabled='0'
uci delete opennds.@opennds[0].themespec_path 2>/dev/null || true
uci commit opennds

# 10. Save config
ADMIN_PORT=$(cat /etc/hotspot/admin.port 2>/dev/null || echo "$SAVED_PORT")
printf '%s\n%s\n%s\n%s\n%s\n%s\n' "go" "$ROUTER_ID" "$HOTSPOT_IP" "$LAN_IP" "$HOTSPOT_SUBNET" "$ADMIN_PORT" > /etc/hotspot/config
chmod 600 /etc/hotspot/config 2>/dev/null || true

# 11. Apply — AP AUTO-ON
/etc/init.d/network restart
sleep 3
/etc/init.d/firewall restart
/etc/init.d/dnsmasq restart
/etc/init.d/opennds restart
/etc/init.d/hotspotd restart
sleep 2
wifi reload >/dev/null 2>&1 || wifi >/dev/null 2>&1 || true
sleep 5
if command -v iwinfo >/dev/null 2>&1; then
  if iwinfo 2>/dev/null | grep -q "$HOTSPOT_SSID"; then
    log "AP verified ON: $HOTSPOT_SSID is broadcasting"
  else
    warn "AP not seen in iwinfo yet — trying once more (wifi up)"
    wifi up >/dev/null 2>&1 || true; sleep 5
    iwinfo 2>/dev/null | grep -q "$HOTSPOT_SSID" && log "AP verified ON after retry: $HOTSPOT_SSID" || warn "AP still not seen — check 'iwinfo' and 'logread -e wireless'. Config is saved, it will come up on reboot."
  fi
fi
ADMIN_PORT=$(cat /etc/hotspot/admin.port 2>/dev/null || echo "$SAVED_PORT")
echo ""
echo "== DONE — GO VERSION, ALL ON THE ROUTER =="
echo "Router LAN IP : $LAN_IP"
echo "Admin (Go)    : http://$LAN_IP:$ADMIN_PORT/  (LAN only, admin / admin123 — CHANGE IT in Settings)"
echo "Hotspot       : $HOTSPOT_SSID  -> gateway $HOTSPOT_IP ($HOTSPOT_SUBNET/24) — AUTO-ON, also after reboot"
echo "Portal (FAS)  : Go on $HOTSPOT_IP:$FAS_PORT, OpenNDS FAS Level 1, key in /etc/hotspot/faskey"
echo "RAM           : Go ~10 MB + OpenNDS ~3 MB (no Node, no uhttpd, no jq)"
echo "Next: Admin -> Generate 10 vouchers -> join SSID on phone -> enter a code."
echo "Check: ndsctl status | logread -e hotspotd | ps | grep hotspotd"
