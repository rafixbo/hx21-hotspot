#!/bin/sh
# Router-only Admin — NICE panel, shell CGI on uhttpd, LAN only.
# Flat pink #D9345E, no gradients, mobile-first, no external JS/CSS (offline).
# Features: dashboard cards, voucher search + copy, live auto-refresh (30s),
# payments approve, settings, system health, reboot/backup.
# Login: admin / /etc/hotspot/admin.pass (default admin123 — change it!).
# Session: random token in /tmp, cookie, 12h expiry.
if [ -f /usr/lib/opennds/hotspot-lib.sh ]; then . /usr/lib/opennds/hotspot-lib.sh;
elif [ -f /etc/hotspot/lib.sh ]; then . /etc/hotspot/lib.sh;
elif [ -f ./lib.sh ]; then . ./lib.sh; fi
HS="/etc/hotspot"
PASSFILE="$HS/admin.pass"
SESSDIR="/tmp/hotspot-sessions"
mkdir -p "$SESSDIR" 2>/dev/null
[ -f "$PASSFILE" ] || { printf 'admin123' > "$PASSFILE"; chmod 600 "$PASSFILE"; }
urldecode() { printf '%s' "$1" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf '%b' 2>/dev/null || printf '%s' "$1"; }
hesc() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
parse_params() {
  _q="$QUERY_STRING"
  if [ "$REQUEST_METHOD" = "POST" ] && [ -n "$CONTENT_LENGTH" ]; then
    _body=$(head -c "$CONTENT_LENGTH" 2>/dev/null)
    _q="$_q&$_body"
  fi
  _oldIFS="$IFS"; IFS='&'
  for _pair in $_q; do
    IFS='='; set -- $_pair; _k="$1"; _v="${2:-}"
    IFS="$_oldIFS"
    case "$_k" in ''|*[!a-zA-Z0-9_]*) continue;; esac
    eval "p_$_k=\"\$(urldecode \"\$_v\")\""
  done
  IFS="$_oldIFS"
}
parse_params
TOKEN=""
_cookie=$(printf '%s' "$HTTP_COOKIE" | tr ';' '\n' | grep 'session=' | cut -d= -f2 | tr -d ' ')
if [ -n "$_cookie" ] && [ -f "$SESSDIR/$_cookie" ]; then
  _age=$(( $(date +%s) - $(stat -c %Y "$SESSDIR/$_cookie" 2>/dev/null || echo 0) ))
  [ "$_age" -lt 43200 ] && TOKEN="$_cookie"
fi
html_head() {
  printf 'Content-type: text/html\r\n\r\n'
  cat <<'HTML'
<!DOCTYPE html><html lang="bn"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Hotspot Admin — HX21</title><style>
*{box-sizing:border-box}body{font-family:system-ui,-apple-system,sans-serif;margin:0;background:#fdf2f4;color:#222}
header{background:#D9345E;color:#fff;padding:16px 20px;position:sticky;top:0;z-index:10}
header b{font-size:19px}.nav{margin-top:8px;display:flex;gap:8px;flex-wrap:wrap}
.nav a{color:#fff;text-decoration:none;background:rgba(255,255,255,.18);padding:7px 13px;border-radius:20px;font-size:14px}
.nav a.on{background:#fff;color:#D9345E;font-weight:700}
main{max-width:980px;margin:0 auto;padding:16px}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px;margin:12px 0}
.card{background:#fff;border-radius:16px;padding:16px;box-shadow:0 2px 12px rgba(217,52,94,.10);border-top:4px solid #D9345E}
.card small{color:#888}.card b{font-size:28px;display:block;color:#D9345E}
.box{background:#fff;border-radius:16px;padding:16px;box-shadow:0 2px 12px rgba(0,0,0,.05);margin:12px 0}
table{width:100%;border-collapse:collapse}td,th{padding:10px;border-bottom:1px solid #f0e0e3;text-align:left;font-size:14px;word-break:break-all}
th{color:#D9345E}tr:hover td{background:#fff5f6}
input,select{padding:11px;border:2px solid #f0d0d6;border-radius:12px;font-size:15px;background:#fff}
button,.btn{padding:11px 16px;background:#D9345E;color:#fff;border:0;border-radius:12px;cursor:pointer;font-size:15px;font-weight:700;text-decoration:none;display:inline-block}
button.ghost,.btn.ghost{background:#fff;color:#D9345E;border:2px solid #D9345E}
.badge{padding:4px 10px;border-radius:20px;font-size:12px;font-weight:700;background:#eee}
.badge.used{background:#ffe8e8;color:#a00}.badge.unused{background:#e3ecff;color:#144}.badge.pending{background:#fff3cd;color:#664}
.badge.ok{background:#d4f5d4;color:#0a6b0a}
.search{width:100%;margin:10px 0}
.health{font-size:14px;line-height:1.7;color:#444}
@media(max-width:600px){.cards{grid-template-columns:1fr 1fr}header b{font-size:17px}}
@media print{header,.nav,.no-print{display:none!important}body{background:#fff}}
</style></head><body>
<header><b>📶 Hotspot Admin — HX21 · Router-only</b><div class="nav">
HTML
}
html_nav_end() { cat <<'HTML'
</div></header><main>
HTML
}
html_foot() {
  cat <<'HTML'
</main><script>
function copyCode(t){if(navigator.clipboard){navigator.clipboard.writeText(t);t='Copied: '+t;}else{var i=document.createElement('input');i.value=t;document.body.appendChild(i);i.select();document.execCommand('copy');i.remove();}var e=event.target;var o=e.textContent;e.textContent='✓ Copied';setTimeout(function(){e.textContent=o;},1200);}
function filterV(){var q=document.getElementById('vsearch').value.toUpperCase();var rows=document.querySelectorAll('#vtable tr[data-code]');rows.forEach(function(r){r.style.display=r.getAttribute('data-code').indexOf(q)>-1?'':'none';});}
</script></body></html>
HTML
}
if [ -z "$TOKEN" ]; then
  if [ "$p_a" = "login" ] && [ "$REQUEST_METHOD" = "POST" ]; then
    _saved=$(cat "$PASSFILE")
    if [ "$p_user" = "admin" ] && [ "$p_pass" = "$_saved" ]; then
      _tok=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
      printf 'admin' > "$SESSDIR/$_tok"
      printf 'Content-type: text/html\r\nSet-Cookie: session=%s; Path=/; HttpOnly\r\n\r\n' "$_tok"
      printf '<meta http-equiv="refresh" content="0;url=?a=vouchers">Logged in…'
      exit 0
    fi
    printf 'Content-type: text/html\r\n\r\n<p style="color:#c00">Wrong login.</p><a href="?">Try again</a>'
    exit 0
  fi
  printf 'Content-type: text/html\r\n\r\n'
  cat <<'HTML'
<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Admin Login</title><style>body{font-family:system-ui,sans-serif;background:#fff1f3;margin:0}form{max-width:360px;margin:80px auto;background:#fff;padding:28px;border-radius:20px;box-shadow:0 8px 30px rgba(217,52,94,.15)}h2{color:#D9345E}input{width:100%;padding:13px;margin:8px 0;border:2px solid #eee;border-radius:12px;box-sizing:border-box}button{width:100%;padding:13px;background:#D9345E;color:#fff;border:0;border-radius:12px;font-size:17px;font-weight:700}</style></head><body><form method="post" action="?a=login"><h2>📶 Hotspot Admin</h2><p><small>Default password is <b>admin123</b> — change it in Settings after first login.</small></p><input name="user" placeholder="Username" value="admin"><input name="pass" type="password" placeholder="Password"><button>Login</button></form></body></html>
HTML
  exit 0
fi
ACTION="${p_a:-vouchers}"
case "$ACTION" in
  logout) rm -f "$SESSDIR/$TOKEN"; printf 'Content-type: text/html\r\nSet-Cookie: session=; Path=/; Max-Age=0\r\n\r\nLogged out. <a href="?">Login</a>'; exit 0;;
  generate)
    _qty="${p_qty:-10}"; _plan="${p_plan:-1d-10mbps}"
    case "$_qty" in *[!0-9]*) _qty=10;; esac; [ "$_qty" -gt 200 ] && _qty=200; [ "$_qty" -lt 1 ] && _qty=1
    html_head; printf '<a href="?a=vouchers">Vouchers</a> <a href="?a=live">Live</a> <a href="?a=payments">Payments</a> <a href="?a=settings">Settings</a> <a href="?a=logout">Logout</a>'; html_nav_end
    printf '<div class="box"><h2>Generated %s vouchers (%s)</h2><table>' "$_qty" "$_plan"
    _i=0; while [ "$_i" -lt "$_qty" ]; do _code=$(voucher_add "$_plan"); printf '<tr><td><b>%s</b></td><td><button onclick="copyCode(%s%s%s)">Copy</button></td></tr>' "$_code" "'" "$_code" "'"; _i=$((_i+1)); done
    printf '</table><p><a class="btn ghost" href="?a=vouchers">← Back</a> <button onclick="window.print()">🖨️ Print</button></p></div>'; html_foot; exit 0;;
  disable)
    _code=$(printf '%s' "$p_code" | tr -cd 'A-Z0-9-')
    grep -v "^$_code," "$MASTER" > "$MASTER.tmp" && mv "$MASTER.tmp" "$MASTER"
    grep -v "^$_code," "$LIVE" > "$LIVE.tmp" && mv "$LIVE.tmp" "$LIVE"
    printf 'Content-type: text/html\r\n\r\nDisabled %s. <a href="?a=vouchers">Back</a>' "$_code"; exit 0;;
  approve)
    _trx=$(printf '%s' "$p_trx" | tr -cd 'A-Z0-9')
    _line=$(grep "^$_trx," "$PAYMENTS" 2>/dev/null | head -1)
    if [ -n "$_line" ]; then
      _plan=$(printf '%s' "$_line" | cut -d, -f2); _phone=$(printf '%s' "$_line" | cut -d, -f3)
      _code=$(voucher_add "$_plan" "$_phone")
      _price=$(plan_get "$_plan" | cut -d'|' -f2)
      printf '%s,%s,bkash/nagad,%s,approved\n' "$(date '+%Y-%m-%d %H:%M')" "$_price" "$_trx" >> "$EARNINGS"
      grep -v "^$_trx," "$PAYMENTS" > "$PAYMENTS.tmp"; printf '%s,%s,%s,,approved,%s\n' "$_trx" "$_plan" "$_phone" "$_code" >> "$PAYMENTS.tmp"; mv "$PAYMENTS.tmp" "$PAYMENTS"
      printf 'Content-type: text/html\r\n\r\nApproved — voucher <b>%s</b> for %s. <a href="?a=payments">Back</a>' "$_code" "$_phone"
    else printf 'Content-type: text/html\r\n\r\nPayment not found.'; fi
    exit 0;;
  reject)
    _trx=$(printf '%s' "$p_trx" | tr -cd 'A-Z0-9')
    grep -v "^$_trx," "$PAYMENTS" > "$PAYMENTS.tmp"; printf '%s,rejected\n' "$_trx" >> "$PAYMENTS.tmp"; mv "$PAYMENTS.tmp" "$PAYMENTS"
    printf 'Content-type: text/html\r\n\r\nRejected %s. <a href="?a=payments">Back</a>' "$_trx"; exit 0;;
  reboot) printf 'Content-type: text/html\r\n\r\nRebooting…'; sync; reboot; exit 0;;
  backup)
    mkdir -p /tmp/hotspot-backup
    sysupgrade -b "/tmp/hotspot-backup/backup-$(date +%Y%m%d-%H%M).tar.gz" 2>/dev/null
    printf 'Content-type: text/html\r\n\r\nBackup in /tmp/hotspot-backup. <a href="?a=settings">Back</a>'; exit 0;;
  save_settings)
    [ -n "$p_bkash" ] && printf '%s' "$p_bkash" > "$HS/bkash.txt"
    [ -n "$p_nagad" ] && printf '%s' "$p_nagad" > "$HS/nagad.txt"
    if [ -n "$p_newpass" ]; then printf '%s' "$p_newpass" > "$PASSFILE"; chmod 600 "$PASSFILE"; fi
    printf 'Content-type: text/html\r\n\r\nSaved. <a href="?a=settings">Back</a>'; exit 0;;
esac
html_head
printf '<a class="on" href="?a=vouchers">🎟️ Vouchers</a> <a href="?a=live">🟢 Live</a> <a href="?a=payments">💰 Payments</a> <a href="?a=settings">⚙️ Settings</a> <a href="?a=logout">Logout</a>'
html_nav_end
_total=$(wc -l < "$MASTER" 2>/dev/null || echo 0)
_unused=$(grep -c ',0$' "$MASTER" 2>/dev/null || echo 0)
_earn=$(awk -F, '$5=="approved"{s+=$2} END{print s+0}' "$EARNINGS" 2>/dev/null || echo 0)
_today=$(grep "^$(date +%Y-%m-%d)" "$EARNINGS" 2>/dev/null | awk -F, '{s+=$2} END{print s+0}')
_live=$(ndsctl json 2>/dev/null | jq 'length' 2>/dev/null || echo 0)
printf '<div class="cards"><div class="card">🎟️ Vouchers<b>%s</b><small>%s unused</small></div><div class="card">🟢 Live now<b>%s</b><small>connected users</small></div><div class="card">💰 Today<b>৳%s</b><small>earnings</small></div><div class="card">💰 Total<b>৳%s</b><small>earnings</small></div></div>' "$_total" "$_unused" "$_live" "$_today" "$_earn"
case "$ACTION" in
  live)
    printf '<div class="box"><h2>🟢 Live Users <small>(auto-refresh 30s)</small></h2><meta http-equiv="refresh" content="30">'
    if command -v ndsctl >/dev/null 2>&1; then
      printf '<pre class="health">'; ndsctl status 2>/dev/null | head -20; printf '</pre><pre class="health">'
      ndsctl json 2>/dev/null | jq -r '.clients[]? | "\(.mac)  \(.ip)  down \(.downloaded) up \(.uploaded)"' 2>/dev/null || ndsctl clients 2>/dev/null
      printf '</pre>'
    else printf '<p>OpenNDS not running.</p>'; fi
    printf '</div>'
    ;;
  payments)
    printf '<div class="box"><h2>💰 Payments / Earnings</h2><table><tr><th>TrxID</th><th>Plan</th><th>Phone</th><th>Status</th><th>Voucher</th><th></th></tr>'
    while IFS=, read -r _trx _plan _phone _mac _status _code _rest; do
      [ -z "$_trx" ] && continue
      printf '<tr><td>%s</td><td>%s</td><td>%s</td><td><span class="badge %s">%s</span></td><td><b>%s</b></td><td>' "$(hesc "$_trx")" "$(hesc "$_plan")" "$(hesc "$_phone")" "$_status" "$(hesc "$_status")" "$(hesc "$_code")"
      [ "$_status" = "pending" ] && printf '<a class="btn" href="?a=approve&trx=%s">✅ Approve</a> <a class="btn ghost" href="?a=reject&trx=%s">Reject</a>' "$_trx" "$_trx"
      printf '</td></tr>'
    done < "$PAYMENTS"
    printf '</table><p><small>Approve → a voucher is auto-generated and linked to the phone. Tell the code to the customer.</small></p></div>'
    ;;
  settings)
    _b=$(cat "$HS/bkash.txt" 2>/dev/null); _n=$(cat "$HS/nagad.txt" 2>/dev/null)
    printf '<div class="box"><h2>⚙️ Settings</h2><form method="post" action="?a=save_settings">bKash number<br><input name="bkash" value="%s"><br>Nagad number<br><input name="nagad" value="%s"><br>New admin password<br><input name="newpass" type="password"><br><br><button>Save</button></form></div>' "$(hesc "$_b")" "$(hesc "$_n")"
    printf '<div class="box health"><h2>🛡️ System health (anti-crash)</h2>'
    printf 'OpenNDS: '; pgrep opennds >/dev/null 2>&1 && printf '<span class="badge ok">running</span>' || printf '<span class="badge used">DOWN — watchdog will restart it</span>'
    printf '<br>uhttpd: '; pgrep uhttpd >/dev/null 2>&1 && printf '<span class="badge ok">running</span>' || printf '<span class="badge used">DOWN</span>'
    printf '<br>Uptime: %s · Free RAM: %s · Watchdog log: <small>/tmp/hotspot-watchdog.log</small>' "$(cut -d' ' -f1 /proc/uptime 2>/dev/null)s" "$(grep MemAvailable /proc/meminfo 2>/dev/null)"
    printf '<br><br><a class="btn ghost" href="?a=backup">📦 Backup router</a> <a class="btn" href="?a=reboot" onclick="return confirm(%s)">🔄 Reboot router</a></div>' "'Reboot now?'"
    ;;
  *)
    printf '<div class="box"><h2>🎟️ Vouchers</h2><form method="post" action="?a=generate"><select name="plan"><option value="1h-5mbps">1 Hour — 5 Mbps — ৳10</option><option value="6h-5mbps">6 Hours — 5 Mbps — ৳20</option><option value="1d-10mbps" selected>1 Day — 10 Mbps — ৳30</option><option value="7d-10mbps">7 Days — 10 Mbps — ৳100</option><option value="30d-10mbps">30 Days — 10 Mbps — ৳300</option></select> <input name="qty" type="number" value="10" min="1" max="200" style="width:90px"> <button>+ Generate</button> <button type="button" class="ghost" onclick="window.print()">🖨️ Print</button></form><input id="vsearch" class="search" placeholder="🔍 Search voucher code…" onkeyup="filterV()">'
    printf '<table id="vtable"><tr><th>Code</th><th>Speed</th><th>Duration</th><th>Status</th><th></th></tr>'
    while IFS=, read -r _code _down _up _data _dur _first; do
      [ -z "$_code" ] && continue
      if [ "$_first" = "0" ]; then _st="unused"; _stt="unused"; else _st="used"; _stt="used"; fi
      printf '<tr data-code="%s"><td><b>%s</b></td><td>%s / %s kbps</td><td>%ss</td><td><span class="badge %s">%s</span></td><td><button onclick="copyCode(%s%s%s)">Copy</button> <a href="?a=disable&code=%s">Disable</a></td></tr>' "$_code" "$_code" "$_down" "$_up" "$_dur" "$_stt" "$_st" "'" "$_code" "'" "$_code"
    done < "$MASTER"
    printf '</table></div>'
    ;;
esac
html_foot
