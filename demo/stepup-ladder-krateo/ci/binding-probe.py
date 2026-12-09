"""Reads (and, for the fault-injection actions, changes) Keycloak directly, for ci/binding-e2e.sh. CI only.

Prints one line per result, starting with PROBE, as JSON: ids, aliases and the description of the test client.
Never prints a token or any other Secret value: the admin token is read from a mounted file and sent to Keycloak.

Actions (argv[1]):
  show                       the client's overrides, the realm's top-level flows (alias -> id), the client's description
  set-override <type> <alias>   fault injection: set the client's override <type> to the flow <alias> out of band
                             (a + in the alias stands for a space: the arguments are split on spaces)
  lose-flow <alias>          fault injection: what a Keycloak restore or a re-import does to a flow, out of band. Clears
                             every override of the client that holds the flow (Keycloak refuses to delete a flow a client
                             still binds), then deletes the flow, executions and all.
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

KC = os.environ["KC_URL"].rstrip("/")
REALM = os.environ["REALM"]
CLIENT_ID = os.environ["CLIENT_ID"]
TOKEN = open("/secrets/admin/token").read().strip()


def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(KC + "/admin/realms/" + REALM + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, None


def client():
    s, cl = call("GET", "/clients?clientId=" + urllib.parse.quote(CLIENT_ID))
    cl = [c for c in (cl or []) if c.get("clientId") == CLIENT_ID]
    return cl[0] if s == 200 and cl else None


def flows():
    s, fl = call("GET", "/authentication/flows")
    if s != 200:
        sys.exit("GET flows: HTTP %s" % s)
    return {f["alias"]: f["id"] for f in fl}


def show():
    c = client()
    print("PROBE " + json.dumps({
        "clientExists": c is not None,
        "overrides": (c or {}).get("authenticationFlowBindingOverrides") or {},
        "description": (c or {}).get("description"),
        "flows": flows()}, sort_keys=True))


act = sys.argv[1]
if act == "show":
    show()
elif act == "set-override":
    c = client()
    alias = sys.argv[3].replace("+", " ")
    fid = flows()[alias]
    s, _ = call("PUT", "/clients/" + c["id"], {"clientId": CLIENT_ID, "authenticationFlowBindingOverrides": {sys.argv[2]: fid}})
    print("set-override %s -> %s: HTTP %s" % (sys.argv[2], alias, s))
    show()
elif act == "lose-flow":
    c = client()
    fid = flows()[sys.argv[2]]
    ov = (c or {}).get("authenticationFlowBindingOverrides") or {}
    for k, v in ov.items():
        if v == fid:
            s, _ = call("PUT", "/clients/" + c["id"], {"clientId": CLIENT_ID, "authenticationFlowBindingOverrides": {k: ""}})
            print("cleared override %s: HTTP %s" % (k, s))
    s, _ = call("DELETE", "/authentication/flows/" + fid)
    print("deleted flow %s (id %s): HTTP %s" % (sys.argv[2], fid, s))
    if s not in (200, 204):
        sys.exit(1)
    show()
else:
    sys.exit("unknown action " + act)
