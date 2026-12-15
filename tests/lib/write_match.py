#!/usr/bin/env python3
"""Match a Ready=True sample to the controller's delegated write, from the controller log (JSON lines mixed with klog text lines).

usage: write_match.py CR LTT WINDOW LOGFILE
Prints key=value lines:
  writes=N          number of "Successfully requested (creation|update) of external resource" lines for CR in the whole log (the
                    instrument control: 0 means the instrument saw nothing)
  match=update|create|none   the NEAREST write line within WINDOW seconds of LTT (whole-second compare), update or creation
  line=<timestamp> <msg>     that line
  mech=<timestamp>           (create only) the 'createApiRef is set but the resource has no get/findby verb' line for CR within 5 s before it
Non-JSON lines are skipped, never fatal."""
import json, sys
from datetime import datetime, timezone

W = {"Successfully requested update of external resource": "update", "Successfully requested creation of external resource": "create"}
MECH = "createApiRef is set but the resource has no get/findby verb"


def ts(s):
    base, _, frac = s.strip().rstrip("Z").partition(".")
    return datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).timestamp() + (float("0." + frac[:9]) if frac else 0.0)


def main(a):
    cr, ltt, window, path = a[1], a[2], float(a[3]), a[4]
    writes, mechs = [], []
    for line in open(path, encoding="utf-8", errors="replace"):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not isinstance(d, dict) or d.get("name") != cr:
            continue
        m = d.get("msg", "")
        if m in W:
            writes.append((ts(d["timestamp"]), d["timestamp"], W[m], m))
        elif m.startswith(MECH):
            mechs.append(ts(d["timestamp"]))
    print(f"writes={len(writes)}")
    best = None
    if ltt not in ("", "-"):
        t_l = int(ts(ltt))
        for t, raw, kind, m in writes:
            diff = abs(t_l - int(t))
            if diff <= window and (best is None or diff < best[0]):
                best = (diff, t, raw, kind, m)
    if best is None:
        print("match=none")
        return 0
    print(f"match={best[3]}")
    print(f"line={best[2]} {best[4]}")
    if best[3] == "create":
        mech = [t for t in mechs if 0 <= best[1] - t <= 5]
        if mech:
            print(f"mech={datetime.fromtimestamp(mech[-1], timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%f')}Z")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
