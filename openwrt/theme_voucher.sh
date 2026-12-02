#!/bin/sh
# Offline voucher theme for OpenNDS — runs entirely on the HX21, no cloud.
# Adapted from the OpenNDS community theme_voucher (GPL-2.0-or-later).
# Install:
#   cp theme_voucher.sh /usr/lib/opennds/
#   chmod 744 /usr/lib/opennds/theme_voucher.sh
#   python3 voucher-generator.py --plan 1d-10mbps --qty 20 --out /tmp/ndslog/vouchers.txt
#   uci set opennds.@opennds[0].login_option_enabled='3'
#   uci set opennds.@opennds[0].themespec_path='/usr/lib/opennds/theme_voucher.sh'
#   uci commit opennds; service opennds restart
# Voucher file format (CSV, one per line, in $logdir = /tmp/ndslog/):
#   CODE,DOWN_KBPS,UP_KBPS,DATA_MB,DURATION_SEC,FIRST_USED_EPOCH
#   e.g. SL-4821-9375,10240,5120,0,86400,0
# WARNING (same as upstream): the roll is written on every login. Keep it in
# /tmp (tmpfs/RAM) — never on flash — or it will wear the NAND out.
# After a reboot the roll is gone: re-copy it from your PC, or use cloud FAS mode.
title="hx21-voucher"
voucher_roll="$logdir""vouchers.txt"

header() {
  echo "<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>$gatewayname — WiFi Voucher</title><style>body{font-family:system-ui,sans-serif;background:#fff1f3;margin:0;padding:24px;color:#222} .card{max-width:420px;margin:40px auto;background:#fff;border-radius:16px;padding:24px;box-shadow:0 4px 24px rgba(0,0,0,.1)} h1{color:#D9345E;font-size:22px} input{width:100%;padding:12px;font-size:18px;letter-spacing:2px;text-transform:uppercase;border:2px solid #ddd;border-radius:10px;box-sizing:border-box} button{width:100%;padding:12px;margin-top:12px;background:#D9345E;color:#fff;border:0;border-radius:10px;font-size:17px} .err{color:#c00}</style></head><body><div class='card'><h1>📶 $gatewayname</h1>"
}
footer() {
  year=$(date +'%Y')
  echo "<hr><small>© $gatewayname $year — Voucher WiFi</small></div></body></html>"
  exit 0
}
voucher_form() {
  echo "<p>ভাউচার কোড দিন — Enter your voucher code:</p>"
  echo "<form method='get' action='$authaction'><input type='hidden' name='tok' value='$tok'>"
  echo "<input name='voucher' placeholder='SL-XXXX-XXXX' maxlength='13' required>"
  echo "<button type='submit'>Connect / কানেক্ট করুন</button></form>"
}
check_voucher() {
  voucher=$(printf '%s' "$voucher" | tr 'a-z' 'A-Z')
  case "$voucher" in *[!A-Z0-9-]*|"") echo "<p class='err'>Invalid voucher format.</p>"; voucher_form; footer;; esac
  [ -f "$voucher_roll" ] || { echo "<p class='err'>No vouchers loaded on this router.</p>"; voucher_form; footer; }
  output=$(awk -F, -v v="$voucher" '$1 == v { print; exit }' "$voucher_roll")
  [ -z "$output" ] && { echo "<p class='err'>❌ ভাউচার পাওয়া যায়নি — Voucher not found.</p>"; voucher_form; footer; }
  # fields: 1 code, 2 down, 3 up, 4 dataMB, 5 duration, 6 first_used
  download_rate=$(printf '%s' "$output" | cut -d, -f2)
  upload_rate=$(printf '%s' "$output" | cut -d, -f3)
  data_mb=$(printf '%s' "$output" | cut -d, -f4)
  time_limit=$(printf '%s' "$output" | cut -d, -f5)
  first=$(printf '%s' "$output" | cut -d, -f6)
  now=$(date +%s)
  if [ "$first" = "0" ] || [ -z "$first" ]; then
    first=$now
    # punch the voucher: rewrite the line with first-use time (in /tmp only)
    tmpf="$voucher_roll.tmp"
    awk -F, -v v="$voucher" -v f="$first" 'BEGIN{OFS=","} $1==v{$6=f} {print}' "$voucher_roll" > "$tmpf" && mv "$tmpf" "$voucher_roll"
  else
    elapsed=$((now - first))
    [ "$elapsed" -ge "$time_limit" ] && { echo "<p class='err'>⏰ ভাউচারের মেয়াদ শেষ — Voucher expired.</p>"; voucher_form; footer; }
    time_limit=$((time_limit - elapsed))
  fi
  # Quotas in kB for OpenNDS (0 = unlimited)
  download_quota=0; upload_quota=0
  [ "$data_mb" != "0" ] && [ -n "$data_mb" ] && { download_quota=$((data_mb * 1024)); upload_quota=$((data_mb * 1024)); }
  sessionlength=$time_limit
  echo "<p>✅ Voucher OK — connecting…</p>"
}
generate_splash_sequence() {
  if [ -n "$voucher" ]; then
    header; check_voucher
    # On success OpenNDS reads these variables and auths the client:
    # $tok, $sessionlength, $upload_rate, $download_rate, $upload_quota, $download_quota
    echo "<meta http-equiv='refresh' content='1;url=$authaction?tok=$tok&redir=$redir'>"
    footer
  else
    header; voucher_form; footer
  fi
}
# OpenNDS calls generate_splash_sequence; keep the dispatch explicit:
generate_splash_sequence
