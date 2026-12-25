#!/usr/bin/env python3
"""Offline cases for the RESTActions of KeycloakAuthenticationExecution that use the key: the rendered chart, every iterator and filter
evaluated with jq over the same fixtures as run.py. No cluster, takes seconds.   tests/execution-key/wiring.py
Exit status: number of FAIL lines."""
import json
import os
import shutil
import subprocess
import sys
import tempfile

import yaml

sys.path.insert(0, os.path.dirname(__file__))
import run as R  # noqa: E402

ROOT = R.ROOT
tmp = tempfile.mkdtemp()
shutil.copytree(os.path.join(ROOT, "helm/keycloak-config-kog"), tmp + "/c")
p = tmp + "/c/Chart.yaml"
txt = open(p).read()
open(p, "w").write(txt.replace("CHART_VERSION", "0.0.0-ci"))
out = subprocess.run(["helm", "template", "t", tmp + "/c", "-n", "krateo-system"], capture_output=True, text=True)
if out.returncode:
    raise SystemExit(out.stderr)
ACT = {}
for d in yaml.safe_load_all(out.stdout):
    if d and d["kind"] == "RESTAction" and "authenticationexecution" in d["metadata"]["name"]:
        ACT[d["metadata"]["name"].split("authenticationexecution-")[1]] = d["spec"]


def jq(prog, c):
    r = subprocess.run(["jq", "-c", prog], input=json.dumps(c), capture_output=True, text=True)
    return r.returncode, (r.stdout.strip() or r.stderr.strip())


def it(action, stage, c):
    st = [s for s in ACT[action]["api"] if s["name"] == stage][0]
    rc, o = jq(st["dependsOn"]["iterator"], c)
    return json.loads(o) if rc == 0 else "ERR " + o


def flt(action, c):
    rc, o = jq(ACT[action]["filter"], c)
    return json.loads(o) if rc == 0 else "ERR " + o


F = 0


def ok(name, cond, got=None):
    global F
    print(("PASS  " if cond else "FAIL  ") + name + ("" if cond else "  got=" + json.dumps(got)))
    F += (not cond)


# syntax of every iterator and filter
for a, spec in ACT.items():
    for s in spec["api"]:
        if "dependsOn" in s and "iterator" in s["dependsOn"]:
            rc, o = jq(s["dependsOn"]["iterator"], {"realm": "r", "flowAlias": "f", "list": [], "executions": []})
            ok("compiles %s/%s" % (a, s["name"]), rc == 0 or "error" in o and "syntax" not in o and "compile" not in o, o)
    rc, o = jq(spec["filter"], {"realm": "r", "flowAlias": "f", "list": [], "executions": []})
    ok("compiles %s filter" % a, "syntax" not in o and "compile" not in o, o)

# peers stage: empty for a sub-flow, one item for a step
ok("peers iterator, step", it("create", "peers", {"subFlow": False}) == [{"kind": "steps"}])
ok("peers iterator, sub-flow", it("create", "peers", {"subFlow": True}) == [])

a0, b0 = R.obj("a", prio=10), R.obj("b", prio=20)
a1 = R.obj("a", prio=10, sid="A1")
L2 = [R.ent("A1", "p", 10), R.ent("B1", "p", 20)]


def ex(me, listing, objs, spec=True, **kw):
    c = R.ctx(me, listing, objs, with_spec=spec, **kw)
    c["executions"] = listing
    return c


# observe
o = flt("observe", ex(a0, L2, [a0, b0], spec=False))
ok("observe: found, id from the key, not the first of the provider", o.get("found") and o.get("id") == "A1", o)
o = flt("observe", ex(b0, L2, [a1, b0], spec=False))
ok("observe: b finds B1, not A1", o.get("id") == "B1", o)
o = flt("observe", ex(b0, [R.ent("A1", "p", 10)], [a1, b0], spec=False))
ok("observe: b absent while a's step exists", o.get("found") is False, o)
o = flt("observe", ex(a1, L2, [a1], spec=False, peers=None, peers_error=[{"code": 403}]))
ok("observe: list refused raises", isinstance(o, str) and "ERR" in o and "cluster-wide" in o, o)
c = ex(a1, L2, [a1], spec=False, peers=None, peers_error=[{"code": 403}]); c.pop("executions")
o = flt("observe", c)
ok("observe: no listing (flow absent) is absent, not an error", o.get("found") is False, o)

# create gate
for name, me, lst, objs, want in [
    ("create: nothing of mine, other's step is there", b0, [R.ent("A1", "p", 10)], [a1, b0], 1),
    ("create: own step present", a0, L2, [a0, b0], 0),
    ("create: same priority as the other: refused", R.obj("c", prio=10), [R.ent("A1", "p", 10)], [a1, R.obj("c", prio=10)], 0),
]:
    g = it("create", "create", R.ctx(me, lst, objs))
    ok(name, isinstance(g, list) and len(g) == want, g)
g = it("create", "create", R.ctx(a0, L2, [], peers=None, peers_error=[{"code": 500}]))
ok("create: list failed, nothing created", g == [], g)
ok("create never raises: a failed list answers {} and posts nothing (a failing create leaves the controller unable to tell)", flt("create", R.ctx(a0, L2, [], peers=None, peers_error=[{"code": 500}])) == {})
ok("create never raises: a refused priority answers {}", flt("create", R.ctx(R.obj("c", prio=10), [R.ent("A1", "p", 10)], [a1, R.obj("c", prio=10)])) == {})

# observe: the reason, and the gate of the create
RS = lambda o: o.get("reason") if isinstance(o, dict) else o
cc_ = R.obj("c", prio=10)
o = flt("observe", ex(cc_, [R.ent("A1", "p", 10)], [a1, cc_], spec=False))
ok("observe: same priority as the other -> absent with the reason, naming it", o.get("found") is False and "ns/a" in o.get("reason", ""), o)
dd = R.obj("d1"); dd2 = R.obj("d2")
o = flt("observe", ex(dd, [], [dd, dd2], spec=False))
ok("observe: no priority next to another object -> reason", o.get("found") is False and "declares no priority" in o.get("reason", ""), o)
o = flt("observe", ex(a1, L2, [a1], spec=False))
ok("observe: nothing to say -> reason is an EMPTY string, always present", o.get("reason") == "" and "reason" in o, o)
t4c = R.obj("a", prio=20, sid="A1")
o = flt("observe", ex(t4c, L2, [t4c, R.obj("b", prio=20, sid="B1")], spec=False))
ok("T4 observe: found with its own step and the reason (exists, not up to date)", o.get("found") is True and o.get("id") == "A1" and "ns/b" in o.get("reason", ""), o)
t3 = R.obj("a", prio=30, sid="A1")
o = flt("observe", ex(t3, L2, [t3, R.obj("b", prio=20, sid="B1")], spec=False))
ok("observe: the step has another priority than declared -> reason with the version", o.get("found") is True and "needs Keycloak 25.0.0 or later" in o.get("reason", ""), o)
o = flt("observe", ex(me16 := R.obj("a", prio=10), [R.ent("E1", "p", 10), R.ent("E2", "p", 10)], [me16], spec=False))
ok("T16 observe: the surplus step is named, found with the lower index", o.get("found") is True and o.get("id") == "E1" and "E2" in o.get("reason", ""), o)
rd = [d for d in yaml.safe_load_all(out.stdout) if d and d["kind"] == "RestDefinition" and d["metadata"]["name"].endswith("authenticationexecution")][0]["spec"]["resource"]["observeApiRef"]
NFE, UTD = rd["notFoundExpr"]["inline"], rd["upToDateExpr"]["inline"]
def jqe(prog, st, spec=None):
    rc, o_ = jq(prog, {"status": st, "spec": spec or {}}); return json.loads(o_) if rc == 0 else o_
ok("notFoundExpr: absent and no reason -> create", jqe(NFE, {"found": False, "reason": ""}) is True)
ok("notFoundExpr: absent WITH a reason -> create is not called", jqe(NFE, {"found": False, "reason": "x"}) is False)
ok("upToDateExpr: a reason is never up to date", jqe(UTD, {"found": True, "requirement": "DISABLED", "reason": "x"}) is False and jqe(UTD, {"found": True, "requirement": "DISABLED", "reason": ""}) is True)

# update: priority moves in place, one PUT
t4 = R.obj("a", prio=30, sid="A1")
c = R.ctx(t4, L2, [t4, R.obj("b", prio=20, sid="B1")]); c["spec"]["requirement"] = "REQUIRED"
w = it("update", "write", c)
ok("update: one PUT with requirement and priority", isinstance(w, list) and len(w) == 1 and w[0]["body"]["priority"] == 30 and w[0]["body"]["requirement"] == "REQUIRED" and w[0]["body"]["id"] == "A1", w)
ok("update: no stage can delete to move a priority", not any(x["name"] in ("pdel", "pcreate", "server") for x in ACT["update"]["api"]))
w = it("update", "write", c)
ok("update: the PUT carries the new priority", w[0]["body"]["priority"] == 30, w)
ok("update: no check stage, nothing raises for a reason", not any(x["name"] == "check" for x in ACT["update"]["api"]) and flt("update", c) == {}, flt("update", c))
# T4: the value the other holds: no move, nothing raised
t4b = R.obj("a", prio=20, sid="A1")
c4 = R.ctx(t4b, L2, [t4b, R.obj("b", prio=20, sid="B1")])
w = it("update", "write", c4)
ok("T4 nothing is written (requirement equal, priority refused)", w == [], w)
ok("T4 update does not raise (the reason is in the observe)", flt("update", c4) == {}, flt("update", c4))
# fail closed: nothing written, nothing raised by the update (the observe raises)
cf = R.ctx(a1, L2, [], peers=None, peers_error=[{"code": 403}])
ok("update: list failed, nothing written", it("update", "write", cf) == [] and it("update", "configcreate", cf) == [], it("update", "write", cf))
ok("update: list failed, answers {}", flt("update", cf) == {}, flt("update", cf))
# waitFor gate still holds back the requirement
sf = {"id": "F1", "authenticationFlow": True, "displayName": "sub", "level": 0, "priority": 10, "requirement": "DISABLED"}
csf = R.ctx(a1, [sf], [], peers=None, sub=True, alias="sub"); csf["spec"] = {"requirement": "CONDITIONAL", "waitFor": {"executions": 2}}
w = it("update", "write", csf)
ok("waitFor: while waiting nothing is written", w == [], w)
f = flt("update", csf)
ok("waitFor: the filter raises", isinstance(f, str) and "stays DISABLED" in f, f)

# ---------------------------------------------------------------------------------------------------------------------------------
# PASSES: every object reconciles in turn, over and over, against a small Keycloak (the listing) that answers the POSTs of the real create
# stage. The property: the number of entries settles (no new step at every pass), whatever the objects declare.
# ---------------------------------------------------------------------------------------------------------------------------------
def passes(name, specs, listing=None, reports=True, rounds=6, want_entries=None, want_ids=None, max_late_posts=0, hidden=None, want_prio=None):
    ents_ = [dict(e) for e in (listing or [])]
    objs = [R.obj(n, prio=p, ts="2026-01-0%dT00:00:00Z" % (i + 1)) for i, (n, p) in enumerate(specs)]
    posts = []
    nxt = [100]
    for rnd in range(rounds):
        n_before = len(posts)
        for me in objs:
            shown = [{**e} for e in ents_]
            if not reports:
                for e in shown:
                    e.pop("priority", None)
            seen = [o for o in objs if o["metadata"]["name"] not in (hidden or {}).get((rnd, me["metadata"]["name"]), ())]
            c = R.ctx(me, shown, seen)
            c = {**c, "uid": me["metadata"].get("uid", "")}
            gate = it("create", "create", c)
            k = R.key(c)
            if k["e"] is not None:
                me["status"] = {"id": k["e"]["id"]}
                want = me["spec"].get("priority")
                if want is not None and k["e"].get("priority") != want and k["conflict"] == "" and reports:
                    for e in ents_:          # the one PUT that moves the priority in place
                        if e["id"] == k["e"]["id"]:
                            e["priority"] = want
            elif isinstance(gate, list) and gate:
                body = gate[0]["body"]
                nxt[0] += 1
                pr = body.get("priority", (max([e["priority"] for e in ents_], default=-1) + 1))
                ents_.append(R.ent("N%d" % nxt[0], "p", pr))
                posts.append((rnd, me["metadata"]["name"]))
        if rnd >= 2 and len(posts) > n_before + max_late_posts:
            break
    late = [p for p in posts if p[0] >= 2]
    ok("passes: %s -> %d entries, %d POSTs, none after the second pass" % (name, len(ents_), len(posts)),
       not late and (want_entries is None or len(ents_) == want_entries), (posts, len(ents_)))
    if want_prio:
        got = {o["metadata"]["name"]: [e["priority"] for e in ents_ if e["id"] == (o.get("status") or {}).get("id")] for o in objs}
        ok("passes: %s -> each object ends on its own priority" % name, got == {k: [v] for k, v in want_prio.items()}, got)
    if want_ids:
        ok("passes: %s -> status.id" % name, {o["metadata"]["name"]: (o.get("status") or {}).get("id") for o in objs} == want_ids,
           {o["metadata"]["name"]: (o.get("status") or {}).get("id") for o in objs})


# ---------------------------------------------------------------------------------------------------------------------------------
# CONFIG BEFORE REQUIREMENT: one reconcile of the update RESTAction, stage by stage in its declared order, against a small Keycloak.
# The property: at no moment is the requirement of the step anything but DISABLED while the step has no config.
# ---------------------------------------------------------------------------------------------------------------------------------
def update_pass(kc, me, cfg_post_ok=True, relist_ok=True, cfg_put_ok=True):
    """kc = {"ents": [entry], "log": [], "cfg": n}. Runs the update stages in declared order. Returns the filter's answer."""
    order = [s["name"] for s in ACT["update"]["api"]]
    c = R.ctx(me, [dict(e) for e in kc["ents"]], [me])
    for st in order:
        if st == "list" or st == "peers":
            continue
        stage = [x for x in ACT["update"]["api"] if x["name"] == st][0]
        items = it("update", st, c)
        if not isinstance(items, list):
            raise SystemExit("iterator error at %s: %s" % (st, items))
        if st == "configcreate":
            for i in items:
                kc["log"].append(("POST config", i["id"], cfg_post_ok))
                if not cfg_post_ok:
                    c["configCreateError"] = [{"code": 500}]
                if cfg_post_ok:
                    for e in kc["ents"]:
                        if e["id"] == i["id"]:
                            e["authenticationConfig"] = "C-" + i["id"]
        elif st == "configupdate":
            for i in items:
                kc["log"].append(("PUT config", i["configId"], cfg_put_ok))
                if not cfg_put_ok:
                    c["configUpdateError"] = [{"code": 500}]
                else:
                    for e in kc["ents"]:
                        if e.get("authenticationConfig") == i["configId"]:
                            e["cfgvalue"] = i["config"]
        elif st == "relist":
            for i in items:
                kc["log"].append(("GET executions", None, relist_ok))
                if relist_ok:
                    c["relist"] = [[dict(e) for e in kc["ents"]]]     # an iterated stage answers one result per item
                else:
                    c["relist"] = [{"error": "x"}]
        elif st == "write":
            for i in items:
                kc["log"].append(("PUT executions", i["body"]["id"], i["body"]["requirement"]))
                kc.setdefault("bodycfg", []).append(i["body"].get("authenticationConfig"))
                for e in kc["ents"]:
                    if e["id"] == i["body"]["id"]:
                        e.update({k: v for k, v in i["body"].items()})
        else:
            raise SystemExit("unknown stage " + st)
    return flt("update", c)


def exposed(kc):
    """True if at some moment of the log the requirement was on while there was no config (checked by replaying the writes)."""
    cfg = {e["id"]: e.get("authenticationConfig") for e in kc["init"]}
    for op, i, v in kc["log"]:
        if op == "POST config" and v:
            cfg[i] = "x"
        if op == "PUT executions" and v != "DISABLED" and not cfg.get(i):
            return True
    return False


def fresh(req="DISABLED", config=None):
    e = R.ent("S1", "p", 10, requirement=req)
    if config:
        e["authenticationConfig"] = config
    return {"ents": [e], "log": [], "init": [dict(e)]}


def spec_of(me, **kw):
    me["spec"].update(kw)
    return me


me = spec_of(R.obj("a", prio=10, sid="S1"), requirement="REQUIRED", config={"k": "zq9-secret-value"})
kc = fresh()
fa = update_pass(kc, me)
ok("config first: POST config, then the requirement; never on without a config", [x[0] for x in kc["log"]] == ["POST config", "GET executions", "PUT executions"]
   and kc["ents"][0]["requirement"] == "REQUIRED" and not exposed(kc), kc["log"])
ok("config first: the pass that switched it on does not raise", fa == {}, fa)

kc = fresh()
update_pass(kc, me, cfg_post_ok=False)
ok("config POST refused: the step stays DISABLED and is not switched on", kc["ents"][0]["requirement"] == "DISABLED" and not exposed(kc), kc["log"])
fa = update_pass(fresh(), me, cfg_post_ok=False)
ok("config POST refused: the filter raises so that the controller retries", isinstance(fa, str) and "not on it yet" in fa, fa)
update_pass(kc, me)
ok("config POST refused, then healed on the next pass: on, with the config", kc["ents"][0]["requirement"] == "REQUIRED" and kc["ents"][0].get("authenticationConfig"), kc["ents"])

kc = fresh()
fa = update_pass(kc, me, relist_ok=False)
ok("second listing unreadable: not switched on, raises (fail closed)", kc["ents"][0]["requirement"] == "DISABLED" and isinstance(fa, str) and "not on it yet" in fa, (kc["log"], fa))

kc = fresh(req="REQUIRED")
update_pass(kc, me)
ok("a step that is on and lost its config: stays on, only the config is put back", [x[0] for x in kc["log"]] == ["POST config", "GET executions"]
   and kc["ents"][0]["requirement"] == "REQUIRED" and kc["ents"][0].get("authenticationConfig"), kc["log"])

kc = fresh(req="REQUIRED", config="C1")
update_pass(kc, me)
ok("a step that is on with its config: only the idempotent config PUT, no write, no second listing", [x[0] for x in kc["log"]] == ["PUT config"], kc["log"])

kc = fresh(config="C1")
update_pass(kc, me)
ok("a DISABLED step that already has its config: config PUT, then switched on, no second listing", [x[0] for x in kc["log"]] == ["PUT config", "PUT executions"]
   and kc["ents"][0]["requirement"] == "REQUIRED", kc["log"])

# the PUT of the step sends the entry as it is now, with the config just written
kc = fresh()
update_pass(kc, me)
ok("the PUT of the step carries the config that was just written (second listing)", kc.get("bodycfg") == ["C-S1"], kc.get("bodycfg"))
# a DISABLED step that already has ANOTHER config: when the PUT of the config fails it is not switched on
kc = fresh(config="OLD")
fa = update_pass(kc, me, cfg_put_ok=False)
ok("DISABLED step with another config, the config PUT refused: not switched on, filter raises", kc["ents"][0]["requirement"] == "DISABLED" and isinstance(fa, str) and "not on it yet" in fa, (kc["log"], fa))
update_pass(kc, me)
ok("DISABLED step with another config, healed on the next pass: switched on", kc["ents"][0]["requirement"] == "REQUIRED", kc["log"])
kc = fresh(req="REQUIRED", config="OLD")
fa = update_pass(kc, me, cfg_put_ok=False)
ok("a step that is already on, its config PUT refused: not switched off, nothing raised", kc["ents"][0]["requirement"] == "REQUIRED" and fa == {}, (kc["log"], fa))

nocfg = spec_of(R.obj("a", prio=10, sid="S1"), requirement="REQUIRED")
kc = fresh()
fa = update_pass(kc, nocfg)
ok("no spec.config: the same as before (one PUT, no config call, no second listing, nothing raised)", [x[0] for x in kc["log"]] == ["PUT executions"]
   and kc["ents"][0]["requirement"] == "REQUIRED" and fa == {}, (kc["log"], fa))

dis = spec_of(R.obj("a", prio=10, sid="S1"), requirement="DISABLED", config={"k": "zq9-secret-value"})
kc = fresh()
fa = update_pass(kc, dis)
ok("requirement DISABLED with a config: the config is written, nothing is switched on, nothing raised", [x[0] for x in kc["log"]] == ["POST config", "GET executions"] and fa == {}, (kc["log"], fa))

kc = fresh()
me2 = spec_of(R.obj("a", prio=30, sid="S1"), requirement="REQUIRED", config={"k": "zq9-secret-value"})
update_pass(kc, me2, cfg_post_ok=False)
ok("a priority change while the config is refused: the priority moves, the requirement stays DISABLED",
   kc["ents"][0]["priority"] == 30 and kc["ents"][0]["requirement"] == "DISABLED" and not exposed(kc), kc)

# the observe says so, and the status holds no config value
cw = ex(me, [R.ent("S1", "p", 10)], [me], spec=True)
o = flt("observe", cw)
ok("observe: a DISABLED step without its config says why", o.get("found") is True and "config of this step is not on it yet" in o.get("reason", ""), o)
mp = spec_of(R.obj("a", prio=90, sid="S1"), requirement="REQUIRED", config={"k": "zq9-secret-value"})
o = flt("observe", ex(mp, [R.ent("S1", "p", 60)], [mp], spec=True))
ok("observe: another priority AND no config yet: both reasons are in the text (the priority one does not hide the config one)",
   "has priority 60 and this object declares 90" in o.get("reason", "") and "config of this step is not on it yet" in o.get("reason", ""), o)
o = flt("observe", ex(mp, [R.ent("S1", "p", 90)], [mp], spec=True))
ok("observe: the priority as declared: only the config reason", o.get("reason", "").startswith("the config of this step is not on it yet") and "priority" not in o.get("reason", ""), o)
cw = ex(me, [R.ent("S1", "p", 10, requirement="REQUIRED")], [me], spec=True)
o = flt("observe", cw)
ok("observe: a step that is on and has no config has no such reason", o.get("reason") == "", o)
ok("status never holds the declared config values", "zq9-secret-value" not in json.dumps({k: v for k, v in flt("observe", ex(me, [R.ent("S1", "p", 10)], [me], spec=True)).items() if k not in ("configValues",)}), None)

passes("one object", [("a", 10)], want_entries=1)
# the list of the older object does not show the newer one yet: it takes the newer one's step ("only"), and it settles afterwards
passes("stale list: the older object takes the newer one's step, then it settles", [("a", 10), ("b", 20)], listing=[R.ent("N1", "p", 20)],
       hidden={(0, "a"): ["b"]}, want_entries=2, want_prio={"a": 10, "b": 20})
passes("stale list on every pass of a but the last", [("a", 10), ("b", 20)], listing=[R.ent("N1", "p", 20)],
       hidden={(0, "a"): ["b"], (1, "a"): ["b"]}, want_entries=2, want_prio={"a": 10, "b": 20})
passes("one object, no priority", [("a", None)], want_entries=1)
passes("two, 10 and 20", [("a", 10), ("b", 20)], want_entries=2)
passes("two, no priority and 20", [("a", None), ("b", 20)], want_entries=1)
passes("two, 20 and no priority", [("b", 20), ("a", None)], want_entries=1)
passes("two, no priority at all", [("a", None), ("b", None)], want_entries=0)
passes("two, same priority", [("a", 10), ("b", 10)], want_entries=0)
passes("three, 10 20 30", [("a", 10), ("b", 20), ("c", 30)], want_entries=3)
passes("one object next to a step made by hand", [("a", None)], listing=[R.ent("H", "p", 5)], want_entries=1, want_ids={"a": "H"})
passes("restored: object with the priority of an existing step", [("a", 10)], listing=[R.ent("H", "p", 10)], want_entries=1, want_ids={"a": "H"})
passes("a Keycloak without priority in the listing: one object", [("a", 10)], reports=False, want_entries=1)
passes("a Keycloak without priority: two objects", [("a", 10), ("b", 20)], reports=False, want_entries=1)
passes("a Keycloak without priority: two objects, no priority", [("a", None), ("b", None)], reports=False, want_entries=0)

# delete
dl = it("delete", "del", R.ctx(b0, L2, [a1, b0], with_spec=False))
ok("delete: only the entry the key resolved", dl == [{"realm": "r1", "id": "B1"}], dl)
dl = it("delete", "del", R.ctx(b0, [R.ent("A1", "p", 10)], [a1, b0], with_spec=False))
ok("delete: never another object's step", dl == [], dl)
dl = it("delete", "del", R.ctx(a1, L2, [], peers=None, peers_error=[{"code": 403}], with_spec=False))
ok("delete: a failed list gives an empty iterator (the stage itself tests it)", dl == [], dl)
f = flt("delete", R.ctx(a1, L2, [], peers=None, peers_error=[{"code": 403}], with_spec=False))
ok("delete: a failed list holds the finalizer", isinstance(f, str) and "ERR" in f, f)
cd = R.ctx(a1, L2, [], peers=None, peers_error=[{"code": 403}], with_spec=False); cd.pop("list")
ok("delete: a gone flow is a no-op", flt("delete", cd) == {}, flt("delete", cd))
print("\n%d FAIL" % (F + R.main()))
sys.exit(F + R.FAILS)
