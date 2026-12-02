#!/usr/bin/env python3
"""Generate an offline voucher roll for theme_voucher.sh.
Usage:
  python3 voucher-generator.py --plan 1d-10mbps --qty 20 --out vouchers.txt
  python3 voucher-generator.py --plan 1h-5mbps --qty 50 --out vouchers.txt
Format per line: CODE,DOWN_KBPS,UP_KBPS,DATA_MB,DURATION_SEC,FIRST_USED_EPOCH
"""
import argparse, random, string

PLANS = {
    "1h-5mbps":  (5120, 2048, 0, 3600),
    "6h-5mbps":  (5120, 2048, 0, 6*3600),
    "1d-10mbps": (10240, 5120, 0, 86400),
    "7d-10mbps": (10240, 5120, 0, 7*86400),
    "30d-10mbps": (10240, 5120, 0, 30*86400),
    "1d-5mbps-2gb": (5120, 2048, 2048, 86400),
}
ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"  # no 0,1,O,I

def code():
    s = "".join(random.choice(ALPHABET) for _ in range(8))
    return f"SL-{s[:4]}-{s[4:]}"

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--plan", default="1d-10mbps", choices=list(PLANS))
    ap.add_argument("--qty", type=int, default=20)
    ap.add_argument("--out", default="vouchers.txt")
    a = ap.parse_args()
    down, up, data_mb, dur = PLANS[a.plan]
    seen = set()
    with open(a.out, "w") as f:
        for _ in range(a.qty):
            while (c := code()) in seen:
                pass
            seen.add(c)
            f.write(f"{c},{down},{up},{data_mb},{dur},0\n")
    print(f"Wrote {a.qty} vouchers ({a.plan}) to {a.out}")

if __name__ == "__main__":
    main()
