#!/usr/bin/env python3
"""Reads the admin events (one JSON object per line, with the representation) or the recording proxy's lines of config-first.rows.sh.
  config-first-analysis.py FLOW-REGEX events FILE     -> steps switched on before their config, sub-flows switched on before their steps, counts
  config-first-analysis.py FLOW-REGEX proxy FILE      -> counts of the calls the proxy kept (method, path, status, time)
A STEP (an execution) must carry a config when it is switched on; a SUB-FLOW has none of its own, its rule is that it is switched on after
the last of its steps (the sub-flow of ladder X is an entry of flow X, its steps are in flow X-blk). The counts of the steps and sub-flows
seen are printed so that the caller can require exact numbers: a changed name must not give a green zero."""
import json, re, sys

rx = re.compile(sys.argv[1]); src = sys.argv[2]
rows = [json.loads(l) for l in open(sys.argv[3]) if l.startswith("{")]
if src == "proxy":
    print(json.dumps({"calls": len(rows), "put_step": sum(1 for r in rows if r["m"] == "PUT" and re.search(r"/authentication/flows/[^/]+/executions$", r["p"])),
                      "post_config": sum(1 for r in rows if r["m"] == "POST" and r["p"].endswith("/config") and 200 <= r["s"] < 300),
                      "put_config": sum(1 for r in rows if r["m"] == "PUT" and "/authentication/config/" in r["p"] and 200 <= r["s"] < 300),
                      "refused": sum(1 for r in rows if r.get("inj"))}))
    sys.exit(0)
bad = 0; puts = 0; cfg = {}; dels = 0; subon = []; stepon = {}; steps_seen = set()
for e in sorted(rows, key=lambda e: e["time"]):
    rp = e.get("resourcePath", ""); rt = e.get("resourceType")
    m = re.match(r"authentication/executions/([^/]+)/config$", rp)
    if e["operationType"] == "CREATE" and rt == "AUTHENTICATOR_CONFIG" and m:
        cfg[m.group(1)] = cfg.get(m.group(1), 0) + 1
    if e["operationType"] == "DELETE" and rt == "AUTHENTICATOR_CONFIG":
        dels += 1
    f = re.match(r"authentication/flows/([^/]+)/executions$", rp)
    if e["operationType"] == "UPDATE" and rt == "AUTH_EXECUTION" and f and rx.search(f.group(1)):
        try:
            rep = json.loads(e.get("representation") or "{}")
        except Exception:
            rep = {}
        puts += 1
        on = rep.get("requirement") not in (None, "DISABLED")
        if rep.get("authenticationFlow"):
            if on:
                subon.append((f.group(1), e["time"]))
        elif on:
            steps_seen.add(rep.get("id"))
            stepon.setdefault(f.group(1), []).append(e["time"])
            if not rep.get("authenticationConfig") and rep.get("id") not in cfg:
                bad += 1
# a sub-flow switched on although none of its steps is on counts as early too
early = sum(1 for (fl, t) in subon if (fl + "-blk") not in stepon or t < max(stepon[fl + "-blk"]))
print(json.dumps({"updates": puts, "bad": bad, "steps_on": len(steps_seen), "subflows_on": len(subon), "subflow_on_before_its_steps": early,
                  "config_creates_per_step_max": max(cfg.values(), default=0), "config_deletes": dels}))
