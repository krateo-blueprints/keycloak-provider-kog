"""The ONE place for the oasgen#1282 stamp rule: the controller-log parser, the timestamp helpers and classify(). Imported by
stamp_cycles.py (per-cycle check in the e2e) and stamp_class.py (per-change check in the upgrade arms); do not copy any of it.

A CR whose Ready must stay False keeps its Ready lastTransitionTime while Status is unchanged (condition.Upsert), so a NEW stamp means Ready was
non-False in between. classify(before, after, confirms) -> (class, matched):
  after == before                                                       -> closed
  floor(confirm - LEAD) <= after <= floor(confirm) + 1 for a confirmation -> known-fail-oasgen1282, matched = that confirm's event
  anything else                                                         -> unexplained
"""
import json
from datetime import datetime, timezone

UPDATE = "Successfully requested update of external resource"
CREATE = "Successfully requested creation of external resource"
CONFIRM = "Post-write confirmation"
# The controller takes the stamp (whole seconds, truncated) in the same pass as the confirmation's log line, a moment before or after it. When
# it is before and a second begins in between, the stamp carries the second before the line's. LEAD bounds that moment, in seconds; it is far
# below the time between an update and its confirmation (5 s), so a stamp of the update itself never matches.
LEAD = 0.25


def ts(s):
    base, _, frac = s.strip().rstrip("Z").partition(".")
    d = datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    return d.timestamp() + (float("0." + frac[:9]) if frac else 0.0)


def sec(s):
    return int(ts(s))  # whole seconds, as a condition stamp has


def read_events(paths, cr):
    """Events of CR from controller logs (JSON lines mixed with text lines, which are skipped): (epoch, timestamp, kind, msg) with kind
    line | update | create | confirm, sorted, duplicates across logs removed."""
    out = set()
    for path in ([paths] if isinstance(paths, str) else paths):
        for line in open(path, encoding="utf-8", errors="replace"):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if not isinstance(d, dict) or d.get("name") != cr:
                continue
            m = d.get("msg", "")
            t = (ts(d["timestamp"]), d["timestamp"])
            out.add(t + ("line", m))
            if m == UPDATE:
                out.add(t + ("update", m))
            elif m == CREATE:
                out.add(t + ("create", m))
            elif m.startswith(CONFIRM):
                out.add(t + ("confirm", m))
    return sorted(out)


def classify(before, after, confirms):
    """confirms: confirmation events (epoch, timestamp, 'confirm', msg) the stamp may be explained by."""
    if after == before:
        return "closed", None
    for c in confirms:
        if int(c[0] - LEAD) <= sec(after) <= int(c[0]) + 1:
            return "known-fail-oasgen1282", c
    return "unexplained", None
