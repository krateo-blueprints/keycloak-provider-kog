#!/usr/bin/env python3
"""Classify the change (or not) of a CR's Ready lastTransitionTime between two samples, for a CR whose Ready must stay False.

usage: stamp_class.py CR BEFORE_LTT AFTER_LTT LOGFILE [LOGFILE...]       (controller logs, oldest first; JSON lines mixed with text lines)

condition.Upsert keeps lastTransitionTime while Status is unchanged, so a NEW stamp means Ready was non-False in between. Then:
  AFTER == BEFORE                                                            -> closed (no transition)
  floor(confirm) <= AFTER <= floor(confirm)+1 for a "Post-write confirmation" -> known-fail-oasgen1282 (the update's Available was undone by
                                                                               the confirmation); the update and confirmation lines are printed
  anything else                                                              -> FAIL
Instrument control: the logs must hold at least one "Successfully requested (creation|update)" line for the CR, else FAIL.
Prints one STAMP-CLASS line. Exit 0 for closed and known-fail (known-fail is FAIL when STAMP_EXPECT=fixed), 1 otherwise."""
import json, os, sys
from datetime import datetime, timezone

W = ("Successfully requested update of external resource", "Successfully requested creation of external resource")
UPD = W[0]
CONFIRM = "Post-write confirmation"


def ts(s):
    base, _, frac = s.strip().rstrip("Z").partition(".")
    return datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).timestamp() + (float("0." + frac[:9]) if frac else 0.0)


def main(a):
    if len(a) < 5:
        print(__doc__.split("usage:")[1].splitlines()[0], file=sys.stderr)
        return 2
    cr, before, after, logs = a[1], a[2], a[3], a[4:]
    ev = []
    for path in logs:
        if not os.path.isfile(path):
            print(f"STAMP-CLASS {cr} FAIL: log missing: {path}")
            return 1
        for line in open(path, encoding="utf-8", errors="replace"):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if isinstance(d, dict) and d.get("name") == cr:
                m = d.get("msg", "")
                if m in W:
                    ev.append((ts(d["timestamp"]), d["timestamp"], "write", m))
                elif m.startswith(CONFIRM):
                    ev.append((ts(d["timestamp"]), d["timestamp"], "confirm", m))
    ev = sorted(set(ev))
    nw = sum(1 for e in ev if e[2] == "write")
    base = f"STAMP-CLASS {cr} before={before} after={after}"
    if nw == 0:
        print(f"{base} class=FAIL instrument saw no write lines for {cr}; log source: {', '.join(logs)}")
        return 1
    if after == before:
        print(f"{base} matched=none class=closed")
        return 0
    a_s = int(ts(after))
    for i, (t, raw, k, m) in enumerate(ev):
        if k != "confirm" or not (int(t) <= a_s <= int(t) + 1):
            continue
        upd = next((e for e in reversed(ev[:i]) if e[2] == "write" and e[3] == UPD), None)
        if upd is None:
            continue
        print(f"{base} matched=[{upd[1]} {upd[3]}] + [{raw} {m[:60]}] class=known-fail-oasgen1282")
        if os.environ.get("STAMP_EXPECT") == "fixed":
            print("STAMP-CLASS FAIL: STAMP_EXPECT=fixed but the window opened")
            return 1
        return 0
    print(f"{base} matched=none class=FAIL (the stamp moved and no update's post-write confirmation explains it)")
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
