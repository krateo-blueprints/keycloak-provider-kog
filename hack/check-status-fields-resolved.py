#!/usr/bin/env python3
"""Ask oasgen-provider itself whether every status field of every RestDefinition the chart installs resolves.

oasgen types the generated status from the response schema of the observe source. A declared status field
(an identifier or an additionalStatusFields entry) that is NOT found there is generated as `type: string`
anyway and reported only as StatusFieldsResolved=False on the RestDefinition, which leaves Ready=True, so the
defect is invisible on a healthy-looking install. hack/validate-chart.py re-implements part of the lookup; this
check does not: it POSTs the rendered RestDefinitions and their OAS documents to oasgen's own render service
(cmd/oasgen-render, the code path the controller runs) and fails on every finding with code StatusFieldNotFound,
the code behind that condition.

It fails on CELRuleDropped too: an x-kubernetes-validations rule of the OAS document that the API server would refuse (it does
not compile, or its estimated cost is over the budget) is left out of the CRD with a warning, and the RestDefinition stays Ready.

Usage: check-status-fields-resolved.py <rendered-manifests.yaml> <oasgen-render-url>
       check-status-fields-resolved.py --selftest <oasgen-render-url>

--selftest is the negative control: it sends a RestDefinition that declares a field its response schema lacks, and one with a rule that
does not compile, and fails unless the render service reports both. A check that cannot fail proves nothing.
"""
import json
import sys
import urllib.request

import yaml

CODES = ("StatusFieldNotFound", "CELRuleDropped")


def render(url, rds, oas):
    req = urllib.request.Request(url.rstrip("/") + "/render", data=json.dumps({"restDefinitions": rds, "oas": oas}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.load(r)


def configmap_documents(docs):
    """oasPath (spelled as each RestDefinition spells it) -> document text, from the rendered ConfigMaps.

    A rendered ConfigMap may carry no namespace (helm template leaves it to the release), while oasPath names
    one, so the document is matched on ConfigMap name and key. A path that matches nothing is left out, and
    oasgen then reports it as OASDocumentMissing, which verdict() refuses.
    """
    cms = {(d["metadata"]["name"], key): text
           for d in docs if d.get("kind") == "ConfigMap" for key, text in (d.get("data") or {}).items()}
    out = {}
    for d in docs:
        if d.get("kind") != "RestDefinition":
            continue
        path = d["spec"].get("oasPath", "")
        if path.startswith("configmap://"):
            try:
                _ns, name, key = path[len("configmap://"):].split("/", 2)
            except ValueError:
                continue
            if (name, key) in cms:
                out[path] = cms[(name, key)]
    return out


def verdict(resp, n_rds):
    """Return (errors, summary). Findings with other codes than CODES are not this check's business."""
    errors = [f"{p['restDefinition']}: {p['field']}: {p['message']}" for p in resp["errors"] if p.get("code") in CODES]
    # Anything that stopped a RestDefinition from being generated at all means its fields were never checked.
    errors += [f"{p['restDefinition']}: not checked, {p['code']}: {p['message']}" for p in resp["errors"]
               if p.get("severity") == "error"]
    if len(resp["crds"]) < n_rds:
        errors.append(f"oasgen generated {len(resp['crds'])} CRD(s) for {n_rds} RestDefinition(s): the check did not see them all")
    return errors


def selftest(url):
    oas = {"configmap://ns/cm/x.yaml": yaml.safe_dump({
        "openapi": "3.0.3", "info": {"title": "t", "version": "1"},
        "paths": {"/x/{id}": {"get": {"operationId": "getX", "parameters": [{"name": "id", "in": "path", "required": True, "schema": {"type": "string"}}],
                                      "responses": {"200": {"description": "ok", "content": {"application/json": {"schema": {
                                          "type": "object", "properties": {"id": {"type": "string"}, "name": {"type": "string"}}}}}}}}}}})}

    def rd(fields):
        return {"apiVersion": "ogen.krateo.io/v1alpha1", "kind": "RestDefinition", "metadata": {"name": "st", "namespace": "ns"},
                "spec": {"oasPath": "configmap://ns/cm/x.yaml", "resourceGroup": "t.example.io",
                         "resource": {"kind": "St", "identifiers": ["id"], "additionalStatusFields": fields,
                                      "verbsDescription": [{"action": "get", "method": "GET", "path": "/x/{id}"}]}}}
    errors = []
    ok = verdict(render(url, [rd(["name"])], oas), 1)
    if ok:
        errors.append(f"self-test: a resolvable status field was refused: {ok}")
    bad = verdict(render(url, [rd(["name", "notInTheResponse"])], oas), 1)
    if not any("notInTheResponse" in e for e in bad):
        errors.append("self-test: the check ACCEPTS a status field absent from the response schema, so its silence means nothing")
    else:
        print(f"self-test: accepted a resolvable field and refused an unresolvable one ({bad[0][:110]}...)")
    doc = yaml.safe_load(oas["configmap://ns/cm/x.yaml"])
    name = {"type": "string", "x-kubernetes-validations": [{"rule": "self.size() > 0"}]}
    doc["paths"]["/x"] = {"post": {"operationId": "createX", "responses": {"201": {"description": "ok"}}, "requestBody": {"content": {
        "application/json": {"schema": {"type": "object", "properties": {"name": name}}}}}}}
    st = rd(["name"])
    st["spec"]["resource"]["verbsDescription"].append({"action": "create", "method": "POST", "path": "/x"})
    for rule, dropped in (("self.size() > 0", False), ("self.noSuchField == 1", True)):
        name["x-kubernetes-validations"][0]["rule"] = rule
        found = verdict(render(url, [st], {"configmap://ns/cm/x.yaml": yaml.safe_dump(doc)}), 1)
        if bool(found) != dropped:
            errors.append(f"self-test: the rule {rule!r} should {'' if dropped else 'not '}be reported as dropped, got {found}")
        else:
            print(f"self-test: the rule {rule!r} is {'reported as dropped' if dropped else 'kept'}")
    return errors


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--selftest":
        errors = selftest(sys.argv[2])
    elif len(sys.argv) == 3:
        with open(sys.argv[1]) as f:
            docs = [d for d in yaml.safe_load_all(f) if isinstance(d, dict)]
        rds = [d for d in docs if d.get("kind") == "RestDefinition"]
        if not rds:
            print("::error::the rendered chart has no RestDefinition: the check would pass on nothing")
            return 1
        resp = render(sys.argv[2], rds, configmap_documents(docs))
        errors = verdict(resp, len(rds))
        print(f"Checked {len(rds)} RestDefinition(s); oasgen generated {len(resp['crds'])} CRD(s); "
              f"{len(errors)} finding(s) (unresolved status field, dropped rule).")
    else:
        print(__doc__)
        return 2
    for e in errors:
        print(f"::error::{e}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
