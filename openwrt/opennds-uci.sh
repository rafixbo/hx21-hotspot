#!/bin/sh
# Re-apply only the OpenNDS FAS config (use after changing CLOUD_HOST / FASKEY).
# Usage: CLOUD_HOST=... FASKEY=... ROUTER_ID=... sh opennds-uci.sh
CLOUD_HOST="${CLOUD_HOST:-hotspot.yourdomain.com}"
FASKEY="${FASKEY:-CHANGE_ME}"
ROUTER_ID="${ROUTER_ID:-hx21-home}"
HOTSPOT_IP="${HOTSPOT_IP:-192.168.10.1}"
[ "$FASKEY" = "CHANGE_ME" ] && { echo "Set FASKEY first."; exit 1; }
CLOUD_IP=$(nslookup "$CLOUD_HOST" 2>/dev/null | awk '/^Address/{print $2}' | tail -1)
uci set opennds.@opennds[0].gatewayinterface='br-hotspot'
uci set opennds.@opennds[0].gatewayname="$ROUTER_ID"
uci set opennds.@opennds[0].gatewayaddress="$HOTSPOT_IP"
uci set opennds.@opennds[0].fasport='443'
uci set opennds.@opennds[0].fasremotefqdn="$CLOUD_HOST"
uci set opennds.@opennds[0].fasremoteip="$CLOUD_IP"
uci set opennds.@opennds[0].faspath='/portal/'
uci set opennds.@opennds[0].fas_secure_enabled='1'
uci set opennds.@opennds[0].faskey="$FASKEY"
uci commit opennds
/etc/init.d/opennds restart
echo "OpenNDS FAS now points at $CLOUD_HOST ($CLOUD_IP), router $ROUTER_ID"
ndsctl status 2>/dev/null || true
