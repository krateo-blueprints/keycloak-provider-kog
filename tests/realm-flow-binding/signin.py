#!/usr/bin/env python3
"""Browser-style sign-ins over the login page, in parallel, each with fresh cookies, until a stop file appears.

    signin.py BASE REALM CLIENT REDIRECT USER OUT STOPFILE WORKERS     (the password is in the environment variable SIGNIN_PASS)
    signin.py --once BASE REALM CLIENT REDIRECT USER                   (one sign-in, prints the outcome and the page title)

One sign-in is: GET the authorization endpoint, follow redirects to the login page, POST its form (action and hidden fields as the page
gives them) with the credentials, and expect a 302 to the redirect address carrying code=. Cookies are collected by hand, whatever their
flags, because the test reaches Keycloak over plain HTTP on a forwarded port while its public host name is https. Absolute addresses on
the public host are re-based on BASE. Each outcome is one line in OUT: "<start epoch> <end epoch> ok|fail <short reason>".
Nothing here prints a password, a code or a cookie.
"""
import html.parser
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


class Form(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.action, self.fields, self.in_form, self.done, self.title, self.in_title, self.alert = None, [], False, False, "", False, []
        self.alert_on = False

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "title":
            self.in_title = True
        if tag == "form" and self.action is None:
            self.action, self.in_form = a.get("action", ""), True
        elif tag == "input" and self.in_form and not self.done and a.get("name"):
            self.fields.append((a["name"], a.get("value") or "", (a.get("type") or "text").lower()))
        cls = (a.get("class") or "") + " " + (a.get("id") or "")
        if "alert" in cls or "kc-feedback-text" in cls or "error" in cls:
            self.alert_on = True

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        if tag == "form" and self.in_form:
            self.in_form, self.done = False, True
        if tag in ("div", "span", "p"):
            self.alert_on = False

    def handle_data(self, d):
        if self.in_title:
            self.title += d.strip()
        if self.alert_on and d.strip():
            self.alert.append(d.strip())


def rebase(base, url):
    u = urllib.parse.urlsplit(url)
    if u.scheme and u.netloc:
        b = urllib.parse.urlsplit(base)
        return urllib.parse.urlunsplit((b.scheme, b.netloc, u.path, u.query, ""))
    return urllib.parse.urljoin(base + "/", url)


def call(base, jar, url, data=None):
    req = urllib.request.Request(rebase(base, url), data=data, method="POST" if data is not None else "GET")
    if jar:
        req.add_header("Cookie", "; ".join("%s=%s" % kv for kv in jar.items()))
    if data is not None:
        req.add_header("Content-Type", "application/x-www-form-urlencoded")
    try:
        r = OPENER.open(req, timeout=20)
        code, hdrs, body = r.status, r.headers, r.read()
    except urllib.error.HTTPError as e:
        code, hdrs, body = e.code, e.headers, e.read()
    for c in hdrs.get_all("Set-Cookie") or []:
        m = re.match(r"([^=;]+)=([^;]*)", c)
        if m:
            jar[m.group(1)] = m.group(2)
    return code, hdrs.get("Location"), body.decode("utf-8", "replace")


def one(base, realm, client, redirect, user, password):
    """Returns (ok, reason). reason is a page title or a status, never a secret."""
    jar = {}
    q = urllib.parse.urlencode({"client_id": client, "response_type": "code", "scope": "openid", "redirect_uri": redirect})
    url = "%s/realms/%s/protocol/openid-connect/auth?%s" % (base, realm, q)
    for _ in range(8):
        code, loc, body = call(base, jar, url)
        if code in (301, 302, 303) and loc:
            if loc.startswith(redirect) and "code=" in loc:
                return True, "code without a form"
            url = loc
            continue
        break
    if code != 200:
        return False, "login page answered %s" % code
    f = Form()
    f.feed(body)
    names = {n for n, _, _ in f.fields}
    if not {"username", "password"} <= names:
        return False, "no login form; page '%s' %s" % (f.title, " ".join(f.alert)[:100])
    fields = []
    for n, v, t in f.fields:
        if n == "username":
            v = user
        elif n == "password":
            v = password
        elif t != "hidden":
            continue
        fields.append((n, v))
    url, first = f.action, True
    for _ in range(8):
        code, loc, body = call(base, jar, url, urllib.parse.urlencode(fields).encode() if first else None)
        first = False
        if code in (301, 302, 303) and loc:
            if loc.startswith(redirect):
                return ("code=" in loc), ("code" if "code=" in loc else "redirect without code")
            url = loc
            continue
        break
    g = Form()
    g.feed(body)
    return False, "after the form: %s '%s' %s" % (code, g.title, " ".join(g.alert)[:100])


def main():
    if sys.argv[1] == "--once":
        base, realm, client, redirect, user = sys.argv[2:7]
        ok, why = one(base, realm, client, redirect, user, os.environ["SIGNIN_PASS"])
        print("%s %s" % ("ok" if ok else "fail", why))
        sys.exit(0 if ok else 1)
    base, realm, client, redirect, user, out, stop, workers = sys.argv[1:9]
    password, lock = os.environ["SIGNIN_PASS"], threading.Lock()

    def worker():
        while not os.path.exists(stop):
            t0 = time.time()
            try:
                ok, why = one(base, realm, client, redirect, user, password)
            except Exception as e:  # a transport failure is a failed sign-in
                ok, why = False, "exception %s" % type(e).__name__
            with lock, open(out, "a") as fh:
                fh.write("%.3f %.3f %s %s\n" % (t0, time.time(), "ok" if ok else "fail", why.replace("\n", " ")))
            time.sleep(0.1)

    ts = [threading.Thread(target=worker) for _ in range(int(workers))]
    [t.start() for t in ts]
    [t.join() for t in ts]


main()
