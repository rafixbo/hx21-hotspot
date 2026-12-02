#!/bin/sh
# Remove the hotspot, leave home Wi-Fi + LAN untouched.
#   sh uninstall.sh
set -e
/etc/init.d/opennds stop 2>/dev/null || true
# Remove hotspot SSID
for s in $(uci show wireless | grep "ssid='Shopno-Hotspot'" | cut -d. -f2); do uci delete "wireless.$s"; done
uci commit wireless
# Remove hotspot network/dhcp/firewall zone (keep the block rules? remove them too)
uci delete network.hotspot 2>/dev/null || true
uci delete network.br_hotspot 2>/dev/null || true
uci delete dhcp.hotspot 2>/dev/null || true
uci delete firewall.hotspot 2>/dev/null || true
uci delete firewall.hotspot_wan 2>/dev/null || true
uci commit network; uci commit dhcp; uci commit firewall; uci commit wireless
sed -i '/hotspot-agent/d' /etc/crontabs/root 2>/dev/null || true
rm -f /usr/bin/hotspot-agent.sh /etc/hotspot/config
/etc/init.d/network restart; /etc/init.d/firewall restart; /etc/init.d/dnsmasq restart
opkg remove opennds 2>/dev/null || true
echo "Hotspot removed. Home Wi-Fi is unchanged."
