"""Create the per-run random credentials of the step-up demo as Secrets, inside the cluster.

Writes two Secrets through the Kubernetes API with this pod's ServiceAccount, and prints only their
names. The values are generated here, never printed, and never leave the cluster.

  stepup-demo-user    password          the test user's password
                      otp-seed          the raw TOTP key (read by the acceptance Job)
                      otp-secret-data   {"value": "<otp-seed>"}, the form KeycloakUser's secretDataSecretRef needs
  stepup-test-client  secret            the test client's secret

An existing Secret is left untouched (HTTP 409), so a re-run never rotates a credential Keycloak holds.
"""
import base64
import json
import os
import secrets
import ssl
import sys
import urllib.error
import urllib.request

NS = open("/var/run/secrets/kubernetes.io/serviceaccount/namespace").read().strip()
TOKEN = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
CTX = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
API = "https://%s:%s" % (os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443"))


def create_secret(name, data):
    body = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {"name": name, "labels": {"app.kubernetes.io/part-of": "stepup-ladder-krateo"}},
        "type": "Opaque",
        "data": {k: base64.b64encode(v.encode()).decode() for k, v in data.items()},
    }
    req = urllib.request.Request(
        "%s/api/v1/namespaces/%s/secrets" % (API, NS),
        data=json.dumps(body).encode(),
        method="POST",
        headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"},
    )
    try:
        urllib.request.urlopen(req, context=CTX).read()
        print("created  secret/%s (keys: %s)" % (name, ", ".join(sorted(data))))
    except urllib.error.HTTPError as e:
        if e.code == 409:
            print("kept     secret/%s (already exists, not rotated)" % name)
        else:
            print("FAILED   secret/%s: HTTP %d" % (name, e.code))
            sys.exit(1)


seed = secrets.token_hex(20)
create_secret(
    "stepup-demo-user",
    {
        "password": secrets.token_urlsafe(24),
        "otp-seed": seed,
        "otp-secret-data": json.dumps({"value": seed}),
    },
)
create_secret("stepup-test-client", {"secret": secrets.token_urlsafe(32)})
