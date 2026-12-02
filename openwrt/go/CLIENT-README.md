# HX21 Hotspot — Client Ready (Go version)

**Client ke dite hole shudhu ei zip ta dao. Ar kichu korte hobe na.**

## Client er jonno — shudhu 3 step, kono LuCI / CLI knowledge lagbe na

### Step 1 — Phone e Termux khulo
F-Droid theke Termux install koro, khulo, ei command dao:
```
pkg install openssh unzip -y
```

### Step 2 — Router e SSH koro
Phone home Wi-Fi te thakte hobe.
```
ssh root@192.168.1.1
```
Router er password dao.

### Step 3 — Ekta command paste koro
```
cd /tmp && wget <link>/hx21-hotspot-go.zip -O go.zip && unzip -o go.zip && cd hx21-hotspot-go && sh client-install.sh
```
**Baas. Ar kichu na.**

`client-install.sh` nije-i korbe:
- ✅ Safety check (18 ta) — fail hoile thambe, kichu change hobe na
- ✅ Shob package auto-install — opennds, WireGuard, redsocks, jq (apk/opkg auto)
- ✅ Hotspot install — AP auto-on, subnet auto, admin port auto
- ✅ 10 ta starter voucher auto-generate (1 Day — 10 Mbps)
- ✅ Sheshe Bangla+English summary — Admin URL, SSID, password

### Tarpor — shob Admin panel thekei
- Admin: `http://192.168.1.1:8080/` (port ta summary te thakbe)
- Login: `admin` / `admin123` — **Settings e giye password bodlao**
- Wi-Fi SSID create, voucher generate, MAC block, Traffic (WireGuard/SOCKS5), payment approve — shob Admin e
- **Kono CLI / LuCI ar lagbe na.**

### Jodi router e internet na thake?
Tahole zip ta phone e download kore Termux diye pathao:
```
cd ~/storage/downloads
unzip hx21-hotspot-go.zip
scp -r hx21-hotspot-go root@192.168.1.1:/tmp/hotspot-go/
ssh root@192.168.1.1 "cd /tmp/hotspot-go && sh client-install.sh"
```

### Note for Rafi (distributor)
- Ei zip er download link expire hoy (24h). Client ke dite hole **permanent link** lagbe — GitHub Release e upload koro, tarpor `client-install.sh` er `<link>` ta oi Release URL diye bodlao.
- Client er router OpenWrt 25.12 (apk) ba 24.10 (opkg) — duita-i cholbe, script nije-i chine ney.
