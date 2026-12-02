# Router-only — ALL in OpenWrt, NO other device

This is the version to use. No PC backend, no VPS, no Heroku, no Node.

## What runs where (all on the HX21)

| Function | Where on the router |
|---|---|
| Captive portal | OpenNDS ThemeSpec `theme_voucher.sh` (port 2050) |
| Voucher check / speed / expiry | OpenNDS itself, from `/tmp/ndslog/vouchers.txt` (RAM) |
| Admin dashboard | uhttpd + `cgi-bin/admin.cgi` (shell), LAN only `http://<LAN-IP>:8080/` |
| Voucher generate / disable | `lib.sh` `voucher_add()` — master in `/etc/hotspot/vouchers.txt` (flash) |
| Live users | `ndsctl status` / `ndsctl json` in Admin → Live |
| Payments / earnings | `/etc/hotspot/payments.txt` + `earnings.txt`, approve in Admin |
| Buy (bKash/Nagad) | Portal form → pending payment file → Admin approves → code linked to phone, user looks it up on the portal by phone number |
| Reboot / backup | Admin → Settings |
| Survives reboot | `/etc/init.d/hotspot` copies master roll to `/tmp/ndslog/` on boot |

## Install (one command)

```bash
# On your PC: copy this folder to the router
scp -r router-only/ root@192.168.1.1:/tmp/hotspot/
ssh root@192.168.1.1
cd /tmp/hotspot
sh install.sh
# No editing. It auto-detects LAN IP, picks a free hotspot subnet,
# creates the SSID, installs the theme + admin, starts uhttpd:8080.
```

Admin: `http://192.168.1.1:8080/` (or whatever your LAN IP is — install prints it)
Login: `admin` / `admin123` — **change it in Settings first.**

Then Admin → Generate vouchers → join `Shopno-Hotspot` on your phone → enter a code.

## Why not Node on the router?

Node needs ~50 MB RAM and ~20 MB flash. HX21 has 256 MB RAM / 128 MB NAND,
and Wi-Fi + OpenNDS already use a chunk of it. Node would choke the router.
Shell + uhttpd + OpenNDS are already on OpenWrt and use <5 MB RAM.

## Limits (honest)

- Vouchers / payments live only on this router. If the router dies / is reset,
  export `/etc/hotspot/` first (Admin → Settings → Backup).
- Flash wear: master voucher file is written only on generate/approve, never
  per login. Logins punch the RAM copy only. That is why the live roll is in /tmp.
- No multi-router cloud sync in this mode — each router is its own hotspot.
  If you later want multi-router, use the `backend/` Node version on a PC.
- Admin is LAN-only by design. Hotspot clients cannot reach it (firewall
  blocks hotspot → LAN). That is intentional, not a bug.
