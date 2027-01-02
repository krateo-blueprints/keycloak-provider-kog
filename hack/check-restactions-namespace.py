#!/usr/bin/env python3
"""CI gate: with snowplow.restActionsNamespace set, every RESTAction of the chart and everything that points at one is in that namespace.

WHY. A kind's controller finds its RESTActions through the *ApiRef fields of the RestDefinition and may `get` them through a Role next to
them. One that stays behind in the release namespace leaves its kind without a working call, and nothing says so at install.

WHAT. The chart is rendered with every restDefinition switched on:
  - value set: each RESTAction, each *ApiRef and each Role/RoleBinding for restactions is in that namespace and nothing else is; each *ApiRef
    names a RESTAction that is rendered, and each RESTAction is named by one; each Role gives `get` on exactly the RESTActions of ONE
    RestDefinition, by name, and is bound to exactly the identity (authn ServiceAccount CR) of that kind's controller; each endpointRef, like
    the endpoint Secret's ExternalSecret, stays in the release namespace.
  - value empty, and value = the release namespace: the same text, and no object names another namespace for a RESTAction.
SELF-TEST. Each RESTAction, *ApiRef, Role and RoleBinding is put back into the release namespace, one at a time, and other faults are planted: the
same check must find every one of them.

Usage: check-restactions-namespace.py [chart-dir]. Needs helm and pyyaml; no cluster.
"""
import copy
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/keycloak-config-kog")
REL, OWN = "kogns", "kog-queries"
REFS = ("observeApiRef", "createApiRef", "updateApiRef", "deleteApiRef")


def render(tmp, **snowplow):
    defs = yaml.safe_load((CHART / "values.yaml").read_text())["restDefinitions"]
    f = Path(tmp) / "values.yaml"
    f.write_text(json.dumps({"restDefinitions": {k: {"enabled": True} for k in defs}, "snowplow": snowplow}))
    r = subprocess.run(["helm", "template", "kog", str(Path(tmp) / "chart"), "-n", REL, "-f", str(f)], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAIL render {snowplow}: {r.stderr.strip()}")
    return r.stdout


def ns(d):
    return d["metadata"].get("namespace", REL)


def about_restactions(d):
    return d["kind"] in ("Role", "ClusterRole") and any("restactions" in r.get("resources", []) for r in d.get("rules") or [])


def check(docs, want):
    """Every complaint about a rendered chart whose RESTActions should be in namespace `want`."""
    bad = []
    actions = {(ns(d), d["metadata"]["name"]): d for d in docs if d["kind"] == "RESTAction"}
    accounts = {d["metadata"]["name"] for d in docs if d["kind"] == "ServiceAccount" and d["apiVersion"].startswith("serviceaccount.authn")}
    named, owner = set(), {}
    for (n, name), d in actions.items():
        if n != want:
            bad.append(f"RESTAction {name} is in {n}")
        for stage in d["spec"]["api"]:
            ref = stage.get("endpointRef")
            if ref and ref.get("namespace") != REL:
                bad.append(f"RESTAction {name}, stage {stage['name']}: endpointRef is in {ref.get('namespace')}")
    for d in docs:
        if d["kind"] != "RestDefinition":
            continue
        res = d["spec"]["resource"]
        unknown = [k for k in res if k.endswith("ApiRef") and k not in REFS]
        if unknown:
            bad.append(f"RestDefinition {d['metadata']['name']}: {unknown} is not known to this check")
        for field in REFS:
            ref = res.get(field)
            if not ref:
                continue
            if ref.get("namespace") != want:
                bad.append(f"RestDefinition {d['metadata']['name']}: {field} names namespace {ref.get('namespace')}")
            if (ref.get("namespace"), ref["name"]) not in actions:
                bad.append(f"RestDefinition {d['metadata']['name']}: {field} names a RESTAction that is not rendered")
            named.add(ref["name"])
            owner.setdefault(f"{res['kind'].lower()}s-{d['spec']['resourceGroup']}-v1alpha1", set()).add(ref["name"])
    for _, name in actions:
        if name not in named:
            bad.append(f"RESTAction {name} is named by no RestDefinition")
    roles = [d for d in docs if about_restactions(d)]
    served = []
    for role in roles:
        name = role["metadata"]["name"]
        if role["kind"] != "Role" or ns(role) != want:
            bad.append(f"{role['kind']} {name} for restactions is in {ns(role)}")
        rules = role["rules"]
        if len(rules) != 1 or rules[0]["verbs"] != ["get"] or not rules[0].get("resourceNames"):
            bad.append(f"Role {name} gives more than get on named RESTActions")
        bound = [b for b in docs if b["kind"] == "RoleBinding" and b["roleRef"]["name"] == name]
        if len(bound) != 1 or ns(bound[0]) != want:
            bad.append(f"Role {name} is bound in {[ns(b) for b in bound]}")
        granted = set(rules[0].get("resourceNames") or [])
        whose = [sa for sa, names in owner.items() if names == granted]
        if len(whose) != 1:
            bad.append(f"Role {name} does not name exactly the RESTActions of one RestDefinition")
            continue
        served += whose
        if want != REL:
            subjects = [(s["kind"], s["name"]) for b in bound for s in b["subjects"]]
            if subjects != [("User", whose[0])] or whose[0] not in accounts:
                bad.append(f"Role {name} is bound to {subjects}, not to its own controller's identity only")
    if sorted(served) != sorted(owner):
        bad.append(f"no Role for the RESTActions of {sorted(set(owner) - set(served))}")
    if want != REL:
        mine = {id(d) for d in roles} | {id(d) for d in actions.values()}
        names = {r["metadata"]["name"] for r in roles}
        for d in docs:
            if ns(d) == want and id(d) not in mine and not (d["kind"] == "RoleBinding" and d["roleRef"]["name"] in names):
                bad.append(f"{d['kind']} {d['metadata']['name']} is in {want} too")
    return bad, len(actions), sum(bool(d["spec"]["resource"].get(f)) for d in docs if d["kind"] == "RestDefinition" for f in REFS), len(roles)


def faults(docs):
    """(what, docs with that one fault), for every object that has to move and for the other rules of check()."""
    def planted(i, change):
        out = copy.deepcopy(docs)
        change(out[i])
        return out
    role_names = {d["metadata"]["name"] for d in docs if about_restactions(d)}
    first = {}
    for i, d in enumerate(docs):
        name = f"{d['kind']} {d['metadata']['name']}"
        moved = d["kind"] == "RESTAction" or about_restactions(d) or (d["kind"] == "RoleBinding" and d["roleRef"]["name"] in role_names)
        if moved:
            yield f"{name} left behind", planted(i, lambda x: x["metadata"].update(namespace=REL))
            first.setdefault(d["kind"], i)
        if d["kind"] == "RestDefinition":
            for f in REFS:
                if d["spec"]["resource"].get(f):
                    yield f"{name}: {f} left behind", planted(i, lambda x, f=f: x["spec"]["resource"][f].update(namespace=REL))
        if d["kind"] == "ExternalSecret":
            first.setdefault("ExternalSecret", i)
    yield "a RoleBinding to the shared group", planted(first["RoleBinding"], lambda x: x.update(subjects=[{"kind": "Group", "name": "krateo:rdc"}]))
    yield "a Role without names", planted(first["Role"], lambda x: x["rules"][0].pop("resourceNames"))
    yield "an endpointRef that moved too", planted(first["RESTAction"], lambda x: next(
        s for s in x["spec"]["api"] if s.get("endpointRef"))["endpointRef"].update(namespace=OWN))
    yield "an ExternalSecret that moved too", planted(first["ExternalSecret"], lambda x: x["metadata"].update(namespace=OWN))
    yield "a RESTAction nobody names", docs + [dict(copy.deepcopy(docs[first["RESTAction"]]), metadata={"name": "extra", "namespace": OWN})]


def main():
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["cp", "-R", str(CHART), f"{tmp}/chart"], check=True)
        c = Path(tmp) / "chart" / "Chart.yaml"
        c.write_text(re.sub(r"CHART_VERSION", "0.0.0-check", c.read_text()))
        own, unset, same = render(tmp, restActionsNamespace=OWN), render(tmp), render(tmp, restActionsNamespace=REL)
    parse = lambda text: [d for d in yaml.safe_load_all(text) if d]
    failed = 0
    for what, text, want in (("value set", own, OWN), ("value empty", unset, REL)):
        bad, actions, refs, roles = check(parse(text), want)
        if not actions or not refs or not roles:
            bad.append("nothing was checked")
        print(f"{'FAIL' if bad else 'PASS'} {what}: {actions} RESTActions, {refs} references, {roles} Roles in {want}")
        for b in bad:
            print(f"     {b}")
        failed += bool(bad)
    if unset != same:
        print("FAIL the release namespace as the value does not render the same as an empty value"); failed += 1
    else:
        print("PASS the release namespace as the value renders the same as an empty value")
    n = missed = 0
    for what, docs in faults(parse(own)):
        n += 1
        if not check(docs, OWN)[0]:
            print(f"FAIL self-test: not found: {what}"); missed += 1
    print(f"{'FAIL' if missed or not n else 'PASS'} self-test: {n - missed} of {n} planted faults found")
    sys.exit(1 if failed or missed or not n else 0)


main()
