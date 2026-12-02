# Deploy — backend first, router second

The backend does NOT run on the router. The router only runs OpenNDS.
Backend runs on a VPS / Heroku (needs a public domain + HTTPS).

## A. Backend on Heroku (easiest, free HTTPS domain)

```bash
cd hx21-hotspot/backend
heroku create your-hotspot-name
heroku config:set FASKEY="a-long-random-string-no-spaces" \
  JWT_SECRET="another-long-random-string" \
  ADMIN_USER="admin" ADMIN_PASS="your-password" \
  CLOUD_HOST="your-hotspot-name.herokuapp.com" \
  BUSINESS_NAME="Shopno Hotspot" BKASH_NUMBER="01XXXXXXXXX" NAGAD_NUMBER="01XXXXXXXXX"
git init; git add .; git commit -m "hotspot backend"; git push heroku main
heroku open
# Admin: https://your-hotspot-name.herokuapp.com/admin/
```

Note the Heroku domain — that is your CLOUD_HOST for the router.
Heroku gives HTTPS automatically, which FAS needs.

## B. Backend on a VPS (Ubuntu)

```bash
# on VPS
apt update && apt install -y nodejs
# copy backend/ to /opt/hotspot, then:
cp .env.example .env   # edit FASKEY, JWT_SECRET, ADMIN_PASS, CLOUD_HOST
node server.js
# Put it behind Caddy/Nginx + Let's Encrypt for HTTPS, or use a Cloudflare Tunnel.
# Keep it running: pm2 start server.js  OR  systemd service
```

## C. Router — HX21, OpenWrt already installed

On your PC (in the unzipped folder):

```bash
# 1. Edit these 3 lines at the top of openwrt/install.sh
#    CLOUD_HOST="your-hotspot-name.herokuapp.com"   <- from step A/B
#    FASKEY="..."   <- MUST be exactly the same as backend .env
#    ROUTER_ID="hx21-home"

# 2. Copy to router (wired, router is 192.168.1.1)
scp -r openwrt/ root@192.168.1.1:/tmp/hotspot/

# 3. SSH in and run it
ssh root@192.168.1.1
cd /tmp/hotspot
sh install.sh
```

What install.sh does: opkg install opennds curl jq, creates hotspot
network br-hotspot 192.168.10.1/24 + DHCP + firewall (hotspot clients
cannot reach your LAN 192.168.1.0/24), creates open SSID
"Shopno-Hotspot", writes OpenNDS FAS Level 1 config pointing at your
cloud host, installs agent.sh + cron every minute, restarts network/firewall/opennds.
Your home Wi-Fi is untouched.

## D. Test

1. Admin: https://YOUR-HOST/admin/ -> login -> Vouchers -> Generate 1x 1h-5mbps
2. Phone: join "Shopno-Hotspot" (forget it first if joined before)
3. Portal opens -> enter voucher code -> internet works, capped at 5 Mbps
4. Check router: `ndsctl status` and `logread -e opennds`
5. Admin -> Live Users: your phone should appear within 60s

## E. No backend? Offline mode only

If you don't want a cloud backend at all:
```bash
# on router
cp theme_voucher.sh /usr/lib/opennds/; chmod 744 /usr/lib/opennds/theme_voucher.sh
python3 voucher-generator.py --plan 1d-10mbps --qty 20 --out /tmp/ndslog/vouchers.txt
# copy vouchers.txt to /tmp/ndslog/ on the router
uci set opennds.@opennds[0].login_option_enabled='3'
uci set opennds.@opennds[0].themespec_path='/usr/lib/opennds/theme_voucher.sh'
uci commit opennds; service opennds restart
```
No admin dashboard, no Telegram, no multi-router — vouchers live only on the router,
and /tmp is wiped on reboot, so re-copy vouchers.txt after a reboot.
