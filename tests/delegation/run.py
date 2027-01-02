#!/usr/bin/env python3
# Static tests for the KeycloakAuthenticationExecution DELEGATION WIRING.
#
# These assert the jq programs of the four Snowplow RESTActions
# (observe / create / update / delete) that the RestDefinition delegates its
# lifecycle verbs to. Unlike hack/validate-executions-live.sh (which needs a
# real Keycloak), this runs FULLY OFFLINE: it renders the chart, extracts the
# EXACT jq from the rendered manifests, and evaluates it with `jq` against
# hand-authored fixture payloads. So it proves the *shipped* filters compose
# and fan out as claimed, with nothing duplicated into the test.
#
# What is asserted (the four wiring behaviours called out in review):
#   1. observe select/compose  — the observe filter picks the level-0 entry by
#      provider (execution) / displayName (subflow) and composes
#      {found,id,requirement,index,level,priority,configured,configValues,configNotCompared}; a 404/empty
#      listing composes {found:false}.
#   2. create fan-out (self-gating) — the create iterator emits exactly ONE POST
#      body when the execution is absent (correct verb-kind + priority), and an
#      EMPTY array when it already exists (a spurious observe cannot duplicate).
#   3. move-list fan-out — the update priority-drift stages (pdel + pcreate)
#      iterate the SAME snapshot and emit a delete+recreate pair ONLY on real
#      priority drift, and nothing when priority already matches.
#   4. delete iterator — emits [{realm,id}] when the entry is present and [] when
#      the parent flow is gone (the no-op that releases the finalizer).
#
# Plus: the RestDefinition predicates (notFoundExpr / upToDateExpr) fire on the
# composed observe status exactly as the reconcile loop expects.
#
# Prereqs: helm, jq, python3 (+pyyaml). Exit 0 = all green.
import json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
CHART = os.path.join(REPO, "helm", "keycloak-config-kog")
FIXTURES = os.path.join(HERE, "fixtures")

try:
    import yaml
except ImportError:
    sys.exit("PyYAML required: pip install pyyaml")


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


# snowplow's declared multi-segment path value, segments(E) (>= 1.12.66): E is split on "/", each piece is escaped as ONE segment, and
# ".", ".." and empty pieces are refused (snowplow answers InvalidPath and does not send the stage). Modelled here, refusals included.
SEGMENTS_DEF = ('def segments(e): e | split("/") | map(if . == "" or . == "." or . == ".." then error("InvalidPath: refused segment") else @uri end) '
                '| join("/"); ')


def jq(program, data):
    """Evaluate a jq program exactly as authored in the manifests."""
    p = sh(["jq", "-c", SEGMENTS_DEF + program], input=json.dumps(data))
    if p.returncode != 0:
        raise RuntimeError(f"jq failed: {p.stderr}\nprogram:\n{program}")
    return json.loads(p.stdout)


def unwrap(tpl):
    """snowplow `${ ... }` path/payload template -> inner jq program."""
    m = re.search(r"\$\{(.*)\}\s*$", tpl.strip(), re.S)
    assert m, f"not a template: {tpl[:80]}"
    return m.group(1).strip()


FAILS = []


def check(desc, cond, got=None):
    print(("  ok   " if cond else "  FAIL ") + desc + ("" if cond or got is None else f"  (got: {got})"))
    if not cond:
        FAILS.append(desc)


# ---------------------------------------------------------------------------
# 0. render the chart and extract the EXACT programs (no jq duplicated here)
# ---------------------------------------------------------------------------
r = sh(["helm", "template", "kog", CHART, "--namespace", "kogns"])
if r.returncode != 0:
    sys.exit("helm template failed:\n" + r.stderr)
docs = [d for d in yaml.safe_load_all(r.stdout) if d]

ras = {d["metadata"]["name"].split("-authenticationexecution-")[-1]: d
       for d in docs if d.get("kind") == "RESTAction"
       and "authenticationexecution" in d["metadata"]["name"]}
missing = {"observe", "create", "update", "delete"} - set(ras)
if missing:
    sys.exit(f"rendered chart missing RESTActions: {missing}")

rd = next(d for d in docs if d.get("kind") == "RestDefinition"
          and d["metadata"]["name"].endswith("authenticationexecution"))
res = rd["spec"]["resource"]
NOT_FOUND = res["observeApiRef"]["notFoundExpr"]["inline"]
UP_TO_DATE = res["observeApiRef"]["upToDateExpr"]["inline"]
IDENTIFIERS = res["identifiers"]

OBSERVE_FILTER = ras["observe"]["spec"]["filter"]
CREATE_STAGES = {s["name"]: s for s in ras["create"]["spec"]["api"]}
UPDATE_STAGES = {s["name"]: s for s in ras["update"]["spec"]["api"]}
DELETE_STAGES = {s["name"]: s for s in ras["delete"]["spec"]["api"]}
OBSERVE_STAGES = {s["name"]: s for s in ras["observe"]["spec"]["api"]}

print(f"extracted from rendered chart: observe filter, "
      f"{len(CREATE_STAGES)} create / {len(UPDATE_STAGES)} update / {len(DELETE_STAGES)} delete stages, "
      f"identifiers={IDENTIFIERS}")

LISTING = json.load(open(os.path.join(FIXTURES, "flow-executions.json")))


# ---------------------------------------------------------------------------
# rdc extras: identifiers resolved from spec (spec-first, omit-when-absent),
# +spec for create/update. The observe/list stages receive the listing under
# the api[] stage name ("executions" for observe; "list" for the mutations).
# ---------------------------------------------------------------------------
def extras(spec, include_spec):
    e = {"name": "cr-" + spec.get("provider", spec.get("alias", "x")), "namespace": "kogns"}
    for ident in IDENTIFIERS:
        if ident in spec:
            e[ident] = spec[ident]
    if include_spec:
        e["spec"] = spec
    # the `peers` stage's answer: the list of KeycloakAuthenticationExecution objects, here this one only (tests/execution-key has the others)
    e["peers"] = {"items": [{"metadata": {"name": e["name"], "namespace": e["namespace"], "creationTimestamp": "2026-01-01T00:00:00Z"}, "spec": spec}]}
    return e


def exec_ids(spec):
    """The identifiers the observe composes into status alongside the observed fields (typed by the OAS get response
    schema; an identifier absent from it is defaulted to string and reported as StatusFieldsResolved=False)."""
    return {"realm": spec.get("realm"), "flowAlias": spec.get("flowAlias"), "provider": spec.get("provider", ""),
            "alias": spec.get("alias", ""), "subFlow": spec.get("subFlow", False)}


def observe(spec, listing, attached=None, description=None):
    d = extras(spec, include_spec=False)
    d["executions"] = listing              # 404-tolerant list stage output
    if attached is not None:
        d["attached"] = attached           # the `attached` stage's output: one GET .../authentication/config/{id} per iterator item
    if description is not None:
        d["description"] = description     # the `description` stage's output: GET .../authentication/config-description/{providerId}
    return jq(OBSERVE_FILTER, d)


def iterate(stage, spec, listing, **more):
    """Run a mutation stage's dependsOn.iterator against the `list` snapshot."""
    d = extras(spec, include_spec=True)
    d["list"] = listing
    d.update(more)
    return jq(stage["dependsOn"]["iterator"], d)


# spec fixtures drawn from samples/20-authentication-mfa.yaml
COOKIE = {"realm": "mfa-demo", "flowAlias": "browser-mfa", "provider": "auth-cookie",
          "requirement": "ALTERNATIVE", "priority": 10}
FORMS = {"realm": "mfa-demo", "flowAlias": "browser-mfa", "subFlow": True,
         "alias": "browser-mfa-forms", "description": "Interactive forms (LoA ladder)",
         "requirement": "ALTERNATIVE", "priority": 30}
LOA2COND = {"realm": "mfa-demo", "flowAlias": "browser-mfa-loa2",
            "provider": "conditional-level-of-authentication", "requirement": "REQUIRED",
            "priority": 10, "configAlias": "loa2-condition",
            "config": {"loa-condition-level": "2", "loa-max-age": "0"}}


# ===========================================================================
# 1. OBSERVE — select the right level-0 entry and COMPOSE the status
# ===========================================================================
print("\n== observe: select level-0 entry + compose status ==")

s = observe(COOKIE, LISTING)
check("execution match composes found+id+requirement+priority",
      s == {"found": True, "reason": "", "id": "exec-cookie", "requirement": "ALTERNATIVE",
            "index": 0, "level": 0, "priority": 10, "configured": False, "configValues": {}, "configNotCompared": [], **exec_ids(COOKIE)}, s)

s = observe(FORMS, LISTING)
check("subflow matched by authenticationFlow+displayName (not providerId)",
      s.get("found") and s.get("id") == "flow-forms" and s.get("priority") == 30, s)

# a conditional-level-of-authentication execution lives at level>0 inside the
# browser-mfa listing but is level-0 within ITS OWN parent's listing — observe
# is always called with the parent flow (flowAlias) listing, so re-list under
# the loa2 subflow: only the two loa2 children are level-0 there.
LOA2_LISTING = [dict(e, level=0, index=i) for i, e in enumerate(
    e for e in LISTING if e["id"] in ("exec-loa2-condition", "exec-loa2-otp"))]
s = observe(LOA2COND, LOA2_LISTING)
check("configured=true when authenticationConfig is attached",
      s.get("found") and s.get("configured") is True and s.get("id") == "exec-loa2-condition", s)

# selection must ignore deeper-level rows that happen to share a providerId
DUP = LISTING + [{"id": "deep-cookie", "providerId": "auth-cookie", "level": 2,
                  "index": 9, "priority": 99, "requirement": "REQUIRED"}]
s = observe(COOKIE, DUP)
check("deeper-level row with same providerId is NOT selected (level-0 only)",
      s.get("id") == "exec-cookie", s)

# 404 / empty parent-flow listing composes {found:false} (create-gating)
s = observe(COOKIE, [])
check("empty listing composes {found:false} and the identifiers", s == {"found": False, "reason": "", **exec_ids(COOKIE)}, s)

# a provider not present composes {found:false}
NOPE = {"realm": "mfa-demo", "flowAlias": "browser-mfa", "provider": "nope"}
s = observe(NOPE, LISTING)
check("absent provider composes {found:false} and the identifiers", s == {"found": False, "reason": "", **exec_ids(NOPE)}, s)


# ===========================================================================
# 2. PREDICATES on the composed status (notFoundExpr / upToDateExpr)
# ===========================================================================
print("\n== predicates: notFoundExpr / upToDateExpr over composed status ==")


def not_found(spec, status):
    return jq(NOT_FOUND, {"spec": spec, "status": status})


def up_to_date(spec, status):
    return jq(UP_TO_DATE, {"spec": spec, "status": status})


check("notFound=true when status.found is false",
      not_found(COOKIE, {"found": False}) is True)
check("notFound=false when status.found is true",
      not_found(COOKIE, observe(COOKIE, LISTING)) is False)
check("upToDate=true when requirement+priority match and no config wanted",
      up_to_date(COOKIE, observe(COOKIE, LISTING)) is True)
check("upToDate=false on requirement drift",
      up_to_date(dict(COOKIE, requirement="REQUIRED"), observe(COOKIE, LISTING)) is False)
check("upToDate=false on priority drift",
      up_to_date(dict(COOKIE, priority=99), observe(COOKIE, LISTING)) is False)
check("upToDate=false when config declared but not attached ",
      up_to_date(dict(COOKIE, config={"x": "y"}), observe(COOKIE, LISTING)) is False)

# the VALUES of the attached config: a declared key whose value differs from what Keycloak holds is drift, an equal one is not,
# and a key Keycloak holds that the CR does not declare is not compared
CFG = {"id": "cfg-loa2", "alias": "loa2-condition", "config": {"loa-condition-level": "2", "loa-max-age": "0", "extra": "kept"}}
DESC = {"name": "Condition - Level of Authentication", "providerId": "conditional-level-of-authentication",
        "properties": [{"name": "loa-condition-level", "type": "String"}, {"name": "loa-max-age", "type": "String"}]}
for shape, attached in (("one object", CFG), ("a list of one", [CFG])):
    s = observe(LOA2COND, LOA2_LISTING, attached, DESC)
    check(f"observe composes the attached config's values ({shape})", s.get("configValues") == CFG["config"], s)
    check(f"upToDate=true when every declared config value equals Keycloak's, an undeclared live key ignored ({shape})", up_to_date(LOA2COND, s) is True, s)
    check(f"upToDate=false when a declared config value differs ({shape})",
          up_to_date(dict(LOA2COND, config={"loa-condition-level": "2", "loa-max-age": "5"}), s) is False)
    check(f"upToDate=false when a declared config key is missing in Keycloak's ({shape})",
          up_to_date(dict(LOA2COND, config={"loa-condition-level": "2", "new-key": "x"}), s) is False)
s = observe(LOA2COND, LOA2_LISTING, [])
check("an empty `attached` result composes configValues {} and not-compared [*] (a failed GET never raises)", s.get("configValues") == {} and s.get("configured") is True and s.get("configNotCompared") == ["*"], s)
check("upToDate=true when the config is attached but could not be read: unknown is not drift", up_to_date(LOA2COND, s) is True)
check("upToDate=true with no config declared, whatever Keycloak holds", up_to_date(COOKIE, observe(COOKIE, LISTING, CFG)) is True)

# SECRET settings: Keycloak's description of the step says which settings are secrets (a property flagged secret, or of type
# Password or Secret). Their values never reach the status; the names do, as configNotCompared; they are not compared. A setting the
# description does not know is compared. When the description cannot be read at all, nothing is reported and nothing is compared.
SECRET_CFG = {"id": "cfg-s", "alias": "loa2-condition",
              "config": {"loa-condition-level": "2", "loa-max-age": "0", "api-key": "VALUE-A", "token": "VALUE-B", "flagged": "VALUE-C",
                         "default.reference.value": "ref"}}
SECRET_DESC = {"properties": [{"name": "loa-condition-level", "type": "String"}, {"name": "loa-max-age", "type": "String"},
                              {"name": "api-key", "type": "Password"}, {"name": "token", "type": "secret"},
                              {"name": "flagged", "type": "String", "secret": True}]}
SECRET_SPEC = dict(LOA2COND, config={"loa-condition-level": "2", "loa-max-age": "0", "api-key": "VALUE-A", "default.reference.value": "ref"})
for shape, d in (("one object", SECRET_DESC), ("a list of one", [SECRET_DESC])):
    s = observe(LOA2COND, LOA2_LISTING, SECRET_CFG, d)
    check(f"secret settings are not in the status, whatever the property's type or flag ({shape})",
          sorted(s["configValues"]) == ["default.reference.value", "loa-condition-level", "loa-max-age"], s)
    check(f"no secret VALUE appears anywhere in the composed status ({shape})", not any(v in json.dumps(s) for v in ("VALUE-A", "VALUE-B", "VALUE-C")), s)
    check(f"configNotCompared names the secret settings ({shape})", sorted(s["configNotCompared"]) == ["api-key", "flagged", "token"], s)
    check(f"upToDate=true: a declared secret is not compared, the other declared values are ({shape})", up_to_date(SECRET_SPEC, s) is True, s)
    check(f"upToDate=false when a setting the description does not know differs ({shape})",
          up_to_date(dict(SECRET_SPEC, config=dict(SECRET_SPEC["config"], **{"default.reference.value": "other"})), s) is False)
    check(f"upToDate=false when a non-secret declared value differs although a secret is declared ({shape})",
          up_to_date(dict(SECRET_SPEC, config=dict(SECRET_SPEC["config"], **{"loa-max-age": "5"})), s) is False)
s = observe(LOA2COND, LOA2_LISTING, SECRET_CFG, [])
check("description unreadable: no value reaches the status and every setting is not compared",
      s["configValues"] == {} and s["configNotCompared"] == ["*"] and not any(v in json.dumps(s) for v in ("VALUE-A", "VALUE-B", "VALUE-C", "ref")), s)
check("description unreadable: upToDate does not claim a drift it cannot see", up_to_date(SECRET_SPEC, s) is True, s)
s = observe(LOA2COND, LOA2_LISTING, CFG, DESC)
check("no secret setting: configNotCompared is empty", s["configNotCompared"] == [], s)

# UNKNOWN IS NOT DRIFT: an execution with a config id whose config could not be read (403, 503, an empty answer) reports nothing and compares nothing
for what, att in (("403 error body", {"error": "HTTP 403 Forbidden"}), ("503 (no answer)", None), ("an empty list", []), ("an empty object", {})):
    s = observe(LOA2COND, LOA2_LISTING, att, DESC) if att is not None else observe(LOA2COND, LOA2_LISTING, None, DESC)
    check(f"config unreadable ({what}): configValues {{}} and configNotCompared [*]", s["configValues"] == {} and s["configNotCompared"] == ["*"], s)
    check(f"config unreadable ({what}): no update is asked for (upToDate=true)", up_to_date(LOA2COND, s) is True, s)
# a REAL empty config (answered, nothing stored) with a declared key IS drift
EMPTY_CFG = {"id": "cfg-empty", "alias": "loa2-condition", "config": {}}
s = observe(LOA2COND, LOA2_LISTING, EMPTY_CFG, DESC)
check("an answered, empty config reports nothing as not compared", s["configValues"] == {} and s["configNotCompared"] == [], s)
check("an answered, empty config with a declared key IS drift", up_to_date(LOA2COND, s) is False, s)
# EMPTY VALUES: a declared "" and a key Keycloak does not keep (missing or null) are equal; a declared "x" against missing is drift
s = observe(LOA2COND, LOA2_LISTING, {"id": "c", "alias": "a", "config": {"loa-condition-level": "2"}}, DESC)
check("a declared empty value equals a key Keycloak does not hold", up_to_date(dict(LOA2COND, config={"loa-condition-level": "2", "loa-max-age": ""}), s) is True, s)
s = observe(LOA2COND, LOA2_LISTING, {"id": "c", "alias": "a", "config": {"loa-condition-level": "2", "loa-max-age": None}}, DESC)
check("a declared empty value equals a null value", up_to_date(dict(LOA2COND, config={"loa-condition-level": "2", "loa-max-age": ""}), s) is True, s)
check("a declared non-empty value against a missing key is drift", up_to_date(dict(LOA2COND, config={"loa-condition-level": "2", "loa-max-age": "5"}), s) is False, s)

# the `description` stage: ONE GET, only when the matched execution has an attached config that was read
dit = OBSERVE_STAGES["description"]["dependsOn"]["iterator"]
def description_items(spec, listing, attached):
    d = extras(spec, include_spec=False)
    d["executions"] = listing
    if attached is not None:
        d["attached"] = attached
    return jq(dit, d)
check("description stage: one item {realm, providerId} when a config is attached and was read",
      description_items(LOA2COND, LOA2_LISTING, CFG) == [{"realm": "mfa-demo", "providerId": "conditional-level-of-authentication"}])
check("description stage: nothing when no config could be read (a failed GET)", description_items(LOA2COND, LOA2_LISTING, None) == [])
check("description stage: nothing for a sub-flow", description_items(FORMS, LOA2_LISTING, CFG) == [])
check("the description GET addresses /authentication/config-description/{providerId}",
      "/authentication/config-description/" in OBSERVE_STAGES["description"]["path"])

# the `attached` stage: ONE GET, only for the matched execution, only when a config is attached
it = OBSERVE_STAGES["attached"]["dependsOn"]["iterator"]
def attached_items(spec, listing):
    d = extras(spec, include_spec=False)
    d["executions"] = listing
    return jq(it, d)
check("attached stage: one item {realm, configId} when the matched execution has a config",
      attached_items(LOA2COND, LOA2_LISTING) == [{"realm": "mfa-demo", "configId": next(e["authenticationConfig"] for e in LOA2_LISTING if e["id"] == "exec-loa2-condition")}])
check("attached stage: nothing when the execution has no config", attached_items(COOKIE, LISTING) == [])
check("attached stage: nothing when the execution is absent", attached_items(NOPE, LISTING) == [] and attached_items(COOKIE, []) == [])
check("the config PUT addresses /authentication/config/{id} (a path Keycloak serves)",
      "/authentication/config/" in UPDATE_STAGES["configupdate"]["path"] and "authenticator-config" not in UPDATE_STAGES["configupdate"]["path"])


# ===========================================================================
# 3. CREATE fan-out — self-gating: 1 body when absent, [] when present
# ===========================================================================
print("\n== create: self-gated iterator fan-out ==")

# execution absent from the listing -> exactly one POST body
absent = [e for e in LISTING if e.get("providerId") != "auth-cookie"]
items = iterate(CREATE_STAGES["create"], COOKIE, absent)
check("absent execution -> exactly one create item", len(items) == 1, items)
if items:
    it = items[0]
    check("create item targets .../executions/execution (kind=execution)", it.get("kind") == "execution", it.get("kind"))
    check("create body carries provider + native priority",
          it.get("body") == {"provider": "auth-cookie", "priority": 10}, it.get("body"))
    # path template resolves against the item
    path = jq(unwrap(CREATE_STAGES["create"]["path"]), it)
    check("create path = /admin/realms/mfa-demo/authentication/flows/browser-mfa/executions/execution",
          path == "/admin/realms/mfa-demo/authentication/flows/browser-mfa/executions/execution", path)

# subflow absent -> flow body with alias/type/description/priority
absent_sub = [e for e in LISTING if e.get("displayName") != "browser-mfa-forms"]
items = iterate(CREATE_STAGES["create"], FORMS, absent_sub)
check("absent subflow -> exactly one create item", len(items) == 1, items)
if items:
    it = items[0]
    check("subflow create targets .../executions/flow (kind=flow)", it.get("kind") == "flow", it.get("kind"))
    check("subflow body = {alias,type=basic-flow,description,priority}",
          it.get("body") == {"alias": "browser-mfa-forms", "type": "basic-flow",
                             "description": "Interactive forms (LoA ladder)", "priority": 30},
          it.get("body"))

# SELF-GATING: execution ALREADY present -> empty iterator (no duplicate POST)
items = iterate(CREATE_STAGES["create"], COOKIE, LISTING)
check("present execution -> EMPTY create iterator (self-gating, no duplicate)", items == [], items)
items = iterate(CREATE_STAGES["create"], FORMS, LISTING)
check("present subflow -> EMPTY create iterator", items == [], items)


# ===========================================================================
# 4. PRIORITY — one PUT in place, judged by its effect; nothing is deleted to move it
# ===========================================================================
print("\n== update: priority drift is one PUT, read again, never a delete ==")
check("no pdel / pcreate stage exists", "pdel" not in UPDATE_STAGES and "pcreate" not in UPDATE_STAGES)
DRIFT = dict(COOKIE, priority=5)
w = iterate(UPDATE_STAGES["write"], DRIFT, LISTING)
check("the one PUT carries the desired priority in place", len(w) == 1 and w[0]["body"].get("priority") == 5 and w[0]["body"].get("id") == "exec-cookie", w)
check("no check stage: the reason is the observe's, not an error of the update", "check" not in UPDATE_STAGES)

# requirement PUT stage: matched entry echoed back with desired requirement
d = extras(dict(COOKIE, requirement="REQUIRED"), include_spec=True)
d["list"] = LISTING
REQ_IT = UPDATE_STAGES["write"]["dependsOn"]["iterator"]
items = jq(REQ_IT, d)
req_body = jq(unwrap(UPDATE_STAGES["write"]["payload"]), items[0])
check("requirement stage PUTs the matched entry with spec.requirement",
      len(items) == 1 and req_body.get("id") == "exec-cookie" and req_body.get("requirement") == "REQUIRED", items)
check("requirement stage: the matched entry is absent -> no PUT", jq(REQ_IT, dict(d, list=[])) == [])

# spec.waitFor on a sub-flow: it stays DISABLED until its own steps are complete
UPDATE_FILTER = ras["update"]["spec"]["filter"]
WSUB = {"realm": "krateo", "flowAlias": "parent", "subFlow": True, "alias": "block", "requirement": "CONDITIONAL",
        "waitFor": {"executions": 3, "configured": 1}}


def tree(req="DISABLED", inner=(), after=()):
    """a flow with a step before the sub-flow `block`, its inner steps, and what follows it"""
    return ([{"id": "before", "providerId": "auth-cookie", "level": 0, "requirement": "ALTERNATIVE", "authenticationConfig": "c0"},
             {"id": "block", "authenticationFlow": True, "displayName": "block", "level": 0, "requirement": req}]
            + list(inner) + list(after))


def gate(listing, **spec):
    """(what is PUT, the message raised or None)"""
    x = dict(extras(dict(WSUB, **spec), include_spec=True), list=listing)
    put = jq(REQ_IT, x)
    p = sh(["jq", "-c", UPDATE_FILTER], input=json.dumps(x))
    return [i["body"].get("requirement") for i in put], (p.stderr.strip() if p.returncode else None)


COND = {"id": "i1", "providerId": "conditional-user-attribute", "level": 1, "requirement": "REQUIRED", "authenticationConfig": "c1"}
NEST = {"id": "i2", "authenticationFlow": True, "displayName": "have", "level": 1, "requirement": "CONDITIONAL"}
FORM = {"id": "i3", "providerId": "auth-otp-form", "level": 2, "requirement": "ALTERNATIVE"}
OTHER = {"id": "o1", "authenticationFlow": True, "displayName": "other", "level": 0, "requirement": "REQUIRED"}
DEEP = {"id": "o2", "providerId": "auth-otp-form", "level": 1, "requirement": "REQUIRED", "authenticationConfig": "c9"}

put, msg = gate(tree())
check("waitFor: an empty sub-flow is not switched on, and the message says how far it is",
      put == [] and msg and "sub-flow block stays DISABLED" in msg and "0 of 3 steps, 0 of 1 configured" in msg, (put, msg))
put, msg = gate(tree(inner=[COND, NEST, dict(FORM, requirement="DISABLED")]))
check("waitFor: a step that is still DISABLED does not count", put == [] and msg and "2 of 3 steps, 1 of 1 configured" in msg, (put, msg))
put, msg = gate(tree(inner=[{k: v for k, v in COND.items() if k != "authenticationConfig"}, NEST, FORM]))
check("waitFor: all steps on but the config missing -> still waiting", put == [] and msg and "3 of 3 steps, 0 of 1 configured" in msg, (put, msg))
put, msg = gate(tree(inner=[COND], after=[OTHER, DEEP, DEEP]))
check("waitFor: the steps of a sibling sub-flow do not count", put == [] and msg and "1 of 3 steps, 1 of 1 configured" in msg, (put, msg))
put, msg = gate(tree(inner=[COND, NEST, FORM], after=[OTHER, DEEP]))
check("waitFor: complete (steps at any depth) -> switched on, nothing raised", put == ["CONDITIONAL"] and msg is None, (put, msg))
put, msg = gate(tree(req="CONDITIONAL", inner=[COND]), requirement="REQUIRED")
check("waitFor: a sub-flow that is already on is never held back", put == ["REQUIRED"] and msg is None, (put, msg))
put, msg = gate(tree(req="CONDITIONAL"), requirement="DISABLED")
check("waitFor: switching it off never waits", put == ["DISABLED"] and msg is None, (put, msg))
put, msg = gate(tree(), waitFor=None)
check("without waitFor the requirement is written at once, as before", put == ["CONDITIONAL"] and msg is None, (put, msg))


def counts(listing, spec=WSUB):
    s = observe({k: v for k, v in spec.items() if k != "waitFor"}, listing)
    return s.get("steps"), s.get("stepsConfigured")


check("status of a sub-flow: an empty one holds 0 steps", counts(tree()) == (0, 0), counts(tree()))
check("status of a sub-flow: steps at any depth, not those of a sibling, not a DISABLED one",
      counts(tree(inner=[COND, NEST, FORM, dict(COND, id="i4", requirement="DISABLED")], after=[OTHER, DEEP])) == (3, 1),
      counts(tree(inner=[COND, NEST, FORM, dict(COND, id="i4", requirement="DISABLED")], after=[OTHER, DEEP])))
s = observe({"realm": "krateo", "flowAlias": "parent", "provider": "auth-cookie"}, tree())
check("status of a step that is not a sub-flow has no step count", s.get("found") is True and "steps" not in s and "stepsConfigured" not in s, s)
s = observe(WSUB, [])
check("an absent sub-flow has no step count", s.get("found") is False and "steps" not in s, s)
x = dict(extras({"realm": "krateo", "flowAlias": "parent", "provider": "auth-cookie", "requirement": "REQUIRED", "waitFor": {"executions": 9}}, include_spec=True), list=tree())
check("waitFor on a step that is not a sub-flow is ignored", [i["body"]["requirement"] for i in jq(REQ_IT, x)] == ["REQUIRED"])

# config presence gating: create-config only when none attached
cfg_items = iterate(UPDATE_STAGES["configcreate"], LOA2COND, LOA2_LISTING)
check("configcreate is EMPTY when config already attached (presence-gated)",
      cfg_items == [], cfg_items)
DETACHED = [dict(e) for e in LOA2_LISTING]
for e in DETACHED:
    e.pop("authenticationConfig", None)
cfg_items = iterate(UPDATE_STAGES["configcreate"], LOA2COND, DETACHED)
check("configcreate emits one POST when config declared but not attached",
      len(cfg_items) == 1 and cfg_items[0].get("config") == {"loa-condition-level": "2", "loa-max-age": "0"}
      and cfg_items[0].get("alias") == "loa2-condition", cfg_items)


# ===========================================================================
# 5. DELETE iterator — [{realm,id}] when present, [] when flow is gone
# ===========================================================================
print("\n== delete: iterator (found -> delete-by-id; gone -> no-op) ==")

items = iterate(DELETE_STAGES["del"], COOKIE, LISTING)
check("present entry -> delete-by-id emitted",
      len(items) == 1 and items[0].get("id") == "exec-cookie" and items[0].get("realm") == "mfa-demo",
      items)
if items:
    dpath = jq(unwrap(DELETE_STAGES["del"]["path"]), items[0])
    check("delete path = /admin/realms/mfa-demo/authentication/executions/exec-cookie",
          dpath == "/admin/realms/mfa-demo/authentication/executions/exec-cookie", dpath)

# parent flow already gone -> list stage 404s (continueOnError) -> .list absent
d = extras(COOKIE, include_spec=True)   # no .list key at all (404-tolerant listError)
items = jq(DELETE_STAGES["del"]["dependsOn"]["iterator"], d)
check("parent flow gone (no listing) -> EMPTY delete iterator (finalizer released as no-op)",
      items == [], items)

# subflow delete matched by alias
items = iterate(DELETE_STAGES["del"], FORMS, LISTING)
check("subflow delete matched by alias -> delete-by-id",
      len(items) == 1 and items[0].get("id") == "flow-forms", items)



# ===========================================================================
# KeycloakServiceAccountRoleMapping (observe / apply / delete RESTActions)
# ===========================================================================
print()
print("KeycloakServiceAccountRoleMapping")
sras = {d["metadata"]["name"].split("-serviceaccountrolemapping-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction"
        and "serviceaccountrolemapping" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(sras) == {"observe", "apply", "delete"}, sorted(sras))
srd = next(d for d in docs if d.get("kind") == "RestDefinition"
           and d["metadata"]["name"].endswith("serviceaccountrolemapping"))
sres = srd["spec"]["resource"]
S_NOT_FOUND = sres["observeApiRef"]["notFoundExpr"]["inline"]
S_UP_TO_DATE = sres["observeApiRef"]["upToDateExpr"]["inline"]
S_GET = next(v for v in sres["verbsDescription"] if v["action"] == "get")
check("create and update both delegate to the apply RESTAction",
      sres["createApiRef"]["name"] == sres["updateApiRef"]["name"] == "kog-serviceaccountrolemapping-apply",
      (sres["createApiRef"]["name"], sres["updateApiRef"]["name"]))

SF = json.load(open(os.path.join(FIXTURES, "serviceaccountrolemapping.json")))
SSPEC = {"realm": "krateo", "clientId": "identity-lifecycle", "roleClientId": "realm-management",
         "roles": ["manage-users", "view-users", "query-groups"]}
SO = {s["name"]: s for s in sras["observe"]["spec"]["api"]}
SA_ = {s["name"]: s for s in sras["apply"]["spec"]["api"]}
SD = {s["name"]: s for s in sras["delete"]["spec"]["api"]}


SIDS = {"realm": SSPEC["realm"], "clientId": SSPEC["clientId"], "roleClientId": SSPEC["roleClientId"]}


def sx(**stages):
    """rdc extras (identifiers + whole spec) plus the given stage outputs."""
    d = {"name": "il-roles", "namespace": "kogns", "realm": SSPEC["realm"], "clientId": SSPEC["clientId"],
         "roleClientId": SSPEC["roleClientId"], "spec": SSPEC}
    d.update(stages)
    return d


def sit(stage, **stages):
    return jq(stage["dependsOn"]["iterator"], sx(**stages))


# --- resolution chain: order is fixed by dependsOn, paths template from the item only
check("observe chain order client -> rclient -> sa -> mapping",
      [s["name"] for s in sras["observe"]["spec"]["api"]] == ["client", "rclient", "sa", "mapping"]
      and SO["rclient"]["dependsOn"]["name"] == "client" and SO["sa"]["dependsOn"]["name"] == "rclient"
      and SO["mapping"]["dependsOn"]["name"] == "sa")
check("client lookup path is the exact clientId query",
      jq(unwrap(SO["client"]["path"]), sx()) == "/admin/realms/krateo/clients?clientId=identity-lifecycle")
items = sit(SO["sa"], client=SF["client"], rclient=SF["rclient"])
check("sa iterator resolves the client id", items == [{"realm": "krateo", "id": "c-il"}], items)
check("sa path", jq(unwrap(SO["sa"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-il/service-account-user")
items = sit(SO["sa"], client=[{"id": "c-x", "clientId": "identity-lifecycle-old"}], rclient=SF["rclient"])
check("sa iterator: a near-miss clientId does not match (exact compare)", items == [], items)
items = sit(SO["mapping"], client=SF["client"], rclient=SF["rclient"], sa=SF["sa"])
check("mapping iterator", items == [{"realm": "krateo", "uid": "u-sa", "rid": "c-rm"}], items)
check("mapping path", jq(unwrap(SO["mapping"]["path"]), items[0])
      == "/admin/realms/krateo/users/u-sa/role-mappings/clients/c-rm")
items = sit(SO["mapping"], client=SF["client"], rclient=SF["rclient"], saError=[{"code": 400}])
check("mapping iterator: no service account (400) -> skipped", items == [], items)

# --- observe compose + predicates
OF = sras["observe"]["spec"]["filter"]
st = jq(OF, sx(client=SF["client"], rclient=SF["rclient"], sa=SF["sa"], mapping=SF["mapping_exact"]))
check("observe composes found/userId/roleClientUuid and SORTED roles",
      st == {"found": True, "userId": "u-sa", "roleClientUuid": "c-rm",
             "roles": ["manage-users", "query-groups", "view-users"], **SIDS}, st)
check("exact set (any declared order) -> found and up to date",
      jq(S_NOT_FOUND, {"spec": SSPEC, "status": st}) is False and jq(S_UP_TO_DATE, {"spec": SSPEC, "status": st}) is True)
st2 = jq(OF, sx(client=SF["client"], rclient=SF["rclient"], sa=SF["sa"], mapping=SF["mapping_partial_with_extra"]))
check("missing + extra role -> drift", jq(S_UP_TO_DATE, {"spec": SSPEC, "status": st2}) is False, st2)
st3 = jq(OF, sx(client=SF["client"], rclient=SF["rclient"], sa=SF["sa"], mapping=[]))
check("no roles held yet -> found, drift (adopt then update)",
      st3.get("found") is True and jq(S_UP_TO_DATE, {"spec": SSPEC, "status": st3}) is False, st3)
for desc, kw in (("client not created yet", dict(client=[], rclient=SF["rclient"])),
                 ("service accounts disabled (400)", dict(client=SF["client"], rclient=SF["rclient"], saError=[{"code": 400}])),
                 ("unknown roleClientId", dict(client=SF["client"], rclient=[], sa=SF["sa"]))):
    st4 = jq(OF, sx(**kw))
    check(f"{desc} -> {{found:false}} -> notFound", st4 == {"found": False, **SIDS} and jq(S_NOT_FOUND, {"spec": SSPEC, "status": st4}) is True, st4)

# --- apply: add exactly the missing ones (with ids), remove exactly the extra ones, same snapshot
check("apply: resolution stages fail hard (no continueOnError before any mutation)",
      all(not SA_[n].get("continueOnError") for n in ("client", "rclient", "sa", "available", "mapping")))
base = dict(client=SF["client"], rclient=SF["rclient"], sa=SF["sa"], available=SF["available"])
items = sit(SA_["add"], mapping=SF["mapping_partial_with_extra"], **base)
check("add: POST body = the missing declared roles with ids",
      len(items) == 1 and sorted(items[0]["roles"], key=lambda r: r["name"])
      == [{"id": "r-mu", "name": "manage-users"}, {"id": "r-qg", "name": "query-groups"}], items)
check("add: verb POST + payload is the role array", SA_["add"].get("verb") == "POST"
      and jq(unwrap(SA_["add"]["payload"]), items[0]) == items[0]["roles"])
items = sit(SA_["remove"], mapping=SF["mapping_partial_with_extra"], **base)
check("remove: DELETE body = the extra held role only",
      items == [{"realm": "krateo", "uid": "u-sa", "rid": "c-rm", "roles": [{"id": "r-mr", "name": "manage-realm"}]}], items)
check("remove: verb DELETE, runs after add", SA_["remove"].get("verb") == "DELETE" and SA_["remove"]["dependsOn"]["name"] == "add")
check("exact set -> add and remove both skipped",
      sit(SA_["add"], mapping=SF["mapping_exact"], **base) == [] and sit(SA_["remove"], mapping=SF["mapping_exact"], **base) == [])
spec_unknown = dict(SSPEC, roles=["manage-users", "no-such-role"])
d = sx(mapping=[], **base); d["spec"] = spec_unknown
items = jq(SA_["add"]["dependsOn"]["iterator"], d)
check("add: an unknown role name is not sent (observe keeps reporting drift)",
      len(items) == 1 and items[0]["roles"] == [{"id": "r-mu", "name": "manage-users"}], items)
check("apply with no client yet -> every mutation skipped (no-op create)",
      sit(SA_["add"], client=[], rclient=SF["rclient"], available=SF["available"]) == []
      and sit(SA_["remove"], client=[], rclient=SF["rclient"]) == [])

# --- delete: remove every held role of the role client; gone client -> no-op; get verifies
items = sit(SD["del"], mapping=SF["mapping_exact"], client=SF["client"], rclient=SF["rclient"], sa=SF["sa"])
check("delete: DELETE body = every held role",
      len(items) == 1 and len(items[0]["roles"]) == 3 and SD["del"].get("verb") == "DELETE", items)
check("delete: client already gone -> no-op", sit(SD["del"], client=[], rclient=SF["rclient"]) == [])
check("delete: nothing held -> no-op", sit(SD["del"], mapping=[], client=SF["client"], rclient=SF["rclient"], sa=SF["sa"]) == [])
NFB = S_GET["notFoundBody"]["inline"]
check("get notFoundBody: [] = gone, roles held = present, non-array never reads as gone",
      jq(NFB, []) is True and jq(NFB, SF["mapping_exact"]) is False and jq(NFB, {}) is False)
check("get path params come from status",
      {(m["inPath"], m["inCustomResource"]) for m in S_GET["fieldMapping"]}
      == {("userId", "status.userId"), ("roleClientUuid", "status.roleClientUuid")})


# ===========================================================================
# KeycloakClientOptionalClientScope (observe / apply / delete RESTActions, NO get verb)
# ===========================================================================
print()
print("KeycloakClientOptionalClientScope")
oras = {d["metadata"]["name"].split("-clientoptionalclientscope-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "clientoptionalclientscope" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(oras) == {"observe", "apply", "delete"}, sorted(oras))
ord_ = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("clientoptionalclientscope"))
ores = ord_["spec"]["resource"]
check("no get verb (Keycloak has no per-assignment GET; rdc does not consult get for observeApiRef kinds)",
      [v["action"] for v in ores["verbsDescription"]] == ["create"], [v["action"] for v in ores["verbsDescription"]])
check("create and update both delegate to the apply RESTAction",
      ores["createApiRef"]["name"] == ores["updateApiRef"]["name"] == "kog-clientoptionalclientscope-apply")
O_NOT_FOUND = ores["observeApiRef"]["notFoundExpr"]["inline"]; O_UP = ores["observeApiRef"]["upToDateExpr"]["inline"]
OFX = json.load(open(os.path.join(FIXTURES, "clientoptionalclientscope.json")))
OSPEC = {"realm": "krateo", "clientId": "krateo-ide", "clientScope": "mcp"}
OO = {s["name"]: s for s in oras["observe"]["spec"]["api"]}
OA = {s["name"]: s for s in oras["apply"]["spec"]["api"]}
OD = {s["name"]: s for s in oras["delete"]["spec"]["api"]}


OIDS = dict(OSPEC)


def ox(**stages):
    d = {"name": "ide-mcp", "namespace": "kogns", "realm": "krateo", "clientId": "krateo-ide", "clientScope": "mcp", "spec": OSPEC}
    d.update(stages)
    return d


check("observe chain order client -> scope -> assigned",
      [s["name"] for s in oras["observe"]["spec"]["api"]] == ["client", "scope", "assigned"])
check("client lookup path is the exact clientId query",
      jq(unwrap(OO["client"]["path"]), ox()) == "/admin/realms/krateo/clients?clientId=krateo-ide")
items = jq(OO["assigned"]["dependsOn"]["iterator"], ox(client=OFX["client"], scope=OFX["scope"]))
check("assigned iterator resolves the EXACT clientId (not a near-miss)", items == [{"realm": "krateo", "id": "c-ide"}], items)
check("assigned path", jq(unwrap(OO["assigned"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/optional-client-scopes")
OF2 = oras["observe"]["spec"]["filter"]
st = jq(OF2, ox(client=OFX["client"], scope=OFX["scope"], assigned=OFX["assigned_with_mcp"]))
check("assigned -> found with both ids, and up to date",
      st == {"found": True, "clientUuid": "c-ide", "clientScopeId": "s-mcp", **OIDS}
      and jq(O_NOT_FOUND, {"spec": OSPEC, "status": st}) is False and jq(O_UP, {"spec": OSPEC, "status": st}) is True, st)
st = jq(OF2, ox(client=OFX["client"], scope=OFX["scope"], assigned=OFX["assigned_without_mcp"]))
check("not assigned (a similarly named scope is) -> notFound (create)",
      st.get("found") is False and jq(O_NOT_FOUND, {"spec": OSPEC, "status": st}) is True, st)
for desc, kw in (("client not created yet", dict(client=[], scope=OFX["scope"])),
                 ("scope not created yet", dict(client=OFX["client"], scope=[OFX["scope"][2]], assigned=OFX["assigned_with_mcp"])),
                 ("realm not created yet (404 on every lookup)", dict(clientError=[{"code": 404}], scopeError=[{"code": 404}]))):
    st = jq(OF2, ox(**kw))
    check(f"{desc} -> {{found:false}} -> notFound", st == {"found": False, **OIDS} and jq(O_NOT_FOUND, {"spec": OSPEC, "status": st}) is True, st)


def raises(program, data):
    """True when the jq program raises: snowplow then fails the resolve, so the controller neither reads an unknown
    as absent (observe) nor releases the finalizer (delete)."""
    return sh(["jq", "-c", program], input=json.dumps(data)).returncode != 0


for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}], scope=OFX["scope"])),
                 ("scope lookup 503", dict(client=OFX["client"], scopeError=[{"code": 503}], assigned=OFX["assigned_without_mcp"])),
                 ("optional list read failed (500)", dict(client=OFX["client"], scope=OFX["scope"], assignedError=[{"code": 500}])),
                 ("a transport failure recorded as plain text", dict(clientError=["dial tcp: refused"], scope=OFX["scope"])),
                 ("a 404 next to a 500", dict(clientError=[{"code": 404}], scopeError=[{"code": 500}]))):
    check(f"observe: {desc} -> raises, never absent", raises(OF2, ox(**kw)))
check("apply: resolution stages fail hard (no continueOnError before the mutation)",
      all(not OA[n].get("continueOnError") for n in ("client", "scope")))
items = jq(OA["assign"]["dependsOn"]["iterator"], ox(client=OFX["client"], scope=OFX["scope"]))
check("assign: one PUT to the resolved ids, no payload",
      items == [{"realm": "krateo", "cu": "c-ide", "sid": "s-mcp"}] and OA["assign"].get("verb") == "PUT" and "payload" not in OA["assign"]
      and jq(unwrap(OA["assign"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/optional-client-scopes/s-mcp", items)
check("assign: client or scope missing -> skipped (no-op)",
      jq(OA["assign"]["dependsOn"]["iterator"], ox(client=[], scope=OFX["scope"])) == []
      and jq(OA["assign"]["dependsOn"]["iterator"], ox(client=OFX["client"], scope=[])) == [])
items = jq(OD["unassign"]["dependsOn"]["iterator"], ox(client=OFX["client"], scope=OFX["scope"]))
check("unassign: one DELETE of exactly this assignment (other optional scopes untouched)",
      items == [{"realm": "krateo", "cu": "c-ide", "sid": "s-mcp"}] and OD["unassign"].get("verb") == "DELETE"
      and jq(unwrap(OD["unassign"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/optional-client-scopes/s-mcp", items)
check("delete chain: client -> scope -> unassign -> verify",
      [x["name"] for x in oras["delete"]["spec"]["api"]] == ["client", "scope", "unassign", "verify"]
      and OD["verify"]["dependsOn"]["name"] == "unassign" and "verb" not in OD["verify"])
DF = oras["delete"]["spec"]["filter"]
both = dict(client=OFX["client"], scope=OFX["scope"])
items = jq(OD["verify"]["dependsOn"]["iterator"], ox(**both))
check("verify: re-reads the client's optional scopes", items == [{"realm": "krateo", "id": "c-ide"}]
      and jq(unwrap(OD["verify"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/optional-client-scopes", items)
check("delete: the scope is gone from the list -> released", jq(DF, ox(**both, verify=OFX["assigned_without_mcp"])) == {})
check("delete: the scope is STILL assigned -> raises (finalizer held)", raises(DF, ox(**both, verify=OFX["assigned_with_mcp"])))
for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}])), ("scope lookup 500", dict(client=OFX["client"], scopeError=[{"code": 500}])),
                 ("DELETE 403", dict(**both, unassignError=[{"code": 403}], verify=OFX["assigned_without_mcp"])),
                 ("verification read 503", dict(**both, verifyError=[{"code": 503}]))):
    check(f"delete: {desc} -> raises (finalizer held)", raises(DF, ox(**kw)))
for desc, kw in (("realm gone (404s)", dict(clientError=[{"code": 404}], scopeError=[{"code": 404}])), ("client gone", dict(client=[], scope=OFX["scope"])),
                 ("client deleted mid-way (404 on DELETE and re-read)", dict(**both, unassignError=[{"code": 404}], verifyError=[{"code": 404}]))):
    check(f"delete: {desc} -> released", jq(DF, ox(**kw)) == {})
check("status is typed by statusSchema, covering exactly the composed fields",
      ores["observeApiRef"].get("statusSchema") == {"realm": "string", "clientId": "string", "clientScope": "string",
                                                    "found": "boolean", "clientUuid": "string", "clientScopeId": "string"}
      and sorted(ores["identifiers"] + ores["additionalStatusFields"]) == sorted(ores["observeApiRef"]["statusSchema"]))
crp = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("-clientregistrationpolicy"))
crpoas = yaml.safe_load(next(d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-clientregistrationpolicy"))["data"]["clientregistrationpolicy.yaml"])
cfgkeys = crpoas["components"]["schemas"]["PolicyConfig"]["properties"]
check("KeycloakClientRegistrationPolicy: every config key is requirePresentFields (a key Keycloak lacks is drift)",
      sorted(crp["spec"]["resource"]["requirePresentFields"]) == sorted("config." + k for k in cfgkeys))
check("KeycloakClientRegistrationPolicy: an empty list stays legal (the only way to clear a key)",
      "minItems" not in crpoas["components"]["schemas"]["StringList"])
check("unassign: client or scope already gone -> no-op",
      jq(OD["unassign"]["dependsOn"]["iterator"], ox(client=[], scope=OFX["scope"])) == [])
# ===========================================================================
print()
print("KeycloakClientDefaultClientScope")
dras = {d["metadata"]["name"].split("-clientdefaultclientscope-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "clientdefaultclientscope" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(dras) == {"observe", "apply", "delete"}, sorted(dras))
drd = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("clientdefaultclientscope"))
dres = drd["spec"]["resource"]
check("no get verb (Keycloak has no per-assignment GET; rdc does not consult get for observeApiRef kinds)",
      [v["action"] for v in dres["verbsDescription"]] == ["create"], [v["action"] for v in dres["verbsDescription"]])
check("create and update both delegate to the apply RESTAction",
      dres["createApiRef"]["name"] == dres["updateApiRef"]["name"] == "kog-clientdefaultclientscope-apply")
D_NOT_FOUND = dres["observeApiRef"]["notFoundExpr"]["inline"]; D_UP = dres["observeApiRef"]["upToDateExpr"]["inline"]
DFX = json.load(open(os.path.join(FIXTURES, "clientdefaultclientscope.json")))
DSPEC = {"realm": "krateo", "clientId": "krateo-ide", "clientScope": "mcp"}
DOO = {s["name"]: s for s in dras["observe"]["spec"]["api"]}
DAA = {s["name"]: s for s in dras["apply"]["spec"]["api"]}
DDD = {s["name"]: s for s in dras["delete"]["spec"]["api"]}


DIDS = dict(DSPEC)


def dx(**stages):
    d = {"name": "ide-mcp", "namespace": "kogns", "realm": "krateo", "clientId": "krateo-ide", "clientScope": "mcp", "spec": DSPEC}
    d.update(stages)
    return d


check("observe chain order client -> scope -> assigned",
      [s["name"] for s in dras["observe"]["spec"]["api"]] == ["client", "scope", "assigned"])
check("client lookup path is the exact clientId query",
      jq(unwrap(DOO["client"]["path"]), dx()) == "/admin/realms/krateo/clients?clientId=krateo-ide")
items = jq(DOO["assigned"]["dependsOn"]["iterator"], dx(client=DFX["client"], scope=DFX["scope"]))
check("assigned iterator resolves the EXACT clientId (not a near-miss)", items == [{"realm": "krateo", "id": "c-ide"}], items)
check("assigned path", jq(unwrap(DOO["assigned"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/default-client-scopes")
DF2 = dras["observe"]["spec"]["filter"]
st = jq(DF2, dx(client=DFX["client"], scope=DFX["scope"], assigned=DFX["assigned_with_mcp"]))
check("assigned -> found with both ids, and up to date",
      st == {"found": True, "clientUuid": "c-ide", "clientScopeId": "s-mcp", **DIDS}
      and jq(D_NOT_FOUND, {"spec": DSPEC, "status": st}) is False and jq(D_UP, {"spec": DSPEC, "status": st}) is True, st)
st = jq(DF2, dx(client=DFX["client"], scope=DFX["scope"], assigned=DFX["assigned_without_mcp"]))
check("not assigned (a similarly named scope is) -> notFound (create)",
      st.get("found") is False and jq(D_NOT_FOUND, {"spec": DSPEC, "status": st}) is True, st)
for desc, kw in (("client not created yet", dict(client=[], scope=DFX["scope"])),
                 ("scope not created yet", dict(client=DFX["client"], scope=[DFX["scope"][2]], assigned=DFX["assigned_with_mcp"])),
                 ("realm not created yet (404 on every lookup)", dict(clientError=[{"code": 404}], scopeError=[{"code": 404}]))):
    st = jq(DF2, dx(**kw))
    check(f"{desc} -> {{found:false}} -> notFound", st == {"found": False, **DIDS} and jq(D_NOT_FOUND, {"spec": DSPEC, "status": st}) is True, st)


for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}], scope=DFX["scope"])),
                 ("scope lookup 503", dict(client=DFX["client"], scopeError=[{"code": 503}], assigned=DFX["assigned_without_mcp"])),
                 ("default list read failed (500)", dict(client=DFX["client"], scope=DFX["scope"], assignedError=[{"code": 500}])),
                 ("a transport failure recorded as plain text", dict(clientError=["dial tcp: refused"], scope=DFX["scope"])),
                 ("a 404 next to a 500", dict(clientError=[{"code": 404}], scopeError=[{"code": 500}]))):
    check(f"observe: {desc} -> raises, never absent", raises(DF2, dx(**kw)))
check("apply: resolution stages fail hard (no continueOnError before the mutation)",
      all(not DAA[n].get("continueOnError") for n in ("client", "scope")))
items = jq(DAA["assign"]["dependsOn"]["iterator"], dx(client=DFX["client"], scope=DFX["scope"]))
check("assign: one PUT to the resolved ids, no payload",
      items == [{"realm": "krateo", "cu": "c-ide", "sid": "s-mcp"}] and DAA["assign"].get("verb") == "PUT" and "payload" not in DAA["assign"]
      and jq(unwrap(DAA["assign"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/default-client-scopes/s-mcp", items)
check("assign: client or scope missing -> skipped (no-op)",
      jq(DAA["assign"]["dependsOn"]["iterator"], dx(client=[], scope=DFX["scope"])) == []
      and jq(DAA["assign"]["dependsOn"]["iterator"], dx(client=DFX["client"], scope=[])) == [])
items = jq(DDD["unassign"]["dependsOn"]["iterator"], dx(client=DFX["client"], scope=DFX["scope"]))
check("unassign: one DELETE of exactly this assignment (other default scopes untouched)",
      items == [{"realm": "krateo", "cu": "c-ide", "sid": "s-mcp"}] and DDD["unassign"].get("verb") == "DELETE"
      and jq(unwrap(DDD["unassign"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/default-client-scopes/s-mcp", items)
check("delete chain: client -> scope -> unassign -> verify",
      [x["name"] for x in dras["delete"]["spec"]["api"]] == ["client", "scope", "unassign", "verify"]
      and DDD["verify"]["dependsOn"]["name"] == "unassign" and "verb" not in DDD["verify"])
DDF = dras["delete"]["spec"]["filter"]
both = dict(client=DFX["client"], scope=DFX["scope"])
items = jq(DDD["verify"]["dependsOn"]["iterator"], dx(**both))
check("verify: re-reads the client's default scopes", items == [{"realm": "krateo", "id": "c-ide"}]
      and jq(unwrap(DDD["verify"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-ide/default-client-scopes", items)
check("delete: the scope is gone from the list -> released", jq(DDF, dx(**both, verify=DFX["assigned_without_mcp"])) == {})
check("delete: the scope is STILL assigned -> raises (finalizer held)", raises(DDF, dx(**both, verify=DFX["assigned_with_mcp"])))
for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}])), ("scope lookup 500", dict(client=DFX["client"], scopeError=[{"code": 500}])),
                 ("DELETE 403", dict(**both, unassignError=[{"code": 403}], verify=DFX["assigned_without_mcp"])),
                 ("verification read 503", dict(**both, verifyError=[{"code": 503}]))):
    check(f"delete: {desc} -> raises (finalizer held)", raises(DDF, dx(**kw)))
for desc, kw in (("realm gone (404s)", dict(clientError=[{"code": 404}], scopeError=[{"code": 404}])), ("client gone", dict(client=[], scope=DFX["scope"])),
                 ("client deleted mid-way (404 on DELETE and re-read)", dict(**both, unassignError=[{"code": 404}], verifyError=[{"code": 404}]))):
    check(f"delete: {desc} -> released", jq(DDF, dx(**kw)) == {})
check("status is typed by statusSchema, covering exactly the composed fields",
      dres["observeApiRef"].get("statusSchema") == {"realm": "string", "clientId": "string", "clientScope": "string",
                                                    "found": "boolean", "clientUuid": "string", "clientScopeId": "string"}
      and sorted(dres["identifiers"] + dres["additionalStatusFields"]) == sorted(dres["observeApiRef"]["statusSchema"]))
check("unassign: client or scope already gone -> no-op",
      jq(DDD["unassign"]["dependsOn"]["iterator"], dx(client=[], scope=DFX["scope"])) == [])

# ===========================================================================
# KeycloakClientFlowBinding (observe / apply / delete RESTActions, NO get verb)
# ===========================================================================
print()
print("KeycloakClientFlowBinding")
fras = {d["metadata"]["name"].split("-clientflowbinding-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "clientflowbinding" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(fras) == {"observe", "apply", "delete"}, sorted(fras))
frd = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("clientflowbinding"))
fres = frd["spec"]["resource"]
check("no get verb (a client GET always answers 200, which would hold the delete finalizer forever)",
      [v["action"] for v in fres["verbsDescription"]] == ["create"], [v["action"] for v in fres["verbsDescription"]])
check("create and update both delegate to the apply RESTAction",
      fres["createApiRef"]["name"] == fres["updateApiRef"]["name"] == "kog-clientflowbinding-apply")
check("identifiers carry everything the observe needs (it is handed only the identifiers)",
      fres["identifiers"] == ["realm", "clientId", "type", "flowAlias"], fres["identifiers"])
fbasset = yaml.safe_load(next(d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-clientflowbinding"))["data"]["clientflowbinding.yaml"])
fin = fbasset["components"]["schemas"]["ClientFlowBindingInput"]
check("schema: clientId, type, flowAlias required; type is an enum of browser|direct_grant",
      sorted(fin["required"]) == ["clientId", "flowAlias", "type"] and fin["properties"]["type"]["enum"] == ["browser", "direct_grant"])
check("schema: clientId and type are immutable (self == oldSelf), flowAlias is not (editing it re-points)",
      all(fin["properties"][k]["x-kubernetes-validations"][0]["rule"] == "self == oldSelf" for k in ("clientId", "type"))
      and "x-kubernetes-validations" not in fin["properties"]["flowAlias"])
F_NOT_FOUND = fres["observeApiRef"]["notFoundExpr"]["inline"]; F_UP = fres["observeApiRef"]["upToDateExpr"]["inline"]
FFX = json.load(open(os.path.join(FIXTURES, "clientflowbinding.json")))
FSPEC = {"realm": "krateo", "clientId": "stepup-test", "type": "browser", "flowAlias": "stepup-browser"}
FO = {s["name"]: s for s in fras["observe"]["spec"]["api"]}
FA = {s["name"]: s for s in fras["apply"]["spec"]["api"]}
FD = {s["name"]: s for s in fras["delete"]["spec"]["api"]}


EX_PARTIAL = [{"requirement": "REQUIRED", "authenticationConfig": "c1"}, {"requirement": "DISABLED"}, {"requirement": "REQUIRED"}]
EX_FULL = [{"requirement": "REQUIRED", "authenticationConfig": "c1"}, {"requirement": "ALTERNATIVE", "authenticationFlow": True}, {"requirement": "REQUIRED"}]
WAIT = {"waitFor": {"executions": 3, "configured": 1}}


def fixslot(d):
    """Every claim in a fixture names its slot, as the controller writes it (compact JSON of the slot's parts)."""
    key = ["client", d["realm"], d["clientId"], d["type"]] if d.get("clientId") is not None else ["realm", d["realm"], d["type"]]
    for v in d.values():
        if isinstance(v, dict) and v.get("kind") == "Lease":
            v["metadata"]["annotations"].setdefault("kog.krateo.io/slot", json.dumps(key, separators=(",", ":"), ensure_ascii=False))
    return d


def autosucc(d):
    """What the successor GET answers by default: the oldest other binding of the slot in the list, as it is (found, same uid)."""
    items = (d.get("peers") or {}).get("items") or []
    oth = [x for x in items if x["spec"].get("realm") == d["realm"] and x["spec"].get("type") == d["type"]
           and x["spec"].get("clientId") == d.get("clientId") and x["metadata"]["uid"] != d["uid"] and not x["metadata"].get("deletionTimestamp")]
    oth.sort(key=lambda x: (x["metadata"]["creationTimestamp"], x["metadata"]["uid"]))
    if oth:
        d["succ"] = oth[0]
    return d


def lease(holder="u1", bound="", nxt="", ns="kogns", name="stepup-bind", rv="5", uid="L1"):
    """The claim of the slot as a fresh GET returns it."""
    return {"apiVersion": "coordination.k8s.io/v1", "kind": "Lease",
            "metadata": {"name": "kogflow-x", "namespace": "kogns", "uid": uid, "resourceVersion": rv,
                         "annotations": {"kog.krateo.io/holder-namespace": ns, "kog.krateo.io/holder-name": name,
                                         "kog.krateo.io/bound": bound, "kog.krateo.io/next": nxt}},
            "spec": {"holderIdentity": holder}}


def fx(**stages):
    d = {"name": "stepup-bind", "namespace": "kogns", "uid": "u1", "realm": "krateo", "clientId": "stepup-test", "type": "browser",
         "flowAlias": "stepup-browser", "spec": FSPEC,
         "kclients": {"items": []},  # default: the list succeeded and found nothing (a known answer)
         "claimget": lease("u1"), "peers": {"items": []},  # default: this binding holds the claim of its slot
         "flows": FFX["flows"]}
    d.update(stages)
    if "succ" not in stages:
        autosucc(d)
    d.setdefault("selfobj", {"metadata": {"uid": d["uid"], "name": d["name"], "namespace": d["namespace"]}})  # this binding, read by name: found
    return fixslot(d)


check("client lookup path is the exact clientId query",
      jq(unwrap(FO["client"]["path"]), fx()) == "/admin/realms/krateo/clients?clientId=stepup-test")
check("flows path", jq(unwrap(FO["flows"]["path"]), fx()) == "/admin/realms/krateo/authentication/flows")
FOF = fras["observe"]["spec"]["filter"]
st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"]))
check("bound to the flow with this alias -> bound, up to date",
      st == {"bound": True, "clientUuid": "c-step", "flowId": "f-step", "currentFlowId": "f-step", "reason": "", **FSPEC}
      and jq(F_NOT_FOUND, {"spec": FSPEC, "status": st}) is False and jq(F_UP, {"spec": FSPEC, "status": st}) is True, st)
check("the observe never reports not-found (a failed create would block the deletion); drift is the update path",
      F_NOT_FOUND == "false" and all(jq(F_NOT_FOUND, {"spec": FSPEC, "status": x}) is False for x in ({}, {"bound": False}, {"bound": True})))
st = jq(FOF, fx(client=FFX["client_unbound"], flows=FFX["flows"]))
check("override unset -> not bound (update), reason says so",
      st["bound"] is False and st["flowId"] == "f-step" and st["currentFlowId"] == ""
      and "not applied yet" in st["reason"] and jq(F_UP, {"spec": FSPEC, "status": st}) is False, st)
st = jq(FOF, fx(client=FFX["client_stale"], flows=FFX["flows"]))
check("override points at another flow id (the flow was recreated) -> not bound (re-point)",
      st["bound"] is False and st["currentFlowId"] == "f-old" and st["flowId"] == "f-step"
      and jq(F_UP, {"spec": FSPEC, "status": st}) is False, st)
st = jq(FOF, fx(client=FFX["client_only_dg"], flows=FFX["flows"]))
check("another override key set (direct_grant) does not count as the browser binding",
      st["bound"] is False and st["currentFlowId"] == "", st)
st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], flowAlias="stepup-browser-2"))
check("a similarly named alias is not matched (exact alias)", st["bound"] is False and st["flowId"] == "f-step2", st)
st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], clientId="stepup"))
check("a clientId prefix is not matched (the query is a substring search, the match is exact)",
      st["bound"] is False and st["clientUuid"] == "" and "client stepup not found" in st["reason"], st)
for desc, kw, want in (("flow alias that does not exist", dict(client=FFX["client_bound"], flows=FFX["flows"], flowAlias="nope"),
                        "authentication flow with alias nope not found in realm krateo"),
                       ("client that does not exist", dict(client=[], flows=FFX["flows"]), "client stepup-test not found in realm krateo"),
                       ("realm not created yet (404 on every lookup)", dict(clientError=[{"code": 404}], flowsError=[{"code": 404}]),
                        "client stepup-test not found in realm krateo")):
    st = jq(FOF, fx(**kw))
    check(f"{desc} -> bound:false with a reason that names it, still not reported as not-found",
          st["bound"] is False and st["reason"] == want and jq(F_UP, {"spec": FSPEC, "status": st}) is False
          and jq(F_NOT_FOUND, {"spec": FSPEC, "status": st}) is False, st)
for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}], flows=FFX["flows"])),
                 ("flows lookup 503", dict(client=FFX["client_bound"], flowsError=[{"code": 503}])),
                 ("a transport failure recorded as plain text", dict(clientError=["dial tcp: refused"], flows=FFX["flows"])),
                 ("a 404 next to a 500", dict(clientError=[{"code": 404}], flowsError=[{"code": 500}]))):
    check(f"observe: {desc} -> raises, never absent", raises(FOF, fx(**kw)))
FAF = fras["apply"]["spec"]["filter"]
check("apply: every stage before the write tolerates failure, so the filter always decides (definite outcome)",
      all(FA[n].get("continueOnError") and FA[n].get("errorKey") for n in ("client", "flows", "kclients", "claimpost", "claimget", "holderobj", "selfobj", "takeover", "execs", "intent", "bind", "confirm")))
for desc, kw in (("realm missing (404 on both lookups)", dict(clientError=[{"code": 404}], flowsError=[{"code": 404}])),
                 ("client lookup 404 only", dict(clientError=[{"code": 404}], flows=FFX["flows"]))):
    check(f"apply: {desc} -> a clean waiting answer (no error, the observe's reason says what is missing), and nothing is written",
          jq(FAF, fx(**kw)) == {} and jq(FA["intent"]["dependsOn"]["iterator"], fx(**kw)) == [] and jq(FA["claimpost"]["dependsOn"]["iterator"], fx(**kw)) == [])
for desc, kw in (("client lookup 503", dict(clientError=[{"code": 503}], flows=FFX["flows"])),
                 ("flows lookup 401", dict(client=FFX["client_unbound"], flows=None, flowsError=[{"code": 401}])),
                 ("a transport failure as plain text", dict(clientError=["dial tcp: refused"]))):
    check(f"apply: {desc} -> raises (retried), and nothing is written",
          raises(FAF, fx(**kw)) and "lookup failed" in sh(["jq", "-c", FAF], input=json.dumps(fx(**kw))).stderr
          and jq(FA["intent"]["dependsOn"]["iterator"], fx(**kw)) == [])
items = jq(FA["bind"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], intent=lease("u1", nxt="stepup-browser")))
check("bind: one PUT of ONLY clientId and the one override key, to the resolved client (sent only after the intention)",
      items == [{"realm": "krateo", "cu": "c-step",
                 "body": {"clientId": "stepup-test", "authenticationFlowBindingOverrides": {"browser": "f-step"}}}]
      and FA["bind"].get("verb") == "PUT" and unwrap(FA["bind"]["payload"]) == ".body"
      and jq(unwrap(FA["bind"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-step", items)
items = jq(FA["bind"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], type="direct_grant", intent=lease("u1", nxt="stepup-browser")))
check("bind: the key is the declared type", items[0]["body"]["authenticationFlowBindingOverrides"] == {"direct_grant": "f-step"}, items)
check("bind: a re-created flow (new id) is what gets written",
      jq(FA["bind"]["dependsOn"]["iterator"], fx(client=FFX["client_stale"], flows=[{"id": "f-new", "alias": "stepup-browser"}], intent=lease("u1", nxt="stepup-browser")))[0]
      ["body"]["authenticationFlowBindingOverrides"] == {"browser": "f-new"})
FAF = fras["apply"]["spec"]["filter"]
check("apply: both resolved and the claim held -> {}", jq(FAF, fx(client=FFX["client_unbound"], flows=FFX["flows"])) == {})
check("apply: a failed write raises", raises(FAF, fx(client=FFX["client_unbound"], flows=FFX["flows"], bindError=[{"code": 500}])))
check("apply: a flow alias that does not exist -> a clean waiting answer, nothing written",
      jq(FAF, fx(client=FFX["client_unbound"], flows=FFX["flows"], flowAlias="nope")) == {}
      and jq(FA["claimpost"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], flowAlias="nope")) == [])
check("apply: an empty answer for the client or the flows with no 404 raises (unknown, never waiting)",
      raises(FAF, fx(client=None, flows=FFX["flows"])) and raises(FAF, fx(client=FFX["client_unbound"], flows=None)))
check("apply: a client that does not exist -> a clean waiting answer, nothing written",
      jq(FAF, fx(client=[], flows=FFX["flows"])) == {} and jq(FA["claimpost"]["dependsOn"]["iterator"], fx(client=[], flows=FFX["flows"])) == [])
both_f = dict(client=FFX["client_unbound"], flows=FFX["flows"])
check("observe chain order client -> flows -> kclients, the last a CLUSTER-scope list through the Kubernetes API (no endpointRef, no iterator, no namespace segment)",
      [s_["name"] for s_ in fras["observe"]["spec"]["api"]][:3] == ["client", "flows", "kclients"]
      and "endpointRef" not in FO["kclients"] and "iterator" not in FO["kclients"]["dependsOn"]
      and FO["kclients"]["path"] == "/apis/keycloak.ogen.krateo.io/v1/keycloakclients"
      and "iterator" not in FA["kclients"]["dependsOn"] and FA["kclients"]["path"] == FO["kclients"]["path"])
for where, ns in (("another namespace than the binding's", "other-ns"), ("the binding's own namespace", "kogns")):
    kl = {"items": [{"metadata": {"name": "rival", "namespace": ns},
                     "spec": {"realm": "krateo", "clientId": "stepup-test", "authenticationFlowBindingOverrides": {"browser": "x"}}}]}
    st = jq(FOF, fx(**both_f, kclients=kl))
    check(f"second writer in {where} (cluster-wide list, no namespace filter) -> bound:false, the reason names it",
          st["bound"] is False and "KeycloakClient rival also declares" in st["reason"], st)
    check(f"bind: second writer in {where} -> nothing is written", jq(FA["intent"]["dependsOn"]["iterator"], fx(**both_f, kclients=kl)) == [])
    check(f"apply: second writer in {where} -> raises", raises(FAF, fx(**both_f, kclients=kl)))
st = jq(FOF, fx(**both_f, kclients=FFX["kclients_rival"]))
check("second writer: a KeycloakClient of the same client declaring the same key -> bound:false, the reason names it",
      st["bound"] is False and "KeycloakClient stepup-test also declares authenticationFlowBindingOverrides.browser" in st["reason"], st)
st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], kclients=FFX["kclients_rival"]))
check("second writer: not bound even when the override already equals the flow (both would keep writing it)", st["bound"] is False, st)
for desc, kc in (("another key", "kclients_other_key"), ("no override declared", "kclients_clean"), ("another realm", "kclients_other_realm")):
    st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], kclients=FFX[kc]))
    check(f"no second writer ({desc}) -> bound", st["bound"] is True and st["reason"] == "", st)
KFAIL = "cannot check for a second writer: listing KeycloakClients (cluster-wide) failed: "
for desc, kw in (("403 Forbidden", dict(kclients=None, kclientsError=[{"code": 403, "status": "Forbidden", "message": "keycloakclients is forbidden"}])),
                 ("a transport failure as plain text", dict(kclients=None, kclientsError=["dial tcp: refused"])),
                 ("no answer at all (stage skipped, no error recorded)", dict(kclients=None)),
                 ("an answer that is not a list", dict(kclients={"kind": "Status"}))):
    st = jq(FOF, fx(client=FFX["client_unbound"], flows=FFX["flows"], **kw))
    check(f"second writer unknown ({desc}) -> bound:false, reason names the failed list, never 'not applied yet'",
          st["bound"] is False and st["reason"].startswith(KFAIL) and "not applied yet" not in st["reason"], st)
    st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], **kw))
    check(f"second writer unknown ({desc}) -> not bound even when the override already equals the flow", st["bound"] is False, st)
    check(f"bind: second writer unknown ({desc}) -> nothing is written", jq(FA["intent"]["dependsOn"]["iterator"], fx(**both_f, **kw)) == [])
    r = sh(["jq", "-c", FAF], input=json.dumps(fx(**both_f, **kw)))
    check(f"apply: second writer unknown ({desc}) -> raises the same message", r.returncode != 0 and KFAIL in r.stderr, r.stderr)
st = jq(FOF, fx(client=FFX["client_bound"], flows=FFX["flows"], kclients=None, kclientsError=[{"code": 403, "status": "Forbidden"}]))
check("the reason carries the failure's code and status", "403 Forbidden" in st["reason"], st)
st = jq(FOF, fx(client=FFX["client_unbound"], flows=FFX["flows"], kclients={"items": []}))
check("positive control: an empty list is a KNOWN answer (no rival) -> not wedged, reason is 'not applied yet'",
      st["bound"] is False and "not applied yet" in st["reason"], st)
check("apply: an empty list -> the PUT ran", jq(FAF, fx(**both_f, kclients={"items": []})) == {})
st = jq(FOF, fx(client=[], flows=FFX["flows"], kclients=None, kclientsError=[{"code": 403}]))
check("a missing client is still reported first (nothing can be written, the list is moot)", "client stepup-test not found" in st["reason"], st)
check("delete: does not depend on the kclients list (it clears only this key)",
      "kclients" not in FD and all(x.get("dependsOn", {}).get("name") != "kclients" for x in fras["delete"]["spec"]["api"])
      and "kclients" not in fras["delete"]["spec"]["filter"])
check("bind: a second writer -> nothing is written", jq(FA["intent"]["dependsOn"]["iterator"], fx(**both_f, kclients=FFX["kclients_rival"])) == [])
check("bind: no second writer -> one PUT", len(jq(FA["intent"]["dependsOn"]["iterator"], fx(**both_f, kclients=FFX["kclients_clean"]))) == 1)
check("apply: a second writer -> raises, naming the KeycloakClient",
      raises(FAF, fx(**both_f, kclients=FFX["kclients_rival"]))
      and "KeycloakClient stepup-test also declares" in sh(["jq", "-c", FAF], input=json.dumps(fx(**both_f, kclients=FFX["kclients_rival"]))).stderr)
fb_role = [d for d in docs if d.get("kind") in ("Role", "ClusterRole") and d["metadata"]["name"].endswith("-clientflowbinding-list-clients")]
fb_bind = [d for d in docs if d.get("kind") in ("RoleBinding", "ClusterRoleBinding") and d["metadata"]["name"].endswith("-clientflowbinding-list-clients")]
check("RBAC: ONE ClusterRole (any namespace) that may only LIST keycloakclients",
      len(fb_role) == 1 and fb_role[0]["kind"] == "ClusterRole"
      and fb_role[0]["rules"] == [{"apiGroups": ["keycloak.ogen.krateo.io"], "resources": ["keycloakclients"], "verbs": ["list"]}], fb_role)
for kd_, rs_ in (("clientflowbinding", "keycloakclientflowbindings"), ("realmflowbinding", "keycloakrealmflowbindings")):
    cr_ = [d for d in docs if d.get("kind") == "ClusterRole" and d["metadata"]["name"].endswith("-%s-read-bindings" % kd_)]
    ro_ = [d for d in docs if d.get("kind") == "Role" and d["metadata"]["name"].endswith("-%s-claims" % kd_)]
    rb_ = [d for d in docs if d.get("kind") == "RoleBinding" and d["metadata"]["name"].endswith("-%s-claims" % kd_)]
    usr_ = "%s-keycloak.ogen.krateo.io-v1alpha1" % rs_
    check(f"RBAC {kd_}: get/list of its own kind cluster-wide, and get/create/update/delete on leases in the release namespace only, both for that controller's User only",
          len(cr_) == 1 and cr_[0]["rules"] == [{"apiGroups": ["keycloak.ogen.krateo.io"], "resources": [rs_], "verbs": ["get", "list"]}]
          and len(ro_) == 1 and ro_[0]["metadata"]["namespace"] == "kogns"
          and ro_[0]["rules"] == [{"apiGroups": ["coordination.k8s.io"], "resources": ["leases"], "verbs": ["get", "create", "update", "delete"]}]
          and len(rb_) == 1 and rb_[0]["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": usr_}], (cr_, ro_, rb_))
check("RBAC: bound by a ClusterRoleBinding to ONLY the flow-binding controller's authn User, not the shared group krateo:rdc",
      len(fb_bind) == 1 and fb_bind[0]["kind"] == "ClusterRoleBinding" and fb_bind[0]["roleRef"]["name"] == fb_role[0]["metadata"]["name"]
      and fb_bind[0]["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User",
                                      "name": "keycloakclientflowbindings-keycloak.ogen.krateo.io-v1alpha1"}], fb_bind)
fb_sa = [d for d in docs if d.get("kind") == "ServiceAccount" and d["metadata"]["name"] == "keycloakclientflowbindings-keycloak.ogen.krateo.io-v1alpha1"
         and d.get("apiVersion", "").startswith("serviceaccount.authn")]
check("RBAC: the User is the authn ServiceAccount CR's name (authn issues that as the username)", len(fb_sa) == 1)
for desc, extra in (("executionIdentity.enabled=false", ["--set", "executionIdentity.enabled=false"]),
                    ("clientflowbinding disabled", ["--set", "restDefinitions.clientflowbinding.enabled=false"])):
    rr = sh(["helm", "template", "kog", CHART, "--namespace", "kogns"] + extra)
    off = [d for d in yaml.safe_load_all(rr.stdout) if d and "clientflowbinding-list-clients" in d.get("metadata", {}).get("name", "")]
    check(f"RBAC: the cluster-wide list grant is absent when {desc}", rr.returncode == 0 and off == [], rr.stderr or off)
check("bind: client or flow missing -> skipped (no-op)",
      jq(FA["intent"]["dependsOn"]["iterator"], fx(client=[], flows=FFX["flows"])) == []
      and jq(FA["intent"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], flowAlias="nope")) == [])
check("delete chain: client -> flows -> claimpost -> claimget -> holderobj -> takeover -> peers -> execs -> clear -> verify -> handover -> claimdel",
      [x["name"] for x in fras["delete"]["spec"]["api"]] == ["client", "flows", "claimpost", "claimget", "holderobj", "selfobj", "takeover", "peers", "succ", "execs", "clear", "verify", "handover", "claimdel"]
      and FD["verify"]["dependsOn"]["name"] == "clear" and "verb" not in FD["verify"])
items = jq(FD["clear"]["dependsOn"]["iterator"], fx(client=FFX["client_bound"]))
check("clear: one PUT that empties ONLY this key (client, flow and other keys untouched)",
      items == [{"realm": "krateo", "cu": "c-step",
                 "body": {"clientId": "stepup-test", "authenticationFlowBindingOverrides": {"browser": ""}}}]
      and FD["clear"].get("verb") == "PUT" and unwrap(FD["clear"]["payload"]) == ".body"
      and jq(unwrap(FD["clear"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-step", items)
check("clear: key not set, or client already gone -> no write",
      jq(FD["clear"]["dependsOn"]["iterator"], fx(client=FFX["client_only_dg"])) == []
      and jq(FD["clear"]["dependsOn"]["iterator"], fx(client=[])) == [])
items = jq(FD["verify"]["dependsOn"]["iterator"], fx(client=FFX["client_bound"]))
check("verify: re-reads the client", items == [{"realm": "krateo", "id": "c-step"}]
      and jq(unwrap(FD["verify"]["path"]), items[0]) == "/admin/realms/krateo/clients/c-step", items)
FDF = fras["delete"]["spec"]["filter"]
check("delete: the key is gone (another key stays) -> released", jq(FDF, fx(client=FFX["client_bound"], verify=FFX["verify_cleared"])) == {})
check("delete: the key is STILL set -> raises (finalizer held)", raises(FDF, fx(client=FFX["client_bound"], verify=FFX["verify_still_set"])))
for desc, kw in (("client lookup 401", dict(clientError=[{"code": 401}])),
                 ("verification read 503", dict(client=FFX["client_bound"], verifyError=[{"code": 503}]))):
    check(f"delete: {desc} -> raises (finalizer held)", raises(FDF, fx(**kw)))
for desc, kw in (("realm gone (404)", dict(clientError=[{"code": 404}])), ("client gone", dict(client=[])),
                 ("client deleted mid-way (404 on the PUT and the re-read)",
                  dict(client=FFX["client_bound"], clearError=[{"code": 404}], verifyError=[{"code": 404}]))):
    check(f"delete: {desc} -> released", jq(FDF, fx(**kw)) == {})
check("status is typed by statusSchema, covering exactly the composed fields",
      fres["observeApiRef"].get("statusSchema") == {"realm": "string", "clientId": "string", "type": "string",
                                                    "flowAlias": "string", "bound": "boolean", "clientUuid": "string",
                                                    "flowId": "string", "currentFlowId": "string", "reason": "string"}
      and sorted(fres["identifiers"] + fres["additionalStatusFields"]) == sorted(fres["observeApiRef"]["statusSchema"]))
check("the KeycloakClient update still merges authenticationFlowBindingOverrides (partialFields), "
      "so a client edit never drops a key it does not declare",
      "authenticationFlowBindingOverrides" in next(v for v in next(d for d in docs if d.get("kind") == "RestDefinition"
          and d["metadata"]["name"].endswith("-client"))["spec"]["resource"]["verbsDescription"] if v["action"] == "update")["partialFields"])

FOTHER = dict(claimget=lease("u9", ns="kogns", name="a"))
FHOBJ = {"metadata": {"uid": "u9"}, "spec": {"realm": "krateo", "clientId": "stepup-test", "type": "browser", "flowAlias": "x"}}
FCL = dict(client=FFX["client_bound"], flows=FFX["flows"])
FLP = jq(unwrap(FO["claimget"]["path"]).strip(), fx())
check("client claim: read by name with a query; the name depends on realm, clientId and type",
      FLP.startswith("/apis/coordination.k8s.io/v1/namespaces/kogns/leases/kogflow-") and "?pretty=false&owner=" in FLP
      and jq(unwrap(FO["claimget"]["path"]).strip(), fx(clientId="other")) != FLP and jq(unwrap(FO["claimget"]["path"]).strip(), fx(type="direct_grant")) != FLP, FLP)
st = jq(FOF, fx(**FCL, **FOTHER))
check("client claim: somebody else holds it -> not bound even though the override equals the flow; the reason names the holder",
      st["bound"] is False and "kogns/a" in st["reason"], st)
check("client claim: somebody else's -> no intention, no PUT; the apply raises naming the holder",
      jq(FA["intent"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], **FOTHER)) == []
      and "kogns/a" in sh(["jq", "-c", FAF], input=json.dumps(fx(client=FFX["client_unbound"], flows=FFX["flows"], **FOTHER, holderobj=FHOBJ))).stderr)
check("client claim: holder gone (404) -> taken over with the resourceVersion; alive -> not",
      len(jq(FA["takeover"]["dependsOn"]["iterator"], fx(**FCL, **FOTHER, holderError=[{"code": 404}]))) == 1
      and jq(FA["takeover"]["dependsOn"]["iterator"], fx(**FCL, **FOTHER, holderobj=FHOBJ)) == [])
st = jq(FOF, fx(**FCL, claimget=None, claimGetError=[{"code": 403}]))
check("client claim: unreadable -> not bound, nothing written", st["bound"] is False and "cannot read the claim" in st["reason"], st)
check("client intent: `next` is written before the PUT, `bound` after; the second writer guard still holds",
      jq(FA["intent"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"]))[0]["body"]["metadata"]["annotations"]["kog.krateo.io/next"] == "stepup-browser"
      and jq(FA["intent"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], kclients=FFX["kclients_rival"])) == []
      and jq(FA["confirm"]["dependsOn"]["iterator"], fx(client=FFX["client_unbound"], flows=FFX["flows"], intent=lease("u1", nxt="stepup-browser", rv="6")))[0]["body"]["metadata"]["annotations"]["kog.krateo.io/bound"] == "stepup-browser")
FCUR = dict(client=FFX["client_bound"], flows=FFX["flows"])
FCLR = [{"realm": "krateo", "cu": "c-step", "body": {"clientId": "stepup-test", "authenticationFlowBindingOverrides": {"browser": ""}}}]
def fsucc(alias, uid="u2", deleting=False, wait=None):
    sp = {"realm": "krateo", "clientId": "stepup-test", "type": "browser", "flowAlias": alias}
    if wait:
        sp["waitFor"] = wait
    md = {"name": "s", "namespace": "kogns", "uid": uid, "creationTimestamp": "2026-12-22T11:00:00Z"}
    if deleting:
        md["deletionTimestamp"] = "2026-12-22T12:00:00Z"
    return {"metadata": md, "spec": sp, "status": {}}
check("client delete: the holder alone clears the key, then deletes the claim with preconditions",
      jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR)) == FCLR
      and jq(FD["claimdel"]["dependsOn"]["iterator"], fx(**FCUR))[0]["body"] == {"preconditions": {"uid": "L1", "resourceVersion": "5"}} and FD["claimdel"]["verb"] == "DELETE")
check("client delete: a NON-holder writes nothing", jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER)) == []
      and jq(FD["claimdel"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER)) == [] and jq(FD["handover"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER)) == [])
check("client delete: a successor naming the same flow leaves the key, the claim is handed over",
      jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [fsucc("stepup-browser")]})) == []
      and jq(FD["handover"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [fsucc("stepup-browser")]}))[0]["body"]["spec"]["holderIdentity"] == "u2")
check("client delete: a successor naming another flow that exists gets its flow set, never an empty key; a missing one clears",
      jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [fsucc("stepup-browser-2")]}))[0]["body"]["authenticationFlowBindingOverrides"] == {"browser": "f-step2"}
      and jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [fsucc("nope")]})) == FCLR)
check("client delete: a successor being deleted is no successor", jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [fsucc("stepup-browser-2", deleting=True)]})) == FCLR)
check("client delete: an unreadable claim raises and writes nothing", raises(FDF, fx(**FCUR, claimget=None, claimGetError=[{"code": 403}])) and jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, claimget=None, claimGetError=[{"code": 403}])) == [])
check("client delete: no claim after the POST raises and writes nothing; I hold the claim and the list, the flows or the successor's steps cannot be read -> nothing is written",
      raises(FDF, fx(**FCUR, claimget=None, claimGetError=[{"code": 404}])) and jq(FD["clear"]["dependsOn"]["iterator"], fx(**FCUR, claimget=None, claimGetError=[{"code": 404}])) == []
      and all(jq(FD["clear"]["dependsOn"]["iterator"], dict(fx(**FCUR), **kw_)) == [] and jq(FD["claimdel"]["dependsOn"]["iterator"], dict(fx(**FCUR), **kw_)) == []
              and raises(FDF, dict(fx(**FCUR), **kw_, verify=FFX["verify_cleared"]))
              for kw_ in (dict(peers=None, peersError=[{"code": 503}]), dict(flowsError=[{"code": 503}]), dict(peers={"items": [], "metadata": {"continue": "x"}}))))
check("client delete: a NON-holder whose holder is being deleted too waits (raises); the holder gone -> raises once and the claim is taken over",
      raises(FDF, fx(**FCUR, **FOTHER, holderobj=dict(FHOBJ, metadata={"uid": "u9", "deletionTimestamp": "2026-12-22T12:00:00Z"}), verify=FFX["verify_cleared"]))
      and raises(FDF, fx(**FCUR, **FOTHER, holderError=[{"code": 404}], verify=FFX["verify_cleared"]))
      and len(jq(FA["takeover"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER, holderobj=dict(FHOBJ, spec={"realm": "krateo", "clientId": "other", "type": "browser"})))) == 1
      and jq(FA["takeover"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER, holderobj=FHOBJ)) == [])
check("client delete: a failed handover or claim deletion (409) raises",
      raises(FDF, fx(**FCUR, verify=FFX["verify_cleared"], claimdelError=[{"code": 409}]))
      and raises(FDF, fx(**FCUR, peers={"items": [fsucc("stepup-browser")]}, handoverError=[{"code": 409}])))


# The successor is confirmed by a GET of the binding by namespace and name before anything is written for it: found, the same uid, not being
# deleted, the same slot. Anything else is "no successor": the key is cleared (the built-in way), the claim deleted, nothing handed over.
FSU = FD["succ"]["dependsOn"]["iterator"]
_s0 = fsucc("stepup-browser-2")
FNOSUCC_CASES = (
    ("found, same uid", {}, True),
    ("an empty answer", dict(succ={}), False), ("an empty string", dict(succ=""), False), ("no answer at all", dict(succ=None), False),
    ("a Status body", dict(succ={"kind": "Status", "status": "Failure", "code": 404, "reason": "NotFound"}), False),
    ("another uid (recreated under the same name)", dict(succ=dict(_s0, metadata=dict(_s0["metadata"], uid="u7"))), False),
    ("being deleted", dict(succ=dict(_s0, metadata=dict(_s0["metadata"], deletionTimestamp="2026-12-22T12:00:00Z"))), False),
    ("another slot now", dict(succ=dict(_s0, spec=dict(_s0["spec"], clientId="other"))), False),
)
for what_, kw_, ok_ in FNOSUCC_CASES:
    d_ = fx(**FCUR, peers={"items": [_s0]}, **kw_)
    d_.pop("succ") if kw_.get("succ", 1) is None else None
    hand_ = jq(FD["handover"]["dependsOn"]["iterator"], d_); cdel_ = jq(FD["claimdel"]["dependsOn"]["iterator"], d_); clr_ = jq(FD["clear"]["dependsOn"]["iterator"], d_)
    check(f"client delete: the successor GET answers '{what_}': " + ("the successor is used (handover, its flow set)" if ok_ else "no successor (the key is cleared, the claim deleted, no handover)"),
          (len(hand_) == 1 and cdel_ == [] and clr_ and clr_[0]["body"]["authenticationFlowBindingOverrides"] == {"browser": "f-step2"}) if ok_
          else (hand_ == [] and len(cdel_) == 1 and clr_ == FCLR), (hand_, cdel_, clr_))
items_ = jq(FSU, fx(**FCUR, peers={"items": [_s0, fsucc("later", uid="u5")]}))
check("client delete: the successor GET asks for the oldest other binding only, by namespace and name, with this binding's uid as the owner query",
      len(items_) == 1 and items_[0]["n"] == "s" and items_[0]["u"] == "u1"
      and jq(unwrap(FD["succ"]["path"]), items_[0]) == "/apis/keycloak.ogen.krateo.io/v1/namespaces/kogns/keycloakclientflowbindings/s?pretty=false&owner=u1"
      and FD["succ"]["errorKey"] == "succError" and FD["succ"]["continueOnError"] is True and FD["succ"]["dependsOn"]["name"] == "peers" and FD["execs"]["dependsOn"]["name"] == "succ", items_)
check("client delete: no other binding -> no successor GET", jq(FSU, fx(**FCUR)) == [] and jq(FSU, fx(**FCUR, peers={"items": [fsucc("x", deleting=True)]})) == [])
check("client claim reads carry the owner query: the claim, the holder and the peers (one read per object, never shared with another binding's)",
      all("&owner=" in jq(unwrap(st_["path"]).strip(), dict(fx(**FCUR), **extra_)) for st_, extra_ in (
          (FD["claimget"], {}), (FD["peers"], {}), (FD["holderobj"], dict(ns="n", n="m", u="u1", rv="7")), (FD["selfobj"], dict(ns="n", n="m", u="u1", rv="7")))))



# A 404 of the holder read counts as "gone" only if this binding, read by name through the same group and version in the same answer, is found
# with its own uid (a 404 can also mean that the API version is not served for a moment). A holder with another uid is gone without that.
FTO = FA["takeover"]["dependsOn"]["iterator"]
FSE = FA["selfobj"]["dependsOn"]["iterator"]
for what_, kw_, gone_ in (
    ("holder 404, own read found (uid ok)", dict(holderError=[{"code": 404}]), True),
    ("holder 404, own read 404", dict(holderError=[{"code": 404}], selfobj=None, selfError=[{"code": 404}]), False),
    ("holder 404, own read 503", dict(holderError=[{"code": 404}], selfobj=None, selfError=[{"code": 503}]), False),
    ("holder 404, own read empty", dict(holderError=[{"code": 404}], selfobj={}), False),
    ("holder 404, own read a Status body", dict(holderError=[{"code": 404}], selfobj={"kind": "Status", "status": "Failure", "code": 503}), False),
    ("holder 404, own read with another uid", dict(holderError=[{"code": 404}], selfobj={"metadata": {"uid": "u-other"}}), False),
    ("holder found with another uid, own read 503", dict(holderobj={"metadata": {"uid": "u-new"}, "spec": {}}, selfobj=None, selfError=[{"code": 503}]), True),
):
    d_ = fx(**FOTHER, **kw_)
    tk_ = jq(FTO, d_)
    check(f"client claim: {what_}: " + ("the claim is taken over" if gone_ else "unknown, nothing is taken over, apply and delete raise"),
          (len(tk_) == 1) if gone_ else (tk_ == [] and raises(FAF, d_) and raises(FDF, fx(**FCUR, **FOTHER, verify=FFX["verify_cleared"], **kw_))), tk_)
ho_ = jq(FA["holderobj"]["dependsOn"]["iterator"], fx(**FOTHER))
se_ = jq(FSE, fx(**FOTHER))
check("client claim: the holder read and the own read are asked for only when the claim is somebody else's, both with the Lease's resourceVersion for the query, the own read by this binding's name",
      len(ho_) == 1 and ho_[0]["rv"] == "5" and len(se_) == 1 and se_[0]["n"] == "stepup-bind" and se_[0]["rv"] == "5"
      and jq(FA["holderobj"]["dependsOn"]["iterator"], fx()) == [] and jq(FSE, fx()) == [], (ho_, se_))


def client_names(**kw):
    cg_ = lease(kw.get("uid", "u1"))
    cl_ = [dict(FFX["client_unbound"][0], clientId=kw.get("clientId", "stepup-test"))]
    full = fx(client=cl_, flows=FFX["flows"], claimget=cg_, **kw)
    return {
        "claimpost": jq(FA["claimpost"]["dependsOn"]["iterator"], full)[0]["body"]["metadata"]["name"],
        "claimget (apply)": lastseg(jq(unwrap(FA["claimget"]["path"]).strip(), dict(full, claimPostError=[{"code": 409}]))),
        "claimget (observe)": lastseg(jq(unwrap(FO["claimget"]["path"]).strip(), full)),
        "claimget (delete)": lastseg(jq(unwrap(FD["claimget"]["path"]).strip(), full)),
        "intent": lastseg(jq(FA["intent"]["dependsOn"]["iterator"], full)[0]["lease"]),
        "confirm": lastseg(jq(FA["confirm"]["dependsOn"]["iterator"], dict(full, intent=lease("u1", nxt="stepup-browser", rv="6")))[0]["lease"]),
        "takeover": lastseg(jq(FA["takeover"]["dependsOn"]["iterator"], fx(**FCUR, **FOTHER, holderError=[{"code": 404}], **kw))[0]["lease"]),
        "handover": lastseg(jq(FD["handover"]["dependsOn"]["iterator"], fx(**FCUR, peers={"items": [dict(fsucc("stepup-browser"), spec=dict(fsucc("stepup-browser")["spec"], realm=kw.get("realm", "krateo"), clientId=kw.get("clientId", "stepup-test"), type=kw.get("type", "browser")))]}, claimget=cg_, **kw))[0]["lease"]),
        "claimdel": lastseg(jq(FD["claimdel"]["dependsOn"]["iterator"], fx(**FCUR, claimget=cg_, **kw))[0]["lease"]),
    }
def lastseg(path):
    return path.split("?")[0].rsplit("/", 1)[-1]
FN0 = client_names()
check("client claim name: one slot, ONE name in every stage (each with its real input)", len(set(FN0.values())) == 1, FN0)
check("client claim name: another binding of the same slot computes the SAME name", set(client_names(name="zz", uid="u77", namespace="other").values()) == set(FN0.values()))
check("client claim name: another realm, client id or type -> another name, each again the same in every stage",
      all(len(set(client_names(**kw_).values())) == 1 and set(client_names(**kw_).values()) != set(FN0.values())
          for kw_ in (dict(realm="r2"), dict(clientId="other"), dict(type="direct_grant"))))
FWRITE_A = ("takeover", "intent", "bind", "confirm")
FWRITE_D = ("clear", "handover", "claimdel")
FKEYS = {"client": "clientError", "flows": "flowsError", "kclients": "kclientsError", "claimget": "claimGetError", "holderobj": "holderError", "selfobj": "selfError", "peers": "peersError", "execs": "execsError"}
def ftable(label, stages_of, writes, baselines):
    nbad = 0; ncase = 0
    for bname, base, relevant in baselines:
        if not [w for w in writes if jq(stages_of[w]["dependsOn"]["iterator"], base)]:
            check(f"{label}: baseline {bname} writes something when everything is read", False); continue
        for stage in relevant:
            for mname, vals in (("503", (None, [{"code": 503}])), ("403", (None, [{"code": 403}])), ("empty body", (None, None)), ("empty object", ({}, None)), ("empty string", ("", None)), ("a Status object with 503 as the body", ({"kind": "Status", "status": "Failure", "code": 503, "message": "unavailable"}, None))):
                d = json.loads(json.dumps(base)); d[stage] = vals[0]
                d.pop(FKEYS[stage], None)
                if vals[1] is not None:
                    d[FKEYS[stage]] = vals[1]
                ncase += 1
                ran = [w for w in writes if jq(stages_of[w]["dependsOn"]["iterator"], d)]
                if ran:
                    nbad += 1; print(f"  {label}: {bname}: {stage} -> {mname}: write stage(s) still run: {ran}")
    check(f"{label}: {ncase} cases (every read stage x 503, 403, empty body, empty object, empty string, a Status body): no write stage runs", nbad == 0 and ncase > 0)
FSW = fsucc("stepup-browser-2", wait=WAIT["waitFor"])
ftable("client apply", FA, FWRITE_A, (
    ("needs a PUT", fx(client=FFX["client_unbound"], flows=FFX["flows"]), ("client", "flows", "kclients", "claimget")),
    ("takes over a vanished holder", fx(**FCUR, **FOTHER, holderError=[{"code": 404}]), ("claimget", "holderobj", "selfobj")),
))
ftable("client delete", FD, FWRITE_D, (
    ("holder alone", fx(**FCUR), ("client", "flows", "claimget", "peers")),
    ("successor, same flow", fx(**FCUR, peers={"items": [fsucc("stepup-browser")]}), ("client", "flows", "claimget", "peers")),
    ("successor, other flow with waitFor", fx(**FCUR, peers={"items": [FSW]}, execs=EX_FULL), ("client", "flows", "claimget", "peers", "execs")),
))
check("client delete: gone only when the client list is a proper, EMPTY list; a 503 or an empty answer is unknown and writes nothing",
      jq(FD["claimdel"]["dependsOn"]["iterator"], fx(client=[], flows=FFX["flows"]))[0:1] != []
      and jq(FD["claimdel"]["dependsOn"]["iterator"], fx(client=None, clientError=[{"code": 503}], flows=FFX["flows"])) == []
      and raises(FDF, fx(client=None, clientError=[{"code": 503}], flows=FFX["flows"], verify=FFX["verify_cleared"])))


# ===========================================================================
# KeycloakUserRealmRoleMapping (observe / apply / delete RESTActions, NO get verb)
# ===========================================================================
print()
print("KeycloakUserRealmRoleMapping")
uras = {d["metadata"]["name"].split("-userrealmrolemapping-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "userrealmrolemapping" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(uras) == {"observe", "apply", "delete"}, sorted(uras))
urd = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("userrealmrolemapping"))
ures = urd["spec"]["resource"]
check("no get verb (the list always holds the default role: a get would hold the finalizer forever)",
      [v["action"] for v in ures["verbsDescription"]] == ["create"])
check("create and update both delegate to the apply RESTAction",
      ures["createApiRef"]["name"] == ures["updateApiRef"]["name"] == "kog-userrealmrolemapping-apply")
check("status is typed by statusSchema, covering exactly the composed fields",
      sorted(ures["identifiers"] + ures["additionalStatusFields"]) == sorted(ures["observeApiRef"]["statusSchema"])
      and set(ures["observeApiRef"]["statusSchema"].values()) <= {"string", "boolean"})
U_NOT_FOUND = ures["observeApiRef"]["notFoundExpr"]["inline"]
U_UP = ures["observeApiRef"]["upToDateExpr"]["inline"]
UF = json.load(open(os.path.join(FIXTURES, "userrealmrolemapping.json")))
USPEC = {"realm": "master", "username": "Admin-E2E", "roles": ["admin"]}
UO = {s["name"]: s for s in uras["observe"]["spec"]["api"]}
UA = {s["name"]: s for s in uras["apply"]["spec"]["api"]}
UD = {s["name"]: s for s in uras["delete"]["spec"]["api"]}
UIDS = {"realm": "master", "username": "Admin-E2E"}


def ux(spec=USPEC, **stages):
    d = {"name": "admin-e2e-roles", "namespace": "kogns", "realm": "master", "username": spec.get("username", "Admin-E2E"), "spec": spec}
    d.update(stages)
    return d


def sp(roles):
    """The CR's spec as the observe receives it: in the request extras, like the create and update RESTActions."""
    return dict(USPEC, roles=list(roles))


check("observe chain order user -> dr -> mapping -> rolecheck",
      [s["name"] for s in uras["observe"]["spec"]["api"]] == ["user", "dr", "mapping", "rolecheck"])
for kind_, ras_ in (("observe", uras["observe"]), ("apply", uras["apply"]), ("delete", uras["delete"])):
    check(f"{kind_}: no stage reads the CR through the Kubernetes API (every stage has an endpointRef to Keycloak, none a /apis path)",
          all("endpointRef" in st_ and "/apis/" not in st_["path"] for st_ in ras_["spec"]["api"]))
check("the chart renders no get-self ClusterRole or ClusterRoleBinding, and no grant on keycloakuserrealmrolemappings",
      not [d for d in docs if d.get("kind") in ("ClusterRole", "ClusterRoleBinding", "Role", "RoleBinding") and "get-self" in d["metadata"]["name"]]
      and "keycloakuserrealmrolemappings" not in json.dumps([d for d in docs if d.get("kind") in ("ClusterRole", "Role")]))
check("the observe's declared roles are read from the extras' spec (.spec.roles), as the create and update RESTActions read theirs",
      ".spec.roles" in UO["rolecheck"]["dependsOn"]["iterator"] and ".spec.roles" in UA["available"]["dependsOn"]["iterator"])
items = jq(UO["rolecheck"]["dependsOn"]["iterator"], ux(spec=sp(["admin", "a b", "admin"])))
check("rolecheck: ONE GET per declared role (unique), by name, url-encoded; no listing and no page size anywhere",
      items == [{"realm": "master", "n": "a b"}, {"realm": "master", "n": "admin"}]
      and [jq(unwrap(UO["rolecheck"]["path"]), i) for i in items] == ["/admin/realms/master/roles/a%20b", "/admin/realms/master/roles/admin"]
      and "max=" not in json.dumps(uras["observe"]["spec"]["api"]) and "max=" not in json.dumps(uras["apply"]["spec"]["api"]))
check("rolecheck: no declared roles -> nothing to check",
      jq(UO["rolecheck"]["dependsOn"]["iterator"], ux(spec=sp([]))) == [])
check("rolecheck tolerates a failure (404 = missing role is an answer, not a failure)", UO["rolecheck"].get("continueOnError") is True)
check("user lookup is the exact username query",
      jq(unwrap(UO["user"]["path"]), ux()) == "/admin/realms/master/users?exact=true&username=Admin-E2E")
items = jq(UO["mapping"]["dependsOn"]["iterator"], ux(user=UF["user"], dr=UF["dr"]))
check("mapping iterator: exact, case-insensitive match; a near-miss (admin-e2e2) is not the user",
      items == [{"realm": "master", "uid": "u-x"}], items)
check("mapping path", jq(unwrap(UO["mapping"]["path"]), items[0]) == "/admin/realms/master/users/u-x/role-mappings/realm")
check("mapping iterator: no such user -> skipped", jq(UO["mapping"]["dependsOn"]["iterator"], ux(user=[UF["user"][1]])) == [])

UOF = uras["observe"]["spec"]["filter"]


def rolecheck_for(roles):
    """What snowplow leaves in dict.rolecheck: the representations of the roles that answered 200 (one -> an object)."""
    have = [r for r in UF["available"] if r["name"] in roles]
    return have[0] if len(have) == 1 else have


def uobs(mapping, roles=("admin",), errors=None, **kw):
    d = dict(user=UF["user"], dr=UF["dr"], rolecheck=rolecheck_for(roles), spec=sp(roles), mapping=mapping)
    if errors is not None:
        d["rolecheckError"] = errors
    d.update(kw)
    return jq(UOF, ux(**d))


st = uobs(UF["mapping_exact"])
check("observe composes found/userId/defaultRole and the held names as a sorted JSON string",
      st == {"found": True, "userId": "u-x", "defaultRole": "default-roles-master",
             "heldRoles": '["admin","default-roles-master"]', "reason": "", **UIDS}, st)
check("declared set held (default role held but unmanaged) -> found, up to date",
      jq(U_NOT_FOUND, {"spec": USPEC, "status": st}) is False and jq(U_UP, {"spec": USPEC, "status": st}) is True)
st2 = uobs(UF["mapping_default_only"])
check("only the default role held -> found, drift (adopt then add)", jq(U_UP, {"spec": USPEC, "status": st2}) is False, st2)
st3 = uobs(UF["mapping_with_extra"])
check("an extra role held by hand -> drift", jq(U_UP, {"spec": USPEC, "status": st3}) is False, st3)
check("an empty declared set with only the default role held -> up to date (default role unmanaged)",
      jq(U_UP, {"spec": dict(USPEC, roles=[]), "status": st2}) is True)
check("the default role DECLARED and held -> up to date; declared and not held -> drift",
      jq(U_UP, {"spec": dict(USPEC, roles=["admin", "default-roles-master"]), "status": st}) is True
      and jq(U_UP, {"spec": dict(USPEC, roles=["admin", "default-roles-master"]), "status": {**st, "heldRoles": '["admin"]'}}) is False)
check("declared set in another order -> still up to date",
      jq(U_UP, {"spec": dict(USPEC, roles=["admin", "admin"]), "status": st}) is True)
st4 = jq(UOF, ux(spec=sp(["admin"]), user=[], rolecheck=rolecheck_for(["admin"])))
check("user not created yet -> {found:false} -> notFound", st4 == {"found": False, "reason": "", **UIDS} and jq(U_NOT_FOUND, {"spec": USPEC, "status": st4}) is True, st4)
st4 = jq(UOF, ux(spec=sp(["admin"]), userError=[{"code": 404}]))
check("realm gone (404) -> {found:false}", st4["found"] is False, st4)
# --- status.reason: composed by the OBSERVE only, from the CR's own spec.roles and the realm's roles
MISSING = "realm role(s) not found in realm master: "
r_none = uobs(UF["mapping_exact"])["reason"]
N404 = {"code": 404, "status": "Failure", "reason": "NotFound"}
r_one = uobs(UF["mapping_default_only"], roles=("admin", "no-such-role"), errors=[N404])["reason"]
r_two = uobs(UF["mapping_default_only"], roles=("admin", "x-one", "x-two"), errors=[N404, N404])["reason"]
check("reason: none missing -> empty", r_none == "", r_none)
check("reason: one missing -> names it and the realm, and only it", r_one == MISSING + "no-such-role", r_one)
check("reason: two missing -> both named, sorted", r_two == MISSING + "x-one, x-two", r_two)
check("reason is a pure function of the spec and Keycloak: the same inputs give the same reason, whatever is held",
      uobs(UF["mapping_exact"], roles=("admin", "no-such-role"), errors=[N404])["reason"] == r_one
      == uobs(UF["mapping_with_extra"], roles=("admin", "no-such-role"), errors=[N404])["reason"])
r_500 = uobs(UF["mapping_exact"], roles=("admin", "no-such-role"), errors=[{"code": 500, "status": "Failure", "reason": "InternalError", "message": "boom"}])["reason"]
check("reason: a NON-404 error on a role lookup is NOT folded into 'missing': it says the lookup failed and names the status",
      r_500.startswith("cannot tell whether realm role(s) exist in realm master: no-such-role") and "500" in r_500 and "InternalError" in r_500 and "not found" not in r_500, r_500)
r_mixed = uobs(UF["mapping_exact"], roles=("admin", "x-one", "x-two"), errors=[N404, {"code": 503}])["reason"]
check("reason: a 404 next to a 503 -> the lookup failed (the unaccounted roles are not declared missing)",
      r_mixed.startswith("cannot tell whether") and "503" in r_mixed and "not found" not in r_mixed, r_mixed)
r_txt = uobs(UF["mapping_exact"], roles=("admin", "no-such-role"), errors=["dial tcp: refused"])["reason"]
check("reason: a transport failure recorded as text is also not 'missing'", r_txt.startswith("cannot tell whether") and "dial tcp" in r_txt, r_txt)
check("reason: every declared role present -> empty even with several roles", uobs(UF["mapping_exact"], roles=("admin", "create-realm"))["reason"] == "")
check("reason: a missing user does not hide a missing role",
      jq(UOF, ux(spec=sp(["no-such-role"]), user=[], rolecheck=[], rolecheckError=[{"code": 404}]))["reason"] == MISSING + "no-such-role")
check("a missing role keeps the CR NOT up to date even when the held set equals the declared set",
      jq(U_UP, {"spec": dict(USPEC, roles=["admin", "no-such-role"]), "status": {**st, "reason": r_one, "heldRoles": '["admin","no-such-role"]'}}) is False)
check("reason: the spec is the only source of the declared roles: an observe without spec.roles reports nothing missing",
      jq(UOF, ux(spec={k: v for k, v in USPEC.items() if k != "roles"}, user=UF["user"], dr=UF["dr"], mapping=UF["mapping_exact"]))["reason"] == "")
check("the reason is composed by the observe only: the apply composes nothing and the delete none",
      uras["apply"]["spec"]["filter"] == "{}" and '"reason"' not in json.dumps(uras["apply"]["spec"]["api"])
      and not re.search(r"\breason\s*:", uras["delete"]["spec"]["filter"]))
# the assertion the e2e makes on the message, with a paired control
check("control: a reason that lacks the role name does not satisfy the name assertion; one that has it does",
      ("no-such-role" in MISSING) is False and ("no-such-role" in r_one) is True)
for desc, kw in (("user lookup 401", dict(userError=[{"code": 401}])),
                 ("mapping read 500", dict(user=UF["user"], dr=UF["dr"], mappingError=[{"code": 500}])),
                 ("realm read 503", dict(user=UF["user"], drError=[{"code": 503}])),
                 ("a transport failure recorded as plain text", dict(userError=["dial tcp: refused"]))):
    check(f"observe: {desc} -> raises, never absent", raises(UOF, ux(**kw)))

# --- apply: add exactly the missing existing roles (with ids), remove exactly the extra ones, never the default role
check("apply: the user, realm and mapping reads fail hard (no continueOnError before any mutation)",
      all(not UA[n].get("continueOnError") for n in ("user", "dr", "mapping")))
check("apply chain order", [s["name"] for s in uras["apply"]["spec"]["api"]] == ["user", "dr", "available", "mapping", "add", "remove"])
items = jq(UA["available"]["dependsOn"]["iterator"], ux(spec=dict(USPEC, roles=["admin", "a b", "admin"])))
check("apply: ONE GET per declared role (unique, url-encoded); a missing one (404) is an answer, so the stage tolerates it",
      items == [{"realm": "master", "n": "a b"}, {"realm": "master", "n": "admin"}]
      and [jq(unwrap(UA["available"]["path"]), i) for i in items] == ["/admin/realms/master/roles/a%20b", "/admin/realms/master/roles/admin"]
      and UA["available"].get("continueOnError") is True)
check("apply: a write's OWN failure must surface: add and remove carry no continueOnError (snowplow would record it under errorKey and still answer 200)",
      not UA["add"].get("continueOnError") and not UA["remove"].get("continueOnError") and "errorKey" not in UA["add"] and "errorKey" not in UA["remove"])
check("apply: the writes still run when a declared role is missing: add depends on `mapping`, a read that tolerates nothing it does not need, "
      "never on `available` (whose 404 is an answer); remove depends on add",
      UA["add"]["dependsOn"]["name"] == "mapping" and UA["remove"]["dependsOn"]["name"] == "add"
      and not UA["mapping"].get("continueOnError") and UA["available"].get("continueOnError") is True)
base1 = dict(user=UF["user"], dr=UF["dr"], available=rolecheck_for(["admin"]))
check("add with only the existing declared role answered (one object, not a list): the missing one is skipped",
      jq(UA["add"]["dependsOn"]["iterator"], ux(spec=dict(USPEC, roles=["admin", "no-such-role"]), mapping=UF["mapping_default_only"], **base1))[0]["roles"] == [{"id": "r-admin", "name": "admin"}])
base = dict(user=UF["user"], dr=UF["dr"], available=UF["available"])
items = jq(UA["add"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_default_only"], **base))
check("add: POST body = the missing declared role, with its id", items == [{"realm": "master", "uid": "u-x", "roles": [{"id": "r-admin", "name": "admin"}]}], items)
check("add: verb POST + payload is the role array", UA["add"].get("verb") == "POST" and jq(unwrap(UA["add"]["payload"]), items[0]) == items[0]["roles"])
items = jq(UA["remove"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_with_extra"], **base))
check("remove: DELETE body = the extra held role only (not the declared one, not the default role)",
      items == [{"realm": "master", "uid": "u-x", "roles": [{"id": "r-cr", "name": "create-realm"}]}], items)
check("remove: verb DELETE, runs after add", UA["remove"].get("verb") == "DELETE" and UA["remove"]["dependsOn"]["name"] == "add")
check("remove: the default role alone is never removed",
      jq(UA["remove"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_default_only"], **base)) == [])
check("remove: a DECLARED default role is not removed either",
      jq(UA["remove"]["dependsOn"]["iterator"], ux(spec=dict(USPEC, roles=["admin", "default-roles-master"]), mapping=UF["mapping_exact"], **base)) == [])
check("exact set -> add and remove both skipped",
      jq(UA["add"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_exact"], **base)) == []
      and jq(UA["remove"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_exact"], **base)) == [])
check("composite roles are never expanded: the lookup is the direct mapping (role-mappings/realm, not /composite)",
      "composite" not in unwrap(UA["mapping"]["path"]))
spec_unknown = dict(USPEC, roles=["admin", "no-such-role"])
items = jq(UA["add"]["dependsOn"]["iterator"], ux(spec=spec_unknown, mapping=UF["mapping_default_only"], **base))
check("add: an unknown role name is not sent", items[0]["roles"] == [{"id": "r-admin", "name": "admin"}], items)
check("apply with no user yet -> every mutation skipped (no-op create)",
      jq(UA["add"]["dependsOn"]["iterator"], ux(user=[], dr=UF["dr"], available=UF["available"])) == []
      and jq(UA["remove"]["dependsOn"]["iterator"], ux(user=[], dr=UF["dr"], available=UF["available"])) == [])
check("apply composes nothing: its filter is {}", uras["apply"]["spec"]["filter"] == "{}")

# --- delete: remove every held role but the default role, verify by re-reading
check("delete chain order", [s["name"] for s in uras["delete"]["spec"]["api"]] == ["user", "dr", "mapping", "del", "verify"])
items = jq(UD["del"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_with_extra"], user=UF["user"], dr=UF["dr"]))
check("delete: DELETE body = every held role except the default role",
      len(items) == 1 and sorted(r["name"] for r in items[0]["roles"]) == ["admin", "create-realm"] and UD["del"].get("verb") == "DELETE", items)
check("delete: only the default role held -> no-op", jq(UD["del"]["dependsOn"]["iterator"], ux(mapping=UF["mapping_default_only"], user=UF["user"], dr=UF["dr"])) == [])
check("delete: user already gone -> no-op", jq(UD["del"]["dependsOn"]["iterator"], ux(user=[])) == [])
UDF = uras["delete"]["spec"]["filter"]
check("delete: only the default role remains -> released",
      jq(UDF, ux(user=UF["user"], dr=UF["dr"], verify=UF["mapping_default_only"])) == {})
check("delete: a managed role is STILL mapped -> raises (finalizer held), naming it",
      "admin" in sh(["jq", "-c", UDF], input=json.dumps(ux(user=UF["user"], dr=UF["dr"], verify=UF["mapping_exact"]))).stderr)
for desc, kw in (("user lookup 401", dict(userError=[{"code": 401}])),
                 ("verification read 503", dict(user=UF["user"], dr=UF["dr"], verifyError=[{"code": 503}])),
                 ("delete call 500", dict(user=UF["user"], dr=UF["dr"], mappingError=[{"code": 500}]))):
    check(f"delete: {desc} -> raises (finalizer held)", raises(UDF, ux(**kw)))
for desc, kw in (("realm gone (404)", dict(userError=[{"code": 404}])), ("user gone", dict(user=[])),
                 ("user deleted mid-way (404 on the re-read)", dict(user=UF["user"], dr=UF["dr"], verifyError=[{"code": 404}]))):
    check(f"delete: {desc} -> released", jq(UDF, ux(**kw)) == {})

# ===========================================================================
# KeycloakUser credentials[].applyOn: the update body (requestTransform) drops a create-only credential
# ===========================================================================
print()
print("KeycloakUser credentials[].applyOn")
urd2 = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("-user"))
upd = next(v for v in urd2["spec"]["resource"]["verbsDescription"] if v["action"] == "update")
RT = upd["requestTransform"]["inline"]
crt = next(v for v in urd2["spec"]["resource"]["verbsDescription"] if v["action"] == "create")["requestTransform"]["inline"]
check("create: applyOn is stripped from every credential (Keycloak rejects it) and the credential is kept, whatever its applyOn",
      jq(crt, {"username": "a", "credentials": [{"type": "password", "value": "x", "applyOn": "create"}, {"type": "otp", "applyOn": "always"}]})
      == {"username": "a", "credentials": [{"type": "password", "value": "x"}, {"type": "otp"}]})
check("create: no credentials -> the body is unchanged", jq(crt, {"username": "a"}) == {"username": "a"})
PW = {"type": "password", "temporary": True, "value": "x"}
OTP = {"type": "otp", "secretData": "y"}
check("applyOn create: the password is NOT in the update body (and no empty credentials key is left)",
      jq(RT, {"username": "a", "credentials": [dict(PW, applyOn="create")]}) == {"username": "a"})
check("applyOn always: the password stays in the update body, applyOn removed",
      jq(RT, {"username": "a", "credentials": [dict(PW, applyOn="always")]}) == {"username": "a", "credentials": [PW]})
check("applyOn absent behaves as always (existing CRs)",
      jq(RT, {"username": "a", "credentials": [PW]}) == {"username": "a", "credentials": [PW]})
check("an OTP credential is still dropped from the update body",
      jq(RT, {"username": "a", "credentials": [PW, OTP]}) == {"username": "a", "credentials": [PW]})
check("mixed: only the applyOn create credential is dropped",
      jq(RT, {"username": "a", "credentials": [dict(PW, applyOn="create"), dict(OTP, applyOn="always")]}) == {"username": "a"})
check("no credentials -> the body is unchanged", jq(RT, {"username": "a", "firstName": "f"}) == {"username": "a", "firstName": "f"})
aoy = yaml.safe_load(open(os.path.join(CHART, "assets", "user.yaml")).read().replace("{{ .Values.keycloak.baseUrl }}", "http://x"))
ao = aoy["components"]["schemas"]["CredentialRepresentation"]["properties"]["applyOn"]
check("the applyOn schema is an enum always|create with NO default (an absent applyOn means always, so existing resources are not rewritten)", ao["enum"] == ["always", "create"] and "default" not in ao, ao)

# ===========================================================================
# KeycloakUserGroupMembership (observe / apply / delete RESTActions, NO get verb)
# ===========================================================================
print()
print("KeycloakUserGroupMembership")
gras = {d["metadata"]["name"].split("-usergroupmembership-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "usergroupmembership" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(gras) == {"observe", "apply", "delete"}, sorted(gras))
grd = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("usergroupmembership"))
gres = grd["spec"]["resource"]
check("no get verb (the user's group list always answers 200: a get would hold the finalizer forever)",
      [v["action"] for v in gres["verbsDescription"]] == ["create"])
check("create and update both delegate to the apply RESTAction",
      gres["createApiRef"]["name"] == gres["updateApiRef"]["name"] == "kog-usergroupmembership-apply")
check("status is typed by statusSchema, covering exactly the composed fields",
      sorted(gres["identifiers"] + gres["additionalStatusFields"]) == sorted(gres["observeApiRef"]["statusSchema"])
      and set(gres["observeApiRef"]["statusSchema"].values()) <= {"string", "boolean"})
G_NOT_FOUND = gres["observeApiRef"]["notFoundExpr"]["inline"]
G_UP = gres["observeApiRef"]["upToDateExpr"]["inline"]
GF = json.load(open(os.path.join(FIXTURES, "usergroupmembership.json")))
GO = {s["name"]: s for s in gras["observe"]["spec"]["api"]}
GA = {s["name"]: s for s in gras["apply"]["spec"]["api"]}
GD = {s["name"]: s for s in gras["delete"]["spec"]["api"]}
check("observe chain order user -> grp -> memberof", [s["name"] for s in gras["observe"]["spec"]["api"]] == ["user", "grp", "memberof"])
check("apply chain order user -> grp -> join", [s["name"] for s in gras["apply"]["spec"]["api"]] == ["user", "grp", "join"])
check("delete chain order user -> grp -> leave -> verify", [s["name"] for s in gras["delete"]["spec"]["api"]] == ["user", "grp", "leave", "verify"])
check("the writes are a PUT (join) and a DELETE (leave) on /users/<id>/groups/<id>",
      GA["join"]["verb"] == "PUT" and GD["leave"]["verb"] == "DELETE"
      and unwrap(GA["join"]["path"]) == unwrap(GD["leave"]["path"]) == '"/admin/realms/" + .realm + "/users/" + .uid + "/groups/" + .gid')
check("the apply's resolution stages carry no continueOnError (a hard failure truncates the chain before the write)",
      not any(GA[n].get("continueOnError") for n in ("user", "grp", "join")))
for kind_, ras_ in (("observe", gras["observe"]), ("apply", gras["apply"]), ("delete", gras["delete"])):
    check(f"{kind_}: every stage calls Keycloak through the endpoint Secret (none reads the Kubernetes API)",
          all("endpointRef" in st_ and "/apis/" not in st_["path"] for st_ in ras_["spec"]["api"]))
check("the group is looked up by PATH (one GET group-by-path, spliced with segments()), never by listing the realm's groups",
      all("/group-by-path/" in GS["grp"]["path"] and "segments(" in GS["grp"]["path"] and "/groups?" not in GS["grp"]["path"] for GS in (GO, GA, GD)))
check("segments() is used ONLY on the GET group-by-path stage: no other stage of any of the three RESTActions carries it, so every mutating stage "
      "(PUT join, DELETE leave) addresses the RESOLVED ids",
      all(("segments(" in st_["path"]) == (st_["name"] == "grp") for ras_ in gras.values() for st_ in ras_["spec"]["api"])
      and all(st_.get("verb", "GET") == "GET" for ras_ in gras.values() for st_ in ras_["spec"]["api"] if "segments(" in st_["path"])
      and all("segments(" not in st_["path"] and ".group" not in st_["path"] and ".spec" not in st_["path"]
              for ras_ in gras.values() for st_ in ras_["spec"]["api"] if st_.get("verb") in ("PUT", "DELETE")))
check("segments() is never in the query part of a path (snowplow refuses it there): nothing before it carries a '?'",
      all("?" not in st_["path"].split("segments(")[0] for ras_ in gras.values() for st_ in ras_["spec"]["api"] if "segments(" in st_["path"]))
check("the expression is the one KeycloakGroup uses: segments(.group | ltrimstr(\"/\"))",
      all(GS["grp"]["path"] == '${ "/admin/realms/" + .realm + "/group-by-path/" + segments(.group | ltrimstr("/")) }' for GS in (GO, GA, GD)))
GIDS = {"realm": "master", "username": "Member-E2E", "group": "/team-a"}


def gx(group="/team-a", username="Member-E2E", **stages):
    d = {"name": "m", "namespace": "kogns", "realm": "master", "username": username, "group": group,
         "spec": {"realm": "master", "username": username, "group": group}}
    d.update(stages)
    return d


check("grp path: leading slash dropped, every segment url-encoded as ONE segment, the separator kept (nested paths too)",
      jq(unwrap(GO["grp"]["path"]), gx(group="/team a/ops")) == "/admin/realms/master/group-by-path/team%20a/ops"
      and jq(unwrap(GO["grp"]["path"]), gx(group="/team-a")) == "/admin/realms/master/group-by-path/team-a"
      and jq(unwrap(GO["grp"]["path"]), gx(group="/org-a/dev")) == "/admin/realms/master/group-by-path/org-a/dev"
      and jq(unwrap(GO["grp"]["path"]), gx(group="/a%2Fb")) == "/admin/realms/master/group-by-path/a%252Fb")
for g_ in ("/a//b", "/a/../b", "/a/./b", "/a/b/", "//a"):
    for nm_, GS in (("observe", GO), ("apply", GA), ("delete", GD)):
        try:
            jq(unwrap(GS["grp"]["path"]), gx(group=g_))
            check(f"{nm_}: segments() refuses {g_!r} (empty, '.' or '..' piece) so the stage is not sent", False)
        except RuntimeError:
            check(f"{nm_}: segments() refuses {g_!r} (empty, '.' or '..' piece) so the stage is not sent", True)
check("the user is matched case-insensitively (Keycloak stores lower case)",
      jq(GO["memberof"]["dependsOn"]["iterator"], gx(user=GF["user"])) == [{"realm": "master", "uid": "u-x"}])
check("an unknown user resolves memberof to nothing",
      jq(GO["memberof"]["dependsOn"]["iterator"], gx(username="nobody", user=GF["user"])) == [])

OF = gras["observe"]["spec"]["filter"]
obs_member = jq(OF, gx(user=GF["user"], grp=GF["group_a"], memberof=GF["member_of_a"]))
check("observe: member -> member true with both ids, empty reason",
      obs_member == dict(GIDS, member=True, userId="u-x", groupId="g-a", reason=""), obs_member)
obs_not = jq(OF, gx(user=GF["user"], grp=GF["group_a"], memberof=GF["member_of_b_only"]))
check("observe (NEGATIVE control): user and group exist but the user holds only another group -> member false, ids still composed",
      obs_not == dict(GIDS, member=False, userId="u-x", groupId="g-a", reason=""), obs_not)
obs_none = jq(OF, gx(user=GF["user"], grp=GF["group_a"], memberof=[]))
check("observe: a user in no group -> member false", obs_none["member"] is False)
obs_nogroup = jq(OF, gx(user=GF["user"], grpError=[{"code": 404}]))
check("observe: the group does not exist (404) -> member false, reason names the path",
      obs_nogroup == dict(GIDS, member=False, reason="group not found in realm master: /team-a"), obs_nogroup)
obs_nouser = jq(OF, gx(user=[], grp=GF["group_a"]))
check("observe: the user does not exist -> member false, reason names the user",
      obs_nouser == dict(GIDS, member=False, reason="user not found in realm master: Member-E2E"), obs_nouser)
for k_ in ("userError", "grpError", "memberofError"):
    try:
        jq(OF, gx(user=GF["user"], grp=GF["group_a"], memberof=GF["member_of_a"], **{k_: [{"code": 500}]}))
        check(f"observe: a non-404 {k_} raises (an unknown is never read as absent)", False)
    except RuntimeError:
        check(f"observe: a non-404 {k_} raises (an unknown is never read as absent)", True)
check("observe: a 404 in userError/grpError/memberofError does not raise",
      jq(OF, gx(user=GF["user"], grp=GF["group_a"], memberof=GF["member_of_a"], memberofError=[{"code": 404}]))["member"] is True)
check("notFoundExpr is never true: the status of a membership whose user or group is missing must still be written (status.reason)",
      all(jq(G_NOT_FOUND, {"status": st}) is False for st in ({"member": False}, {"member": True}, {})))
check("upToDateExpr: member true -> up to date; member false or absent -> drift (update re-joins)",
      jq(G_UP, {"status": {"member": True}}) is True and jq(G_UP, {"status": {"member": False}}) is False and jq(G_UP, {"status": {}}) is False)

check("apply: join iterates exactly the user id and group id",
      jq(GA["join"]["dependsOn"]["iterator"], gx(user=GF["user"], grp=GF["group_a"])) == [{"realm": "master", "uid": "u-x", "gid": "g-a"}])
check("apply: an unknown user -> no join (a no-op)", jq(GA["join"]["dependsOn"]["iterator"], gx(username="nobody", user=GF["user"], grp=GF["group_a"])) == [])
check("apply: a missing group -> no join (a no-op)", jq(GA["join"]["dependsOn"]["iterator"], gx(user=GF["user"])) == [])
check("apply: the grp stage is skipped for an unknown user", jq(GA["grp"]["dependsOn"]["iterator"], gx(username="nobody", user=GF["user"])) == [])

DF = gras["delete"]["spec"]["filter"]
check("delete: leave iterates the pair; a gone user or group is a no-op",
      jq(GD["leave"]["dependsOn"]["iterator"], gx(user=GF["user"], grp=GF["group_a"])) == [{"realm": "master", "uid": "u-x", "gid": "g-a"}]
      and jq(GD["leave"]["dependsOn"]["iterator"], gx(user=GF["user"])) == []
      and jq(GD["leave"]["dependsOn"]["iterator"], gx(user=[], grp=GF["group_a"])) == [])
check("delete: verified gone -> {} (the finalizer is released)",
      jq(DF, gx(user=GF["user"], grp=GF["group_a"], verify=GF["member_of_b_only"])) == {})
try:
    jq(DF, gx(user=GF["user"], grp=GF["group_a"], verify=GF["member_of_a"]))
    check("delete (NEGATIVE control): still a member after the leave raises, so the finalizer is held", False)
except RuntimeError:
    check("delete (NEGATIVE control): still a member after the leave raises, so the finalizer is held", True)
check("delete: the group is already gone (404) -> {} (nothing to verify)", jq(DF, gx(user=GF["user"], grpError=[{"code": 404}], verify=GF["member_of_b_only"])) == {})
try:
    jq(DF, gx(user=GF["user"], grp=GF["group_a"], leaveError=[{"code": 500}], verify=GF["member_of_b_only"]))
    check("delete: a non-404 failure of the leave raises", False)
except RuntimeError:
    check("delete: a non-404 failure of the leave raises", True)
check("delete: the user is already gone (empty lookup, no verify) -> {} (the finalizer is released)", jq(DF, gx(user=[], grp=GF["group_a"])) == {})
check("delete: user and group both gone -> {}", jq(DF, gx(user=[], grpError=[{"code": 404}])) == {})
for k_ in ("userError", "grpError", "verifyError"):
    try:
        jq(DF, gx(user=GF["user"], grp=GF["group_a"], verify=GF["member_of_b_only"], **{k_: [{"code": 500}]}))
        check(f"delete (NEGATIVE control): a non-404 {k_} still raises", False)
    except RuntimeError:
        check(f"delete (NEGATIVE control): a non-404 {k_} still raises", True)
def raised(fn):
    try:
        fn()
        return False
    except RuntimeError:
        return True


GDA, GDB = GF["group_dev_a"], GF["group_dev_b"]
o_a = jq(OF, gx(group="/org-a/dev", user=GF["user"], grp=GDA, memberof=GF["member_of_dev_a"]))
check("NESTED observe: /org-a/dev resolves to ITS dev (g-dev-a) and the user who holds it is a member",
      o_a == dict(GIDS, group="/org-a/dev", member=True, userId="u-x", groupId="g-dev-a", reason=""), o_a)
o_b = jq(OF, gx(group="/org-b/dev", user=GF["user"], grp=GDB, memberof=GF["member_of_dev_a"]))
check("NESTED observe (NEGATIVE control): the same user, holding /org-a/dev only, is NOT a member of /org-b/dev (same leaf name, other parent)",
      o_b["member"] is False and o_b["groupId"] == "g-dev-b", o_b)
o_c = jq(OF, gx(group="/dev", user=GF["user"], grpError=[{"code": 404}], memberof=GF["member_of_dev_a"]))
check("NESTED observe: /dev (top-level, 404 from group-by-path) is neither nested dev: group not found",
      o_c["member"] is False and o_c["reason"] == "group not found in realm master: /dev", o_c)
check("NESTED apply: join iterates the nested group's id",
      jq(GA["join"]["dependsOn"]["iterator"], gx(group="/org-b/dev", user=GF["user"], grp=GDB)) == [{"realm": "master", "uid": "u-x", "gid": "g-dev-b"}])
check("NESTED delete: leave iterates the nested group's id",
      jq(GD["leave"]["dependsOn"]["iterator"], gx(group="/org-a/dev", user=GF["user"], grp=GDA)) == [{"realm": "master", "uid": "u-x", "gid": "g-dev-a"}])
check("NESTED delete (NEGATIVE control): still a member of /org-a/dev after the leave raises",
      raised(lambda: jq(DF, gx(group="/org-a/dev", user=GF["user"], grp=GDA, verify=GF["member_of_dev_a"]))))
check("NESTED delete: a member of the OTHER dev only is verified gone from /org-a/dev -> {}",
      jq(DF, gx(group="/org-a/dev", user=GF["user"], grp=GDA, verify=GF["member_of_dev_b"])) == {})
# ---- spec.accountId: the membership is bound to the id of the account ----------------------------------------------------------------------
AID = "id-1"


def ga(account_id=AID, stale_name="a-name-from-the-status", **stages):
    """The context of an object that uses spec.accountId. `username` at the top is what rest-dynamic-controller copies from the STATUS into the
    extras (an identifier is read from the spec, else from the status): it is the account's name as last observed, and must never decide anything."""
    d = {"name": "m", "namespace": "kogns", "realm": "master", "group": "/team-a",
         "spec": {"realm": "master", "group": "/team-a", "accountId": account_id}}
    if stale_name is not None:
        d["username"] = stale_name
    d.update(stages)
    return d


ACC = {"id": AID, "username": "member-e2e"}
ACC_RENAMED = {"id": AID, "username": "renamed-since"}
OTHER = {"id": "id-2", "username": "member-e2e"}
GIDS_ID = {"realm": "master", "group": "/team-a"}

# usernames with a dot, an underscore, an "@" and capitals: escaped as ONE query value, matched case-insensitively, with and without expectedUserId
for un_, esc_ in (("il.dot", "il.dot"), ("il_under", "il_under"), ("il@example.com", "il%40example.com"), ("Il.Mixed@Example.com", "Il.Mixed%40Example.com")):
    for nm_, GS in (("observe", GO), ("apply", GA), ("delete", GD)):
        check(f"{nm_}: the username {un_!r} is one escaped query value",
              jq(unwrap(GS["user"]["path"]), gx(username=un_)) == "/admin/realms/master/users?exact=true&username=" + esc_)
    usr_ = [{"id": "u-q", "username": un_.lower()}, {"id": "u-z", "username": "other"}]
    for exp_ in (None, "u-q"):
        d_ = gx(username=un_, user=usr_, grp=GF["group_a"], memberof=GF["member_of_a"])
        if exp_:
            d_["spec"]["expectedUserId"] = exp_
        o_ = jq(OF, d_)
        check(f"observe: the username {un_!r} finds the account (stored in lower case), expectedUserId {exp_}",
              o_["member"] is True and o_["userId"] == "u-q" and o_["username"] == un_ and o_["reason"] == "", o_)
        check(f"apply/delete: the username {un_!r} acts on that account only, expectedUserId {exp_}",
              jq(GA["join"]["dependsOn"]["iterator"], dict(d_, user=usr_)) == [{"realm": "master", "uid": "u-q", "gid": "g-a"}]
              and jq(GD["leave"]["dependsOn"]["iterator"], dict(d_, user=usr_)) == [{"realm": "master", "uid": "u-q", "gid": "g-a"}])
    d_ = gx(username=un_, user=usr_, grp=GF["group_a"], memberof=GF["member_of_a"])
    d_["spec"]["expectedUserId"] = "u-other"
    check(f"observe (NEGATIVE control): {un_!r} with another expectedUserId is a mismatch", jq(OF, d_)["reason"].startswith("user id mismatch"))

print("  -- spec.accountId")
# the request: exactly the old one without accountId, the id as ONE escaped path segment with it
OLD_PATH = '"/admin/realms/" + .realm + "/users?exact=true&username=" + (.username|@uri)'
for nm_, GS in (("observe", GO), ("apply", GA), ("delete", GD)):
    p_ = unwrap(GS["user"]["path"])
    for u_ in ("Member-E2E", "a b", "a/b", "ü", "x?y=1&z"):
        check(f"{nm_}: without accountId the user request is exactly the old one ({u_!r})",
              jq(p_, gx(username=u_)) == jq(OLD_PATH, gx(username=u_)) == "/admin/realms/master/users?exact=true&username=" + jq('.username|@uri', {"username": u_}))
    check(f"{nm_}: with accountId the user request is GET /users/<id>, no search, no username", jq(p_, ga()) == "/admin/realms/master/users/id-1")
    for id_, want_ in (("a b/c", "a%20b%2Fc"), ("x?y=1#f", "x%3Fy%3D1%23f"), ("../x", "..%2Fx"), ("%2F", "%252F"), ("ü", "%C3%BC")):
        got_ = jq(p_, ga(account_id=id_))
        check(f"{nm_}: the id {id_!r} is ONE escaped path segment", got_ == "/admin/realms/master/users/" + want_ and got_.count("/") == 5, got_)
    check(f"{nm_}: the stale username from the status does not change the request", jq(p_, ga(stale_name=None)) == jq(p_, ga(stale_name="zzz")))
check("the user stage keeps its failure handling: observe and delete record it (404 tolerated), apply carries none",
      GO["user"].get("continueOnError") and GO["user"]["errorKey"] == "userError"
      and GD["user"].get("continueOnError") and GD["user"]["errorKey"] == "userError" and not GA["user"].get("continueOnError"))

# observe
o_id = jq(OF, ga(user=ACC, grp=GF["group_a"], memberof=GF["member_of_a"]))
check("observe by id: member true, userId the id found, username the name the account has NOW, empty reason",
      o_id == dict(GIDS_ID, username="member-e2e", member=True, userId=AID, groupId="g-a", reason=""), o_id)
o_ren = jq(OF, ga(user=ACC_RENAMED, grp=GF["group_a"], memberof=GF["member_of_a"], stale_name="member-e2e"))
check("observe by id, the account was RENAMED: still found by the id, still a member, status.username follows the new name",
      o_ren == dict(GIDS_ID, username="renamed-since", member=True, userId=AID, groupId="g-a", reason=""), o_ren)
check("observe by id: memberof reads the groups of the id found, whatever the status says the account is called",
      jq(GO["memberof"]["dependsOn"]["iterator"], ga(user=ACC, stale_name="somebody-else")) == [{"realm": "master", "uid": AID}])
check("observe by id (NEGATIVE control): an account called like the status says, but with another id, is never used",
      jq(GO["memberof"]["dependsOn"]["iterator"], ga(user=OTHER, stale_name="member-e2e")) == [])
o_not = jq(OF, ga(user=ACC, grp=GF["group_a"], memberof=GF["member_of_b_only"]))
check("observe by id (NEGATIVE control): an account in another group only is not a member", o_not["member"] is False and o_not["userId"] == AID, o_not)
o_nobody = jq(OF, ga(grp=GF["group_a"], userError=[{"code": 404}]))
check("observe by id: nobody has the id (404) -> member false, the reason says so, no failure, no username claimed",
      o_nobody == dict(GIDS_ID, member=False, reason="user not found in realm master: account id id-1"), o_nobody)
check("observe by id: nobody has the id and the group is missing too -> the account is named first, as with a username",
      jq(OF, ga(userError=[{"code": 404}], grpError=[{"code": 404}]))["reason"] == "user not found in realm master: account id id-1")
check("observe by id: the account exists, the group does not -> group not found, with the name of the account",
      jq(OF, ga(user=ACC, grpError=[{"code": 404}])) == dict(GIDS_ID, username="member-e2e", member=False, reason="group not found in realm master: /team-a"))
for k_ in ("userError", "grpError", "memberofError"):
    check(f"observe by id: a non-404 {k_} raises (an unknown is never read as absent)",
          raised(lambda: jq(OF, ga(user=ACC, grp=GF["group_a"], memberof=GF["member_of_a"], **{k_: [{"code": 500}]}))))
check("observe by id: a 500 for the account raises even though no answer came back",
      raised(lambda: jq(OF, ga(grp=GF["group_a"], userError=[{"code": 500}]))))
check("observe by id: an answer about ANOTHER account raises (not read as absent, not acted on)",
      raised(lambda: jq(OF, ga(user=OTHER, grp=GF["group_a"], memberof=GF["member_of_a"]))))
for nm_, body_ in (("a list", [ACC]), ("an empty object", {}), ("a string", "x"), ("an object without id", {"username": "member-e2e"})):
    check(f"observe by id: an answer that is {nm_} raises", raised(lambda: jq(OF, ga(user=body_, grp=GF["group_a"], memberof=GF["member_of_a"]))))
check("observe by id: no answer and no recorded 404 raises (an empty answer is not a 404)", raised(lambda: jq(OF, ga(grp=GF["group_a"]))))
check("observe by id: the path of the id is escaped as the asked id, so an id answered with other case is another id",
      raised(lambda: jq(OF, ga(account_id="ID-1", user=ACC, grp=GF["group_a"], memberof=GF["member_of_a"]))))
check("observe by id: an id that looks like a username of another account is not looked up by name (no list is read)",
      raised(lambda: jq(OF, ga(account_id="member-e2e", user=GF["user"], grp=GF["group_a"], memberof=GF["member_of_a"]))))

# apply
check("apply by id: join iterates the id found and the group id",
      jq(GA["join"]["dependsOn"]["iterator"], ga(user=ACC, grp=GF["group_a"])) == [{"realm": "master", "uid": AID, "gid": "g-a"}])
check("apply by id, renamed: the same join", jq(GA["join"]["dependsOn"]["iterator"], ga(user=ACC_RENAMED, grp=GF["group_a"], stale_name="member-e2e")) == [{"realm": "master", "uid": AID, "gid": "g-a"}])
check("apply by id: an answer about another account joins nobody and resolves no group",
      jq(GA["join"]["dependsOn"]["iterator"], ga(user=OTHER, grp=GF["group_a"])) == [] and jq(GA["grp"]["dependsOn"]["iterator"], ga(user=OTHER)) == [])
check("apply by id: the id is known, the group is missing -> no join", jq(GA["join"]["dependsOn"]["iterator"], ga(user=ACC)) == [])
check("apply by id: the grp stage runs for an account that exists and not for one that does not",
      jq(GA["grp"]["dependsOn"]["iterator"], ga(user=ACC)) == [{"realm": "master", "group": "/team-a"}] and jq(GA["grp"]["dependsOn"]["iterator"], ga()) == [])

# delete
check("delete by id: leave iterates the id found and the group id",
      jq(GD["leave"]["dependsOn"]["iterator"], ga(user=ACC, grp=GF["group_a"])) == [{"realm": "master", "uid": AID, "gid": "g-a"}])
check("delete by id: verify reads the groups of the id found", jq(GD["verify"]["dependsOn"]["iterator"], ga(user=ACC, grp=GF["group_a"])) == [{"realm": "master", "uid": AID}])
check("delete by id, renamed: leaves by the id, and the verified result releases the finalizer",
      jq(GD["leave"]["dependsOn"]["iterator"], ga(user=ACC_RENAMED, grp=GF["group_a"], stale_name="member-e2e")) == [{"realm": "master", "uid": AID, "gid": "g-a"}]
      and jq(DF, ga(user=ACC_RENAMED, grp=GF["group_a"], verify=GF["member_of_b_only"])) == {})
check("delete by id (NEGATIVE control): still a member after the leave raises", raised(lambda: jq(DF, ga(user=ACC, grp=GF["group_a"], verify=GF["member_of_a"]))))
check("delete by id: nobody has the id (404) -> nothing to leave, released",
      jq(GD["leave"]["dependsOn"]["iterator"], ga(grp=GF["group_a"], userError=[{"code": 404}])) == []
      and jq(GD["verify"]["dependsOn"]["iterator"], ga(grp=GF["group_a"], userError=[{"code": 404}])) == []
      and jq(DF, ga(grp=GF["group_a"], userError=[{"code": 404}])) == {})
check("delete by id: a 500 for the account raises (the finalizer is held)", raised(lambda: jq(DF, ga(grp=GF["group_a"], userError=[{"code": 500}]))))
check("delete by id: an answer about ANOTHER account leaves nobody and raises (the finalizer is held, the other account is untouched)",
      jq(GD["leave"]["dependsOn"]["iterator"], ga(user=OTHER, grp=GF["group_a"])) == [] and jq(GD["verify"]["dependsOn"]["iterator"], ga(user=OTHER, grp=GF["group_a"])) == []
      and raised(lambda: jq(DF, ga(user=OTHER, grp=GF["group_a"]))))
check("delete by id: no answer and no recorded 404 raises", raised(lambda: jq(DF, ga(grp=GF["group_a"]))))
check("delete by id: a non-404 grpError/leaveError/verifyError still raises",
      all(raised(lambda k_=k_: jq(DF, ga(user=ACC, grp=GF["group_a"], verify=GF["member_of_b_only"], **{k_: [{"code": 500}]}))) for k_ in ("grpError", "leaveError", "verifyError")))
check("delete by id: user and group both gone -> {}", jq(DF, ga(userError=[{"code": 404}], grpError=[{"code": 404}])) == {})

# the contract of the object: the CRD
gasset = yaml.safe_load(open(os.path.join(CHART, "assets", "usergroupmembership.yaml")).read().replace("{{ .Values.keycloak.baseUrl }}", "http://x"))
gprops = gasset["components"]["schemas"]["UserGroupMembershipInput"]["properties"]
gin = gasset["components"]["schemas"]["UserGroupMembershipInput"]
check("the identifiers and the status of the RestDefinition are unchanged (identifiers are immutable in oasgen-provider): username stays one",
      gres["identifiers"] == ["realm", "username", "group"] and gres["observeApiRef"]["statusSchema"]["username"] == "string"
      and gres["observeApiRef"]["statusSchema"]["userId"] == "string")
check("accountId is a spec field of its own: not a path parameter, not excluded from the spec, not a status field",
      "accountId" in gprops and "accountId" not in gres["excludedSpecFields"] and "accountId" not in gres["additionalStatusFields"]
      and "accountId" not in gres["identifiers"]
      and not {"userId", "groupId", "realm"} & {"accountId"}
      and sorted(gres["excludedSpecFields"]) == ["groupId", "userId"])
check("username is no longer required (group, and one of the two by CEL, are)", gin["required"] == ["group"], gin["required"])
ap_ = gprops["accountId"]
check("accountId: string, minLength 1, maxLength 255, immutable",
      ap_["type"] == "string" and ap_["minLength"] == 1 and ap_["maxLength"] == 255
      and [v_["rule"] for v_ in ap_["x-kubernetes-validations"]] == ["self == oldSelf"])
# a model of the object rules, one lambda per rule TEXT: an unmodelled or changed rule fails here
H = lambda o, k: k in o
RULE_MODEL = {
    "has(self.username) != has(self.accountId)": lambda n, o: H(n, "username") != H(n, "accountId"),
    "!has(self.expectedUserId) || has(self.username)": lambda n, o: (not H(n, "expectedUserId")) or H(n, "username"),
    "has(self.expectedUserId) == has(oldSelf.expectedUserId)": lambda n, o: H(n, "expectedUserId") == H(o, "expectedUserId"),
    "has(self.username) == has(oldSelf.username)": lambda n, o: H(n, "username") == H(o, "username"),
    "has(self.accountId) == has(oldSelf.accountId)": lambda n, o: H(n, "accountId") == H(o, "accountId"),
}
rules_ = gin["x-kubernetes-validations"]
check("every object rule is modelled here (a new or changed rule must be added to the model)", [r_["rule"] for r_ in rules_] == list(RULE_MODEL), [r_["rule"] for r_ in rules_])
check("every object rule has a message", all(len(r_.get("message", "")) > 10 for r_ in rules_))


def admitted(new, old=None):
    """Create (old None: the transition rules, which mention oldSelf, do not apply) or update."""
    for r_ in rules_:
        if old is None and "oldSelf" in r_["rule"]:
            continue
        if not RULE_MODEL[r_["rule"]](new, new if old is None else old):
            return r_["message"]
    return None


U = {"realm": "r", "group": "/g", "username": "u"}
A = {"realm": "r", "group": "/g", "accountId": "id-1"}
check("CRD create: username alone is admitted", admitted(U) is None)
check("CRD create: accountId alone is admitted", admitted(A) is None)
check("CRD create: both fields are refused with the exactly-one message", (admitted(dict(U, accountId="x")) or "").startswith("exactly one of username and accountId"))
check("CRD create: none of the two is refused with the exactly-one message", (admitted({"realm": "r", "group": "/g"}) or "").startswith("exactly one of username and accountId"))
check("CRD create: username with expectedUserId is admitted", admitted(dict(U, expectedUserId="id")) is None)
check("CRD create: accountId with expectedUserId is refused", "only together with username" in (admitted(dict(A, expectedUserId="id")) or ""))
check("CRD update: an object made before (username only) stays valid and can be updated as before", admitted(U, U) is None and admitted(dict(U, expectedUserId="i"), dict(U, expectedUserId="i")) is None)
check("CRD update: accountId alone stays valid", admitted(A, A) is None)
check("CRD update: accountId cannot be added to a username object (the exactly-one rule or the transition rule says so)",
      admitted(dict(U, accountId="x"), U) is not None and admitted(dict(A), U) is not None)
check("CRD update: username cannot be added to an accountId object, nor accountId removed", admitted(dict(A, username="u"), A) is not None and admitted(U, A) is not None)
check("CRD update: expectedUserId can neither be added nor removed (as before)",
      admitted(dict(U, expectedUserId="i"), U) is not None and admitted(U, dict(U, expectedUserId="i")) is not None)
check("CRD update: neither field can be removed and left without the other", admitted({"realm": "r", "group": "/g"}, U) is not None and admitted({"realm": "r", "group": "/g"}, A) is not None)

gasset = yaml.safe_load(open(os.path.join(CHART, "assets", "usergroupmembership.yaml")).read().replace("{{ .Values.keycloak.baseUrl }}", "http://x"))
gprops = gasset["components"]["schemas"]["UserGroupMembershipInput"]["properties"]
check("username and group are immutable at admission (CEL self == oldSelf), like the siblings' natural keys",
      all(p_["x-kubernetes-validations"][0]["rule"] == "self == oldSelf" for p_ in (gprops["username"], gprops["group"])))
GPAT, GMAX, GMIN = gprops["group"]["pattern"], gprops["group"]["maxLength"], gprops["group"].get("minLength", 0)


def group_ok(v):
    """What the CRD schema (pattern, minLength, maxLength) admits; the pattern is unanchored in Kubernetes, and anchored here as authored."""
    return GMIN <= len(v) <= GMAX and re.search(GPAT, v) is not None


for v_ in ("/org/team", "/team-a", "/a", "/team a/ops", "/org/.hidden", "/org/..x", "/org/...", "/a.b/c", "/org-a/dev", "/ü/ß"):
    check(f"spec.group schema (control): {v_!r} is accepted", group_ok(v_))
for v_ in ("/a//b", "/a/../b", "/a/./b", "a/b", "", "/", "//", "/a/b/", "/..", "/.", "/a/..", "/a/.", "//a", "team-a", "/" + "a" * GMAX):
    check(f"spec.group schema: {v_[:40]!r} is refused", not group_ok(v_))
check("spec.group has a sane maxLength", 0 < GMAX <= 4096, GMAX)

# ===========================================================================
# KeycloakRealmFlowBinding (observe / apply / delete RESTActions, NO get verb)
# ===========================================================================
print()
print("KeycloakRealmFlowBinding")
rras = {d["metadata"]["name"].split("-realmflowbinding-")[-1]: d
        for d in docs if d.get("kind") == "RESTAction" and "realmflowbinding" in d["metadata"]["name"]}
check("rendered RESTActions observe/apply/delete", set(rras) == {"observe", "apply", "delete"}, sorted(rras))
rrd = next(d for d in docs if d.get("kind") == "RestDefinition" and d["metadata"]["name"].endswith("realmflowbinding"))
rres = rrd["spec"]["resource"]
check("no get verb (a realm GET always answers 200, which would hold the delete finalizer forever)",
      [v["action"] for v in rres["verbsDescription"]] == ["create"], [v["action"] for v in rres["verbsDescription"]])
check("create and update both delegate to the apply RESTAction",
      rres["createApiRef"]["name"] == rres["updateApiRef"]["name"] == "kog-realmflowbinding-apply")
check("identifiers carry everything the observe needs", rres["identifiers"] == ["realm", "type", "flowAlias"], rres["identifiers"])
rasset = yaml.safe_load(next(d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-realmflowbinding"))["data"]["realmflowbinding.yaml"])
rin = rasset["components"]["schemas"]["RealmFlowBindingInput"]
check("schema: type and flowAlias required; type is an enum of browser|directGrant|resetCredentials",
      sorted(rin["required"]) == ["flowAlias", "type"] and rin["properties"]["type"]["enum"] == ["browser", "directGrant", "resetCredentials"])
check("schema: type is immutable, flowAlias is not",
      rin["properties"]["type"]["x-kubernetes-validations"][0]["rule"] == "self == oldSelf"
      and "x-kubernetes-validations" not in rin["properties"]["flowAlias"])
R_NOT_FOUND = rres["observeApiRef"]["notFoundExpr"]["inline"]; R_UP = rres["observeApiRef"]["upToDateExpr"]["inline"]
RO = {s["name"]: s for s in rras["observe"]["spec"]["api"]}
RA = {s["name"]: s for s in rras["apply"]["spec"]["api"]}
RD_ = {s["name"]: s for s in rras["delete"]["spec"]["api"]}
RSPEC = {"realm": "r1", "type": "browser", "flowAlias": "my-flow"}
RFLOWS = [{"id": "f1", "alias": "browser"}, {"id": "f2", "alias": "my-flow"}, {"id": "f3", "alias": "my-flow-2"}]


def rb(name, uid, created, alias="my-flow", bound="", deleting=False, wait=None, type_="browser", realm="r1"):
    """One KeycloakRealmFlowBinding object as the cluster-wide list returns it."""
    spec = {"realm": realm, "type": type_, "flowAlias": alias}
    if wait:
        spec["waitFor"] = wait
    md = {"name": name, "namespace": "kogns", "uid": uid, "creationTimestamp": created}
    if deleting:
        md["deletionTimestamp"] = "2026-12-22T12:00:00Z"
    return {"metadata": md, "spec": spec, "status": ({"boundFlow": bound} if bound else {})}


ME = rb("b", "u1", "2026-12-22T10:00:00Z")


def lease(holder="u1", bound="", nxt="", ns="kogns", name="b", rv="5", uid="L1"):
    """The claim of the slot as a fresh GET returns it."""
    return {"apiVersion": "coordination.k8s.io/v1", "kind": "Lease",
            "metadata": {"name": "kogflow-x", "namespace": "kogns", "uid": uid, "resourceVersion": rv,
                         "annotations": {"kog.krateo.io/holder-namespace": ns, "kog.krateo.io/holder-name": name,
                                         "kog.krateo.io/bound": bound, "kog.krateo.io/next": nxt}},
            "spec": {"holderIdentity": holder}}


def rx(cur=None, peers=None, **stages):
    d = {"name": "b", "namespace": "kogns", "uid": "u1", "realm": "r1", "type": "browser", "flowAlias": "my-flow", "spec": RSPEC,
         "rlm": {"realm": "r1", "browserFlow": "browser", "directGrantFlow": "direct grant", "resetCredentialsFlow": "reset credentials"},
         "flows": RFLOWS, "claimget": lease("u1"), "peers": {"items": [] if peers is None else peers}}
    if cur is not None:
        d["rlm"] = dict(d["rlm"], **cur)
    d.update(stages)
    if "succ" not in stages:
        autosucc(d)
    d.setdefault("selfobj", {"metadata": {"uid": d["uid"], "name": d["name"], "namespace": d["namespace"]}})  # this binding, read by name: found
    return fixslot(d)


ROF = rras["observe"]["spec"]["filter"]; RAF = rras["apply"]["spec"]["filter"]; RDF = rras["delete"]["spec"]["filter"]
check("lookup paths", jq(unwrap(RO["rlm"]["path"]), rx()) == "/admin/realms/r1"
      and jq(unwrap(RO["flows"]["path"]), rx()) == "/admin/realms/r1/authentication/flows")
st = jq(ROF, rx(cur={"browserFlow": "my-flow"}))
check("bound to the flow with this alias -> bound, up to date, never not-found",
      st == {"bound": True, "flowId": "f2", "currentFlow": "my-flow", "reason": "", **RSPEC}
      and jq(R_UP, {"spec": RSPEC, "status": st}) is True and jq(R_NOT_FOUND, {"spec": RSPEC, "status": st}) is False, st)
st = jq(ROF, rx())
check("another flow bound (built-in or set by hand) -> not bound, reason says so",
      st["bound"] is False and st["currentFlow"] == "browser" and "not applied yet" in st["reason"] and jq(R_UP, {"spec": RSPEC, "status": st}) is False, st)
st = jq(ROF, rx(cur={"directGrantFlow": "my-flow"}))
check("the same alias on ANOTHER field does not count", st["bound"] is False, st)
st = jq(ROF, rx(cur={"browserFlow": "my-flow"}, type="directGrant", spec=dict(RSPEC, type="directGrant")))
check("type selects the field", st["bound"] is False and st["currentFlow"] == "direct grant", st)
check("a similarly named alias is not matched (exact alias)", jq(ROF, rx(flowAlias="my-flo"))["bound"] is False)
for desc, kw, want in (("flow that does not exist", dict(flowAlias="nope"), "authentication flow with alias nope not found in realm r1"),
                       ("realm that does not exist (404 on both)", dict(rlm=[], realmError=[{"code": 404}], flows=[], flowsError=[{"code": 404}]), "realm r1 not found")):
    st = jq(ROF, rx(**kw))
    check(f"{desc} -> bound:false with a reason that names it", st["bound"] is False and st["reason"] == want, st)
for desc, kw in (("realm lookup 401", dict(realmError=[{"code": 401}])), ("flows lookup 503", dict(flowsError=[{"code": 503}])),
                 ("transport failure as text", dict(realmError=["dial tcp: refused"]))):
    check(f"observe: {desc} -> raises, never absent", raises(ROF, rx(**kw)))
check("apply: every stage before the write tolerates failure, the filter decides",
      all(RA[n].get("continueOnError") and RA[n].get("errorKey") for n in ("rlm", "flows", "claimpost", "claimget", "holderobj", "selfobj", "takeover", "execs", "intent", "bind", "confirm")))
for desc, kw in (("realm missing", dict(rlm=[], realmError=[{"code": 404}], flows=[], flowsError=[{"code": 404}])),
                 ("flow missing", dict(flowAlias="nope"))):
    check(f"apply: {desc} -> a clean waiting answer (no error; the observe's reason names what is missing), nothing is written",
          jq(RAF, rx(**kw)) == {} and jq(RA["claimpost"]["dependsOn"]["iterator"], rx(**kw)) == [] and jq(RA["bind"]["dependsOn"]["iterator"], rx(**kw)) == [])
for desc, kw, msg in (("lookup 503", dict(rlm=[], realmError=[{"code": 503}]), "lookup failed"),
                      ("lookup 403", dict(rlm=[], realmError=[{"code": 403}]), "lookup failed"),
                      ("an empty answer for the realm with no 404", dict(rlm=[], realmError=None), "unknown"),
                      ("an empty answer for the flows with no 404", dict(flows=None), "unknown")):
    check(f"apply: {desc} -> raises (an unknown is never a waiting answer), and the bind stage emits nothing",
          raises(RAF, rx(**kw)) and jq(RA["bind"]["dependsOn"]["iterator"], rx(**kw)) == [])
for t_, field_ in (("browser", "browserFlow"), ("directGrant", "directGrantFlow"), ("resetCredentials", "resetCredentialsFlow")):
    items = jq(RA["bind"]["dependsOn"]["iterator"], rx(type=t_, intent=lease("u1", nxt="my-flow")))
    check(f"bind {t_}: one PUT of ONLY the one field",
          items == [{"realm": "r1", "body": {field_: "my-flow"}}] and RA["bind"].get("verb") == "PUT"
          and unwrap(RA["bind"]["payload"]) == ".body" and jq(unwrap(RA["bind"]["path"]), items[0]) == "/admin/realms/r1", items)
check("apply succeeds with an empty object when both resolved and the claim is held", jq(RAF, rx()) == {})
check("apply: a failed write raises, nothing is claimed as bound", raises(RAF, rx(bindError=[{"code": 500}])))
EX_PARTIAL = [{"requirement": "REQUIRED", "authenticationConfig": "c1"}, {"requirement": "DISABLED"}, {"requirement": "REQUIRED"}]
EX_FULL = [{"requirement": "REQUIRED", "authenticationConfig": "c1"}, {"requirement": "ALTERNATIVE", "authenticationFlow": True}, {"requirement": "REQUIRED"}]
WAIT = {"waitFor": {"executions": 3, "configured": 1}}
check("waitFor: no execs listing is requested without it", jq(RA["execs"]["dependsOn"]["iterator"], rx()) == []
      and jq(RA["execs"]["dependsOn"]["iterator"], rx(spec=dict(RSPEC, **WAIT))) == [{"realm": "r1", "alias": "my-flow"}])
check("waitFor: execs path is the flow's executions listing, alias URL-encoded",
      jq(unwrap(RA["execs"]["path"]), {"realm": "r1", "alias": "my flow"}) == "/admin/realms/r1/authentication/flows/my%20flow/executions")
W = rx(spec=dict(RSPEC, **WAIT), execs=EX_PARTIAL)
check("waitFor: an incomplete flow is not bound, and the message says how far it is",
      jq(RA["bind"]["dependsOn"]["iterator"], W) == [] and raises(RAF, W)
      and "is not complete: 2 of 3 steps, 1 of 1 configured" in sh(["jq", "-c", RAF], input=json.dumps(W)).stderr)
W = rx(spec=dict(RSPEC, **WAIT), execs=EX_PARTIAL[:1] + [{"requirement": "REQUIRED"}, {"requirement": "REQUIRED"}])
check("waitFor: counted but not configured -> still waiting", jq(RA["bind"]["dependsOn"]["iterator"], dict(W, execs=[{"requirement": "REQUIRED"}] * 3)) == [])
W = rx(spec=dict(RSPEC, **WAIT), execs=EX_FULL)
check("waitFor: a complete flow gets its intention written, and the apply succeeds", len(jq(RA["intent"]["dependsOn"]["iterator"], W)) == 1 and jq(RAF, W) == {})
check("waitFor: a failed executions listing raises", raises(RAF, rx(spec=dict(RSPEC, **WAIT), execsError=[{"code": 500}])))
for t_, field_, builtin in (("browser", "browserFlow", "browser"), ("directGrant", "directGrantFlow", "direct grant"),
                            ("resetCredentials", "resetCredentialsFlow", "reset credentials")):
    PT = [rb("b", "u1", "2026-12-22T10:00:00Z", type_=t_)]
    items = jq(RD_["rebind"]["dependsOn"]["iterator"], rx(cur={field_: "my-flow"}, type=t_, peers=PT))
    check(f"delete {t_}: rebinds to the built-in '{builtin}'", items == [{"realm": "r1", "body": {field_: builtin}}], items)
    check(f"delete {t_}: a different flow set by someone else is left alone",
          jq(RD_["rebind"]["dependsOn"]["iterator"], rx(cur={field_: "other"}, type=t_, peers=PT)) == [])
check("delete: realm already gone -> nothing to rebind, released",
      jq(RD_["rebind"]["dependsOn"]["iterator"], rx(rlm=[], realmError=[{"code": 404}])) == [] and jq(RDF, rx(rlm=[], realmError=[{"code": 404}], verify=[], verifyError=[{"code": 404}])) == {})
HOLD = {"browserFlow": "my-flow"}
check("delete: still bound after the write -> raises (finalizer kept)", raises(RDF, rx(cur=HOLD, verify={"browserFlow": "my-flow"})))
check("delete: rebound -> released", jq(RDF, rx(cur=HOLD, verify={"browserFlow": "browser"})) == {})
check("delete: a failed verification -> raises", raises(RDF, rx(cur=HOLD, verifyError=[{"code": 500}])))
check("delete: a failed rebind write -> raises", raises(RDF, rx(cur=HOLD, rebindError=[{"code": 500}], verify={"browserFlow": "my-flow"})))
check("delete: the verification did not return the realm (no object, no 404) -> raises", raises(RDF, rx(cur=HOLD, verify=[])))
check("delete: a realm lookup that returns nothing and no 404 -> raises, never 'gone'", raises(RDF, rx(rlm=[])))

# --- KeycloakRealmFlowBinding: the CLAIM -----------------------------------------------------------------------------------
KEY_R = "realm|r1|browser"
CP = RA["claimpost"]["dependsOn"]["iterator"]
IN = RA["intent"]["dependsOn"]["iterator"]
BI = RA["bind"]["dependsOn"]["iterator"]
CF = RA["confirm"]["dependsOn"]["iterator"]
HO = RA["holderobj"]["dependsOn"]["iterator"]
TO = RA["takeover"]["dependsOn"]["iterator"]
RB_ = RD_["rebind"]["dependsOn"]["iterator"]
RD_STAGES = rras["delete"]["spec"]["api"]
HAND = RD_["handover"]["dependsOn"]["iterator"]
CDEL = RD_["claimdel"]["dependsOn"]["iterator"]
LP = jq(unwrap(RO["claimget"]["path"]).strip(), rx())
check("claim: the observe, apply and delete read the claim by NAME with a query (snowplow sends that to the API server, never to its copy)",
      LP.startswith("/apis/coordination.k8s.io/v1/namespaces/kogns/leases/kogflow-") and "?pretty=false&owner=" in LP
      and jq(unwrap(RA["claimget"]["path"]).strip(), rx()) == LP and jq(unwrap(RD_["claimget"]["path"]).strip(), rx()) == LP, LP)
check("claim: the name depends on realm and type (another slot, another claim), and is a valid DNS name",
      jq(unwrap(RO["claimget"]["path"]).strip(), rx(type="directGrant")) != LP and jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="r2")) != LP
      and re.fullmatch(r"[a-z0-9-]+", LP.rsplit("/", 1)[1].split("?")[0]) is not None, LP)
LONG = "r" * 150
LPL = jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm=LONG, type="resetCredentials"))
LPU = jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="r\u4e2d\U0001F600\"|\\ "))
check("claim: the name has a FIXED length from a checksum, whatever the names (the longest, and unusual characters), and the full slot is in an annotation",
      len(LPL) == len(LP) and len(LPU) == len(LP) and LPL != LP and LPU != LP
      and jq(CP, rx(realm=LONG))[0]["body"]["metadata"]["annotations"]["kog.krateo.io/slot"] == json.dumps(["realm", LONG, "browser"], separators=(",", ":"))
      and len(jq(CP, rx(realm=LONG))[0]["body"]["metadata"]["name"]) < 60, (LPL, LPU))
CL_ = jq(unwrap(FO["claimget"]["path"]).strip(), fx(clientId="child-" + "a" * 56 + "." + "b" * 40))
check("claim: a client id of about 100 characters (child-<56>.<40>) gets a name of a fixed length", len(CL_) == len(jq(unwrap(FO["claimget"]["path"]).strip(), fx())), CL_)
check("claim: names that differ only in one character, or only in where the parts are cut, give different claim names",
      len({jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm=r_, type=t_)) for r_, t_ in (("ab", "c"), ("a", "bc"), ("a", "b"), ("b", "a"), ("a|b", "c"), ("a", "b|c"), ("a,b", "c"))}) == 7)
# a checksum clash (made up): the claim of ANOTHER slot sits under this slot's name
CLASH = rx(cur=HOLD, claimget=lease("u1"))
CLASH["claimget"]["metadata"]["annotations"]["kog.krateo.io/slot"] = json.dumps(["realm", "other", "browser"], separators=(",", ":"))
st = jq(ROF, CLASH)
check("claim: a claim that names ANOTHER slot is not this slot's: not bound, a readable reason, nothing written on observe, apply or delete",
      st["bound"] is False and "another slot" in st["reason"] and raises(RAF, CLASH) and jq(IN, CLASH) == [] and jq(BI, CLASH) == [] and jq(CF, CLASH) == []
      and raises(RDF, CLASH) and jq(RB_, CLASH) == [] and jq(CDEL, CLASH) == [] and jq(HAND, CLASH) == [] and jq(HO, CLASH) == [] and jq(TO, CLASH) == [], st)
for code_, word_ in ((403, "forbidden"), (503, "unavailable"), (500, "boom")):
    st_ = jq(ROF, rx(claimget=None, claimGetError=[{"code": code_, "message": word_}]))
    check(f"claim: a failed read of the claim ({code_}) says so in the reason, with the status code, and writes nothing",
          st_["bound"] is False and "cannot read the claim of this slot" in st_["reason"] and f"status {code_}" in st_["reason"] and word_ in st_["reason"]
          and raises(RAF, rx(claimget=None, claimGetError=[{"code": code_, "message": word_}])), st_)
st_ = jq(ROF, rx(claimget=None, claimGetError=None))
check("claim: an empty answer to the read of the claim says (no answer)", st_["bound"] is False and "(no answer)" in st_["reason"], st_)
check("claim: a claim with an empty holder namespace or name that is not mine is an error: no read of a crooked path, no takeover",
      all(jq(HO, rx(claimget=lease("u9", ns=n_, name=m_))) == [] and jq(TO, rx(claimget=lease("u9", ns=n_, name=m_))) == [] and raises(RAF, rx(claimget=lease("u9", ns=n_, name=m_)))
          and raises(RDF, rx(cur=HOLD, claimget=lease("u9", ns=n_, name=m_))) for n_, m_ in (("", "a"), ("kogns", ""), ("", ""))))
check("claim: realm and type cannot run into each other (the parts are encoded one by one and joined with a dash)",
      jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="a-b", type="c")) != jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="a", type="b-c"))
      and jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="a|b", type="c")) != jq(unwrap(RO["claimget"]["path"]).strip(), rx(realm="a", type="b|c")))
check("claim: the peers list is read with a harmless query (always fresh) and NO limit: the API server cuts a list only when asked to", "keycloakrealmflowbindings?pretty=false&owner=" in RD_["peers"]["path"] and "limit" not in RD_["peers"]["path"])
check("claim: a POST creates it, holder = this binding's uid, with namespace and name as annotations, nothing bound",
      jq(CP, rx())[0]["body"]["spec"]["holderIdentity"] == "u1"
      and jq(CP, rx())[0]["body"]["metadata"]["annotations"] == {"kog.krateo.io/holder-namespace": "kogns", "kog.krateo.io/holder-name": "b",
                                                                 "kog.krateo.io/bound": "", "kog.krateo.io/next": "",
                                                                 "kog.krateo.io/slot": '["realm","r1","browser"]'}
      and RA["claimpost"]["verb"] == "POST" and RA["claimpost"]["errorKey"] == "claimPostError")
check("claim: no POST while the realm or the flow is missing", jq(CP, rx(flowAlias="nope")) == [] and jq(CP, rx(rlm=[])) == [])
check("claim: the PUT to Keycloak hangs on the intention, never on the POST (a stage whose dependsOn failed is not sent)",
      RA["bind"]["dependsOn"]["name"] == "intent" and RA["intent"]["dependsOn"]["name"] == "execs" and RA["claimget"]["dependsOn"]["name"] == "claimpost")
# holder is me: 409 and mine = success
check("claim: 409 on the POST and the holder is me -> success", jq(RAF, rx(claimPostError=[{"code": 409}])) == {})
check("claim: another error on the POST raises", raises(RAF, rx(claimPostError=[{"code": 500}])) and raises(RAF, rx(claimPostError=[{"code": 403}])))
# somebody else's
OTHER = dict(claimget=lease("u9", ns="kogns", name="a"))
HOBJ = {"metadata": {"uid": "u9"}, "spec": {"realm": "r1", "type": "browser", "flowAlias": "x"}}
st = jq(ROF, rx(cur=HOLD, **OTHER))
check("claim: somebody else holds it -> not bound even if the field holds this binding's flow; the reason names the holder",
      st["bound"] is False and "kogns/a" in st["reason"] and jq(R_UP, {"spec": RSPEC, "status": st}) is False, st)
check("claim: somebody else's -> nothing is written (no intention, no PUT, no confirmation) and the apply raises, naming the holder",
      IN and jq(IN, rx(**OTHER, holderobj=HOBJ)) == [] and jq(BI, rx(**OTHER)) == [] and jq(CF, rx(**OTHER)) == []
      and "kogns/a" in sh(["jq", "-c", RAF], input=json.dumps(rx(**OTHER, holderobj=HOBJ))).stderr)
st = jq(ROF, rx(cur=HOLD))
check("claim: mine -> bound", st["bound"] is True and st["reason"] == "", st)
d = rx(cur=HOLD); d.pop("claimget"); d["claimGetError"] = [{"code": 404}]
st = jq(ROF, d)
check("claim: no claim yet but the realm already holds the flow -> not bound yet (it is claimed first), the reason says so; 404 is a known answer",
      st["bound"] is False and "claim of this slot is not taken yet" in st["reason"], st)
check("realm answer: a realm without the binding's field (Keycloak shortens the answer if the account may not view the realm) is an ERROR, never somebody else's flow",
      raises(ROF, rx(rlm={"realm": "r1"})) and raises(RAF, rx(rlm={"realm": "r1"})) and raises(RDF, rx(rlm={"realm": "r1"}, verify=HOLD)) and jq(RB_, rx(rlm={"realm": "r1"})) == [])
# holder gone / holder unreadable
check("takeover: nothing is taken while the holder is alive (GET by name: same uid)",
      jq(HO, rx(**OTHER)) == [{"ns": "kogns", "n": "a", "u": "u1", "rv": "5"}] and jq(TO, rx(**OTHER, holderobj=HOBJ)) == [])
check("takeover: a holder that is 404 is gone -> the claim is taken over with a PUT carrying its resourceVersion",
      jq(TO, rx(**OTHER, holderError=[{"code": 404}]))[0]["body"]["spec"]["holderIdentity"] == "u1"
      and jq(TO, rx(**OTHER, holderError=[{"code": 404}]))[0]["body"]["metadata"]["resourceVersion"] == "5")
check("takeover: a holder with another uid under the same name is gone", len(jq(TO, rx(**OTHER, holderobj=dict(HOBJ, metadata={"uid": "other"})))) == 1)
check("takeover: a holder that is being deleted is NOT gone", jq(TO, rx(**OTHER, holderobj=dict(HOBJ, metadata={"uid": "u9", "deletionTimestamp": "2026-12-22T12:00:00Z"}))) == [])
check("takeover: any other error reading the holder -> nothing is taken", jq(TO, rx(**OTHER, holderError=[{"code": 500}])) == [])
check("takeover: the apply raises once (retried), the next one finds itself the holder",
      raises(RAF, rx(**OTHER, holderError=[{"code": 404}])) and "no longer exists" in sh(["jq", "-c", RAF], input=json.dumps(rx(**OTHER, holderError=[{"code": 404}]))).stderr)
# claim unreadable
for desc, kw in (("403", dict(claimGetError=[{"code": 403}])), ("no answer at all", dict(claimGetError=[{"code": 500}]))):
    d = rx(cur=HOLD, **kw); d.pop("claimget")
    st = jq(ROF, d)
    check(f"claim unreadable ({desc}): observe not bound with a reason, apply raises, nothing written, the delete raises",
          st["bound"] is False and "cannot read the claim" in st["reason"] and raises(RAF, d) and jq(IN, d) == [] and raises(RDF, d), st)
# the intention before the PUT, then confirm
INT = rx(intent=lease("u1", nxt="my-flow", rv="6"))
check("intent: the flow is written down as `next` BEFORE the PUT, with the claim's resourceVersion as the precondition",
      jq(IN, rx())[0]["body"]["metadata"]["annotations"]["kog.krateo.io/next"] == "my-flow"
      and jq(IN, rx())[0]["body"]["metadata"]["resourceVersion"] == "5" and jq(IN, rx())[0]["body"]["metadata"]["annotations"]["kog.krateo.io/bound"] == ""
      and RA["intent"]["verb"] == "PUT")
check("intent: the last CONFIRMED flow is kept while the next one is written",
      jq(IN, rx(claimget=lease("u1", bound="old")))[0]["body"]["metadata"]["annotations"]["kog.krateo.io/bound"] == "old")
check("intent: nothing when the realm already holds the flow (no write needed)", jq(IN, rx(cur=HOLD)) == [])
check("bind: the PUT is sent only after the intention succeeded", jq(BI, rx()) == [] and len(jq(BI, INT)) == 1
      and jq(BI, dict(INT, intentError=[{"code": 409}])) == [])
check("confirm: after the PUT the flow is recorded as `bound`, `next` is cleared, with the intention's resourceVersion",
      jq(CF, INT)[0]["body"]["metadata"]["annotations"]["kog.krateo.io/bound"] == "my-flow"
      and jq(CF, INT)[0]["body"]["metadata"]["annotations"]["kog.krateo.io/next"] == ""
      and jq(CF, INT)[0]["body"]["metadata"]["resourceVersion"] == "6")
check("confirm: not when the PUT failed", jq(CF, dict(INT, bindError=[{"code": 500}])) == [])
check("confirm: adoption: the realm already holds the flow and the claim is mine -> recorded without a write to Keycloak",
      len(jq(CF, rx(cur=HOLD))) == 1 and jq(IN, rx(cur=HOLD)) == [])
check("apply: a lost intention (claim changed under it, 409) raises and nothing else is sent",
      raises(RAF, dict(rx(), intentError=[{"code": 409}])) and jq(BI, dict(INT, intentError=[{"code": 409}])) == [])
check("apply: the PUT failing raises (not claimed bound); the confirmation failing raises (retried)",
      raises(RAF, dict(INT, bindError=[{"code": 500}])) and raises(RAF, dict(INT, confirmError=[{"code": 409}])))
# waitFor only for the first binding of an alias
SPEC_W = dict(RSPEC, **WAIT)
check("waitFor: first binding (nothing bound before) with an incomplete flow waits: no intention, the message says how far",
      jq(IN, rx(spec=SPEC_W, execs=EX_PARTIAL)) == [] and raises(RAF, rx(spec=SPEC_W, execs=EX_PARTIAL))
      and "is not complete: 2 of 3 steps" in sh(["jq", "-c", RAF], input=json.dumps(rx(spec=SPEC_W, execs=EX_PARTIAL))).stderr
      and len(jq(RA["execs"]["dependsOn"]["iterator"], rx(spec=SPEC_W))) == 1)
check("waitFor: a flow this binding bound before (claim bound == alias) is repaired whatever the flow looks like now, no executions listing is asked for",
      len(jq(IN, rx(spec=SPEC_W, execs=EX_PARTIAL, claimget=lease("u1", bound="my-flow")))) == 1
      and jq(RA["execs"]["dependsOn"]["iterator"], rx(spec=SPEC_W, claimget=lease("u1", bound="my-flow"))) == []
      and jq(RAF, rx(spec=SPEC_W, execs=EX_PARTIAL, claimget=lease("u1", bound="my-flow"))) == {})
check("waitFor: an intention already written (next == alias) is not held back again", len(jq(IN, rx(spec=SPEC_W, execs=EX_PARTIAL, claimget=lease("u1", nxt="my-flow")))) == 1)
check("waitFor: a CHANGED alias is a first binding again", jq(IN, rx(spec=SPEC_W, execs=EX_PARTIAL, claimget=lease("u1", bound="my-flow-2"))) == [])
st = jq(ROF, rx(spec=SPEC_W, execs=EX_PARTIAL, claimget=lease("u1", bound="my-flow-2")))
check("waitFor: the progress is also in status.reason (when the controller hands the spec to the observe)", "is not complete: 2 of 3 steps, 1 of 1 configured" in st["reason"], st)
# delete
def rbk(**kw):
    return jq(RB_, rx(**kw))
BUILTIN = [{"realm": "r1", "body": {"browserFlow": "browser"}}]
check("delete: the holder alone, the realm holds the flow -> the built-in flow, then the claim is deleted with uid and resourceVersion preconditions",
      rbk(cur=HOLD) == BUILTIN
      and jq(CDEL, rx(cur=HOLD)) == [{"lease": LP.split("?")[0].rsplit("/", 1)[1], "body": {"preconditions": {"uid": "L1", "resourceVersion": "5"}}}]
      and RD_["claimdel"]["verb"] == "DELETE" and jq(HAND, rx(cur=HOLD)) == [])
check("delete: remembers what was bound: the spec was edited to another alias, the realm still holds `bound` -> the built-in flow",
      rbk(cur={"browserFlow": "my-flow-2"}, claimget=lease("u1", bound="my-flow-2")) == BUILTIN)
check("delete: ... or `next` (the controller died between the intention and the PUT)",
      rbk(cur={"browserFlow": "my-flow-2"}, claimget=lease("u1", bound="old", nxt="my-flow-2")) == BUILTIN)
check("delete: the realm holds none of the flow, bound or next -> left alone (but the claim is released)",
      rbk(cur={"browserFlow": "set-by-hand"}, claimget=lease("u1", bound="my-flow-2")) == [] and len(jq(CDEL, rx(cur={"browserFlow": "set-by-hand"}))) == 1)
check("delete: a NON-holder writes nothing: no rebind, no handover, no claim deletion; released",
      rbk(cur=HOLD, **OTHER) == [] and jq(HAND, rx(cur=HOLD, **OTHER)) == [] and jq(CDEL, rx(cur=HOLD, **OTHER)) == []
      and jq(RDF, rx(cur=HOLD, **OTHER, holderobj=HOBJ, verify=HOLD)) == {})
d = rx(cur=HOLD); d.pop("claimget"); d["claimGetError"] = [{"code": 404}]
check("delete: the claim is taken first (POST, fresh GET), then one path for every case; a claim that is still not there raises and writes nothing",
      [x["name"] for x in RD_STAGES][:9] == ["rlm", "flows", "claimpost", "claimget", "holderobj", "selfobj", "takeover", "peers", "succ"]
      and jq(RD_["claimpost"]["dependsOn"]["iterator"], rx())[0]["body"]["spec"]["holderIdentity"] == "u1"
      and raises(RDF, d) and jq(RB_, d) == [] and jq(CDEL, d) == [])
# A: a failed READ never changes the flow
BADREAD = {"list of bindings": dict(peers=None, peersError=[{"code": 503}]), "flows": dict(flowsError=[{"code": 503}], flows=None),
           "list (cut by a continue token)": dict(peers={"items": [], "metadata": {"continue": "abc"}})}
for nm_, kw_ in BADREAD.items():
    dd_ = rx(cur=HOLD)
    dd_.update(kw_)
    check(f"delete: I hold the claim and the {nm_} cannot be read -> nothing is written (no rebind, no handover, no claim deletion) and the delete raises",
          jq(RB_, dd_) == [] and jq(HAND, dd_) == [] and jq(CDEL, dd_) == [] and raises(RDF, dict(dd_, verify=HOLD)))
SW_ = rb("c", "u2", "2026-12-22T11:00:00Z", alias="my-flow-2", wait=WAIT["waitFor"])
dd_ = rx(cur=HOLD, peers=[SW_], execsError=[{"code": 503}])
check("delete: the successor's steps cannot be read -> nothing is written, raises", jq(RB_, dd_) == [] and jq(HAND, dd_) == [] and raises(RDF, dict(dd_, verify=HOLD)))
# B: the non-holder waits while the holder is being deleted too
HDEL = dict(HOBJ, metadata={"uid": "u9", "deletionTimestamp": "2026-12-22T12:00:00Z"})
check("delete: a NON-holder whose holder is being deleted too raises and waits (the holder never waits)",
      raises(RDF, rx(cur=HOLD, **OTHER, holderobj=HDEL, verify=HOLD)) and "waits for it" in sh(["jq", "-c", RDF], input=json.dumps(rx(cur=HOLD, **OTHER, holderobj=HDEL, verify=HOLD))).stderr
      and jq(RB_, rx(cur=HOLD, **OTHER, holderobj=HDEL)) == [] and jq(CDEL, rx(cur=HOLD, **OTHER, holderobj=HDEL)) == [])
check("delete: a NON-holder whose holder is gone raises once (the claim is taken over, retried); a holder that cannot be read -> raises",
      raises(RDF, rx(cur=HOLD, **OTHER, holderError=[{"code": 404}], verify=HOLD)) and len(jq(TO, rx(cur=HOLD, **OTHER, holderError=[{"code": 404}]))) == 1
      and raises(RDF, rx(cur=HOLD, **OTHER, holderError=[{"code": 503}], verify=HOLD)) and jq(TO, rx(cur=HOLD, **OTHER, holderError=[{"code": 503}])) == [])
# E: the holder counts only while its spec still names this slot
check("takeover: an answer for the holder WITHOUT a uid ({} or a Status object) is no answer: no takeover, and the apply says the holder cannot be read",
      all(jq(TO, rx(**OTHER, holderobj=x_)) == [] and "cannot be read" in sh(["jq", "-c", RAF], input=json.dumps(rx(**OTHER, holderobj=x_))).stderr
          and raises(RDF, rx(cur=HOLD, **OTHER, holderobj=x_, verify=HOLD)) for x_ in ({}, "", {"kind": "Status", "status": "Failure", "code": 503})))
check("takeover: a holder that is alive but no longer names this slot (realm, type) is gone; same slot: not gone",
      len(jq(TO, rx(**OTHER, holderobj=dict(HOBJ, spec={"realm": "r1", "type": "directGrant"})))) == 1
      and len(jq(TO, rx(**OTHER, holderobj=dict(HOBJ, spec={"realm": "r2", "type": "browser"})))) == 1
      and jq(TO, rx(**OTHER, holderobj=HOBJ)) == [])
SUCC_SAME = rb("c", "u2", "2026-12-22T11:00:00Z")
MANY = [rb("m%d" % i_, "uid%03d" % i_, "2026-12-22T10:%02d:00Z" % (i_ % 60), alias="other") for i_ in range(500)]
MANY = [dict(x, spec=dict(x["spec"], realm="r2")) for x in MANY]  # 500 bindings of other realms
LASTS = rb("last", "u-last", "2026-12-22T09:00:00Z")  # the successor is the last of 501
check("delete: 501 bindings, the successor is the last one: it is found and the claim is handed over to it",
      jq(HAND, rx(cur=HOLD, peers=MANY + [LASTS]))[0]["body"]["spec"]["holderIdentity"] == "u-last")
check("delete: a successor naming the SAME alias: the field is left as it is (never the built-in flow), the claim is handed over",
      rbk(cur=HOLD, peers=[SUCC_SAME]) == []
      and jq(HAND, rx(cur=HOLD, peers=[SUCC_SAME]))[0]["body"]["spec"]["holderIdentity"] == "u2"
      and jq(HAND, rx(cur=HOLD, peers=[SUCC_SAME]))[0]["body"]["metadata"]["annotations"]["kog.krateo.io/bound"] == "my-flow"
      and jq(HAND, rx(cur=HOLD, peers=[SUCC_SAME]))[0]["body"]["metadata"]["resourceVersion"] == "5"
      and jq(CDEL, rx(cur=HOLD, peers=[SUCC_SAME])) == [] and RD_["handover"]["verb"] == "PUT"
      and jq(RDF, rx(cur=HOLD, peers=[SUCC_SAME], verify=HOLD)) == {})
SUCC2 = rb("c", "u2", "2026-12-22T11:00:00Z", alias="my-flow-2")
check("delete: a successor naming ANOTHER alias that exists binds the successor's flow; the built-in flow is never written",
      rbk(cur=HOLD, peers=[SUCC2]) == [{"realm": "r1", "body": {"browserFlow": "my-flow-2"}}]
      and jq(RDF, rx(cur=HOLD, peers=[SUCC2], verify={"browserFlow": "my-flow-2"})) == {}
      and raises(RDF, rx(cur=HOLD, peers=[SUCC2], verify={"browserFlow": "browser"})))
check("delete: ... the successor's flow is not there -> the built-in flow, the claim is still handed over",
      rbk(cur=HOLD, peers=[rb("c", "u2", "2026-12-22T11:00:00Z", alias="nope")]) == BUILTIN
      and len(jq(HAND, rx(cur=HOLD, peers=[rb("c", "u2", "2026-12-22T11:00:00Z", alias="nope")]))) == 1)
SUCC_W = rb("c", "u2", "2026-12-22T11:00:00Z", alias="my-flow-2", wait=WAIT["waitFor"])
check("delete: ... or not complete -> the built-in flow; complete -> the successor's flow",
      rbk(cur=HOLD, peers=[SUCC_W], execs=EX_PARTIAL) == BUILTIN
      and rbk(cur=HOLD, peers=[SUCC_W], execs=EX_FULL) == [{"realm": "r1", "body": {"browserFlow": "my-flow-2"}}]
      and jq(RD_["execs"]["dependsOn"]["iterator"], rx(cur=HOLD, peers=[SUCC_W])) == [{"realm": "r1", "alias": "my-flow-2"}])
check("delete: a successor that is itself being deleted is no successor; the oldest live one is chosen",
      rbk(cur=HOLD, peers=[rb("c", "u2", "2026-12-22T11:00:00Z", deleting=True)]) == BUILTIN
      and jq(HAND, rx(cur=HOLD, peers=[rb("z", "u3", "2026-12-22T13:00:00Z"), rb("y", "u4", "2026-12-22T12:00:00Z")]))[0]["body"]["spec"]["holderIdentity"] == "u4")
check("delete: the handover or the claim deletion failing (409: the claim changed under it) raises; deleting an already-deleted claim (404) does not",
      raises(RDF, rx(cur=HOLD, verify={"browserFlow": "browser"}, claimdelError=[{"code": 409}]))
      and raises(RDF, rx(cur=HOLD, peers=[SUCC_SAME], verify=HOLD, handoverError=[{"code": 409}]))
      and jq(RDF, rx(cur=HOLD, verify={"browserFlow": "browser"}, claimdelError=[{"code": 404}])) == {})

# --- the claim's NAME: the same slot -> the SAME name in every stage and from every binding; another slot -> another name ----------
def lastseg(path):
    return path.split("?")[0].rsplit("/", 1)[-1]

# The successor is confirmed by a GET of the binding before anything is written for it (found, same uid, not being deleted, same slot).
RSU = RD_["succ"]["dependsOn"]["iterator"]
_r0 = rb("c", "u2", "2026-12-22T11:00:00Z", alias="my-flow-2")
for what_, kw_, ok_ in (
    ("found, same uid", {}, True),
    ("an empty answer", dict(succ={}), False), ("an empty string", dict(succ=""), False), ("no answer at all", dict(succ=None), False),
    ("a Status body", dict(succ={"kind": "Status", "status": "Failure", "code": 404, "reason": "NotFound"}), False),
    ("another uid (recreated under the same name)", dict(succ=dict(_r0, metadata=dict(_r0["metadata"], uid="u7"))), False),
    ("being deleted", dict(succ=dict(_r0, metadata=dict(_r0["metadata"], deletionTimestamp="2026-12-22T12:00:00Z"))), False),
    ("another slot now", dict(succ=dict(_r0, spec=dict(_r0["spec"], realm="r9"))), False),
):
    d_ = rx(cur=HOLD, peers=[_r0], **kw_)
    if kw_.get("succ", 1) is None:
        d_.pop("succ")
    hand_ = jq(HAND, d_); cdel_ = jq(CDEL, d_); rb2_ = jq(RB_, d_)
    check(f"realm delete: the successor GET answers '{what_}': " + ("the successor is used (handover)" if ok_ else "no successor (built-in flow, the claim deleted, no handover)"),
          (len(hand_) == 1 and cdel_ == [] and hand_[0]["body"]["spec"]["holderIdentity"] == "u2") if ok_
          else (hand_ == [] and len(cdel_) == 1 and rb2_ == BUILTIN), (hand_, cdel_, rb2_))
items_ = jq(RSU, rx(cur=HOLD, peers=[_r0, rb("later", "u5", "2026-12-22T12:00:00Z")]))
check("realm delete: the successor GET asks for the oldest other binding only, by namespace and name, with this binding's uid as the owner query",
      len(items_) == 1 and items_[0]["n"] == "c" and items_[0]["u"] == "u1"
      and jq(unwrap(RD_["succ"]["path"]), items_[0]) == "/apis/keycloak.ogen.krateo.io/v1/namespaces/kogns/keycloakrealmflowbindings/c?pretty=false&owner=u1"
      and RD_["succ"]["errorKey"] == "succError" and RD_["succ"]["continueOnError"] is True and RD_["succ"]["dependsOn"]["name"] == "peers" and RD_["execs"]["dependsOn"]["name"] == "succ", items_)
check("realm delete: no other binding -> no successor GET", jq(RSU, rx(cur=HOLD)) == [] and jq(RSU, rx(cur=HOLD, peers=[rb("x", "u8", "2026-12-22T10:00:00Z", deleting=True)])) == [])
check("realm claim reads carry the owner query: the claim, the holder and the peers (one read per object, never shared with another binding's)",
      all("&owner=" in jq(unwrap(st_["path"]).strip(), dict(rx(cur=HOLD), **extra_)) for st_, extra_ in (
          (RD_["claimget"], {}), (RD_["peers"], {}), (RD_["holderobj"], dict(ns="n", n="m", u="u1", rv="7")), (RD_["selfobj"], dict(ns="n", n="m", u="u1", rv="7")))))



# A 404 of the holder read counts as "gone" only if this binding, read by name through the same group and version in the same answer, is found
# with its own uid (a 404 can also mean that the API version is not served for a moment). A holder with another uid is gone without that.
RTO = TO
RSE = RA["selfobj"]["dependsOn"]["iterator"]
for what_, kw_, gone_ in (
    ("holder 404, own read found (uid ok)", dict(holderError=[{"code": 404}]), True),
    ("holder 404, own read 404", dict(holderError=[{"code": 404}], selfobj=None, selfError=[{"code": 404}]), False),
    ("holder 404, own read 503", dict(holderError=[{"code": 404}], selfobj=None, selfError=[{"code": 503}]), False),
    ("holder 404, own read empty", dict(holderError=[{"code": 404}], selfobj={}), False),
    ("holder 404, own read a Status body", dict(holderError=[{"code": 404}], selfobj={"kind": "Status", "status": "Failure", "code": 503}), False),
    ("holder 404, own read with another uid", dict(holderError=[{"code": 404}], selfobj={"metadata": {"uid": "u-other"}}), False),
    ("holder found with another uid, own read 503", dict(holderobj={"metadata": {"uid": "u-new"}, "spec": {}}, selfobj=None, selfError=[{"code": 503}]), True),
):
    d_ = rx(**OTHER, **kw_)
    tk_ = jq(RTO, d_)
    check(f"realm claim: {what_}: " + ("the claim is taken over" if gone_ else "unknown, nothing is taken over, apply and delete raise"),
          (len(tk_) == 1) if gone_ else (tk_ == [] and raises(RAF, d_) and raises(RDF, rx(cur=HOLD, verify=HOLD, **OTHER, **kw_))), tk_)
ho_ = jq(HO, rx(**OTHER))
se_ = jq(RSE, rx(**OTHER))
check("realm claim: the holder read and the own read are asked for only when the claim is somebody else's, both with the Lease's resourceVersion for the query, the own read by this binding's name",
      len(ho_) == 1 and ho_[0]["rv"] == "5" and len(se_) == 1 and se_[0]["n"] == "b" and se_[0]["rv"] == "5"
      and jq(HO, rx()) == [] and jq(RSE, rx()) == [], (ho_, se_))


def realm_names(**kw):
    """The claim name every stage of apply and delete computes, from its real (grown) input, for one binding of a slot."""
    ms = dict(RSPEC, **WAIT)
    cg_ = lease(kw.get("uid", "u1"))
    full = rx(spec=ms, execs=EX_FULL, claimget=cg_, **kw)
    names = {
        "claimpost": jq(CP, full)[0]["body"]["metadata"]["name"],
        "claimget (apply)": lastseg(jq(unwrap(RA["claimget"]["path"]).strip(), dict(full, claimPostError=[{"code": 409}]))),
        "claimget (observe)": lastseg(jq(unwrap(RO["claimget"]["path"]).strip(), full)),
        "claimget (delete)": lastseg(jq(unwrap(RD_["claimget"]["path"]).strip(), full)),
        "intent": lastseg(jq(IN, full)[0]["lease"]),
        "confirm": lastseg(jq(CF, dict(full, intent=lease("u1", nxt="my-flow", rv="6"), claimget=full["claimget"]))[0]["lease"]),
        "takeover": lastseg(jq(TO, dict(rx(**OTHER, holderError=[{"code": 404}], **kw)))[0]["lease"]),
        "handover": lastseg(jq(HAND, rx(cur=HOLD, peers=[rb("c", "u2", "2026-12-22T11:00:00Z", type_=kw.get("type", "browser"), realm=kw.get("realm", "r1"))], claimget=cg_, **kw))[0]["lease"]),
        "claimdel": lastseg(jq(CDEL, rx(cur=HOLD, claimget=cg_, **kw))[0]["lease"]),
    }
    return names

N0 = realm_names()
check("claim name: one slot, ONE name in claimpost, claimget (apply, observe, delete), intent, confirm, takeover, handover and claimdel (each with its real input)",
      len(set(N0.values())) == 1, N0)
check("claim name: another BINDING of the same slot (other name, uid, namespace, flow alias) computes the SAME name",
      set(realm_names(name="zz", uid="u77", namespace="other").values()) == set(N0.values()))
for what, kw_ in (("realm", dict(realm="r2")), ("type", dict(type="directGrant")), ("realm that only looks like a cut of the type", dict(realm="r1b", type="resetCredentials"))):
    NX = realm_names(**kw_)
    check(f"claim name: another {what} -> another name (and again the same in every stage)", len(set(NX.values())) == 1 and set(NX.values()) != set(N0.values()), NX)

# --- NO write stage may run when a read stage did not answer: a table over every read stage and every kind of failure -------------
RWRITE_A = ("takeover", "intent", "bind", "confirm")
RWRITE_D = ("rebind", "handover", "claimdel")
BREAK = (("503", lambda d, k, e: (d.__setitem__(k, None), d.__setitem__(e, [{"code": 503}]))),
         ("403", lambda d, k, e: (d.__setitem__(k, None), d.__setitem__(e, [{"code": 403}]))),
         ("empty body (nothing, no error)", lambda d, k, e: (d.__setitem__(k, None), d.pop(e, None))),
         ("empty object", lambda d, k, e: (d.__setitem__(k, {}), d.pop(e, None))),
         ("empty string", lambda d, k, e: (d.__setitem__(k, ""), d.pop(e, None))),
         ("a Status object with 503 as the body", lambda d, k, e: (d.__setitem__(k, {"kind": "Status", "status": "Failure", "code": 503, "message": "unavailable"}), d.pop(e, None))))
STAGEKEYS = {"rlm": "realmError", "flows": "flowsError", "claimget": "claimGetError", "holderobj": "holderError", "selfobj": "selfError", "peers": "peersError", "execs": "execsError"}
def table(label, stages_of, writes, baselines):
    nbad = 0; ncase = 0
    for bname, base, relevant in baselines:
        healthy = [w for w in writes if jq(stages_of[w]["dependsOn"]["iterator"], base)]
        if not healthy:
            check(f"{label}: baseline {bname} writes something when everything is read (so the table is not vacuous)", False)
            continue
        for stage in relevant:
            for mname, brk in BREAK:
                d = json.loads(json.dumps(base)); brk(d, stage, STAGEKEYS[stage]); ncase += 1
                ran = [w for w in writes if jq(stages_of[w]["dependsOn"]["iterator"], d)]
                if ran:
                    nbad += 1; print(f"  {label}: {bname}: {stage} -> {mname}: write stage(s) still run: {ran}")
    check(f"{label}: {ncase} cases (every read stage x 503, 403, empty body, empty object, empty string, a Status body): no write stage runs", nbad == 0 and ncase > 0)
SW2 = rb("c", "u2", "2026-12-22T11:00:00Z", alias="my-flow-2", wait=WAIT["waitFor"])
table("realm apply", RA, RWRITE_A, (
    ("needs a PUT", rx(spec=SPEC_W, execs=EX_FULL), ("rlm", "flows", "claimget", "execs")),
    ("adopts what the realm holds", rx(cur=HOLD, spec=SPEC_W, execs=EX_FULL), ("rlm", "flows", "claimget", "execs")),
    ("takes over a vanished holder", rx(**OTHER, holderError=[{"code": 404}]), ("claimget", "holderobj", "selfobj")),
))
table("realm delete", RD_, RWRITE_D, (
    ("holder alone", rx(cur=HOLD), ("rlm", "flows", "claimget", "peers")),
    ("successor, same flow", rx(cur=HOLD, peers=[SUCC_SAME]), ("rlm", "flows", "claimget", "peers")),
    ("successor, other flow with waitFor", rx(cur=HOLD, peers=[SW2], execs=EX_FULL), ("rlm", "flows", "claimget", "peers", "execs")),
))
check("realm delete: only a PROVEN 404 of the realm is gone (the claim is released, nothing else is written); a 503 or an empty answer is unknown",
      jq(RD_["claimdel"]["dependsOn"]["iterator"], rx(rlm=None, realmError=[{"code": 404}], flows=None, flowsError=[{"code": 404}]))[0:1] != []
      and jq(RD_["claimdel"]["dependsOn"]["iterator"], rx(rlm=None, realmError=[{"code": 503}])) == []
      and jq(RB_, rx(rlm=None, realmError=[{"code": 404}], flows=None, flowsError=[{"code": 404}])) == [])
check("realm delete: every error the filter raises for is decided BEFORE a write (a realm 503 with readable flows writes nothing and raises)",
      raises(RDF, rx(cur=HOLD, rlm=None, realmError=[{"code": 503}], verify=HOLD)) and jq(HAND, rx(cur=HOLD, peers=[SUCC_SAME], rlm=None, realmError=[{"code": 503}])) == [])

# ---------------------------------------------------------------------------
print()
if FAILS:
    print(f"DELEGATION WIRING TESTS FAILED: {len(FAILS)} assertion(s):")
    for f in FAILS:
        print("  -", f)
    sys.exit(1)
print("ALL DELEGATION WIRING TESTS PASSED")
