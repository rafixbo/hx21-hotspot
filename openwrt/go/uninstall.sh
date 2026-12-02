#!/bin/sh
# HX21 Hotspot — FULL UNINSTALL (Go version).
# Removes: hotspotd, Shopno-Hotspot SSID(s), hotspot network/DHCP/firewall,
# OpenNDS FAS config, watchdog cron, /etc/hotspot (vouchers + config).
# KEEPS: home Wi-Fi (network=lan), Tailscale, all other settings.
# Run on the router as root:  sh uninstall.sh
set -u
echo "== HX21 Hotspot — full uninstall =="
# 1. Stop services
/etc/init.d/hotspotd stop 2>/dev/null || true
/etc/init.d/opennds stop 2>/dev/null || true
/etc/init.d/hotspotd disable 2>/dev/null || true
killall hotspotd 2>/dev/null || true

# 2. Remove watchdog cron
crontab -l 2>/dev/null | grep -v hotspot-watchdog | crontab - 2>/dev/null || true
rm -f /usr/bin/hotspot-watchdog-go.sh /usr/bin/hotspot-watchdog.sh

# 3. Remove hotspot Wi-Fi SSIDs (ONLY network=hotspot, home Wi-Fi untouched)
_i=$(uci show wireless 2>/dev/null | grep -c "wireless.@wifi-iface")
_n=0
while [ "$_n" -lt "$_i" ]; do
  _net=$(uci get wireless.@wifi-iface[$_n].network 2>/dev/null || true)
  if [ "$_net" = "hotspot" ]; then
    _ssid=$(uci get wireless.@wifi-iface[$_n].ssid 2>/dev/null || true)
    echo "Removing SSID: $_ssid"
    uci delete wireless.@wifi-iface[$_n] 2>/dev/null || true
    _i=$((_i-1)); continue
  fi
  _n=$((_n+1))
done

# 4. Remove hotspot network / DHCP
uci delete network.hotspot 2>/dev/null || true
uci delete dhcp.hotspot 2>/dev/null || true
# Remove DHCP static hosts that were pinned on the hotspot subnet (192.168.10.x etc.)
# — only if they point at the hotspot interface; skip if unsure (harmless to leave).

# 5. Remove hotspot firewall zone + rules by name
for _s in $(uci show firewall 2>/dev/null | grep -E "name='(Block-hotspot-to-LAN|Allow-hotspot-FAS-DNS|hotspot)'" | cut -d. -f2 | cut -d= -f1 | sort -u); do
  uci delete firewall.$_s 2>/dev/null || true
done
# Zone named hotspot (usually firewall.@zone[N] with name='hotspot')
_z=$(uci show firewall 2>/dev/null | grep "name='hotspot'" | head -1 | cut -d. -f2)
[ -n "$_z" ] && uci delete firewall.$_z 2>/dev/null || true

uci commit wireless; uci commit network; uci commit dhcp; uci commit firewall
uci commit opennds 2>/dev/null || true

# 6. Disable OpenNDS (package left installed so reinstall is fast; remove with 'apk del opennds' if you want)
uci set opennds.@opennds[0].enabled='0' 2>/dev/null || true
uci commit opennds 2>/dev/null || true

# 7. Delete files
rm -rf /etc/hotspot /tmp/ndslog /tmp/hotspot-restarts /tmp/hotspot-sessions \
  /tmp/hotspot-watchdog.log /tmp/hx21-hotspot-go /tmp/go.zip \
  /usr/bin/hotspotd /etc/init.d/hotspotd /etc/hotspot

# 8. Reload
wifi reload 2>/dev/null || wifi up 2>/dev/null || true
/etc/init.d/network reload 2>/dev/null || true
/etc/init.d/firewall reload 2>/dev/null || true
/etc/init.d/dnsmasq restart 2>/dev/null || true

echo ""
echo "== UNINSTALL DONE =="
echo "Check: iwinfo | grep -i Shopno   (should print nothing)"
echo "Check: ps | grep hotspotd        (should print nothing)"
echo "Home Wi-Fi + Tailscale are untouched."
echo "To remove OpenNDS package too: apk del opennds"
