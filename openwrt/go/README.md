# HX21 Hotspot — GO version

One static Go binary (`hotspotd`), no runtime, no Node / PHP / Python / uhttpd / jq.

## What it does
- **Portal:** OpenNDS FAS Level 1. OpenNDS redirects hotspot clients to
  `hotspot-IP:9090/fas/?fas=...`. Go shows the voucher page (Bangla+English,
  flat pink), validates the code, punches first-use, and redirects to
  `http://<gateway>:2050/opennds_auth/?tok=sha256(hid+faskey)&...`
  with session length + up/down rates from the voucher plan.
- **Admin:** Go on LAN-IP:<free port> — login `admin` / `admin123`,
  vouchers (generate / search / copy / disable / print), live users
  (`ndsctl`), payments (approve → auto voucher + earnings), settings
  (bKash/Nagad, new password, backup, reboot), system health.
- **Storage:** same files as the shell version (`/etc/hotspot/vouchers.txt`
  `CODE,DOWN,UP,DATA,DUR,FIRST_USED`). Switch shell ↔ Go without losing vouchers.
- **Plans:** 1h-5Mbps ৳10, 6h-5Mbps ৳20, 1d-10Mbps ৳30, 7d-10Mbps ৳100,
  30d-10Mbps ৳300. Codes `SL-XXXX-XXXX`, no 0/1/O/I.

## RAM / size (measured)
- arm64 binary: ~7 MB stripped, static (`CGO_ENABLED=0`, `GOOS=linux GOARCH=arm64`)
- Running: Go ~10 MB + OpenNDS ~3 MB = ~13 MB extra on 256 MB HX21.
- Build: `CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o hotspotd ./cmd/hotspotd`
  (from `go/` in this repo). Do NOT compile on the router.

## Deploy via phone (Termux)
1. Download `hx21-hotspot-go.zip` on your phone.
2. Termux: `pkg install openssh unzip -y`
3. `ssh root@192.168.1.1`
4. On the router:
   ```
   cd /tmp && wget <link>/hx21-hotspot-go.zip -O go.zip && unzip -o go.zip && cd hx21-hotspot-go && sh install.sh
   ```
   Or SCP the folder: `scp -r hx21-hotspot-go root@192.168.1.1:/tmp/hotspot-go/` then `ssh root@192.168.1.1 "cd /tmp/hotspot-go && sh install.sh"`
5. Admin URL is printed at the end, e.g. `http://192.168.1.1:8080/`

## Files in this folder
- `hotspotd` — arm64 static binary (the Go version)
- `install.sh` — AP auto-on, free subnet, free admin port, FAS config, procd, watchdog
- `watchdog.sh` — cron every 2 min, restarts hotspotd/opennds/dnsmasq only if dead, max 5/hr
- `README.md` — this file

## Source
`go/cmd/hotspotd/main.go` — stdlib only, no external dependencies.
`go/go.mod` — `module hotspotd, go 1.23`
