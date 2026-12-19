#!/usr/bin/env python3
"""One browser sign-in against the authorization-code form flow, as a user would, printing which pages Keycloak showed.

  PASSWORD=... browser_login.py LOCAL_URL PUBLIC_URL REALM CLIENT_ID REDIRECT_URI USERNAME

LOCAL_URL is where this runner reaches Keycloak; PUBLIC_URL is the hostname Keycloak is configured with and writes into its form
actions and redirects (they are mapped back to LOCAL_URL). Prints one JSON line: prompts (password, update-password, ...) and whether
an authorization code was issued. REMEMBER_ME=1 ticks "Remember me"; CODE_OUT=FILE saves the authorization code. The password comes from the environment, never from the command line, and is never printed.
Keycloak marks its cookies Secure for its https hostname while this runner speaks http, so the cookie jar accepts them over http."""
import http.cookiejar, json, os, re, sys, urllib.error, urllib.parse, urllib.request

local, public, realm, client, redirect, user = sys.argv[1:7]
password = os.environ["PASSWORD"]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)


def to_local(u):
    u = u.replace("&amp;", "&")
    return local + u[len(public):] if u.startswith(public) else (local + u if u.startswith("/") else u)


def call(method, url, data=None):
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/x-www-form-urlencoded"})
    try:
        r = op.open(req, timeout=30)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def classify(body):
    if 'name="password-new"' in body:
        return "update-password"
    if 'name="password"' in body:
        return "password"
    return "unknown"


q = {"client_id": client, "response_type": "code", "scope": "openid", "redirect_uri": redirect, "state": "st", "nonce": "no"}
resp = call("GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (local, realm, urllib.parse.urlencode(q)))
prompts, code = [], False
for _ in range(8):
    s, h, b = resp
    if s in (302, 303):
        loc = h.get("Location", "")
        if "/login-actions/" in loc:
            resp = call("GET", to_local(loc))
            continue
        qs = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)
        code = "code" in qs
        if code and os.environ.get("CODE_OUT"):  # for a caller that exchanges the code; the file is never printed
            open(os.environ["CODE_OUT"], "w").write(qs["code"][0])
        break
    if s != 200:
        print(json.dumps({"error": "HTTP %d" % s, "prompts": prompts})); sys.exit(1)
    kind = classify(b)
    prompts.append(kind)
    if kind != "password":
        break
    m = re.search(r'<form[^>]*action="([^"]+)"', b)
    if not m:
        print(json.dumps({"error": "no form", "prompts": prompts})); sys.exit(1)
    resp = call("POST", to_local(m.group(1)), urllib.parse.urlencode(dict({"username": user, "password": password, "credentialId": ""}, **({"rememberMe": "on"} if os.environ.get("REMEMBER_ME") else {}))).encode())
print(json.dumps({"prompts": prompts, "code": code}))
