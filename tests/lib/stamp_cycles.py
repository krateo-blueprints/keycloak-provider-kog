#!/usr/bin/env python3
"""Deterministic per-cycle check for oasgen#1282, from the controller log and sampled Ready conditions.

unstructured-runtime keeps a condition's lastTransitionTime only while Status is unchanged (RFC3339, whole seconds, truncated; written just
AFTER the log line). For a CR whose upToDateExpr stays false (Ready must be False) each update cycle is: "Successfully requested update of
external resource" (rest-dynamic-controller sets Available), then "Post-write confirmation ..." (the observe sets Ready=False again).

Only cycles that went INTO the update with Ready already False are judged: the first update after the CR's creation is excluded outright,
and every later cycle needs a Ready sample with status False taken after the previous confirmation and before this update's log line (its
lastTransitionTime is the "before" stamp; the latest such sample is used). With the first sample taken after this cycle's confirmation
(its stamp is the "post" stamp), at second granularity:
  floor(confirm) <= post <= floor(confirm) + 1 s   -> known-fail-oasgen1282  (Ready left False between the update and the confirmation)
  post == before (both are condition stamps)       -> closed                  (Ready never left False: either legitimate fix)
  anything else                                    -> unexplained             (FAIL, all three timestamps printed)
A cycle without a qualifying before-sample, a confirmation or a post sample is "unjudged" and does not count.

FAIL (exit 1) when: the log is missing or holds no line for the CR (the path is printed); no cycle was judged ("no cycle observed: the
instrument saw nothing"); any cycle is unexplained; or, unless STAMP_EXPECT=fixed, no judged cycle is known-fail (the positive control on
a controller that has the defect; with STAMP_EXPECT=fixed, K == 0 with at least one closed cycle prints the XPASS line instead).

usage: stamp_cycles.py CR LOGFILE SAMPLESFILE        (SAMPLESFILE lines: "<ISO sample time> <Ready status> <Ready lastTransitionTime>")"""
import json, os, sys
from datetime import datetime, timezone

UPDATE = "Successfully requested update of external resource"
CONFIRM = "Post-write confirmation"


def ts(s):
    base, _, frac = s.strip().rstrip("Z").partition(".")
    d = datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    return d.timestamp() + (float("0." + frac) if frac else 0.0)


def sec(s):
    return int(ts(s))


def events(path, cr):
    out = []
    for line in open(path, encoding="utf-8", errors="replace"):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if isinstance(d, dict) and d.get("name") == cr:
            out.append(("line", d["timestamp"]))
            m = d.get("msg", "")
            if m == UPDATE:
                out.append(("update", d["timestamp"]))
            elif m.startswith(CONFIRM):
                out.append(("confirm", d["timestamp"]))
    return sorted(out, key=lambda e: ts(e[1]))


def judge(cr, logpath, samplespath):
    """Returns (cycles, nlines): cycles are (update, confirm, before, post, class)."""
    samples = []
    for line in open(samplespath):
        p = line.split()
        if len(p) == 3 and p[2] != "-":
            samples.append((ts(p[0]), p[1], p[2]))
    ev = events(logpath, cr)
    nlines = sum(1 for k, _ in ev if k == "line")
    ups = [t for k, t in ev if k == "update"]
    confs = [t for k, t in ev if k == "confirm"]
    cycles = []
    for i, u in enumerate(ups):
        if i == 0:
            cycles.append((u, "-", "-", "-", "unjudged: first cycle after the CR's creation"))
            continue
        conf = next((c for c in confs if ts(c) > ts(u) and (i + 1 >= len(ups) or ts(c) < ts(ups[i + 1]))), None)
        if conf is None:
            cycles.append((u, "-", "-", "-", "unjudged: no confirmation for this update"))
            continue
        prev = max((c for c in confs if ts(c) < ts(u)), key=ts, default=None)
        bef = [s for s in samples if prev is not None and ts(prev) < s[0] < ts(u) and s[1] == "False"]
        if not bef:
            cycles.append((u, conf, "-", "-", "unjudged: no False sample before the update"))
            continue
        before = max(bef)[2]
        post = next((s[2] for s in sorted(samples) if s[0] > ts(conf)), None)
        if post is None:
            cycles.append((u, conf, before, "-", "unjudged: no sample after the confirmation"))
            continue
        if sec(conf) <= sec(post) <= sec(conf) + 1:
            c = "known-fail-oasgen1282"
        elif sec(post) == sec(before) and post == before:
            c = "closed"
        else:
            c = "unexplained"
        cycles.append((u, conf, before, post, c))
    return cycles, nlines


def main(argv):
    if len(argv) != 4:
        print("usage: stamp_cycles.py CR LOGFILE SAMPLESFILE", file=sys.stderr)
        return 2
    cr, logpath, samplespath = argv[1:]
    for p in (logpath, samplespath):
        if not os.path.isfile(p):
            print(f"STAMP-CYCLES FAIL: file missing: {p}")
            return 1
    try:
        cycles, nlines = judge(cr, logpath, samplespath)
    except (OSError, ValueError, KeyError) as e:
        print(f"STAMP-CYCLES FAIL: malformed input: {e}")
        return 1
    print(f"STAMP-CYCLES read {logpath}: {nlines} log line(s) for {cr}; samples {samplespath}")
    if nlines == 0:
        print(f"STAMP-CYCLES FAIL: the controller log has no line for {cr}: the instrument saw nothing")
        return 1
    n = {"known-fail-oasgen1282": 0, "closed": 0, "unexplained": 0}
    for u, c, b, p, cls in cycles:
        if cls in n:
            n[cls] += 1
            print(f"STAMP-CYCLE update={u} confirm={c} before_ltt={b} post_ltt={p} class={cls}")
            if cls == "unexplained":
                print(f"STAMP-CYCLE unexplained stamp: confirm={c} before={b} post={p}")
        else:
            print(f"STAMP-CYCLE update={u} {cls}")
    total = sum(n.values())
    print(f"STAMP-CYCLES total={total} known_fail_oasgen1282={n['known-fail-oasgen1282']} closed={n['closed']} unexplained={n['unexplained']}")
    rc = 0
    if total == 0:
        print("STAMP-CYCLES FAIL: no cycle observed: the instrument saw nothing")
        rc = 1
    if n["unexplained"]:
        print("STAMP-CYCLES FAIL: unexplained stamp")
        rc = 1
    if total and n["known-fail-oasgen1282"] == 0:
        if os.environ.get("STAMP_EXPECT") == "fixed":
            if n["closed"] >= 1:
                print("XPASS (oasgen#1282): no cycle opened the window; make this required once the oasgen fix is pinned")
        else:
            print("STAMP-CYCLES FAIL: no cycle showed the oasgen#1282 window on a controller expected to have it (positive control); if oasgen is fixed, set STAMP_EXPECT=fixed")
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
