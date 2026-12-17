#!/usr/bin/env bash
# Exercise hack/check-version-move.sh against stand-in kubectl and helm (no cluster, no network). The fakes serve
# canned JSON per command from the fixture directory named by $FX. Each case takes a snapshot on one fixture and
# verifies on another, then asserts the exit code and the output. Fixtures hold an email-like string in the spec of
# every KeycloakUser: it must never appear in stdout, stderr or the snapshot file.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/check-version-move.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
touch "$work/kubeconfig"

OLDID1="11111111-aaaa-4aaa-8aaa-000000000001"
OLDID2="22222222-bbbb-4bbb-8bbb-000000000002"
NEWID="99999999-eeee-4eee-8eee-0000000000ff"
SPECMAIL="spec-canary-1@example.invalid"
SPECMAIL2="spec-canary-2@example.invalid"

cat > "$work/bin/kubectl" <<'KUBECTL'
#!/usr/bin/env bash
# Stand-in kubectl: reads the verb and resource, serves a file from $FX.
echo "$*" >> "$FX/../kubectl.log"
args=("$@")
# drop the leading --kubeconfig X --context Y
shift 4
case "$1 $2" in
  "config get-contexts") echo "test-ctx"; exit 0 ;;
  "get ns")        cat "$FX/uid.txt"; exit 0 ;;
  "get crd")       cat "$FX/crd.json"; exit 0 ;;
  "get events")    cat "$FX/events.json"; exit 0 ;;
  "get restdefinitions.ogen.krateo.io")
    # numbered reads: rd.N.json when present (N counts the listings so far), else rd.last.json, else rd.json
    n=$(( $(cat "$FX/rd.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FX/rd.count"
    if [ -f "$FX/rd.$n.json" ]; then cat "$FX/rd.$n.json"
    elif [ -f "$FX/rd.last.json" ]; then cat "$FX/rd.last.json"
    else cat "$FX/rd.json"; fi
    exit 0 ;;
  "get deploy")
    if [ "$3" = "oasgen-provider" ]; then cat "$FX/oasgen.json"; else cat "$FX/ctl.json"; fi; exit 0 ;;
esac
if [ "$1" = get ]; then
  res="${2%%.*}"
  case "$res" in
    *Configuration)
      [ -f "$FX/cfg-$res.txt" ] || { echo "error: the server doesn't have a resource type \"$res\"" >&2; exit 1; }
      cat "$FX/cfg-$res.txt"; exit 0 ;;
    Keycloak*)
      [ -f "$FX/cr-$res.json" ] || { echo "error: the server doesn't have a resource type \"$res\"" >&2; exit 1; }
      cat "$FX/cr-$res.json"; exit 0 ;;
  esac
fi
echo "unexpected kubectl call: ${args[*]}" >&2; exit 99
KUBECTL
cat > "$work/bin/helm" <<'HELM'
#!/usr/bin/env bash
shift 4
case "$1" in
  list) cat "$FX/helm.json" ;;
  template) cat "$FX/render.yaml" ;;
  *) echo "unexpected helm call: $*" >&2; exit 99 ;;
esac
HELM
chmod +x "$work/bin/kubectl" "$work/bin/helm"

# mkfx DIR USER1_ID: a healthy cluster with two KeycloakUsers (spec holds an email-like string) and a realm
mkfx() {
  local d="$1" id1="$2"
  mkdir -p "$d"
  printf 'uid-test-cluster' > "$d/uid.txt"
  cat > "$d/helm.json" <<JSON
[{"name":"keycloak-config-kog","chart":"keycloak-config-kog-0.17.2","status":"deployed"}]
JSON
  cat > "$d/rd.json" <<'JSON'
{"items":[
 {"metadata":{"name":"keycloak-config-kog-user"},"spec":{"resourceGroup":"keycloak.ogen.krateo.io","resource":{"kind":"KeycloakUser","verbsDescription":[
   {"action":"findby"},{"action":"get","requestFieldMapping":[{"inCustomResource":"status.id"}]}]}},
  "status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"keycloak-config-kog-realm"},"spec":{"resourceGroup":"keycloak.ogen.krateo.io","resource":{"kind":"KeycloakRealm","verbsDescription":[
   {"action":"get","requestFieldMapping":[{"inCustomResource":"spec.realm"}]}]}},
  "status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
  cat > "$d/render.yaml" <<'YAML'
apiVersion: ogen.krateo.io/v1alpha1
kind: RestDefinition
metadata:
  name: keycloak-config-kog-user
spec:
  resourceGroup: keycloak.ogen.krateo.io
  resource:
    kind: KeycloakUser
    verbsDescription:
      - action: findby
      - action: get
        requestFieldMapping:
          - inCustomResource: status.id
---
apiVersion: ogen.krateo.io/v1alpha1
kind: RestDefinition
metadata:
  name: keycloak-config-kog-realm
spec:
  resourceGroup: keycloak.ogen.krateo.io
  resource:
    kind: KeycloakRealm
    verbsDescription:
      - action: get
        requestFieldMapping:
          - inCustomResource: spec.realm
YAML
  cat > "$d/crd.json" <<'JSON'
{"items":[
 {"spec":{"group":"keycloak.ogen.krateo.io","names":{"kind":"KeycloakUser"},"versions":[{"schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"configurationRef":{"type":"object"}}}}}}}]}},
 {"spec":{"group":"keycloak.ogen.krateo.io","names":{"kind":"KeycloakUserConfiguration"},"versions":[{"schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{}}}}}}]}},
 {"spec":{"group":"keycloak.ogen.krateo.io","names":{"kind":"KeycloakRealm"},"versions":[{"schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"configurationRef":{"type":"object"}}}}}}}]}},
 {"spec":{"group":"keycloak.ogen.krateo.io","names":{"kind":"KeycloakRealmConfiguration"},"versions":[{"schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{}}}}}}]}}]}
JSON
  cat > "$d/cr-KeycloakUser.json" <<JSON
{"items":[
 {"metadata":{"namespace":"demo","name":"user-a"},"spec":{"username":"$SPECMAIL","email":"$SPECMAIL"},
  "status":{"id":"$id1","conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"namespace":"demo","name":"user-b"},"spec":{"username":"$SPECMAIL2","email":"$SPECMAIL2"},
  "status":{"id":"$OLDID2","conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
  cat > "$d/cr-KeycloakRealm.json" <<'JSON'
{"items":[{"metadata":{"namespace":"demo","name":"realm-a"},"spec":{"realm":"demo"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
  printf 'demo/user-cfg\n' > "$d/cfg-KeycloakUserConfiguration.txt"
  printf 'demo/realm-cfg\n' > "$d/cfg-KeycloakRealmConfiguration.txt"
  cat > "$d/oasgen.json" <<'JSON'
{"spec":{"template":{"spec":{"containers":[{"image":"example.invalid/oasgen-provider:1.0.0"}]}}}}
JSON
  cat > "$d/ctl.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"krateo-system","name":"keycloak-config-kog-user-controller","generation":1},"spec":{"replicas":1,"template":{"spec":{"containers":[{"image":"example.invalid/rdc:1.0.0"}]}}},"status":{"observedGeneration":1,"readyReplicas":1}},
 {"metadata":{"namespace":"krateo-system","name":"keycloak-config-kog-realm-controller","generation":1},"spec":{"replicas":1,"template":{"spec":{"containers":[{"image":"example.invalid/rdc:1.0.0"}]}}},"status":{"observedGeneration":1,"readyReplicas":1}}]}
JSON
  cat > "$d/events.json" <<'JSON'
{"items":[
 {"type":"Normal","reason":"Scheduled","message":"ok","lastTimestamp":"2025-12-31T00:00:00Z","involvedObject":{"kind":"Pod"}},
 {"type":"Normal","reason":"Scheduled","message":"ok","lastTimestamp":"2026-06-01T00:00:00Z","involvedObject":{"kind":"Pod"}}]}
JSON
}

fails=0
check() { # label ok(0/1)
  if [ "$2" -eq 0 ]; then echo "  ok   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi
}
run() { # outfile errfile args...: runs the script with the fakes on PATH, FX from the environment
  local out="$1" err="$2"; shift 2
  PATH="$work/bin:$PATH" bash "$script" --context test-ctx --kubeconfig "$work/kubeconfig" "$@" >"$out" 2>"$err"
  echo $?
}
COMMON=(--expect-chart-version 0.17.2 --since 2026-01-01T00:00:00Z --settle-seconds 0 --chart "$work/chart")
mkdir -p "$work/chart"; printf 'name: keycloak-config-kog\nversion: CHART_VERSION\n' > "$work/chart/Chart.yaml"
leakcheck() { # label files...
  local label="$1"; shift
  ! grep -l -e "$SPECMAIL" -e "$SPECMAIL2" "$@" >/dev/null 2>&1
  check "$label: no spec email-like string in stdout, stderr or the snapshot file" $?
}

# ---- (a) clean snapshot then verify: the pagination arm is not exercised -> exit 3
echo "case (a): clean snapshot then verify"
mkfx "$work/fx/a1" "$OLDID1"; FX="$work/fx/a1" ; export FX
rc=$(run "$work/a.snap.out" "$work/a.snap.err" --snapshot "$work/a.json" --require demo/user-a,demo/user-b)
[ "$rc" = 0 ] || cat "$work/a.snap.out" "$work/a.snap.err"
check "snapshot exits 0 (got $rc)" $([ "$rc" = 0 ] && echo 0 || echo 1)
check "snapshot records the configuration CRs" $(jq -e '[.cfgs[]|.key]|sort==["demo/realm-cfg","demo/user-cfg"]' "$work/a.json" >/dev/null && echo 0 || echo 1)
check "snapshot records the identifier value" $(jq -e --arg v "$OLDID1" '[.crs[]|select(.key=="demo/user-a")|.idv.id]==[$v]' "$work/a.json" >/dev/null && echo 0 || echo 1)
check "snapshot never stores a .spec" $(! grep -q '"spec"' "$work/a.json" && echo 0 || echo 1)
rc=$(run "$work/a.out" "$work/a.err" "${COMMON[@]}" --verify "$work/a.json" --require demo/user-a)
check "verify exits 3 (got $rc)" $([ "$rc" = 3 ] && echo 0 || echo 1)
check "verify names the required key first as OK" $(grep -q 'REQUIRED  KeycloakUser demo/user-a: OK' "$work/a.out" && echo 0 || echo 1)
check "only the pagination arm is not exercised" $([ "$(grep -c '^NOT-EXERCISED' "$work/a.out")" = 1 ] && grep -q '^NOT-EXERCISED KeycloakUser count' "$work/a.out" && echo 0 || echo 1)
leakcheck "(a)" "$work"/a.snap.out "$work"/a.snap.err "$work"/a.json "$work"/a.out "$work"/a.err

# ---- (b) one KeycloakUser's status.id changed -> exit 1, IDCHANGED, the new id is never printed
echo "case (b): identifier changed between snapshot and verify"
mkfx "$work/fx/b2" "$NEWID"; FX="$work/fx/b2"
rc=$(run "$work/b.out" "$work/b.err" "${COMMON[@]}" --verify "$work/a.json" --require demo/user-a)
check "verify exits 1 (got $rc)" $([ "$rc" = 1 ] && echo 0 || echo 1)
check "IDCHANGED KeycloakUser demo/user-a is reported" $(grep -q 'IDCHANGED KeycloakUser demo/user-a' "$work/b.out" && echo 0 || echo 1)
check "the required key's verdict is IDCHANGED" $(grep -q 'REQUIRED  KeycloakUser demo/user-a: IDCHANGED' "$work/b.out" && echo 0 || echo 1)
check "user-b (unchanged) is not reported" $(! grep -q 'IDCHANGED KeycloakUser demo/user-b' "$work/b.out" && echo 0 || echo 1)
check "the new id value appears nowhere in the output" $(! grep -q "$NEWID" "$work/b.out" "$work/b.err" && echo 0 || echo 1)
check "the old id value appears nowhere in the output" $(! grep -q "$OLDID1" "$work/b.out" "$work/b.err" && echo 0 || echo 1)
leakcheck "(b)" "$work"/b.out "$work"/b.err

# ---- (c) a KeycloakUserConfiguration is gone at verify -> exit 1, MISSING
echo "case (c): a Configuration CR is missing at verify"
mkfx "$work/fx/c2" "$OLDID1"; : > "$work/fx/c2/cfg-KeycloakUserConfiguration.txt"; FX="$work/fx/c2"
rc=$(run "$work/c.out" "$work/c.err" "${COMMON[@]}" --verify "$work/a.json")
check "verify exits 1 (got $rc)" $([ "$rc" = 1 ] && echo 0 || echo 1)
check "MISSING KeycloakUserConfiguration demo/user-cfg is reported" $(grep -q 'MISSING   KeycloakUserConfiguration demo/user-cfg' "$work/c.out" && echo 0 || echo 1)
leakcheck "(c)" "$work"/c.out "$work"/c.err

# ---- (d) --require naming an absent key -> exit 2
echo "case (d): --require names a key that is absent"
FX="$work/fx/a1"
rc=$(run "$work/d.out" "$work/d.err" --snapshot "$work/d.json" --require demo/user-a,demo/no-such-user)
check "snapshot REFUSES with exit 2 (got $rc)" $([ "$rc" = 2 ] && echo 0 || echo 1)
check "the refusal is about the --require key" $(grep -q '^REFUSED .*--require demo/no-such-user' "$work/d.out" && echo 0 || echo 1)
check "no snapshot file was written" $([ ! -e "$work/d.json" ] && echo 0 || echo 1)
rc=$(run "$work/d2.out" "$work/d2.err" "${COMMON[@]}" --verify "$work/a.json" --require demo/no-such-user)
check "(b) and (c) had no REFUSED line" $(! grep -q '^REFUSED' "$work/b.out" "$work/c.out" && echo 0 || echo 1)
check "verify REFUSES with exit 2 when the key is not in the snapshot (got $rc)" $([ "$rc" = 2 ] && echo 0 || echo 1)
leakcheck "(d)" "$work"/d.out "$work"/d.err "$work"/d2.out "$work"/d2.err

# ---- (e) spec email-like strings never leave the script (also asserted in every case above)
echo "case (e): spec contents are never printed or stored"
rc=$(run "$work/e.out" "$work/e.err" "${COMMON[@]}" --verify "$work/a.json")
leakcheck "(e)" "$work"/e.out "$work"/e.err "$work"/a.json "$work"/a.snap.out "$work"/a.snap.err
check "the fixture does carry the string in a spec (the assertion can fail)" $(grep -q "$SPECMAIL" "$work/fx/a1/cr-KeycloakUser.json" && echo 0 || echo 1)

# rdset FILE STATUS REASON MESSAGE: the fixture's rd.json with the user RestDefinition's Ready condition replaced
rdset() {
  jq --arg s "$2" --arg r "$3" --arg m "$4" \
    '(.items[]|select(.metadata.name=="keycloak-config-kog-user")|.status.conditions) = [{"type":"Ready","status":$s,"reason":$r,"message":$m}]' \
    "$work/fx/a1/rd.json" > "$1"
}
PRUNEMSG="retiring served CRD versions that are no longer declared: [v1alpha1]"

# ---- (f) an RD is Creating with the oasgen prune message for two reads, then Ready -> PASS plus the info line
echo "case (f): RestDefinition in the served-version prune window settles"
mkfx "$work/fx/f" "$OLDID1"; FX="$work/fx/f"
rdset "$FX/rd.1.json" False Creating "$PRUNEMSG"
rdset "$FX/rd.2.json" False Creating "$PRUNEMSG"
# reads 3 and 4 (polls) still Creating, then rd.last.json (Ready) serves every later read
rdset "$FX/rd.3.json" False Creating "$PRUNEMSG"
cp "$work/fx/a1/rd.json" "$FX/rd.last.json"
rc=$(run "$work/f.out" "$work/f.err" "${COMMON[@]}" --rd-poll-seconds 0 --rd-settle-timeout 30s --verify "$work/a.json")
check "verify exits 3, as case (a): only the pagination arm is not exercised (got $rc)" $([ "$rc" = 3 ] && echo 0 || echo 1)
check "check 3 PASSes" $(grep -q '^PASS          all 2 expected RestDefinitions Ready=True on two consecutive reads' "$work/f.out" && echo 0 || echo 1)
check "the transition is classified as the oasgen prune" $(grep -q 'keycloak-config-kog-user (KeycloakUser): retiring served versions (oasgen prune, by design)' "$work/f.out" && echo 0 || echo 1)
check "the transition back to Ready=True is printed" $(grep -q 'keycloak-config-kog-user (KeycloakUser): Ready=True' "$work/f.out" && echo 0 || echo 1)
check "the informational line names the RD, a duration and the label" $(grep -Eq 'INFO: keycloak-config-kog-user was not Ready for [0-9]+s: retiring served versions \(oasgen prune, by design\)' "$work/f.out" && echo 0 || echo 1)
check "no FAIL line" $(! grep -q '^FAIL' "$work/f.out" && echo 0 || echo 1)
leakcheck "(f)" "$work"/f.out "$work"/f.err
echo "--- case (f) check 3 output"; sed -n '/^--- 3\./,/^--- 4\./p' "$work/f.out" | sed '$d'

# ---- (g) an RD stays Creating with a different message -> FAIL after the short timeout
echo "case (g): RestDefinition stays Creating with another message"
mkfx "$work/fx/g" "$OLDID1"; FX="$work/fx/g"
rdset "$FX/rd.last.json" False Creating "the generated CRD is applied but the apiserver is not serving KeycloakUser yet"
rc=$(run "$work/g.out" "$work/g.err" "${COMMON[@]}" --rd-poll-seconds 1 --rd-settle-timeout 3s --verify "$work/a.json")
check "verify exits 1 (got $rc)" $([ "$rc" = 1 ] && echo 0 || echo 1)
check "FAIL names the reason and message and says it did not settle" $(grep -q '^FAIL          RestDefinition keycloak-config-kog-user did not settle within 3s: last seen not Ready: Creating: the generated CRD' "$work/g.out" && echo 0 || echo 1)
check "the label is unrecognised, with the message" $(grep -q 'label: unrecognised: the generated CRD' "$work/g.out" && echo 0 || echo 1)
echo "--- case (g) check 3 output"; sed -n '/^--- 3\./,/^--- 4\./p' "$work/g.out" | sed '$d'

# rdsetall FILE STATUS REASON MESSAGE: the same for every RestDefinition
rdsetall() {
  jq --arg s "$2" --arg r "$3" --arg m "$4" \
    '(.items[]|.status.conditions) = [{"type":"Ready","status":$s,"reason":$r,"message":$m}]' "$work/fx/a1/rd.json" > "$1"
}
UPGMSG="the provider that generated this CRD has been upgraded; regenerating the CRD"
RBACMSG='the secretRef RBAC "keycloak-config-kog-user-secretref" is missing in namespace(s) demo, so the controller cannot read the Secrets its resolvers name; reprovisioning'

# ---- (h) every RD reports the provider-upgrade window for two reads, then Ready -> PASS plus info lines
echo "case (h): provider upgrade window on every RestDefinition settles"
mkfx "$work/fx/h" "$OLDID1"; FX="$work/fx/h"
rdsetall "$FX/rd.1.json" False Creating "$UPGMSG"; rdsetall "$FX/rd.2.json" False Creating "$UPGMSG"
cp "$work/fx/a1/rd.json" "$FX/rd.last.json"
rc=$(run "$work/h.out" "$work/h.err" "${COMMON[@]}" --rd-poll-seconds 0 --rd-settle-timeout 30s --verify "$work/a.json")
check "verify exits 3 (got $rc)" $([ "$rc" = 3 ] && echo 0 || echo 1)
check "check 3 PASSes" $(grep -q '^PASS          all 2 expected RestDefinitions Ready=True on two consecutive' "$work/h.out" && echo 0 || echo 1)
check "both RDs get an INFO line with the upgrade label" $([ "$(grep -c 'INFO: .* was not Ready for [0-9]*s: oasgen-provider upgraded, CRD regenerating' "$work/h.out")" = 2 ] && echo 0 || echo 1)
check "no FAIL line" $(! grep -q '^FAIL' "$work/h.out" && echo 0 || echo 1)

# ---- (i) the secretRef RBAC window persists -> FAIL as did not settle, with the label
echo "case (i): secretRef RBAC reprovisioning that never settles"
mkfx "$work/fx/i" "$OLDID1"; FX="$work/fx/i"
rdset "$FX/rd.last.json" False Creating "$RBACMSG"
rc=$(run "$work/i.out" "$work/i.err" "${COMMON[@]}" --rd-poll-seconds 1 --rd-settle-timeout 3s --verify "$work/a.json")
check "verify exits 1 (got $rc)" $([ "$rc" = 1 ] && echo 0 || echo 1)
check "FAIL says did not settle, with the label" $(grep -q '^FAIL          RestDefinition keycloak-config-kog-user did not settle within 3s: .*(label: secretRef RBAC reprovisioning)' "$work/i.out" && echo 0 || echo 1)
echo "--- case (i) check 3 output"; sed -n '/^--- 3\./,/^--- 4\./p' "$work/i.out" | sed '$d' | tail -3

# ---- (j) the same window settles -> PASS plus info
echo "case (j): secretRef RBAC reprovisioning that settles"
mkfx "$work/fx/j" "$OLDID1"; FX="$work/fx/j"
rdset "$FX/rd.1.json" False Creating "$RBACMSG"; rdset "$FX/rd.2.json" False Creating "$RBACMSG"
cp "$work/fx/a1/rd.json" "$FX/rd.last.json"
rc=$(run "$work/j.out" "$work/j.err" "${COMMON[@]}" --rd-poll-seconds 0 --rd-settle-timeout 30s --verify "$work/a.json")
check "verify exits 3 (got $rc)" $([ "$rc" = 3 ] && echo 0 || echo 1)
check "check 3 PASSes with the RBAC label in an INFO line" $(grep -q '^PASS          all 2' "$work/j.out" && grep -q 'INFO: keycloak-config-kog-user was not Ready for [0-9]*s: secretRef RBAC reprovisioning' "$work/j.out" && echo 0 || echo 1)

# ---- (k) Ready on the last poll before the deadline: the confirmation read is still taken
echo "case (k): Ready on the last poll before the deadline, confirmed"
mkfx "$work/fx/k" "$OLDID1"; FX="$work/fx/k"
rdset "$FX/rd.1.json" False Creating "$PRUNEMSG"; rdset "$FX/rd.2.json" False Creating "$PRUNEMSG"
cp "$work/fx/a1/rd.json" "$FX/rd.last.json"
rc=$(run "$work/k.out" "$work/k.err" "${COMMON[@]}" --rd-poll-seconds 1 --rd-settle-timeout 1s --verify "$work/a.json")
check "verify exits 3 (got $rc)" $([ "$rc" = 3 ] && echo 0 || echo 1)
check "check 3 has a PASS verdict" $(grep -q '^PASS          all 2 expected RestDefinitions Ready=True on two consecutive' "$work/k.out" && echo 0 || echo 1)

# ---- (l) Ready on the last poll, not Ready again on the confirmation read: a FAIL verdict, never none
echo "case (l): Ready on the last poll before the deadline, not confirmed"
mkfx "$work/fx/l" "$OLDID1"; FX="$work/fx/l"
rdset "$FX/rd.1.json" False Creating "$PRUNEMSG"; rdset "$FX/rd.2.json" False Creating "$PRUNEMSG"
cp "$work/fx/a1/rd.json" "$FX/rd.3.json"
rdset "$FX/rd.last.json" False Creating "$PRUNEMSG"
rc=$(run "$work/l.out" "$work/l.err" "${COMMON[@]}" --rd-poll-seconds 1 --rd-settle-timeout 1s --verify "$work/a.json")
check "verify exits 1 (got $rc)" $([ "$rc" = 1 ] && echo 0 || echo 1)
check "check 3 has a FAIL verdict" $(grep -q '^FAIL          RestDefinition keycloak-config-kog-user did not settle' "$work/l.out" && echo 0 || echo 1)

# ---- (m) the target chart DELEGATES a kind that the snapshot's chart addressed by a status identifier (get verb): the id is still compared
echo "case (m): a kind that became delegated (no get verb in the render) keeps its identifier comparison"
delegate() { # delegate DIR: the rendered KeycloakUser RestDefinition now has an observeApiRef and a create verb only
  python3 - "$1/render.yaml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("""    kind: KeycloakUser
    verbsDescription:
      - action: findby
      - action: get
        requestFieldMapping:
          - inCustomResource: status.id
""", """    kind: KeycloakUser
    observeApiRef:
      name: x
    verbsDescription:
      - action: create
""")
open(p, "w").write(s)
PY
}
mkfx "$work/fx/m1" "$OLDID1"; delegate "$work/fx/m1"; FX="$work/fx/m1"
grep -q observeApiRef "$FX/render.yaml"; check "fixture: the render now delegates KeycloakUser" $?
rc=$(run "$work/m1.out" "$work/m1.err" "${COMMON[@]}" --verify "$work/a.json" --require demo/user-a)
check "unchanged id: verify does not FAIL on identifier (got $rc)" $([ "$rc" != 1 ] && echo 0 || echo 1)
check "unchanged id: demo/user-a is OK" $(grep -q 'REQUIRED  KeycloakUser demo/user-a: OK' "$work/m1.out" && echo 0 || echo 1)
mkfx "$work/fx/m2" "$NEWID"; delegate "$work/fx/m2"; FX="$work/fx/m2"
rc=$(run "$work/m2.out" "$work/m2.err" "${COMMON[@]}" --verify "$work/a.json" --require demo/user-a)
check "NEGATIVE control, a changed id is still caught after the kind became delegated (got $rc)" $([ "$rc" = 1 ] && grep -q 'IDCHANGED KeycloakUser demo/user-a' "$work/m2.out" && echo 0 || echo 1)

echo
if [ "$fails" -eq 0 ]; then echo "test-check-version-move: all cases passed"; else echo "test-check-version-move: $fails assertion(s) failed"; exit 1; fi
