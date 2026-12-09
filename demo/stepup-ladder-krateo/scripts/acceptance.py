"""In-cluster acceptance of the step-up ladder. Prints decoded claims and verdicts only.

Never prints a token, a password, an OTP seed, a client secret or any other Secret value: the admin
token, the client secret and the test user's credentials are read from files mounted from Secrets, held
in memory, and sent to Keycloak / authn; nothing derived from them except the decoded id_token claims
named below is written to stdout.

Checks (each prints PASS or FAIL; the exit code is non-zero if any FAIL):
  strategies  unauthenticated GET <authn>/strategies: with EXPECT_UNLISTED=1 the OIDCConfig must NOT be named
     (proves the running authn honours spec.listed, not only that the CRD stores it); with 0 it is only recorded
  1  every CR of the demo exists and is Ready
  2  Keycloak shows the ladder's flow bound as the browser-flow override of the test client
  3  a plain login (password only) yields acr=silver
  4  a login with acr_values=gold (password + OTP) yields acr=gold; authn's step-up grants a credential
     whose groups include krateo:loa:2, and authn wrote <user>-clientconfig-stepup
"""
import base64
import hashlib
import html
import http.cookiejar
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

E = os.environ
KC = E["KC_URL"].rstrip("/")
# Keycloak builds the login form URLs from its configured public hostname. Calls from this pod go to KC_URL (the
# single input: where this pod reaches Keycloak). PUBLIC, derived below from the realm's discovery document, is
# the base Keycloak puts in its URLs; a form URL under it is rewritten to KC_URL. Equal: nothing to rewrite.
PUBLIC = ""
REALM = E["REALM"]
CLIENT_ID = E["CLIENT_ID"]
USERNAME = E["USERNAME"]
FLOW_ALIAS = E["FLOW_ALIAS"]
REDIRECT = E["REDIRECT_URI"]
AUTHN = E["AUTHN_URL"].rstrip("/")
OIDC_CONFIG = E["OIDC_CONFIG"]
SELECTOR = E.get("CR_SELECTOR", "app.kubernetes.io/part-of=stepup-ladder-krateo")
EXPECT_UNLISTED = E.get("EXPECT_UNLISTED", "0") == "1"
EXPECTED_LISTED = [x for x in E.get("EXPECTED_LISTED", "").split(",") if x]
ALLOW_UNCONTROLLED = E.get("ALLOW_UNCONTROLLED_STRATEGIES", "0") == "1"
PLURALS = E["CR_PLURALS"].split(",")


def read(path):
    return open(path).read().strip()


NS = read("/var/run/secrets/kubernetes.io/serviceaccount/namespace")
SA_TOKEN = read("/var/run/secrets/kubernetes.io/serviceaccount/token")
K8S = "https://%s:%s" % (E["KUBERNETES_SERVICE_HOST"], E.get("KUBERNETES_SERVICE_PORT", "443"))
K8S_CTX = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")

failures = []


def verdict(n, ok, text):
    print("CHECK %s %s  %s" % (n, "PASS" if ok else "FAIL", text), flush=True)
    if not ok:
        failures.append(n)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def call(opener, method, url, data=None, headers=None):
    """Returns (status, headers, body) and never raises on an HTTP status."""
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        r = opener.open(req, timeout=30)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def k8s_get(path):
    return call(urllib.request.build_opener(urllib.request.HTTPSHandler(context=K8S_CTX)), "GET", K8S + path,
                headers={"Authorization": "Bearer " + SA_TOKEN})


def admin_get(path):
    tok = read("/secrets/admin/token")
    s, _, b = call(urllib.request.build_opener(), "GET", KC + "/admin/realms/" + REALM + path,
                   headers={"Authorization": "Bearer " + tok})
    return s, (json.loads(b) if s == 200 else None)


def discover_public_base():
    """The issuer of the realm's OIDC discovery document, minus /realms/<realm>: never built from host plus path."""
    s, _, b = call(urllib.request.build_opener(), "GET",
                   "%s/realms/%s/.well-known/openid-configuration" % (KC, REALM))
    if s != 200:
        raise RuntimeError("discovery document: HTTP %d" % s)
    iss = json.loads(b)["issuer"].rstrip("/")
    suffix = "/realms/" + REALM
    return iss[:-len(suffix)] if iss.endswith(suffix) else iss


def claims(jwt):
    p = jwt.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))


# ---------------------------------------------------------------------------------------------- check 1
def check_crs():
    rows, ok = [], True
    for plural in PLURALS:
        s, _, b = k8s_get("/apis/keycloak.ogen.krateo.io/v1/namespaces/%s/%s?labelSelector=%s"
                          % (NS, plural, urllib.parse.quote(SELECTOR)))
        if s != 200:
            rows.append("%s: list failed HTTP %d" % (plural, s))
            ok = False
            continue
        for it in json.loads(b)["items"]:
            ready = [c for c in it.get("status", {}).get("conditions", []) if c.get("type") == "Ready"]
            st = ready[0]["status"] if ready else "none"
            rows.append("%-34s %-44s Ready=%s" % (plural, it["metadata"]["name"], st))
            ok = ok and st == "True"
        if not json.loads(b)["items"]:
            rows.append("%s: no CR carries the label" % plural)
            ok = False
    print("\n".join("    " + r for r in rows))
    verdict(1, ok, "%d CR kinds listed, every CR Ready=True" % len(PLURALS))


# ---------------------------------------------------------------------------------------------- check 2
def check_binding():
    s, cl = admin_get("/clients?clientId=" + urllib.parse.quote(CLIENT_ID))
    if s != 200 or not cl:
        verdict(2, False, "client %s not readable (HTTP %s)" % (CLIENT_ID, s))
        return
    ov = cl[0].get("authenticationFlowBindingOverrides") or {}
    flows = (admin_get("/authentication/flows")[1]) or []
    alias = {f["id"]: f["alias"] for f in flows}.get(ov.get("browser"))
    print("    client %s: authenticationFlowBindingOverrides keys=%s, browser -> flow %s"
          % (CLIENT_ID, sorted(ov), alias))
    s, rl = admin_get("")
    amap = ((rl or {}).get("attributes") or {}).get("acr.loa.map")
    print("    realm %s: acr.loa.map = %s" % (REALM, amap))
    s, ex = admin_get("/authentication/flows/%s/executions" % urllib.parse.quote(FLOW_ALIAS))
    for e in ex or []:
        cfg = ""
        if e.get("authenticationConfig"):
            c = admin_get("/authentication/config/" + e["authenticationConfig"])[1] or {}
            cfg = "  config=" + json.dumps(c.get("config"), sort_keys=True)
        print("    %s%s %s [%s]%s" % ("  " * e.get("level", 0), e.get("displayName"), e.get("providerId") or "(subflow)",
                                      e.get("requirement"), cfg))
    verdict(2, alias == FLOW_ALIAS and amap == '{"silver":1,"gold":2}',
            "browser override of %s is flow %r; realm acr.loa.map as declared" % (CLIENT_ID, alias))


# ---------------------------------------------------------------------------------------------- logins
last_step = [0]


def totp():
    """A 6-digit TOTP (RFC 6238, HMAC-SHA1, 30 s) over the raw seed; never reuses a time step."""
    import hashlib
    import hmac
    import struct
    while int(time.time()) // 30 <= last_step[0]:
        time.sleep(1)
    step = int(time.time()) // 30
    last_step[0] = step
    h = hmac.new(read("/secrets/user/otp-seed").encode(), struct.pack(">Q", step), hashlib.sha1).digest()
    o = h[-1] & 0x0F
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


def form_action(body):
    m = re.search(r'<form[^>]*action="([^"]+)"', body)
    if not m:
        return None
    url = html.unescape(m.group(1))
    return KC + url[len(PUBLIC):] if PUBLIC and PUBLIC != KC and url.startswith(PUBLIC) else url


def login(acr_values):
    """Browser login with a cookie jar: password, then OTP if Keycloak asks. Returns (code, otp_asked, pkce_verifier)."""
    # Keycloak marks its cookies Secure when its public URL is https, and this pod calls it over the in-cluster http
    # Service: let the jar send them back over http.
    jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
    # PKCE (S256): authn 0.61.0 refuses a login without a verifier, confidential client or not.
    verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    q = {"client_id": CLIENT_ID, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT,
         "state": "st", "nonce": "no", "code_challenge": challenge, "code_challenge_method": "S256"}
    if acr_values:
        q["acr_values"] = acr_values
    s, _, b = call(op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))
    action = form_action(b) if s == 200 else None
    if not action:
        raise RuntimeError("no login form (HTTP %d)" % s)
    s, h, b = call(op, "POST", action, urllib.parse.urlencode(
        {"username": USERNAME, "password": read("/secrets/user/password"), "credentialId": ""}).encode(),
        {"Content-Type": "application/x-www-form-urlencoded"})
    otp_asked = False
    if s == 200 and 'name="otp"' in b:
        otp_asked = True
        s, h, b = call(op, "POST", form_action(b), urllib.parse.urlencode({"otp": totp()}).encode(),
                       {"Content-Type": "application/x-www-form-urlencoded"})
    loc = h.get("Location", "") if s in (301, 302, 303) else ""
    code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query).get("code", [None])[0]
    if not code:
        raise RuntimeError("no authorization code after the form (HTTP %d, otp_asked=%s)" % (s, otp_asked))
    return code, otp_asked, verifier


def exchange(code, verifier):
    s, _, b = call(urllib.request.build_opener(), "POST",
                   "%s/realms/%s/protocol/openid-connect/token" % (KC, REALM),
                   urllib.parse.urlencode({"grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT,
                                           "client_id": CLIENT_ID, "code_verifier": verifier,
                                           "client_secret": read("/secrets/client/secret")}).encode(),
                   {"Content-Type": "application/x-www-form-urlencoded"})
    j = json.loads(b) if b.startswith("{") else {}
    if "id_token" not in j:
        raise RuntimeError("token exchange failed: HTTP %d %s" % (s, j.get("error")))
    return claims(j["id_token"])


def show(c):
    out = {k: c.get(k) for k in ("acr", "groups", "auth_time", "sub")}
    print("    id_token claims: " + json.dumps(out, sort_keys=True), flush=True)


def check_strategies():
    """authn's GET /strategies is a JSON array of {kind, path, name?, ...}; an OIDCConfig has kind "oidc" and its name.
    Positive control: every OIDCConfig in EXPECTED_LISTED must be there, else an empty answer (authn failing to list
    still returns 200) would make "absent" prove nothing."""
    try:
        s, _, b = call(urllib.request.build_opener(), "GET", AUTHN + "/strategies")
        if s != 200:
            raise RuntimeError("HTTP %d" % s)
        names = [x.get("name") for x in json.loads(b) if x.get("kind") == "oidc"]
    except Exception as e:
        verdict("strategies", False, "GET /strategies: %s" % e)
        return
    controlled = bool(EXPECTED_LISTED)
    if controlled:
        missing = [n for n in EXPECTED_LISTED if n not in names]
        verdict("strategies", not missing, ("controls missing: " + ",".join(missing)) if missing
                else "controls present (%s)" % ",".join(EXPECTED_LISTED))
        if missing:
            return
    else:
        print("CHECK strategies NOT-EXERCISED no listed OIDCConfig to control against", flush=True)
    listed = OIDC_CONFIG in names
    if EXPECT_UNLISTED:
        if listed:
            verdict("strategies", False, "%s listed (the running authn ignores spec.listed)" % OIDC_CONFIG)
        elif controlled:
            verdict("strategies", True, "%s absent" % OIDC_CONFIG)
        else:
            verdict("strategies", ALLOW_UNCONTROLLED,
                    "%s absent, but unproven without a control (ALLOW_UNCONTROLLED_STRATEGIES=%s)" % (OIDC_CONFIG, int(ALLOW_UNCONTROLLED)))
    else:
        verdict("strategies", True, "%s %s" % (OIDC_CONFIG, "listed (expected on authn < 0.63.0)" if listed else "absent"))


def run():
    global PUBLIC
    PUBLIC = discover_public_base()
    print("    issuer base (from discovery): %s; this pod reaches Keycloak at %s" % (PUBLIC, KC))
    check_strategies()
    check_crs()
    check_binding()

    try:
        code, otp, ver = login(None)
        c = exchange(code, ver)
        show(c)
        verdict(3, c.get("acr") == "silver", "plain login: acr=%s (OTP asked: %s, want silver / False)" % (c.get("acr"), otp))
    except Exception as e:
        verdict(3, False, "plain login: %s" % e)

    try:
        code, otp, ver = login("gold")
        c = exchange(code, ver)
        show(c)
        verdict("4a", c.get("acr") == "gold" and otp, "acr_values=gold: acr=%s (OTP asked: %s, want gold / True)" % (c.get("acr"), otp))
    except Exception as e:
        verdict("4a", False, "acr_values=gold: %s" % e)

    # authn's step-up: a fresh login (a code is single-use) whose code authn itself exchanges.
    try:
        code, _, ver = login("gold")
        s, _, b = call(urllib.request.build_opener(), "POST", "%s/oidc/stepup?name=%s" % (AUTHN, OIDC_CONFIG),
                       b"", {"X-Auth-Code": code, "X-Code-Verifier": ver})
        j = json.loads(b) if b.startswith("{") else {}
        if s != 200:
            raise RuntimeError("authn /oidc/stepup HTTP %d cause=%s message=%s" % (s, j.get("cause") or j.get("reason"), j.get("message")))
        groups = j.get("groups") or []
        print("    authn step-up groups: " + json.dumps(groups), flush=True)
        verdict("4b", "krateo:loa:2" in groups, "authn step-up granted; groups include krateo:loa:2")
        name = "%s-clientconfig-stepup" % USERNAME
        s, _, _ = k8s_get("/api/v1/namespaces/%s/secrets/%s" % (NS, name))
        verdict("4c", s == 200, "secret/%s exists (HTTP %d; content not read)" % (name, s))
    except Exception as e:
        verdict("4b", False, "authn step-up: %s" % e)
        verdict("4c", False, "not reached")


run()
print("RESULT %s" % ("FAIL (%s)" % ",".join(map(str, failures)) if failures else "PASS"), flush=True)
sys.exit(1 if failures else 0)
