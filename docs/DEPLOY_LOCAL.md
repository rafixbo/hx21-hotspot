# Deploy — LOCAL ONLY (no Heroku, no cloud)

## The 192.168.1.1 question — be conscious

- **192.168.1.1 = the router itself** (br-lan gateway). It is NOT your PC,
  NOT the backend, and NOT the hotspot gateway.
- Backend = a *different* device on the same LAN, e.g. **192.168.1.100:3000**
  (your PC / laptop / Raspberry Pi running `node server.js`).
- Hotspot gateway = a *different subnet*, e.g. **192.168.10.1**
  (auto-picked by install.sh — if your LAN is already 192.168.10.x,
  it picks 192.168.20.1, then 30.1, 50.1, 100.1, …).
- install.sh **never** overwrites `network.lan`, never deletes your home
  Wi-Fi, never uses 192.168.1.1 as backend/hotspot. If it cannot detect
  something safely, it stops instead of guessing.

## Step 0 — Start the backend on your PC (same Wi-Fi / LAN as the router)

```bash
cd hx21-hotspot/backend
cp ../.env.example .env
# edit .env: only ADMIN_PASS + JWT_SECRET. Leave FASKEY EMPTY (auto-pair).
node server.js
# It prints your LAN IP, e.g.:
#   Admin: http://192.168.1.100:3000/admin/
# Keep this PC on while the hotspot is in use.
# If the PC sleeps / turns off, vouchers stop working — use offline mode below instead.
```

Check from the router later: `curl http://192.168.1.100:3000/health`
should say `{"ok":true,...}`.

## Step 1 — Router: one command, everything auto-detected

```bash
# On your PC:
scp -r openwrt/ root@192.168.1.1:/tmp/hotspot/
ssh root@192.168.1.1
cd /tmp/hotspot
sh install.sh
# No editing needed. It auto-detects:
#   LAN IP + subnet (from uci network.lan.ipaddr / br-lan)
#   Free hotspot subnet (skips LAN subnet + any subnet already in use)
#   Backend PC (tries $SSH_CLIENT first, then DHCP leases, then ARP — port 3000 /health)
#   Radio, existing SSID, FASKEY (generated + auto-paired via /api/setup/pair)
```

What it prints at the end tells you exactly what it chose:
```
Router LAN IP : 192.168.1.1  (this is the router — NOT the backend)
Hotspot       : Shopno-Hotspot -> gateway 192.168.10.1 (192.168.10.0/24)
Mode          : fas-local
Backend       : http://192.168.1.100:3000  (auto-found on LAN)
Admin         : http://192.168.1.100:3000/admin/
```

## Step 2 — Test

1. Admin (on your PC): `http://192.168.1.100:3000/admin/` → Generate 1 voucher
2. Phone: join `Shopno-Hotspot` → portal opens → enter code → internet works
3. Router check: `ndsctl status`, `logread -e opennds`, `cat /etc/hotspot/config`

## If auto-detect finds the wrong PC / no backend

- Wrong PC: on the router, run `BACKEND_IP=192.168.1.100 sh install.sh`
  (only the IP, nothing else to edit).
- No backend at all: install.sh finishes in **offline mode** — hotspot still
  works with vouchers stored on the router:
  ```bash
  python3 openwrt/voucher-generator.py --plan 1d-10mbps --qty 20 --out vouchers.txt
  # copy vouchers.txt to /tmp/ndslog/vouchers.txt on the router
  ```
  Re-run `sh install.sh` later after you start `node server.js` — it will
  find the backend and switch to FAS mode automatically.

## If your LAN is NOT 192.168.1.x

Nothing changes for you — install.sh reads your real LAN IP from the router.
Example: if your LAN is 192.168.0.1, backend might be 192.168.0.50:3000,
hotspot will still be 192.168.10.1 (free), and the firewall exception
allows hotspot clients to reach *only* that backend IP:3000.
