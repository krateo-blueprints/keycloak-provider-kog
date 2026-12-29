#!/usr/bin/env python3
"""CI gate: a label key of admission.namespaceSelector is written into the refusal's text as it is given, also with a character
that helm unittest can't pass on. The object must be the one of an ordinary key, apart from the key.

Usage: hack/check-text-fields.py [CHART_DIR]   (from the repo root; needs helm >= 3.16 and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/keycloak-config-kog")
errors = []
with tempfile.TemporaryDirectory() as work:
    chart = Path(work, "chart")
    shutil.copytree(CHART, chart)
    cy = chart / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))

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
    for c in ("\x85", "\u2028", "\u2029", "\x7f", "\n"):
        docs = policy(f"a{c}b: c")
        got, texts = split(docs) if docs else (None, [])
        if got != plain or not all("b: c" in t for t in texts):
            errors.append(f"a label key with {c!r}: the objects differ from those of a plain key by more than the key")
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("text fields: every label key stays inside the refusal's text")
