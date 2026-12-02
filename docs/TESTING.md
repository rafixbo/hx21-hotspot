# Testing checklist (phone is the real proof)

## Backend smoke test (on your PC / VPS)
```bash
cd backend && node server.js
curl localhost:3000/health
# → {"ok":true,...}
# Open http://localhost:3000/admin/ — log in with ADMIN_USER / ADMIN_PASS from .env
# Generate 1 voucher (plan 1h-5mbps) and copy the code.
```

## Router test
1. SSH to HX21, `ndsctl status` — should show gateway `br-hotspot`, FAS on.
2. `logread -e opennds` — no errors, `fas_secure_enabled=1`.
3. Join `Shopno-Hotspot` on your phone (forget it first if you joined before).
4. Portal should open automatically. If it doesn't, open `http://neverssl.com/`
   or `http://example.com/` in the browser — that forces the captive check.
5. Enter the voucher → you should be redirected and get internet.
   Wrong code → "Voucher not found" (Bangla + English).
   Expired code → "Voucher expired".
6. Speed test: should cap near the voucher's rate (5 / 10 Mbps).
7. Second phone with the same code → "already used on another device"
   (MAC binding, 1 device per voucher by default).
8. Admin → Live Users: your phone's MAC + IP + voucher should appear
   within 60 seconds (agent heartbeat).
9. Admin → Routers → Reboot: phone loses Wi-Fi for ~1 min, router comes back.
10. Turn the router off for 3+ min → Admin shows it offline + Telegram alert (if configured).

## If the portal doesn't open
- Check `uci show opennds` — fasremotefqdn / fasremoteip / faskey match backend.
- Check DNS: from the router, `nslookup <CLOUD_HOST>` must return the same IP
  as `fasremoteip`. If your backend is behind Cloudflare, use the real origin IP.
- Check the phone isn't on mobile data / VPN — turn mobile data off for the test.
- iOS / Android captive detection uses plain HTTP — HTTPS-only portals will
  not trigger the pop-up. The backend serves the portal over HTTP(S) as
  configured; OpenNDS redirects to `https://<host>/portal/?fas=...` for Level 1
  with fasport 443 — that is the documented flow.

## Offline mode test
- Copy `theme_voucher.sh` + a generated `vouchers.txt` to the router,
  set `login_option_enabled=3`, restart OpenNDS, join the SSID, use a code
  from the file. No cloud needed. Remember: `/tmp/ndslog/vouchers.txt`
  disappears on reboot — re-copy it.
