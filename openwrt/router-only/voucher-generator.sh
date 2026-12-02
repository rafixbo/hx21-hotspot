#!/bin/sh
# Router-only voucher generator — run ON the router, or on any sh box.
# Usage: sh voucher-generator.sh 1d-10mbps 20
# Writes to /etc/hotspot/vouchers.txt (master) + /tmp/ndslog/vouchers.txt (live)
if [ -f /etc/hotspot/lib.sh ]; then . /etc/hotspot/lib.sh;
elif [ -f ./lib.sh ]; then . ./lib.sh;
else echo "lib.sh not found"; exit 1; fi
PLAN="${1:-1d-10mbps}"
QTY="${2:-20}"
i=0
while [ "$i" -lt "$QTY" ]; do
  code=$(voucher_add "$PLAN")
  echo "$code"
  i=$((i+1))
done
echo "Wrote $QTY vouchers ($PLAN) — master: /etc/hotspot/vouchers.txt"
