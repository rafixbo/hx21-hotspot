#!/bin/sh
# Router-only captive portal — OpenNDS ThemeSpec, runs ENTIRELY on the HX21.
# No PC, no VPS, no Node, no other device.
# OpenNDS calls generate_splash_sequence() and provides these variables:
#   $gatewayname $authaction $tok $redir $clientmac $clientip $logdir
#   $voucher $trxid $phone $plan $mode  (from the portal form, GET params)
# Voucher file: $logdir/vouchers.txt  (/tmp/ndslog, RAM — see lib.sh, master in /etc/hotspot)
# Buy flow (all on router): user pays bKash/Nagad, submits TrxID + phone here.
#   Theme writes a pending payment to /etc/hotspot/payments.txt.
#   Admin approves in Admin (LAN: http://192.168.1.1:8080/) -> voucher is
#   generated + linked to the phone. User re-enters the phone here to see the code.
title="hx21-hotspot"
voucher_roll="$logdir""vouchers.txt"
# Source lib.sh safely — `.` on a missing file is fatal in dash/ash, so test first.
if [ -f /usr/lib/opennds/hotspot-lib.sh ]; then . /usr/lib/opennds/hotspot-lib.sh;
elif [ -f /etc/hotspot/lib.sh ]; then . /etc/hotspot/lib.sh; fi
PAYMENTS="/etc/hotspot/payments.txt"
PHONE_MAP="/etc/hotspot/phone-vouchers.txt"
BKASH=$(cat /etc/hotspot/bkash.txt 2>/dev/null || echo "01XXXXXXXXX")
NAGAD=$(cat /etc/hotspot/nagad.txt 2>/dev/null || echo "01XXXXXXXXX")

header() {
  echo "Content-type: text/html"
  echo ""
  echo "<!DOCTYPE html><html lang='bn'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>$gatewayname — WiFi</title><style>body{font-family:system-ui,sans-serif;background:#fff1f3;margin:0;color:#222}.card{max-width:440px;margin:20px auto;background:#fff;border-radius:20px;padding:24px;box-shadow:0 8px 30px rgba(217,52,94,.15)}h1{color:#D9345E;margin:0 0 4px}input,select{width:100%;padding:13px;margin:6px 0;border:2px solid #eee;border-radius:12px;font-size:16px;box-sizing:border-box}input.v{letter-spacing:2px;text-transform:uppercase;font-size:19px;text-align:center}button{width:100%;padding:14px;margin-top:10px;background:#D9345E;color:#fff;border:0;border-radius:12px;font-size:17px;font-weight:700}.err{color:#a00;background:#fde8e8;padding:12px;border-radius:10px}.ok{color:#0a6b0a;background:#e6f7e6;padding:12px;border-radius:10px}.pay{background:#fff8e1;padding:12px;border-radius:12px;font-size:15px}small{color:#888}</style></head><body><div class='card'><h1>📶 $gatewayname</h1><p>ভাউচার দিয়ে ইন্টারনেট চালু করুন</p>"
}
footer() { echo "<hr><small>© $gatewayname — Voucher WiFi, all on your router</small></div></body></html>"; exit 0; }
voucher_form() {
  echo "<form method='get' action='$authaction'><input type='hidden' name='tok' value='$tok'>"
  echo "<input class='v' name='voucher' placeholder='SL-XXXX-XXXX' maxlength='13' required>"
  echo "<button type='submit'>Connect / কানেক্ট করুন</button></form>"
  echo "<hr><h3>💳 Buy / কিনুন — bKash / Nagad</h3>"
  echo "<div class='pay'>bKash: <b>$BKASH</b><br>Nagad: <b>$NAGAD</b><br>1h ৳10 · 1 day ৳30 · 7 days ৳100 · 30 days ৳300<br>Send Money করুন, তারপর নিচে TrxID দিন।</div>"
  echo "<form method='get' action='$authaction'><input type='hidden' name='tok' value='$tok'>"
  echo "<input type='hidden' name='mode' value='buy'>"
  echo "<select name='plan'><option value='1h-5mbps'>1 Hour — 5 Mbps — ৳10</option><option value='1d-10mbps'>1 Day — 10 Mbps — ৳30</option><option value='7d-10mbps'>7 Days — 10 Mbps — ৳100</option><option value='30d-10mbps'>30 Days — 10 Mbps — ৳300</option></select>"
  echo "<input name='trxid' placeholder='TrxID — যেমন 9HX7K2L...' required>"
  echo "<input name='phone' placeholder='Your mobile number' required>"
  echo "<button type='submit'>Submit payment / জমা দিন</button></form>"
  echo "<hr><h3>🔎 My voucher code</h3><p><small>Approved হলে আপনার ফোন নম্বর দিয়ে কোড দেখুন:</small></p>"
  echo "<form method='get' action='$authaction'><input type='hidden' name='tok' value='$tok'>"
  echo "<input type='hidden' name='mode' value='lookup'>"
  echo "<input name='phone' placeholder='Your mobile number' required>"
  echo "<button type='submit'>Show my code</button></form>"
}
check_voucher() {
  voucher=$(printf '%s' "$voucher" | tr 'a-z' 'A-Z')
  case "$voucher" in *[!A-Z0-9-]*|"") echo "<p class='err'>Invalid voucher format.</p>"; voucher_form; footer;; esac
  [ -f "$voucher_roll" ] || { echo "<p class='err'>No vouchers loaded on this router.</p>"; voucher_form; footer; }
  output=$(awk -F, -v v="$voucher" '$1 == v { print; exit }' "$voucher_roll")
  [ -z "$output" ] && { echo "<p class='err'>❌ ভাউচার পাওয়া যায়নি — Voucher not found.</p>"; voucher_form; footer; }
  download_rate=$(printf '%s' "$output" | cut -d, -f2)
  upload_rate=$(printf '%s' "$output" | cut -d, -f3)
  data_mb=$(printf '%s' "$output" | cut -d, -f4)
  time_limit=$(printf '%s' "$output" | cut -d, -f5)
  first=$(printf '%s' "$output" | cut -d, -f6)
  now=$(date +%s)
  if [ "$first" = "0" ] || [ -z "$first" ]; then
    first=$now
    tmpf="$voucher_roll.tmp"
    awk -F, -v v="$voucher" -v f="$first" 'BEGIN{OFS=","} $1==v{$6=f} {print}' "$voucher_roll" > "$tmpf" && mv "$tmpf" "$voucher_roll"
  else
    elapsed=$((now - first))
    [ "$elapsed" -ge "$time_limit" ] && { echo "<p class='err'>⏰ ভাউচারের মেয়াদ শেষ — Voucher expired.</p>"; voucher_form; footer; }
    time_limit=$((time_limit - elapsed))
  fi
  download_quota=0; upload_quota=0
  [ "$data_mb" != "0" ] && [ -n "$data_mb" ] && { download_quota=$((data_mb * 1024)); upload_quota=$((data_mb * 1024)); }
  sessionlength=$time_limit
  echo "<p class='ok'>✅ Voucher OK — connecting…</p>"
}
do_buy() {
  # $trxid $phone $plan come from the form. Validate, store pending payment.
  trxid=$(printf '%s' "$trxid" | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')
  phone=$(printf '%s' "$phone" | tr -cd '0-9+')
  [ ${#trxid} -lt 6 ] && { echo "<p class='err'>TrxID দিন — Enter a valid TrxID.</p>"; voucher_form; footer; }
  [ ${#phone} -lt 10 ] && { echo "<p class='err'>সঠিক মোবাইল নম্বর দিন.</p>"; voucher_form; footer; }
  grep -q "^$trxid," "$PAYMENTS" 2>/dev/null && { echo "<p class='err'>এই TrxID আগেই জমা হয়েছে — already submitted.</p>"; voucher_form; footer; }
  printf '%s,%s,%s,%s,pending,%s\n' "$trxid" "${plan:-1d-10mbps}" "$phone" "$clientmac" "$(date '+%Y-%m-%d %H:%M')" >> "$PAYMENTS"
  echo "<p class='ok'>✅ জমা হয়েছে! ভেরিফাই হলে ভাউচার পাবেন — Submitted, pending verification. আপনার ফোন নম্বর দিয়ে পরে কোড দেখতে পারবেন।</p>"
  voucher_form; footer
}
do_lookup() {
  phone=$(printf '%s' "$phone" | tr -cd '0-9+')
  code=$(grep "^$phone," "$PHONE_MAP" 2>/dev/null | tail -1 | cut -d, -f2)
  if [ -n "$code" ]; then echo "<p class='ok'>🎟️ Your voucher code: <b>$code</b><br>উপরে ভাউচার বক্সে কোডটি দিয়ে Connect করুন।</p>"
  else echo "<p class='err'>এখনো approve হয়নি / নম্বর মেলেনি — Not approved yet, or wrong number.</p>"; fi
  voucher_form; footer
}
generate_splash_sequence() {
  header
  case "$mode" in
    buy) do_buy;;
    lookup) do_lookup;;
    *) if [ -n "$voucher" ]; then check_voucher; echo "<meta http-equiv='refresh' content='1;url=$authaction?tok=$tok&redir=$redir'>"; footer; else voucher_form; footer; fi;;
  esac
}
generate_splash_sequence
