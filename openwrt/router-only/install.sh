#!/bin/sh
# HX21 Hotspot — ROUTER-ONLY install. v3.1
# ALL in OpenWrt, NO other device. No PC backend, no VPS, no Heroku, no Node.
# AP AUTO-ON: yes. The new SSID is created with disabled='0', the radio is
# enabled, then `wifi reload` is run and the script VERIFIES the SSID is
# broadcasting (iwinfo). On every reboot OpenWrt brings Wi-Fi up by itself
# (wireless config persists), and the watchdog re-loads Wi-Fi if it ever drops.
# What runs where:
#   Portal  : OpenNDS ThemeSpec (itself, port 2050, on the router)
#   Admin   : uhttpd + shell CGI on LAN only, http://<LAN-IP>:8080/
#   Data    : /etc/hotspot/ on the router (flash, written only on generate/approve)
#             /tmp/ndslog/vouchers.txt on RAM (live roll, rebuilt on boot)
#   Why no Node on the router? Node needs ~50 MB RAM + ~20 MB flash.
#   HX21 has 256 MB RAM / 128 MB NAND — Node would choke Wi-Fi + OpenNDS.
#   Shell + uhttpd + OpenNDS are already on the router and use <5 MB RAM.
#
# Auto-detect (same conscious rules as v2):
#   192.168.1.1 = router itself. Never backend, never hotspot gateway.
#   LAN IP from uci network.lan.ipaddr / br-lan. Hotspot subnet = first free
#   subnet that is NOT the LAN subnet. Home Wi-Fi + LAN are never touched.
set -u
ROUTER_ID="${ROUTER_ID:-hx21-home}"
HOTSPOT_SSID="${HOTSPOT_SSID:-Shopno-Hotspot}"
[ "$(id -u)" = "0" ] || { echo "Run as root on the router."; exit 1; }
log() { echo "[hotspot] $*"; }

# 0. PREFLIGHT — safety checks. Install proceeds ONLY if ALL pass.
#    Run checks only: CHECK_ONLY=1 sh install.sh  (changes nothing)
PASS=0; FAIL=0
check() { _name="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "[check] PASS  $_name"; else FAIL=$((FAIL+1)); echo "[check] FAIL  $_name"; fi; }
check_msg() { if [ "$2" = "ok" ]; then PASS=$((PASS+1)); echo "[check] PASS  $1 ($3)"; else FAIL=$((FAIL+1)); echo "[check] FAIL  $1 ($3)"; fi; }
echo "== PREFLIGHT — checking environment before installing =="
check "running as root" test "$(id -u)" = "0"
check "OpenWrt system" test -f /etc/openwrt_release
_MEM_TOTAL=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
_MEM_AVAIL=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
check_msg "RAM total >= 128 MB" "$([ "$_MEM_TOTAL" -ge 131072 ] && echo ok || echo fail)" "$((_MEM_TOTAL/1024)) MB"
check_msg "RAM free >= 32 MB" "$([ "$_MEM_AVAIL" -ge 32768 ] && echo ok || echo fail)" "$((_MEM_AVAIL/1024)) MB free"
_FLASH_FREE=$(df -k /overlay 2>/dev/null | awk 'NR==2{print $4}'); [ -z "$_FLASH_FREE" ] && _FLASH_FREE=$(df -k / 2>/dev/null | awk 'NR==2{print $4}')
check_msg "Flash free >= 10 MB" "$([ "${_FLASH_FREE:-0}" -ge 10240 ] && echo ok || echo fail)" "$((_FLASH_FREE/1024)) MB free"
for _t in uci ip opkg uhttpd; do check "tool: $_t" command -v "$_t"; done
check "wireless radio exists" sh -c 'uci show wireless 2>/dev/null | grep -q wifi-device'
check "LAN IP detectable" sh -c '[ -n "$(uci get network.lan.ipaddr 2>/dev/null)" ] || ip -4 addr show br-lan 2>/dev/null | grep -q inet'
check_msg "OpenNDS available" "$(if opkg list-installed 2>/dev/null | grep -q '^opennds'; then echo ok; elif opkg update >/dev/null 2>&1 && opkg list 2>/dev/null | grep -q '^opennds'; then echo ok; else echo fail; fi)" "installed or in opkg list (needs internet if not installed)"
echo "== PREFLIGHT RESULT: $PASS passed, $FAIL failed =="
if [ "$FAIL" -gt 0 ]; then echo "STOPPED: $FAIL check(s) failed. NOTHING was installed or changed."; exit 1; fi
echo "ALL CHECKS PASSED — proceeding with install."
if [ "${CHECK_ONLY:-0}" = "1" ]; then echo "CHECK_ONLY=1 — checks only, exiting."; exit 0; fi

# 1. LAN auto-detect
LAN_IP=$(uci get network.lan.ipaddr 2>/dev/null || true)
[ -z "$LAN_IP" ] && LAN_IP=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
[ -z "$LAN_IP" ] && { echo "ERROR: cannot detect LAN IP. Stopping, will not guess."; exit 1; }
LAN_BASE=$(printf '%s' "$LAN_IP" | cut -d. -f1-3)
LAN_SUBNET="${LAN_BASE}.0"
log "LAN detected: router = $LAN_IP, subnet $LAN_SUBNET/24 (this is the router — admin will be on this IP:8080)"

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

# 3. Packages — only OpenNDS + jq (uhttpd is already on OpenWrt)
# LOWEST RAM: LOW_RAM=1 (default) skips luci-app-opennds (LuCI page, ~2 MB
# flash/RAM, not needed — Admin is the uhttpd CGI panel). Run with
# LOW_RAM=0 only if you really want the LuCI OpenNDS page too.
LOW_RAM="${LOW_RAM:-1}"
opkg update
opkg install opennds jq || opkg install opennds
if [ "$LOW_RAM" = "0" ]; then opkg install luci-app-opennds 2>/dev/null || true; fi
# Lean uhttpd: fewer processes, no extra LuCI work on the hotspot instance.
# (Main LuCI on :80 is untouched.)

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
# Hotspot -> LAN: BLOCKED. No exception needed — everything is on the router itself.
# Admin is on LAN IP:8080, hotspot clients cannot reach LAN at all.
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

# 5. Guest Wi-Fi (open SSID, OpenNDS is the security) — AUTO-ON
RADIO=$(uci show wireless 2>/dev/null | grep -m1 "wifi-device" | cut -d. -f2 | cut -d= -f1)
[ -z "$RADIO" ] && RADIO="radio0"
# Make sure the radio itself is ON (a fresh OpenWrt radio is often disabled='1')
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

# 6. Router-only files
mkdir -p /etc/hotspot /tmp/ndslog /www/hotspot/cgi-bin /usr/lib/opennds
cp lib.sh /etc/hotspot/lib.sh
cp lib.sh /usr/lib/opennds/hotspot-lib.sh
cp theme_voucher.sh /usr/lib/opennds/theme_voucher.sh
chmod 744 /usr/lib/opennds/theme_voucher.sh
cp cgi-bin/admin.cgi /www/hotspot/cgi-bin/admin.cgi
chmod 755 /www/hotspot/cgi-bin/admin.cgi
# Admin password: default admin123, change in Admin -> Settings
[ -f /etc/hotspot/admin.pass ] || { printf 'admin123' > /etc/hotspot/admin.pass; chmod 600 /etc/hotspot/admin.pass; }
# bKash/Nagad numbers (edit in Admin -> Settings, or here before install)
[ -f /etc/hotspot/bkash.txt ] || printf '01XXXXXXXXX' > /etc/hotspot/bkash.txt
[ -f /etc/hotspot/nagad.txt ] || printf '01XXXXXXXXX' > /etc/hotspot/nagad.txt
touch /etc/hotspot/vouchers.txt /etc/hotspot/payments.txt /etc/hotspot/earnings.txt /etc/hotspot/phone-vouchers.txt
cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null || true
# Boot init: restore live roll from master on every boot
cat > /etc/init.d/hotspot <<'INIT'
#!/bin/sh /etc/rc.common
START=99
start() { mkdir -p /tmp/ndslog; cp /etc/hotspot/vouchers.txt /tmp/ndslog/vouchers.txt 2>/dev/null; }
INIT
chmod 755 /etc/init.d/hotspot
/etc/init.d/hotspot enable 2>/dev/null || true

# 7. OpenNDS — ThemeSpec voucher mode, NO FAS, NO backend
uci set opennds.@opennds[0].gatewayinterface='br-hotspot'
uci set opennds.@opennds[0].gatewayname="$ROUTER_ID"
uci set opennds.@opennds[0].gatewayaddress="$HOTSPOT_IP"
uci delete opennds.@opennds[0].fasremoteip 2>/dev/null || true
uci delete opennds.@opennds[0].fasremotefqdn 2>/dev/null || true
uci delete opennds.@opennds[0].fasport 2>/dev/null || true
uci set opennds.@opennds[0].login_option_enabled='3'
uci set opennds.@opennds[0].themespec_path='/usr/lib/opennds/theme_voucher.sh'
uci commit opennds

# 8. Admin web server — SEPARATE uhttpd instance on LAN only, AUTO free port.
#    LuCI on port 80 is untouched. Hotspot clients cannot reach LAN, so they
#    cannot reach Admin either — only your home Wi-Fi / wired LAN can.
#    Port: reuse the saved port on re-run if it is still free/ours, else pick
#    the first free one from 8080, 8081, 8082, 8888, 8000, 9000, 8443, 18080…
#    (find_free_port in lib.sh checks /proc/net/tcp + ss/netstat/nc).
. ./lib.sh
SAVED_PORT=$(sed -n 6p /etc/hotspot/config 2>/dev/null || true)
case "$SAVED_PORT" in ''|*[!0-9]*) SAVED_PORT=8080;; esac
ADMIN_PORT=$(find_free_port "$SAVED_PORT")
log "Admin port auto-detected: $ADMIN_PORT (saved was $SAVED_PORT, 80/443 skipped)"
#    Remove a previous hotspot instance first (idempotent re-run).
for _s in $(uci show uhttpd 2>/dev/null | grep "=uhttpd" | cut -d. -f2 | cut -d= -f1); do
  _home=$(uci get "uhttpd.$_s.home" 2>/dev/null || true)
  [ "$_home" = "/www/hotspot" ] && uci delete "uhttpd.$_s"
done
uci add uhttpd uhttpd
_U="uhttpd.@uhttpd[-1]"
uci set "$_U.listen_http=$LAN_IP:$ADMIN_PORT"
uci set "$_U.home=/www/hotspot"
uci set "$_U.cgi_prefix=/cgi-bin"
uci add_list "$_U.interpreter=.cgi=/bin/sh"
uci set "$_U.index_page=admin.cgi"
uci set "$_U.no_dirlists=1"
# Lowest RAM: cap the admin web server (only you use it, not hotspot clients)
uci set "$_U.max_requests=3"
uci set "$_U.max_connections=10"
uci commit uhttpd

# 9. Anti-crash watchdog — install + cron every 2 min
cp watchdog.sh /usr/bin/hotspot-watchdog.sh 2>/dev/null || true
chmod 755 /usr/bin/hotspot-watchdog.sh 2>/dev/null || true
grep -q hotspot-watchdog /etc/crontabs/root 2>/dev/null || \
  echo "*/2 * * * * /usr/bin/hotspot-watchdog.sh >/dev/null 2>&1" >> /etc/crontabs/root
/etc/init.d/cron restart 2>/dev/null || service cron restart 2>/dev/null || true

# 10. Save detected config (line6 = admin port, reused on re-run)
printf '%s\n%s\n%s\n%s\n%s\n%s\n' "router-only" "$ROUTER_ID" "$HOTSPOT_IP" "$LAN_IP" "$HOTSPOT_SUBNET" "$ADMIN_PORT" > /etc/hotspot/config
chmod 600 /etc/hotspot/config 2>/dev/null || true

# 11. Apply — AP AUTO-ON here
/etc/init.d/network restart
sleep 3
/etc/init.d/firewall restart
/etc/init.d/dnsmasq restart
/etc/init.d/uhttpd restart
/etc/init.d/opennds restart
sleep 2
wifi reload >/dev/null 2>&1 || wifi >/dev/null 2>&1 || true
sleep 5
# Verify the new AP is actually broadcasting
if command -v iwinfo >/dev/null 2>&1; then
  if iwinfo 2>/dev/null | grep -q "$HOTSPOT_SSID"; then
    log "AP verified ON: $HOTSPOT_SSID is broadcasting"
  else
    warn "AP not seen in iwinfo yet — trying once more (wifi up)"
    wifi up >/dev/null 2>&1 || true; sleep 5
    iwinfo 2>/dev/null | grep -q "$HOTSPOT_SSID" && log "AP verified ON after retry: $HOTSPOT_SSID" || warn "AP still not seen — check 'iwinfo' and 'logread -e wireless'. The config is saved, so it will come up on reboot."
  fi
else
  log "iwinfo not found — cannot verify AP here, but disabled='0' + wifi reload were run, so it should be on. Check on your phone."
fi
echo ""
echo "== DONE — ALL ON THE ROUTER, NO OTHER DEVICE =="
echo "Router LAN IP : $LAN_IP  (admin is here)"
echo "Admin         : http://$LAN_IP:$ADMIN_PORT/  (LAN only, user admin / pass admin123 — CHANGE IT in Settings)"
echo "Hotspot       : $HOTSPOT_SSID  -> gateway $HOTSPOT_IP  ($HOTSPOT_SUBNET/24) — AUTO-ON, also auto-on after reboot"
echo "Watchdog      : anti-crash every 2 min — restarts opennds/uhttpd/dnsmasq/wifi if dead, max 5/hr"
echo "Portal        : join $HOTSPOT_SSID on your phone — voucher page opens, no internet needed"
echo "Next: Admin -> Generate 10 vouchers -> join SSID on phone -> enter a code."
echo "Check: ndsctl status | logread -e opennds | cat /etc/hotspot/vouchers.txt | iwinfo | grep $HOTSPOT_SSID"
