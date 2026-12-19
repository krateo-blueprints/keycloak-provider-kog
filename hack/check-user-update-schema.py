#!/usr/bin/env python3
"""KeycloakUser.enabled, requiredActions and attributes are create-only: the update body must be the create body minus them, with compareScope updatable.

WHY: `enabled` is sent on create and then left alone, so identity-lifecycle can deactivate a leaver without this
chart's controller re-enabling the account (krateo-blueprints/keycloak-provider-kog#111). The mechanism is the
stack's own and has two halves that fail silently if either drifts:
  - assets/user.yaml declares the PUT body (UserUpdateRepresentation) WITHOUT `enabled`, so rest-dynamic-controller has
    nowhere to send it and `compareScope: updatable` leaves it out of the drift comparison;
  - templates/rd-user.yaml sets `compareScope: updatable`. Without it the field stays compared and is reverted at every
    poll; with it but a copy of the create schema as the update body, `enabled` is compared and re-sent again.
The update schema is a hand-kept copy of the create schema, so a property added to one and not the other would silently
become create-only or update-only. This check pins the copy.

WHAT: POST uses UserRepresentation and PUT uses UserUpdateRepresentation; the two have the same required list and the
same properties, each deep-equal, except `enabled` (only in the create schema, and described there as create-only);
and rd-user.yaml declares compareScope: updatable. Exit 1 on any difference.
"""
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ASSET = ROOT / "helm/keycloak-config-kog/assets/user.yaml"
RD = ROOT / "helm/keycloak-config-kog/templates/rd-user.yaml"
CREATE_ONLY = {"enabled", "requiredActions", "attributes"}


def ref(op):
    return op["requestBody"]["content"]["application/json"]["schema"]["$ref"].split("/")[-1]


def main():
    doc = yaml.safe_load(ASSET.read_text())
    schemas = doc["components"]["schemas"]
    paths = doc["paths"]
    errs = []
    post = ref(paths["/admin/realms/{realm}/users"]["post"])
    put = ref(paths["/admin/realms/{realm}/users/{id}"]["put"])
    if post != "UserRepresentation":
        errs.append(f"POST /users must use UserRepresentation, uses {post}")
    if put != "UserUpdateRepresentation":
        errs.append(f"PUT /users/{{id}} must use UserUpdateRepresentation, uses {put}")
    create, update = schemas["UserRepresentation"], schemas["UserUpdateRepresentation"]
    if create.get("required") != update.get("required"):
        errs.append(f"required differs: create {create.get('required')} update {update.get('required')}")
    cp, up = create["properties"], update["properties"]
    for name in sorted(CREATE_ONLY):
        if name not in cp:
            errs.append(f"create schema lost the create-only property {name}")
        if name in up:
            errs.append(f"update schema carries {name}: it is create-only, so it would be compared and re-sent")
    for name in sorted(CREATE_ONLY):
        if "reate-only" not in cp.get(name, {}).get("description", ""):
            errs.append(f"create schema's `{name}` has no description saying it is create-only")
    for name in sorted(set(cp) | set(up)):
        if name in CREATE_ONLY:
            continue
        if name not in up:
            errs.append(f"property {name} is in the create schema only: add it to UserUpdateRepresentation or to CREATE_ONLY on purpose")
        elif name not in cp:
            errs.append(f"property {name} is in the update schema only")
        elif cp[name] != up[name]:
            errs.append(f"property {name} differs between the create and update schemas")
    rd = RD.read_text()
    if not re.search(r"^    compareScope: updatable\s*$", rd, re.M):
        errs.append("rd-user.yaml does not set compareScope: updatable under spec.resource")
    for e in errs:
        print("FAIL", e)
    if errs:
        return 1
    print(f"ok: PUT body = POST body minus {sorted(CREATE_ONLY)} ({len(up)} properties), compareScope updatable")
    return 0


if __name__ == "__main__":
    sys.exit(main())
