#!/usr/bin/env python3
"""Offline cases for the key of a KeycloakAuthenticationExecution (jq define `keycloak-config-kog.executionKey`).

No cluster: the define is cut out of helm/keycloak-config-kog/templates/_helpers.tpl and run with jq over fixtures that stand for
the listing of the parent flow and the list of the other objects. Takes seconds.   tests/execution-key/run.py
Exit status: number of FAIL lines.
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TPL = open(os.path.join(ROOT, "helm/keycloak-config-kog/templates/_helpers.tpl")).read()
m = re.search(r'\{\{- define "keycloak-config-kog\.executionKey" -\}\}\n(.*?)\n\{\{- end -\}\}', TPL, re.S)
DEF = m.group(1)

REALM, FLOW, CFG = "r1", "f1", {"name": "cfg", "namespace": "ns"}


def ent(i, prov, prio, level=0, **kw):
    e = {"id": i, "providerId": prov, "priority": prio, "level": level, "index": 0, "requirement": "DISABLED"}
    e.update(kw)
    return e


def obj(name, prov="p", prio=None, sid=None, ts="2026-01-01T00:00:00Z", ns="ns", cfg=CFG, realm=REALM, flow=FLOW, sub=False):
    spec = {"configurationRef": cfg, "realm": realm, "flowAlias": flow, "provider": prov, "subFlow": sub}
    if prio is not None:
        spec["priority"] = prio
    o = {"metadata": {"name": name, "namespace": ns, "creationTimestamp": ts}, "spec": spec}
    if sid is not None:
        o["status"] = {"id": sid}
    return o


def ctx(me, listing, objs, prov="p", with_spec=True, peers_error=None, peers="ok", sub=False, alias=""):
    c = {"name": me["metadata"]["name"], "namespace": me["metadata"]["namespace"], "realm": REALM, "flowAlias": FLOW,
         "provider": prov, "alias": alias, "subFlow": sub, "list": listing}
    if with_spec:
        c["spec"] = me["spec"]
    if peers == "ok":
        c["peers"] = {"items": objs}
    elif peers_error:
        c["peersError"] = peers_error
    return c


def key(c):
    out = subprocess.run(["jq", "-c", DEF + "\nxkey(.list)"], input=json.dumps(c), capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit("jq: " + out.stderr)
    return json.loads(out.stdout)


FAILS = 0


def check(name, got, **want):
    global FAILS
    bad = []
    for k, v in want.items():
        g = got["e"]["id"] if k == "eid" and got["e"] else (None if k == "eid" else got.get(k))
        if k == "conflict_has":
            g = v if v in got["conflict"] else got["conflict"]
            k, v = "conflict contains", v
        if g != v:
            bad.append("%s: want %r got %r" % (k, v, g))
    print(("PASS  " if not bad else "FAIL  ") + name + ("" if not bad else "  " + "; ".join(bad) + "  full=" + json.dumps(got)))
    FAILS += bool(bad)


def case(name, me, listing, others, **want):
    check(name, key(ctx(me, listing, [me] + others if me else others)), **want)


def main():
    global FAILS
    L2 = [ent("A1", "p", 10), ent("B1", "p", 20)]
    # R1: my status.id names an entry of this flow
    a = obj("a", prio=10, sid="A1")
    case("R1 id wins whatever its priority", obj("a", prio=15, sid="A1"), L2, [obj("b", prio=20, sid="B1")], eid="A1", how="id")
    # T1: two objects at once, different priorities, nobody has an id yet: each takes its own by priority
    a0, b0 = obj("a", prio=10), obj("b", prio=20)
    check("T1 a finds its own by priority", key(ctx(a0, L2, [a0, b0])), eid="A1", how="priority")
    check("T1 b finds its own by priority", key(ctx(b0, L2, [a0, b0])), eid="B1", how="priority")
    # T2: one after the other: a has an id, b has none yet
    a1 = obj("a", prio=10, sid="A1")
    check("T2 b does not take a's step", key(ctx(b0, [ent("A1", "p", 10)], [a1, b0])), eid=None, how="none", conflict="")
    check("T2 b takes its own when created", key(ctx(b0, L2, [a1, b0])), eid="B1", how="priority")
    # T3: priority changed to a free value: still mine by id
    check("T3 changed to a free value stays mine", key(ctx(obj("a", prio=30, sid="A1"), L2, [obj("a", prio=30, sid="A1"), obj("b", prio=20, sid="B1")])), eid="A1", how="id", conflict="")
    # T4: priority changed to the one the other holds: mine, but the conflict is named
    t4 = obj("a", prio=20, sid="A1")
    check("T4 value held by the other is refused with its name", key(ctx(t4, L2, [t4, obj("b", prio=20, sid="B1")])), eid="A1", conflict_has="ns/b")
    # T5 / T6 / T7
    check("T6 step gone by hand: nothing to take, it is created", key(ctx(a1, [ent("B1", "p", 20)], [a1, obj("b", prio=20, sid="B1")])), eid=None, how="none", conflict="")
    check("T7 outdated id of a recreated step: priority finds the new one", key(ctx(obj("a", prio=10, sid="OLD"), [ent("A9", "p", 10), ent("B1", "p", 20)], [obj("a", prio=10, sid="OLD"), obj("b", prio=20, sid="B1")])), eid="A9", how="priority")
    # T8: restored without status
    t8 = obj("a", prio=10)
    check("T8 restored without status is adopted", key(ctx(t8, [ent("A1", "p", 10)], [t8])), eid="A1", how="priority")
    # T9: 0.31.0 flow: one object per step, status.id as written then
    t9 = obj("a", prio=10, sid="A1")
    check("T9 the id of 0.31.0 stays", key(ctx(t9, [ent("A1", "p", 10)], [t9])), eid="A1", how="id")
    # T10: 0.31.0 conflict state: two objects of one provider, ids flipping: one id, two claimants -> oldest owns
    x = obj("x", prio=10, sid="S", ts="2026-01-01T00:00:00Z")
    y = obj("y", prio=20, sid="S", ts="2026-01-02T00:00:00Z")
    check("T10 older claimant of one id owns it", key(ctx(x, [ent("S", "p", 11)], [x, y])), eid="S", how="id")
    check("T10 younger claimant does not take it", key(ctx(y, [ent("S", "p", 11)], [x, y])), eid=None, how="none")
    # T11
    c1, c2 = obj("c1", prio=10), obj("c2", prio=10)
    check("T11 same provider same priority", key(ctx(c1, [], [c1, c2])), eid=None, conflict_has="ns/c2")
    d1, d2 = obj("d1"), obj("d2")
    check("T11 same provider no priority", key(ctx(d1, [], [d1, d2])), eid=None, conflict_has="declares no priority")
    # T14: A has just created its step (priority 10, id not yet written); B (priority 20) does not touch it
    b14 = obj("b", prio=20)
    check("T14 B does not touch A's fresh step", key(ctx(b14, [ent("A1", "p", 10)], [obj("a", prio=10), b14])), eid=None, how="none", conflict="")
    # T15: same realm and flow names under another configuration have no influence
    other = obj("o", prio=10, sid="A1", cfg={"name": "other", "namespace": "ns"})
    me15 = obj("a", prio=10)
    check("T15 other configuration: not a rival", key(ctx(me15, [ent("A1", "p", 10)], [me15, other])), eid="A1", how="priority", conflict="")
    check("T15 other configuration: its id is not a claim on mine", key(ctx(obj("a", prio=12), [ent("A1", "p", 10)], [obj("a", prio=12), other])), eid="A1", how="only")
    # T16: two unowned steps, same provider and priority: lower index, no third, the other is named
    me16 = obj("a", prio=10)
    check("T16 lower index, surplus named", key(ctx(me16, [ent("E1", "p", 10), ent("E2", "p", 10)], [me16])), eid="E1", how="priority", surplus=["E2"])
    # R3
    me3 = obj("a", prio=40)
    check("R3 only object takes the only unowned step", key(ctx(me3, [ent("H", "p", 5)], [me3])), eid="H", how="only")
    check("R3 with another object it creates", key(ctx(me3, [ent("H", "p", 5)], [me3, obj("b", prio=50)])), eid=None, how="none", conflict="")
    check("R3 two unowned, priority set and unmatched: create", key(ctx(me3, [ent("H", "p", 5), ent("I", "p", 6)], [me3])), eid=None, how="none", conflict="")
    check("R3 two unowned, no priority: named conflict", key(ctx(obj("a"), [ent("H", "p", 5), ent("I", "p", 6)], [obj("a")])), eid=None, conflict_has="no object owns")
    # an entry that carries another object's id is never mine
    check("owned entry is never taken by priority", key(ctx(b0, [ent("A1", "p", 20)], [obj("a", prio=10, sid="A1"), b0])), eid=None, how="none")
    # a stale id of another flow owns nothing
    check("id not in this flow owns nothing", key(ctx(t8, [ent("A1", "p", 10)], [t8, obj("z", prio=99, sid="ELSEWHERE")])), eid="A1", how="priority", conflict="")
    # other providers and nested entries do not count
    check("other provider and level>0 are not candidates", key(ctx(t8, [ent("Q", "q", 10), ent("N", "p", 10, level=1), ent("A1", "p", 10)], [t8])), eid="A1")
    # fail closed
    check("peers failed: unknown", key(ctx(t8, [ent("A1", "p", 10)], [], peers=None, peers_error=[{"code": 403, "message": "forbidden"}])), unknown=True, why="403 forbidden", eid=None, how="none")
    check("peers not a list: unknown", key(ctx(t8, [ent("A1", "p", 10)], [], peers=None)), unknown=True, why="no list was returned", eid=None, how="none")
    check("observe without spec and absent from the list: unknown", key(ctx(t8, [ent("A1", "p", 10)], [], with_spec=False)), unknown=True, eid=None, how="none")
    check("observe without spec finds itself in the list", key(ctx(a1, [ent("A1", "p", 10)], [a1], with_spec=False)), eid="A1", how="id", unknown=False)
    # peers as an iterator result (array of one)
    cc = ctx(a1, [ent("A1", "p", 10)], [a1]); cc["peers"] = [cc["peers"]]
    check("peers wrapped in an array", key(cc), eid="A1", unknown=False)
    # sub-flows: by display name, no peers needed
    sf = {"id": "F1", "authenticationFlow": True, "displayName": "sub", "level": 0, "priority": 10}
    check("sub-flow by name, no peers", key(ctx(a1, [sf, ent("A1", "p", 10)], [], peers=None, sub=True, alias="sub")), eid="F1", how="name", unknown=False)
    # the object is found in the list by uid (a name can be reused), and the request carries it
    u = obj("a", prio=10, sid="A1"); u["metadata"]["uid"] = "U1"
    imp = obj("a", prio=10, sid="ZZ", ns="ns"); imp["metadata"]["uid"] = "U2"
    c = ctx(u, [ent("A1", "p", 10)], [imp, u], with_spec=False); c["uid"] = "U1"
    check("self is found by uid, not by name", key(c), eid="A1", how="id")
    print("\n%d FAIL" % FAILS)
    return FAILS


if __name__ == "__main__":
    sys.exit(main())
