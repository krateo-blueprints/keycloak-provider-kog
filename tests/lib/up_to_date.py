#!/usr/bin/env python3
"""usage: up_to_date.py CR LOGFILE. Prints lastwrite=<ts> (the CR's last "Successfully requested creation|update of external resource" line),
and, when the log has an observe "External resource is up to date" for the CR AFTER it, uptodate=<ts> and line=<ts> <msg>. Non-JSON lines are skipped."""
import json, sys

WRITES = ("Successfully requested update of external resource", "Successfully requested creation of external resource")
UPTODATE = "External resource is up to date"


def main(a):
    cr, path = a[1], a[2]
    last, ups = None, []
    for line in open(path, encoding="utf-8", errors="replace"):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not isinstance(d, dict) or d.get("name") != cr:
            continue
        if d.get("msg") in WRITES:
            last = d["timestamp"]
        elif d.get("msg") == UPTODATE:
            ups.append(d["timestamp"])
    if last:
        print(f"lastwrite={last}")
    after = [u for u in ups if last is None or u > last]
    if after:
        print(f"uptodate={after[-1]}")
        print(f"line={after[-1]} {UPTODATE}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
