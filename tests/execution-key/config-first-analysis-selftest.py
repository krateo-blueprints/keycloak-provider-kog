#!/usr/bin/env python3
"""The analysis of config-first.rows.sh must see a real hole: a good ladder is green, every changed copy is red. No cluster."""
import json, os, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
AN = os.path.join(HERE, "config-first-analysis.py")
FAILS = 0


def ladder(n, step_first=False, sub_first=False, sub_no_steps=False, flow_prefix="nlad", renamed=False):
    t = 1000
    ev = []
    for i, sid in enumerate(("s%da" % n, "s%db" % n)):
        ev.append({"time": t + i, "operationType": "CREATE", "resourceType": "AUTHENTICATOR_CONFIG", "resourcePath": "authentication/executions/%s/config" % sid, "representation": json.dumps({"id": "c" + sid})})
    for i, sid in enumerate(("s%da" % n, "s%db" % n)):
        rep = {"id": sid, "requirement": "REQUIRED", "authenticationConfig": "c" + sid}
        tt = t + 100 + i
        if step_first and i == 0:
            rep.pop("authenticationConfig"); tt = t - 50
        ev.append({"time": tt, "operationType": "UPDATE", "resourceType": "AUTH_EXECUTION", "resourcePath": "authentication/flows/%s%d-blk/executions" % (flow_prefix, n), "representation": json.dumps(rep)})
    sub = {"id": "f%d" % n, "requirement": "CONDITIONAL", "authenticationFlow": True}
    ev.append({"time": (t + 10) if sub_first else (t + 200), "operationType": "UPDATE", "resourceType": "AUTH_EXECUTION", "resourcePath": "authentication/flows/%s%d/executions" % (flow_prefix, n), "representation": json.dumps(sub)})
    if sub_no_steps:
        ev = [e for e in ev if "-blk" not in e["resourcePath"]]
    return ev


def run(events, rx="^nlad"):
    with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
        for e in events:
            f.write(json.dumps(e) + "\n")
    out = subprocess.run([sys.executable, "-I", AN, rx, "events", f.name], capture_output=True, text=True)
    os.unlink(f.name)
    return json.loads(out.stdout)


def check(name, cond, got):
    global FAILS
    print(("PASS  " if cond else "FAIL  ") + name + ("" if cond else "  got=" + json.dumps(got)))
    FAILS += (not cond)


good = sum((ladder(n) for n in (1, 2, 3)), [])
r = run(good)
check("three good ladders: 0 steps without config, 0 early sub-flows, exactly 6 steps and 3 sub-flows seen", r["bad"] == 0 and r["subflow_on_before_its_steps"] == 0 and r["steps_on"] == 6 and r["subflows_on"] == 3, r)
r = run(sum((ladder(n, step_first=(n == 2)) for n in (1, 2, 3)), []))
check("red: one step switched on before its config is seen", r["bad"] == 1, r)
r = run(sum((ladder(n, sub_first=(n == 3)) for n in (1, 2, 3)), []))
check("red: a sub-flow switched on before its steps is seen", r["subflow_on_before_its_steps"] == 1, r)
r = run(sum((ladder(n, sub_no_steps=(n == 1)) for n in (1, 2, 3)), []))
check("red: a sub-flow switched on with NONE of its steps on is early too", r["subflow_on_before_its_steps"] == 1 and r["steps_on"] == 4, r)
r = run(sum((ladder(n, flow_prefix="other") for n in (1, 2, 3)), []))
check("red: a changed name gives zero counts, which the caller must not take for green (steps and sub-flows seen are 0, not 6 and 3)", r["steps_on"] == 0 and r["subflows_on"] == 0, r)
print("%d FAIL" % FAILS)
sys.exit(FAILS)
