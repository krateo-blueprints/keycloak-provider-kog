#!/usr/bin/env python3
"""CI gate: every findby query parameter is mapped explicitly (oasgen-provider 1.9.0).

oasgen-provider / rest-dynamic-controller 1.9.0 stops filling a findby verb's query parameters from the spec field of
the same name. It does so SILENTLY: the findby request is sent without the filter (a KeycloakUser would adopt the
first user of the first page). A findby query parameter is only safe when one of these covers it:
  - excludedSpecFields lists it,
  - an `inQuery` requestFieldMapping on the findby verb names it,
  - a static `queries` entry on the verb names it,
  - a configurationFields entry (in: query) names it.
And an `inQuery` mapping must read the parameter's OWN field (`spec.<same name>`): sourcing it from another field
removes the parameter's property from the generated CRD and the apiserver prunes it from CRs silently.

Usage:
  check-findby-query-mapped.py                      render the chart (stamped copy, --kube-version 1.36.0) and check it
  check-findby-query-mapped.py RENDERED.yaml        check an already rendered file
  check-findby-query-mapped.py RENDERED.yaml ASSETS check it against another assets directory
Always runs its self-test first: a render with one mapping removed, and one with a mapping sourced from another
field, must be REJECTED, and the unmodified render must pass.
"""
import copy, os, shutil, subprocess, sys, tempfile
import yaml

CHART = "helm/keycloak-config-kog"


def render():
    work = tempfile.mkdtemp(prefix="findby-")
    try:
        dst = os.path.join(work, "c")
        shutil.copytree(CHART, dst)
        cy = os.path.join(dst, "Chart.yaml")
        with open(cy) as f:
            stamped = f.read().replace("CHART_VERSION", "0.0.0-ci")
        with open(cy, "w") as f:
            f.write(stamped)
        p = subprocess.run(["helm", "template", "t", dst, "--kube-version", "1.36.0"], capture_output=True, text=True)
        if p.returncode != 0:
            sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
        return [d for d in yaml.safe_load_all(p.stdout) if d]
    finally:
        shutil.rmtree(work, ignore_errors=True)


def check(docs, assets):
    """Returns (errors, number of findby query parameters examined)."""
    errors, examined = [], 0
    for rd in (d for d in docs if d.get("kind") == "RestDefinition"):
        res = rd["spec"]["resource"]
        kind = res["kind"]
        oas = yaml.safe_load(open(os.path.join(assets, rd["spec"]["oasPath"].rsplit("/", 1)[1])))
        excluded = set(res.get("excludedSpecFields") or [])
        cfg = {c["fromOpenAPI"]["name"] for c in res.get("configurationFields") or [] if c["fromOpenAPI"].get("in") == "query"}
        for v in res.get("verbsDescription") or []:
            if v["action"] != "findby":
                continue
            item = oas["paths"].get(v["path"])
            if item is None:
                errors.append(f"{kind}: findby path {v['path']} is not in its asset")
                continue
            params = list(item.get("parameters") or []) + list(item.get(v["method"].lower(), {}).get("parameters") or [])
            params = [oas["components"]["parameters"][p["$ref"].split("/")[-1]] if "$ref" in p else p for p in params]
            mapped = {m["inQuery"]: m.get("inCustomResource") for m in v.get("requestFieldMapping") or [] if m.get("inQuery")}
            q0 = v.get("queries") or {}
            static = set(q0) if isinstance(q0, dict) else {q.get("name") for q in q0 if isinstance(q, dict)}
            for name in (p["name"] for p in params if p.get("in") == "query"):
                examined += 1
                if not (name in excluded or name in mapped or name in static or name in cfg):
                    errors.append(f"{kind}: findby {v['method']} {v['path']} query parameter `{name}` is not covered by "
                                  f"excludedSpecFields, an inQuery requestFieldMapping, static queries or configurationFields: "
                                  f"oasgen 1.9.0 sends the request WITHOUT this filter. Add `requestFieldMapping: [{{inQuery: {name}, "
                                  f"inCustomResource: spec.{name}}}]` to the findby verb. These mappings look redundant and must NOT be "
                                  f"simplified away: they exist because oasgen 1.9.0 removed findby auto-fill from same-named spec fields")
            for name, src in mapped.items():
                if src != f"spec.{name}":
                    errors.append(f"{kind}: findby inQuery `{name}` is sourced from `{src}`, it must be `spec.{name}` "
                                  f"(another source drops the property from the generated CRD). Do not simplify these mappings away: oasgen 1.9.0 "
                                  f"removed findby auto-fill from same-named spec fields")
    return errors, examined


def mutate(docs, drop=None, resource=None):
    """A copy where every inQuery mapping of `resource` is removed (drop='remove') or sourced from another field."""
    docs = copy.deepcopy(docs)
    for rd in docs:
        if rd.get("kind") != "RestDefinition" or rd["spec"]["resource"]["kind"] != resource:
            continue
        for v in rd["spec"]["resource"]["verbsDescription"]:
            if v["action"] != "findby":
                continue
            if drop == "remove":
                v.pop("requestFieldMapping", None)
            else:
                for m in v.get("requestFieldMapping") or []:
                    m["inCustomResource"] = "spec.realm"
    return docs


def selftest(docs, assets):
    errs, n = check(docs, assets)
    if errs or n == 0:
        sys.exit(f"::error::self-test: the unmodified render must pass with parameters examined (errors={errs}, examined={n})")
    for kind in ("KeycloakUser", "KeycloakClientEnablement", "KeycloakClientRegistrationPolicy", "KeycloakDefaultClientRegistrationPolicy"):
        for how in ("remove", "other-field"):
            errs, _ = check(mutate(docs, how, kind), assets)
            if not any(e.startswith(kind + ":") for e in errs):
                sys.exit(f"::error::self-test: a render with {kind}'s findby mapping ({how}) was NOT rejected; the gate cannot see this defect")
    print("self-test: the unmodified render passes; removing or re-sourcing a mapping is rejected for each of the four kinds.")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
    else:
        docs = render()
    assets = sys.argv[2] if len(sys.argv) > 2 else os.path.join(CHART, "assets")
    errors, n = check(docs, assets)
    if errors:
        print(f"Checked {n} findby query parameter(s).")
        for e in errors:
            print(f"::error::{e}")
        sys.exit(1)
    selftest(docs, assets)
    print(f"Checked {n} findby query parameter(s) of {sum(1 for d in docs if d.get('kind') == 'RestDefinition')} RestDefinition(s).")
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1 if errors else 0)
