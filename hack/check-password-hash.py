#!/usr/bin/env python3
"""A KeycloakUser password is a plain value (valueSecretRef) or a ready-made hash (secretDataSecretRef), and a hash that cannot work is never sent.

WHY: Keycloak stores a hash as it is given. An unknown algorithm or a missing field replaces a working password with one nobody can sign
in with, and the API answers 204. The chart's own guards are four pieces that fail silently when one of them drifts:
  - each password mapping is guarded on its OWN ref, in the create and in the update;
  - `inBody` and `inCustomResource` of the valueSecretRef mapping are part of the recorded digest of each user's Secrets: a change
    would send the password of every existing user again;
  - the request transform (jq) lets a plain value pass unchanged (an empty one is refused) and refuses a hash that cannot work, without quoting any of it;
  - the CRD rules ask for exactly one of the two refs.

WHAT: renders the chart once and evaluates the EXACT shipped jq over fixtures. `--selftest` breaks each piece in turn and requires a
failure: a check that cannot fail proves nothing. Needs helm, jq and pyyaml.
"""
import copy
import json
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
CHART = ROOT / "helm/keycloak-config-kog"
OLD = {  # what 0.37.0 makes of these bodies; the plain value must come out the same for ever
    "create": 'if has("credentials") then .credentials |= map(del(.applyOn)) else . end',
    "update": 'if has("credentials") then (.credentials |= map(select(.type != "otp" and ((.applyOn // "always") != "create")) | del(.applyOn))) | (if (.credentials | length) == 0 then del(.credentials) else . end) else . end',
}
MARK = "QUJDREVGR0hJSktMTU5PUA=="  # stands for the hash: no message may contain it
SECRET = json.dumps({"value": MARK, "salt": "AAAAAAAAAAAAAAAAAAAAAA=="})
PBKDF2 = json.dumps({"hashIterations": 210000, "algorithm": "pbkdf2-sha512", "algorithmData": {}})
ARGON = {"hashIterations": 5, "algorithm": "argon2",
         "algorithmData": {"type": ["id"], "version": ["1.3"], "hashLength": ["32"], "memory": ["7168"], "parallelism": ["1"]}}


def hashed(secret=SECRET, data=PBKDF2, **more):
    return {"type": "password", "secretData": secret, "credentialData": data, **more}


def argon_without(key):
    a = copy.deepcopy(ARGON)
    del a["algorithmData"][key]
    return json.dumps(a)


OTP = {"type": "otp", "credentialData": "{}", "secretData": '{"value":"seed"}'}
PASS = {  # must be sent exactly as the transform of 0.37.0 sends it
    "plain value": [{"type": "password", "value": "x"}],
    "plain value, applyOn always": [{"type": "password", "value": "x", "applyOn": "always", "temporary": True}],
    "plain value, applyOn create": [{"type": "password", "value": "x", "applyOn": "create"}],
    "plain value with credentialData": [{"type": "password", "value": "x", "credentialData": "not json"}],
    "plain value and otp": [{"type": "password", "value": "x"}, OTP],
    "otp only": [OTP],
    "no type": [{"userLabel": "x"}],
    "no credentials": None,
    "empty credentials": [],
    "pbkdf2 hash": [hashed()],
    "argon2 hash": [hashed(data=json.dumps(ARGON), applyOn="always", userLabel="l")],
    "hash, applyOn create": [hashed(applyOn="create")],
    "hash and otp": [hashed(), OTP],
}
REFUSE = {  # (credential, text the message must have)
    "empty plain value": ({"type": "password", "value": ""}, "valueSecretRef is empty"),
    "neither ref": ({"type": "password"}, "exactly one of them"),
    "not JSON": (hashed("{" + MARK), "does not hold a JSON object"),
    "a bare hash": (hashed(MARK), "does not hold a JSON object"),
    "JSON but no object": (hashed(json.dumps([MARK])), "does not hold a JSON object"),
    "empty secret": (hashed(""), "does not hold a JSON object"),
    "no value": (hashed(json.dumps({"salt": MARK})), 'no usable "value"'),
    "value without padding": (hashed(json.dumps({"value": MARK.rstrip("="), "salt": MARK})), 'no usable "value"'),
    "value in the PHC form": (hashed(json.dumps({"value": "$argon2id$v=19$" + MARK, "salt": MARK})), 'no usable "value"'),
    "value is a number": (hashed(json.dumps({"value": 5, "salt": MARK})), 'no usable "value"'),
    "no salt": (hashed(json.dumps({"value": MARK})), 'no usable "salt"'),
    "no credentialData": ({"type": "password", "secretData": SECRET}, "credentialData is not a JSON object"),
    "credentialData not JSON": (hashed(data="{"), "credentialData is not a JSON object"),
    "unknown algorithm": (hashed(data=PBKDF2.replace("sha512", "sha999")), "credentialData.algorithm must be"),
    "no algorithm": (hashed(data='{"hashIterations":5}'), "credentialData.algorithm must be"),
    "iterations as text": (hashed(data=PBKDF2.replace("210000", '"210000"')), "hashIterations must be"),
    "no iterations": (hashed(data='{"algorithm":"pbkdf2"}'), "hashIterations must be"),
    "zero iterations": (hashed(data=PBKDF2.replace("210000", "0")), "hashIterations must be"),
    "argon2 parameter not in a list": (hashed(data=json.dumps({**ARGON, "algorithmData": {**ARGON["algorithmData"], "type": "id"}})), "algorithmData of argon2"),
    "argon2 without algorithmData": (hashed(data='{"hashIterations":5,"algorithm":"argon2"}'), "algorithmData of argon2"),
    **{f"argon2 without {k}": (hashed(data=argon_without(k)), "algorithmData of argon2") for k in ARGON["algorithmData"]},
}


def jq(program, body):
    r = subprocess.run(["jq", "-c", program], input=json.dumps(body), capture_output=True, text=True)
    return (json.loads(r.stdout) if r.returncode == 0 else None), r.stderr


def check(rd, oas):
    errs = []
    verbs = {v["action"]: v for v in rd["spec"]["resource"]["verbsDescription"]}
    for action in ("create", "update"):
        verb = verbs[action]
        found = {m["inBody"]: m for m in verb["fieldMapping"] if "inBody" in m}
        for field, ref in (("value", "valueSecretRef"), ("secretData", "secretDataSecretRef")):
            path = f"spec.credentials[?type=password].{ref}"
            want = {"inBody": f"credentials[?type=password].{field}", "inCustomResource": path, "resolver": {
                "type": "secretRef", "when": {"customResourceFieldPresent": path},
                "secretRef": {"nameFromCustomResource": path + ".name", "keyFromCustomResource": path + ".key"}}}
            if found.get(want["inBody"]) != want:
                errs.append(f"{action}: the mapping of {want['inBody']} is not the one guarded on {ref}")
        program = verb["requestTransform"]["inline"]
        for name, creds in PASS.items():
            body = {"username": "u"} if creds is None else {"username": "u", "credentials": creds}
            want, _ = jq(OLD[action], body)
            got, err = jq(program, body)
            if got != want:
                errs.append(f"{action}: {name}: is not sent as before: {got} {err.strip()}")
        for name, (cred, text) in REFUSE.items():
            got, err = jq(program, {"username": "u", "credentials": [cred]})
            if got is not None:
                errs.append(f"{action}: {name}: is sent")
            elif text not in err:
                errs.append(f"{action}: {name}: the message lacks {text!r}: {err.strip()}")
            if MARK.rstrip("=") in err:
                errs.append(f"{action}: {name}: the message quotes the Secret")
    got, err = jq(verbs["update"]["requestTransform"]["inline"], {"username": "u", "credentials": [hashed("{", applyOn="create")]})
    if got != {"username": "u"}:
        errs.append(f"update: a credential with applyOn create is checked although it is not sent: {err.strip()}")
    rules = [r["rule"] for r in oas["components"]["schemas"]["CredentialRepresentation"].get("x-kubernetes-validations", [])]
    if not any("has(self.valueSecretRef) != has(self.secretDataSecretRef)" in r for r in rules):
        errs.append("the CRD has no rule for exactly one of valueSecretRef and secretDataSecretRef")
    for want, text in (("|| has(self.credentialData)", "needs credentialData"), ("|| !has(self.value)", "takes no value")):
        if not any("!has(self.secretDataSecretRef) " + want in r for r in rules):
            errs.append(f"the CRD has no rule that a hash {text}")
    return errs


def render():
    out = subprocess.run(["helm", "template", "release", str(CHART), "-s", "templates/rd-user.yaml", "-s", "templates/configmaps.yaml"],
                         capture_output=True, text=True, check=True).stdout
    docs = [d for d in yaml.safe_load_all(out) if d]
    rd = next(d for d in docs if d["kind"] == "RestDefinition")
    oas = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "release-user")
    return rd, yaml.safe_load(oas["data"]["user.yaml"])


def selftest(rd, oas):
    def mapping(rd, action, field):
        v = next(v for v in rd["spec"]["resource"]["verbsDescription"] if v["action"] == action)
        return next(m for m in v["fieldMapping"] if m.get("inBody") == f"credentials[?type=password].{field}"), v

    def old_guard(rd, oas, a):
        mapping(rd, a, "value")[0]["resolver"]["when"]["customResourceFieldPresent"] = "spec.credentials[?type=password]"

    def no_hash_mapping(rd, oas, a):
        m, v = mapping(rd, a, "secretData")
        v["fieldMapping"].remove(m)

    def moved_source(rd, oas, a):
        mapping(rd, a, "value")[0]["inCustomResource"] = "spec.credentials"

    def old_transform(rd, oas, a):
        mapping(rd, a, "value")[1]["requestTransform"]["inline"] = OLD[a]

    def edit(old, new):
        def f(rd, oas, a):
            t = mapping(rd, a, "value")[1]["requestTransform"]
            assert old in t["inline"], old
            t["inline"] = t["inline"].replace(old, new)
        return f

    def no_rule(n):
        def f(rd, oas, a):
            del oas["components"]["schemas"]["CredentialRepresentation"]["x-kubernetes-validations"][n]
        return f

    faults = {"old guard": old_guard, "no mapping for the hash": no_hash_mapping, "source of the value mapping changed": moved_source,
              "transform without the check": old_transform, "plain value checked too": edit("elif .value != null then .", ""),
              "empty value let through": edit('elif .value == "" then error("credentials[type=password]: the Secret key in valueSecretRef is empty")', ""),
              "message of fromjson let through": edit("(.secretData | (try fromjson catch null))", "(.secretData | fromjson)"),
              "padding not checked": edit("and (length % 4) == 0", ""), "salt not checked": edit("$s.salt | b64 | not", "false"),
              "any algorithm": edit('IN("argon2", "pbkdf2-sha512", "pbkdf2-sha256", "pbkdf2") | not', "false"),
              "iterations not checked": edit('type == "number" and . >= 1 and . == floor | not', "false"),
              "argon2 parameters not checked": edit('$c.algorithm == "argon2" and', "false and"),
              "no rule for one ref": no_rule(0), "no rule for credentialData": no_rule(1), "no rule for value": no_rule(2)}
    bad = 0
    for name, fault in faults.items():
        for action in ("create", "update"):
            r, o = copy.deepcopy(rd), copy.deepcopy(oas)
            fault(r, o, action)
            n = len(check(r, o))
            print(f"{'ok' if n else 'FAIL'}   planted in {action}: {name}: {n} finding(s)")
            bad += not n
    return bad


def main():
    rd, oas = render()
    errs = check(rd, oas)
    for e in errs:
        print("FAIL", e)
    if errs:
        return 1
    print(f"ok: {len(PASS)} bodies pass as before, {len(REFUSE)} hashes that cannot work are refused, in create and update")
    return 1 if "--selftest" in sys.argv and selftest(rd, oas) else 0


if __name__ == "__main__":
    sys.exit(main())
