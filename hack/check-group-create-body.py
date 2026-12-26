#!/usr/bin/env python3
"""The create body of a KeycloakGroup must not carry `id`; the update and read schemas keep it.

WHY: rest-dynamic-controller fills a create body from the spec and from the status, for every field the create schema has.
When POST /groups shares GroupRepresentation (which has `id`) with PUT and GET, a group that was deleted in Keycloak is
created again with its old status.id in the body. The create body carries no `id`: Keycloak reads an id in a top-level
create as moving an existing group.

WHAT: POST /groups uses GroupCreateRepresentation, which has no `id` anywhere in its properties; PUT and GET /groups/{id}
use GroupRepresentation, which keeps `id`; and the two have the same required list and the same other properties,
deep-equal. rd-group.yaml still lists `id` under additionalStatusFields and excludedSpecFields. Exit 1 on any difference.

`--selftest` runs the check over a broken copy (a create schema that carries `id`, and one that lost a property) and
requires both to fail: a check that cannot fail proves nothing.
"""
import copy
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ASSET = ROOT / "helm/keycloak-config-kog/assets/group.yaml"
RD = ROOT / "helm/keycloak-config-kog/templates/rd-group.yaml"


def ref(op):
    return op["requestBody"]["content"]["application/json"]["schema"]["$ref"].split("/")[-1]


def check(doc, rd):
    errs = []
    schemas, paths = doc["components"]["schemas"], doc["paths"]
    post = ref(paths["/admin/realms/{realm}/groups"]["post"])
    put = ref(paths["/admin/realms/{realm}/groups/{id}"]["put"])
    if post != "GroupCreateRepresentation":
        errs.append(f"POST /groups must use GroupCreateRepresentation, uses {post}")
    if put != "GroupRepresentation":
        errs.append(f"PUT /groups/{{id}} must use GroupRepresentation, uses {put}")
    create = schemas.get("GroupCreateRepresentation")
    update = schemas.get("GroupRepresentation")
    if create is None or update is None:
        return errs + ["GroupCreateRepresentation or GroupRepresentation is missing"]
    cp, up = create["properties"], update["properties"]
    if "id" in cp:
        errs.append("the create schema carries `id`: the old status.id would be sent in the create body")
    if "id" not in up:
        errs.append("GroupRepresentation lost `id`: status.id could not be filled")
    if create.get("required") != update.get("required"):
        errs.append(f"required differs: create {create.get('required')} update {update.get('required')}")
    for name in sorted((set(cp) | set(up)) - {"id"}):
        if name not in cp:
            errs.append(f"property {name} is in GroupRepresentation only")
        elif name not in up:
            errs.append(f"property {name} is in GroupCreateRepresentation only")
        elif cp[name] != up[name]:
            errs.append(f"property {name} differs between the two schemas")
    for key in ("additionalStatusFields", "excludedSpecFields"):
        if not re.search(rf"^    {key}:\n      - id\s*$", rd, re.M):
            errs.append(f"rd-group.yaml does not list `id` under {key}")
    return errs


def main():
    doc = yaml.safe_load(ASSET.read_text())
    rd = RD.read_text()
    if "--selftest" in sys.argv:
        bad1 = copy.deepcopy(doc)
        bad1["components"]["schemas"]["GroupCreateRepresentation"]["properties"]["id"] = {"type": "string"}
        bad2 = copy.deepcopy(doc)
        del bad2["components"]["schemas"]["GroupCreateRepresentation"]["properties"]["realmRoles"]
        bad3 = copy.deepcopy(doc)
        bad3["paths"]["/admin/realms/{realm}/groups"]["post"]["requestBody"]["content"]["application/json"]["schema"]["$ref"] = "#/components/schemas/GroupRepresentation"
        for name, d in (("id in the create schema", bad1), ("a lost property", bad2), ("POST back on the shared schema", bad3)):
            if not check(d, rd):
                print(f"FAIL selftest: the check passed a broken copy ({name})")
                return 1
        if check(doc, rd):
            print("FAIL selftest: the real files do not pass")
            return 1
        print("ok: selftest, three broken copies fail and the real files pass")
        return 0
    errs = check(doc, rd)
    for e in errs:
        print("FAIL", e)
    if errs:
        return 1
    print(f"ok: POST /groups body has no `id` ({len(doc['components']['schemas']['GroupCreateRepresentation']['properties'])} properties); PUT and GET keep it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
