#!/usr/bin/env python3
"""Classify EVERY change of a CR's Ready lastTransitionTime across a series of stamps, for a CR whose Ready must stay False.

usage: stamp_class.py CR STAMPSFILE LOGFILE [LOGFILE...]
  STAMPSFILE: one Ready=False lastTransitionTime per line in the order sampled; the first line is the "before" stamp.
  LOGFILEs: controller logs, oldest first (JSON lines mixed with text lines).
The rule is stamp_rule.classify (the one copy: closed / known-fail-oasgen1282 / unexplained). Each consecutive pair of DISTINCT stamps is one
change and prints one STAMP-CLASS line; with no change at all one closed line is printed. Instrument control: the logs must hold at least one
"Successfully requested (creation|update)" line for the CR, else FAIL. Exit 1 if any change is FAIL (or, with STAMP_EXPECT=fixed, known-fail)."""
import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from stamp_rule import read_events, classify


def main(a):
    if len(a) < 4:
        print(__doc__.split("usage:")[1].splitlines()[0], file=sys.stderr)
        return 2
    cr, stamps_path, logs = a[1], a[2], a[3:]
    for p in [stamps_path] + logs:
        if not os.path.isfile(p):
            print(f"STAMP-CLASS {cr} FAIL: file missing: {p}")
            return 1
    stamps = [l.strip() for l in open(stamps_path) if l.strip() and l.strip() != "-"]
    ev = read_events(logs, cr)
    if not any(k in ("update", "create") for _, _, k, _ in ev):
        print(f"STAMP-CLASS {cr} class=FAIL instrument saw no write lines for {cr}; log source: {', '.join(logs)}")
        return 1
    if not stamps:
        print(f"STAMP-CLASS {cr} class=FAIL no Ready=False stamp was sampled")
        return 1
    # consecutive DISTINCT stamps, in the order sampled
    chain = [stamps[0]]
    for s in stamps[1:]:
        if s != chain[-1]:
            chain.append(s)
    confirms = [e for e in ev if e[2] == "confirm"]
    rc = 0
    if len(chain) == 1:
        print(f"STAMP-CLASS {cr} before={chain[0]} after={chain[0]} matched=none class=closed")
        return 0
    for before, after in zip(chain, chain[1:]):
        cls, c = classify(before, after, confirms)
        base = f"STAMP-CLASS {cr} before={before} after={after}"
        if cls == "known-fail-oasgen1282":
            upd = next((e for e in reversed(ev) if e[2] == "update" and e[0] < c[0]), None)
            print(f"{base} matched=[{upd[1] + ' ' + upd[3] if upd else 'no update line'}] + [{c[1]} {c[3][:60]}] class={cls}")
            if os.environ.get("STAMP_EXPECT") == "fixed":
                print("STAMP-CLASS FAIL: STAMP_EXPECT=fixed but the window opened")
                rc = 1
            if upd is None:
                print(f"{base} class=FAIL the confirmation has no update line before it")
                rc = 1
        else:
            print(f"{base} matched=none class=FAIL (the stamp moved and no update's post-write confirmation explains it)")
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
