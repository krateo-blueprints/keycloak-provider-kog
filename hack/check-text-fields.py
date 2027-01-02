#!/usr/bin/env python3
"""CI gate: a text from the values stays inside its field, also with a character that helm unittest can't pass on.

  label keys   a label key of admission.namespaceSelector is written into the refusal's text as it is given. The object must be the one
               of an ordinary key, apart from the key.
  every field  with the schema on, a text of several lines in any string field of values.schema.json is refused, or the objects are
               those of an ordinary text, apart from the text.
  baseUrl      the template refuses it too (the schema is skipped), naming the key.

Usage: hack/check-text-fields.py [CHART_DIR]   (from the repo root; needs helm >= 3.16 and pyyaml)
"""
import copy, json, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import quote_plus
import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/keycloak-config-kog")
BREAKS = ("\x85", "\u2028", "\u2029", "\x7f", "\n")
# Every option on, so that every field is written. The bootstrap mode replaces the client id and its Secret: a second set.
FULL = {
    "keycloak": {"baseUrl": "https://kc.example.com", "caSecretRef": {"namespace": "other", "name": "ca", "key": "ca.crt"}},
    "auth": {"externalSecret": {"caProvider": {"type": "Secret", "name": "ca", "key": "ca.crt"},
                                "controllerServiceAccount": {"name": "eso", "namespace": "other"}}},
    "admission": {"allowedNamespaces": ["one"], "namespaceSelector": {
        "matchLabels": {"a": "b"}, "matchExpressions": [{"key": "c", "operator": "In", "values": ["d"]}]},
                  "membershipWriters": {"mode": "refuse", "protected": ["/one"], "allowed": [
                      {"name": "w", "users": ["u"], "userPrefixes": ["system:serviceaccount:a:b"], "userGroups": ["g"],
                       "memberships": ["/one"], "membershipPrefixes": ["/two/"]}]}},
}
BOOTSTRAP = {**FULL, "auth": {**FULL["auth"], "bootstrap": {"enabled": True, "namespace": "source"}}}
errors = []


def fields(schema, path=()):
    """The path of every string in the schema; "*" is any key of a map, 0 an entry of a list."""
    if schema.get("type") == "string":
        yield path
    for k, v in schema.get("properties", {}).items():
        yield from fields(v, (*path, k))
    if isinstance(schema.get("items"), dict):
        yield from fields(schema["items"], (*path, 0))
    if isinstance(schema.get("additionalProperties"), dict):
        yield from fields(schema["additionalProperties"], (*path, "*"))


def put(values, path, text):
    values = copy.deepcopy(values)
    at = values
    for i, k in enumerate(path[:-1]):
        at = at[k] if isinstance(k, int) else at.setdefault("a" if k == "*" else k, {})
    at["a" if path[-1] == "*" else path[-1]] = text
    return values


def written(path, text):
    """The text as its field carries it: form-encoded in the token request, as a JSON string inside a CEL expression, else as it is."""
    if path[-1] == "clientId":
        return quote_plus(text)
    if "membershipWriters" in path:
        return json.dumps(text, ensure_ascii=False)[1:-1].replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")
    return text


def swap(node, old, new):
    if isinstance(node, dict):
        return {swap(k, old, new): swap(v, old, new) for k, v in node.items()}
    if isinstance(node, list):
        return [swap(v, old, new) for v in node]
    return node.replace(old, new) if isinstance(node, str) else node


with tempfile.TemporaryDirectory() as work:
    chart = Path(work, "chart")
    shutil.copytree(CHART, chart)
    cy = chart / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))

    def render(values, *args):
        """The objects (None: not YAML), or the text of the error."""
        p = subprocess.run(["helm", "template", "r", str(chart), "-n", "example", "--kube-version", "1.36.0", "-f", "-", *args],
                           input=json.dumps(values), capture_output=True, text=True)
        if p.returncode:
            return p.stderr
        try:
            return [d for d in yaml.load_all(p.stdout, getattr(yaml, "CSafeLoader", yaml.SafeLoader)) if d]
        except yaml.YAMLError:
            return None

    def field(path):
        """What is wrong with one field, and whether an ordinary or a broken text was accepted."""
        name, found, reached = ".".join(map(str, path)), [], False
        plain = "https://ordinary-text" if path[-1] in ("baseUrl", "tokenEndpoint") else "ordinary-text"
        for values in (FULL, BOOTSTRAP):
            ordinary = None
            for c in BREAKS:
                text = f"{plain}{c}---{c}z:"
                got = render(put(values, path, text))
                if isinstance(got, str):
                    if "don't meet the specifications of the schema" not in got and "without spaces or control characters" not in got:
                        found.append(f"{name} with {c!r}: neither refused nor written: {got.strip()[:200]}")
                    continue
                ordinary = ordinary or render(put(values, path, plain))
                if isinstance(ordinary, str) or got != swap(ordinary, plain, written(path, text)):
                    found.append(f"{name} with {c!r}: the objects differ from those of an ordinary text by more than the text")
                reached |= plain in json.dumps(ordinary)
        return name, found, reached

    paths = list(fields(json.loads((chart / "values.schema.json").read_text())))
    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(field, paths))
    errors += [e for _, found, _ in results for e in found]
    accepted = [name for name, _, reached in results if reached]
    for c in BREAKS:
        got = render(put(FULL, ("keycloak", "baseUrl"), f"https://ordinary-text{c}---{c}z:"), "--skip-schema-validation")
        if not isinstance(got, str) or "keycloak.baseUrl must be" not in got:
            errors.append(f"keycloak.baseUrl with {c!r}: the template did not refuse it")

    def policy(key):
        f = Path(work, "values.json")
        f.write_text(json.dumps({"admission": {"namespaceSelector": {"matchLabels": {key: "b"}}}}))
        p = subprocess.run(["helm", "template", "r", str(chart), "-n", "example", "--kube-version", "1.36.0", "-f", str(f),
                            "--show-only", "templates/admission-policy.yaml"], capture_output=True, text=True)
        if p.returncode:
            return None
        try:
            return [d for d in yaml.safe_load_all(p.stdout) if d]
        except yaml.YAMLError:
            return None

    def split(docs):
        """The objects without the two texts that carry the key, and those texts."""
        spec = docs[0]["spec"]
        selected = next(v for v in spec["variables"] if v["name"] == "selected")
        return docs, [spec["validations"][0].pop("messageExpression"), selected.pop("expression")]

    plain, texts = split(policy("plainkey"))
    if not all("plainkey" in t for t in texts):
        sys.exit("::error::self-test: the plain key is not in the texts")
    for c in BREAKS:
        docs = policy(f"a{c}b: c")
        got, texts = split(docs) if docs else (None, [])
        if got != plain or not all("b: c" in t for t in texts):
            errors.append(f"a label key with {c!r}: the objects differ from those of a plain key by more than the key")
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"text fields: every label key stays inside the refusal's text; {len(paths)} fields refuse a text of several lines or keep it ({len(accepted)}: {', '.join(accepted)})")
