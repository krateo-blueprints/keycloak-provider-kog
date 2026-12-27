#!/usr/bin/env python3
"""Gate: KeycloakClientProfiles' client-uri-fields enum is exactly the set of client URI fields Keycloak 26.8 knows
(ClientUriField.getNames()). The API server refuses a value outside the enum, so a name missing here cannot be used at all.

The check compares both ways and then runs a control: the same comparison must go red for an enum that lacks a name and
for one that has a name Keycloak does not know.

Usage: hack/check-client-uri-fields.py   (from the repo root; needs pyyaml)
"""
import sys
from pathlib import Path
import yaml

ASSET = Path("helm/keycloak-config-kog/assets/clientprofiles.yaml")
KEYCLOAK = [
    "rootUrl", "adminUrl", "baseUrl", "redirectUris", "webOrigins", "jwksUri", "requestUris", "backchannelLogoutUrl",
    "frontChannelLogoutUrl", "postLogoutRedirectUris", "cibaClientNotificationEndpoint", "logoUri", "policyUri", "tosUri",
    "sectorIdentifierUri", "saml_assertion_consumer_url_post", "saml_assertion_consumer_url_redirect",
    "saml_artifact_binding_url", "saml_single_logout_service_url_post", "saml_single_logout_service_url_artifact",
    "saml_single_logout_service_url_redirect", "saml_single_logout_service_url_soap", "saml_artifact_resolution_service_url",
    "saml.metadataDescriptorUrl",
]


def problems(enum):
    out = [f"Keycloak knows {n}, the enum lacks it" for n in KEYCLOAK if n not in enum]
    out += [f"the enum has {n}, Keycloak does not know it" for n in enum if n not in KEYCLOAK]
    out += [f"{n} is listed twice" for n in sorted(set(enum)) if enum.count(n) > 1]
    return out


doc = yaml.safe_load(ASSET.read_text())
enum = doc["components"]["schemas"]["ExecutorConfiguration"]["properties"]["client-uri-fields"]["items"]["enum"]
errors = problems(enum)
if len(KEYCLOAK) != 24 or len(set(KEYCLOAK)) != 24:
    errors.append("the list in this check is not 24 distinct names")
for label, bad in (("a missing name", [n for n in enum if n != KEYCLOAK[-1]]), ("an unknown name", enum + ["notAClientUriField"])):
    if not problems(bad):
        errors.append(f"control: {label} is accepted, so the check cannot fail")
if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print(f"Checked client-uri-fields: {len(enum)} values, the same as Keycloak's, and the controls go red.")
