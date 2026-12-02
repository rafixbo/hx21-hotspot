#!/bin/sh
# HX21 router-only shared library — sourced by theme + admin CGI + generator.
# No Node, no PHP, no Python, no other device. BusyBox ash only.
# Storage (all on the router):
#   /etc/hotspot/vouchers.txt        master roll, survives reboot (flash, written
#                                    only on generate/approve — NOT per login)
#   /tmp/ndslog/vouchers.txt         live roll OpenNDS reads (RAM, re-built on boot)
#   /etc/hotspot/payments.txt        pending/approved payments (TrxID, plan, phone)
#   /etc/hotspot/earnings.txt        approved payments log (date, amount, method, trxid)
#   /etc/hotspot/admin.pass          admin password (plain, chmod 600 — change it!)
#   /etc/hotspot/phone-vouchers.txt  phone -> voucher code (for buy lookup)
# Format vouchers.txt: CODE,DOWN_KBPS,UP_KBPS,DATA_MB,DURATION_SEC,FIRST_USED_EPOCH
HS_DIR="/etc/hotspot"
MASTER="$HS_DIR/vouchers.txt"
LIVE="/tmp/ndslog/vouchers.txt"
PAYMENTS="$HS_DIR/payments.txt"
EARNINGS="$HS_DIR/earnings.txt"
PHONE_MAP="$HS_DIR/phone-vouchers.txt"
mkdir -p "$HS_DIR" /tmp/ndslog 2>/dev/null
touch "$MASTER" "$PAYMENTS" "$EARNINGS" "$PHONE_MAP" 2>/dev/null

# plan_id -> "label|price|down|up|dataMB|durationSec"
plan_get() {
  case "$1" in
    1h-5mbps) echo "1 Hour — 5 Mbps|10|5120|2048|0|3600";;
    6h-5mbps) echo "6 Hours — 5 Mbps|20|5120|2048|0|21600";;
    1d-10mbps) echo "1 Day — 10 Mbps|30|10240|5120|0|86400";;
    7d-10mbps) echo "7 Days — 10 Mbps|100|10240|5120|0|604800";;
    30d-10mbps) echo "30 Days — 10 Mbps|300|10240|5120|0|2592000";;
    *) echo "1 Day — 10 Mbps|30|10240|5120|0|86400";;
  esac
}
# Generate one code: SL-XXXX-XXXX, no 0/1/O/I
gen_code() {
  _c=""
  while [ ${#_c} -lt 8 ]; do
    _b=$(head -c 1 /dev/urandom | od -An -tu1 | tr -d ' \n')
    _a="23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    # od gives 0-255; map via cut (position = byte % 32 + 1)
    _p=$(( (_b % 32) + 1 ))
    _ch=$(printf '%s' "$_a" | cut -c "$_p")
    _c="${_c}${_ch}"
  done
  printf 'SL-%s-%s' "$(printf '%s' "$_c" | cut -c1-4)" "$(printf '%s' "$_c" | cut -c5-8)"
}
# Add a voucher to master + live. $1=plan, $2=phone (optional)
voucher_add() {
  _plan="$1"; _phone="${2:-}"
  _info=$(plan_get "$_plan")
  _down=$(printf '%s' "$_info" | cut -d'|' -f3)
  _up=$(printf '%s' "$_info" | cut -d'|' -f4)
  _data=$(printf '%s' "$_info" | cut -d'|' -f5)
  _dur=$(printf '%s' "$_info" | cut -d'|' -f6)
  _code=""
  _tries=0
  while [ "$_tries" -lt 20 ]; do
    _code=$(gen_code)
    grep -q "^$_code," "$MASTER" 2>/dev/null || break
    _tries=$((_tries + 1))
  done
  printf '%s,%s,%s,%s,%s,0\n' "$_code" "$_down" "$_up" "$_data" "$_dur" >> "$MASTER"
  printf '%s,%s,%s,%s,%s,0\n' "$_code" "$_down" "$_up" "$_data" "$_dur" >> "$LIVE"
  [ -n "$_phone" ] && printf '%s,%s\n' "$_phone" "$_code" >> "$PHONE_MAP"
  printf '%s' "$_code"
}
# Sync master -> live (on boot). Live is RAM, master is flash.
vouchers_sync() { cp "$MASTER" "$LIVE" 2>/dev/null; }
# URL-decode a value (+ -> space, %XX -> char)
urldecode() {
  printf '%s' "$1" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf '%b' 2>/dev/null || printf '%s' "$1"
}
# HTML-escape
hesc() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'; }

# --- Auto-detect a FREE port (for Admin uhttpd) ---
# Never returns 80 (LuCI) or 443 (LuCI HTTPS) or 2050 (OpenNDS) or 53/67/68.
# Checks /proc/net/tcp + tcp6 (always present on OpenWrt), plus ss/netstat/nc if available.
port_in_use() {
  _p="$1"
  _hex=$(printf '%04X' "$_p" 2>/dev/null)
  if grep -qi ":${_hex} " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then return 0; fi
  if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -q ":${_p} "; then return 0; fi
  if command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -q ":${_p} "; then return 0; fi
  if command -v nc >/dev/null 2>&1 && nc -z 127.0.0.1 "$_p" 2>/dev/null; then return 0; fi
  return 1
}
# $1 = preferred port (reuse it if it is free OR already ours). Prints a free port.
find_free_port() {
  _pref="${1:-8080}"
  # Reuse preferred if free
  if ! port_in_use "$_pref"; then printf '%s' "$_pref"; return 0; fi
  for _c in 8080 8081 8082 8888 8000 9000 8443 18080 18081 18082; do
    [ "$_c" = "$_pref" ] && continue
    if ! port_in_use "$_c"; then printf '%s' "$_c"; return 0; fi
  done
  # Last resort: scan 8100-8199
  _p=8100
  while [ "$_p" -le 8199 ]; do
    if ! port_in_use "$_p"; then printf '%s' "$_p"; return 0; fi
    _p=$((_p+1))
  done
  printf '8080'
}
