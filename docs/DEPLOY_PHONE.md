# Deploy via PHONE only (no PC)

You only need: your Android phone + the HX21 router (on OpenWrt) + Wi-Fi.

## Method A — Easiest: router downloads it itself (1 command, from your phone)

1. On your phone, connect to your **home Wi-Fi** (not the hotspot yet).
2. Open **Termux** (free, Play Store / F-Droid). If you don't have it, install it first.
   Or use **JuiceSSH** / **ConnectBot** — any SSH app works, Termux is easiest
   because it also has `scp` / `curl`.
3. In Termux, SSH into the router:
   ```
   pkg install openssh -y
   ssh root@192.168.1.1
   # enter your router root password
   ```
   If `192.168.1.1` is not your router IP, use your real LAN IP
   (check in your phone Wi-Fi settings → gateway).
4. On the router, run ONE command (replace the URL with the link Arlo gave you):
   ```
   cd /tmp && wget https://<your-link>/hx21-hotspot.zip -O hotspot.zip && unzip -o hotspot.zip && cd hx21-hotspot/openwrt/router-only && sh install.sh
   ```
   The router downloads the zip itself with its own internet — your phone
   is only the keyboard. No SCP, no PC.
5. Wait for `== DONE ==`. It prints the Admin URL with the auto-detected port,
   e.g. `http://192.168.1.1:8080/`
6. On your phone browser (still on home Wi-Fi), open that Admin URL →
   login `admin` / `admin123` → Generate 10 vouchers.
7. On your phone, join Wi-Fi `Shopno-Hotspot` → portal opens → enter a code.

## Method B — Phone downloads zip, then sends it to the router (Termux)

If the router cannot download directly (no internet yet):

1. On your phone, download `hx21-hotspot.zip` from the link Arlo gave you.
2. In Termux:
   ```
   pkg install openssh unzip -y
   cd ~/storage/downloads   # or wherever the zip is — use `termux-setup-storage` first
   unzip hx21-hotspot.zip
   scp -r hx21-hotspot/openwrt/router-only root@192.168.1.1:/tmp/hotspot/
   ssh root@192.168.1.1
   cd /tmp/hotspot && sh install.sh
   ```

## Method C — JuiceSSH (no Termux)

1. JuiceSSH → New connection → `root@192.168.1.1`, port 22.
2. Use its SFTP / file transfer to upload the `router-only/` folder to `/tmp/hotspot/`.
3. In the SSH terminal: `cd /tmp/hotspot && sh install.sh`

## After install, everything is on your phone

- Admin: phone browser → `http://192.168.1.1:8080/` (port is printed by install)
- Live / vouchers / payments: all in Admin, mobile layout.
- If the AP does not appear: on the router (Termux SSH) run
  `iwinfo | grep Shopno-Hotspot` and `logread -e opennds`
- If Admin port is busy, install auto-picks another free port — read the
  `Admin : http://...` line at the end, don't guess 8080.

## Lowest RAM — what runs, and how much

Router-only version, no Node / PHP / Python:

| Process | RAM (approx) |
|---|---|
| OpenNDS (portal + auth) | ~2–3 MB |
| uhttpd admin (port 8080+, only when you open Admin) | ~1–2 MB |
| dnsmasq + firewall + Wi-Fi (already running) | ~5–8 MB |
| Hotspot scripts / watchdog (cron, runs 10s every 2 min) | <1 MB |
| **Total extra for the hotspot** | **~4–6 MB** |

HX21 has 256 MB, so you still have ~200 MB free. Tips that are already in
install.sh (`LOW_RAM=1`, the default):
- No `luci-app-opennds` installed (saves ~2 MB).
- Admin uhttpd capped: `max_requests=3`, `max_connections=10`.
- Voucher logins write to RAM (`/tmp`), not flash.
- Watchdog restarts OpenNDS if free RAM drops under 15 MB.

Do NOT install Node / Python on the router to “make it easier” — Node alone
is ~50 MB RAM and would be the biggest RAM user on the whole router.
