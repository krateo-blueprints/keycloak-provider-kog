#!/usr/bin/env python3
"""Deterministic check for oasgen#1282, per update cycle, from the controller log and sampled Ready lastTransitionTime values.

unstructured-runtime's condition.Upsert keeps lastTransitionTime only while Status is unchanged. For a CR whose upToDateExpr stays false
(Ready must be False), each update cycle is: "Successfully requested update of external resource" (rest-dynamic-controller sets Available,
Ready=True), then "Post-write confirmation ..." (the observe sets Ready=False again). So, sampled AFTER the confirmation:
  stamp == the confirmation's timestamp truncated to seconds -> Ready was not False between the update and the confirmation: known-fail-oasgen1282
  stamp older than the update (by whole seconds)             -> Ready never left False in this cycle: closed
  anything else                                              -> ambiguous (reported, not counted as either)
No update line for the CR at all prints "no cycle observed" and counts nothing.

usage: stamp_cycles.py CR LOGFILE SAMPLESFILE     (SAMPLESFILE lines: "<ISO sample time> <Ready lastTransitionTime>")
Prints one STAMP-CYCLE line per cycle, then STAMP-CYCLES total=N known_fail_oasgen1282=K closed=C ambiguous=A, and an XPASS line when K == 0 and C >= 1.
Exit status is always 0 for a classified run: the known-fail is tolerated by design; a malformed input exits 2."""
import json, sys
from datetime import datetime, timezone

UPDATE = "Successfully requested update of external resource"
CONFIRM = "Post-write confirmation"


def ts(s):
    s = s.strip()
    base, _, frac = s.rstrip("Z").partition(".")
    d = datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    return d.timestamp() + (float("0." + frac) if frac else 0.0)


def sec(s):
    return int(ts(s))  # whole seconds, as the condition's stamp has


def events(path, cr):
    out = []
    for line in open(path, encoding="utf-8", errors="replace"):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not isinstance(d, dict) or d.get("name") != cr:
            continue
        m = d.get("msg", "")
        if m == UPDATE:
            out.append(("update", d["timestamp"]))
        elif m.startswith(CONFIRM):
            out.append(("confirm", d["timestamp"]))
    return sorted(out, key=lambda e: ts(e[1]))


def classify(cr, logpath, samplespath):
    samples = []
    for line in open(samplespath):
        p = line.split()
        if len(p) == 2 and p[1] != "-":
            samples.append((ts(p[0]), p[1]))
    ev = events(logpath, cr)
    cycles = []
    for i, (k, t) in enumerate(ev):
        if k != "update":
            continue
        conf = next((t2 for k2, t2 in ev[i + 1:] if k2 == "confirm"), None)
        nxt = next((t2 for k2, t2 in ev[i + 1:] if k2 == "update"), None)
        if conf is None or (nxt is not None and ts(nxt) < ts(conf)):
            cycles.append((t, None, None, "no-confirm"))
            continue
        after = [s for s in samples if s[0] > ts(conf)]
        if not after:
            cycles.append((t, conf, None, "no-sample"))
            continue
        ltt = after[0][1]
        if sec(ltt) == sec(conf):
            c = "known-fail-oasgen1282"
        elif sec(ltt) < sec(t):
            c = "closed"
        else:
            c = "ambiguous"
        cycles.append((t, conf, ltt, c))
    return cycles


def main(argv):
    if len(argv) != 4:
        print(__doc__.split("usage:")[1].splitlines()[0], file=sys.stderr)
        return 2
    cr, logpath, samplespath = argv[1:]
    try:
        cycles = classify(cr, logpath, samplespath)
    except (OSError, ValueError, KeyError) as e:
        print(f"STAMP-CYCLES malformed input: {e}", file=sys.stderr)
        return 2
    if not cycles:
        print(f"STAMP-CYCLES {cr}: no cycle observed (no update line in the log); nothing counted")
        return 0
    n = {"known-fail-oasgen1282": 0, "closed": 0, "ambiguous": 0}
    for u, c, l, cls in cycles:
        print(f"STAMP-CYCLE update={u} confirm={c or '-'} ready_ltt={l or '-'} class={cls}")
        if cls in n:
            n[cls] += 1
    total = sum(n.values())
    print(f"STAMP-CYCLES total={total} known_fail_oasgen1282={n['known-fail-oasgen1282']} closed={n['closed']} ambiguous={n['ambiguous']}")
    if n["known-fail-oasgen1282"] == 0 and n["closed"] >= 1:
        print("XPASS (oasgen#1282): no cycle opened the window; make this required once the oasgen fix is pinned")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
