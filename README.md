# HX21 Hotspot — OpenWrt Hotspot (Go)

ShopnoLink-style hotspot for the Imou HX21 (OpenWrt 25.12 / 24.10), rebuilt from scratch with open parts. Everything runs on the router itself — no PC, no VPS, no Heroku.

**Client-ready:** one command installs everything — `sh client-install.sh`

## Features
- Captive portal (OpenNDS FAS) + voucher login, Bangla + English, flat pink UI
- Voucher plans, bKash/Nagad payment approve, earnings tracker
- Admin panel (LAN only): vouchers, live users, payments, settings, backup, reboot
- Auto-detect LAN IP / free hotspot subnet / free admin port (192.168.1.1 is never the hotspot gateway)
- Admin SSID create/rename/delete (home Wi-Fi protected), per-user IP + isolation (hotspot users can't reach LAN)
- Strict time + MAC: 1 voucher = 1 device, expiry checked on every login, MAC block/unbind
- Per-user traffic: WireGuard / SOCKS5 per MAC, Admin import + alive check, fallback to Direct
- Anti-crash watchdog (every 2 min), preflight safety checks (install stops if any fail)
- Go binary (stdlib only, ~5 MB, ~10 MB RAM) + OpenNDS

## Install (client)
```bash
scp -r hx21-hotspot-go root@192.168.1.1:/tmp/hotspot-go/
ssh root@192.168.1.1
cd /tmp/hotspot-go && sh client-install.sh
```
Or download the release zip: https://github.com/rafixbo/hx21-hotspot/releases

Default admin: `admin` / `admin123` — change it in Settings.
