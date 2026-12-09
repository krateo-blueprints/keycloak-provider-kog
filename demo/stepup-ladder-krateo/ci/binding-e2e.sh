#!/usr/bin/env bash
# shellcheck disable=SC2319  # `[ ... ]` followed by `res N $?` reports that test on purpose
# CI end-to-end of KeycloakClientFlowBinding on the demo's live stack (run by ci/rehearse.sh after the demo is applied
# and accepted). Reads Keycloak through ci/binding-probe.py (a Job that mounts the admin token; nothing here reads a
# Secret value) and changes the CRs with kubectl.
#
#   KUBECONFIG=... KEYCLOAK_URL=... KC_INTERNAL_URL=... ./ci/binding-e2e.sh
#
# Env: KC_INTERNAL_URL (required, where pods reach Keycloak), KEYCLOAK_URL (for run.sh accept), WAIT_S (seconds that
# every wait may take, default 600), OUT (artifact dir, default ./out).
# Prints one line per check, "E2E <n> PASS|FAIL <text>", and exits with the number of failures:
#   1  a binding declared by alias makes the client use the flow (read back from Keycloak)
#   4  a KeycloakClient spec edit does not clear the override
#   5  a binding to a missing flow alias or clientId is not Ready, says why, and no controller restarts
#   6  a KeycloakClient declaring the same override key is a second writer: the binding is not Ready and names it,
#      the override does not flap, and removing the key makes the binding Ready
#   2  an override that points at another flow (what a recreated flow's new id looks like to the binding) is re-pointed
#      with no manual step; and a flow lost from Keycloak and recreated by its CR is re-bound, and the ladder still works
#   7  ordering: the binding applied before its realm, client and flow exist reaches Ready with the override written and no
#      krateo.io/external-create-pending annotation
#   3  deleting the binding clears ONLY its key: the client, the flow and the other override key remain
set -uo pipefail
DEMO=$(cd "$(dirname "$0")/.." && pwd)
NS=krateo-system
G=keycloak.ogen.krateo.io
WAIT_S="${WAIT_S:-600}"
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
: "${KC_INTERNAL_URL:?KC_INTERNAL_URL}"
K=(kubectl -n "$NS")
B="keycloakclientflowbinding.$G"
FAILS=0
res() { # res <n> <ok 0|1> <text>
  if [ "$2" = 0 ]; then echo "E2E $1 PASS $3"; else echo "E2E $1 FAIL $3"; FAILS=$((FAILS+1)); fi
}
now() { date -u +%H:%M:%SZ; }

"${K[@]}" create configmap stepup-binding-probe --from-file=binding-probe.py="$DEMO/ci/binding-probe.py" \
  --dry-run=client -o yaml | "${K[@]}" apply -f - >/dev/null || { echo "cannot create the probe ConfigMap"; exit 1; }
trap '"${K[@]}" delete job,configmap -l app.kubernetes.io/part-of=stepup-binding-e2e --ignore-not-found >/dev/null 2>&1;
      "${K[@]}" delete configmap stepup-binding-probe --ignore-not-found >/dev/null 2>&1;
      "${K[@]}" delete "$B" -l app.kubernetes.io/part-of=stepup-binding-e2e --ignore-not-found --wait=false >/dev/null 2>&1' EXIT

P=""
probe() { # probe <args...>: runs the probe Job, sets P to its PROBE line (JSON), echoes the other lines
  "${K[@]}" delete job stepup-binding-probe --ignore-not-found --wait=true >/dev/null
  awk -v args="$*" '/^ +- PROBE_ARGS_PLACEHOLDER$/ { n = split(args, a, " "); for (i = 1; i <= n; i++) print "            - " a[i]; next } { print }' \
      "$DEMO/ci/binding-probe-job.yaml" | sed -e "s|KC_URL_PLACEHOLDER|$KC_INTERNAL_URL|" -e "s|REALM_PLACEHOLDER|${PROBE_REALM:-krateo}|" -e "s|CLIENT_PLACEHOLDER|${PROBE_CLIENT:-stepup-test}|" | "${K[@]}" apply -f - >/dev/null || return 1
  "${K[@]}" wait --for=condition=complete job/stepup-binding-probe --timeout=180s >/dev/null 2>&1
  local rc=$?
  local logs; logs=$("${K[@]}" logs job/stepup-binding-probe 2>&1)
  echo "$logs" | grep -v '^PROBE ' | sed 's/^/    probe: /'
  P=$(echo "$logs" | grep '^PROBE ' | tail -1 | sed 's/^PROBE //')
  [ "$rc" = 0 ] && [ -n "$P" ] || { echo "    probe failed: $logs" | head -20; return 1; }
}
pj() { echo "$P" | jq -r "$@"; }
# until_probe <jq-expression>: re-probes every 15 s until the expression is true on the probe JSON, up to WAIT_S.
until_probe() {
  local t0 t bad=0; t0=$(date +%s)
  while :; do
    if probe show; then bad=0; echo "$P" | jq -e "$1" >/dev/null 2>&1 && return 0; else bad=$((bad+1)); fi
    [ "$bad" -ge 3 ] && { echo "    the probe itself failed 3 times in a row"; return 2; }
    t=$(( $(date +%s) - t0 ))
    [ "$t" -ge "$WAIT_S" ] && return 1
    sleep 15
  done
}
elapsed() { echo $(( $(date +%s) - $1 )); }
why() { # why <name>: everything a user sees about why the binding is not Ready (status.reason + the Ready condition)
  "${K[@]}" get "$B/$1" -o jsonpath='{.status.reason} | {.status.conditions[*].reason} | {.status.conditions[*].message}' 2>/dev/null
}
want_reason() { # want_reason <name> <substring>
  local t0; t0=$(date +%s)
  while [ "$(elapsed "$t0")" -lt 300 ]; do
    case "$(why "$1")" in *"$2"*) return 0 ;; esac
    sleep 10
  done
  return 1
}

# ordering_outcome <n> <seconds-to-wait>: the ordering binding is Ready, has no create-pending annotation, and Keycloak shows
# the override on the ordering client equal to the id of the ordering flow.
ordering_outcome() {
  local OB="$B/ordering-e2e-binding" t0 rc pending oid
  t0=$(date +%s)
  "${K[@]}" wait --for=condition=Ready "$OB" --timeout="${2}s" >/dev/null 2>&1
  rc=$?
  res "$1" "$rc" "the binding is Ready $(elapsed "$t0") s after the wait began, within $2 s"
  pending=$("${K[@]}" get "$OB" -o jsonpath='{.metadata.annotations.krateo\.io/external-create-pending}')
  [ -z "$pending" ]
  res "$1" $? "no krateo.io/external-create-pending annotation on the binding (${pending:-none})"
  PROBE_REALM=ordering-e2e PROBE_CLIENT=ordering-e2e-client probe show
  echo "$P" | jq -e '(.overrides.browser // "") != "" and .overrides.browser == .flows["ordering-e2e-browser"]' >/dev/null
  rc=$?; oid=$(pj '.overrides.browser // "none"')
  res "$1" "$rc" "Keycloak reports the ordering client's browser override equal to the id of flow ordering-e2e-browser ($oid)"
  echo "    binding status: $("${K[@]}" get "$OB" -o jsonpath="{.status}")"
}

if [ "${E2E_ONLY:-}" = ordering ]; then ordering_outcome "${E2E_N:-8}" "$WAIT_S"; echo "E2E SUMMARY FAILS=$FAILS"; exit "$FAILS"; fi

echo "== $(now) 1: a binding declared by alias makes the client use the flow"
"${K[@]}" wait --for=condition=Ready "$B/stepup-test-browser" --timeout="${WAIT_S}s" >/dev/null 2>&1
probe show
echo "    client override browser -> $(pj '.overrides.browser // "(none)"'), flow stepup-browser has id $(pj '.flows["stepup-browser"]')"
echo "    status of the binding: $("${K[@]}" get "$B/stepup-test-browser" -o jsonpath="{.status}")"
echo "$P" | jq -e '(.overrides.browser // "") != "" and .overrides.browser == .flows["stepup-browser"]' >/dev/null
res 1 $? "Keycloak reports the client's browser override equal to the id of flow stepup-browser"
FLOW0=$(pj '.flows["stepup-browser"]')
[ "$("${K[@]}" get "$B/stepup-test-browser" -o jsonpath='{.status.flowId}')" = "$FLOW0" ]
res 1 $? "status.flowId of the binding is that id too"

echo "== $(now) 4: a KeycloakClient spec edit does not clear the override"
D="binding-e2e-$(date +%s)"
"${K[@]}" patch "keycloakclient.$G" stepup-test --type merge -p "{\"spec\":{\"description\":\"$D\"}}" >/dev/null
T0=$(date +%s)
until_probe ".description == \"$D\""
res 4 $? "the client edit (description=$D) reached Keycloak after $(elapsed "$T0") s"
echo "    after the edit: overrides=$(pj '.overrides') description=$(pj '.description')"
echo "$P" | jq -e ".overrides.browser == \"$FLOW0\"" >/dev/null
res 4 $? "the browser override is still the flow after the KeycloakClient update"

echo "== $(now) 5: a binding to a missing flow alias or clientId is not Ready, says why, and nothing crash-loops"
restarts() { "${K[@]}" get pods -o json | jq '[.items[] | select(.metadata.name | test("clientflowbinding")) | .status.containerStatuses[]?.restartCount] | add // 0'; }
npods() { "${K[@]}" get pods -o json | jq '[.items[] | select(.metadata.name | test("clientflowbinding")) | select(.status.phase == "Running")] | length'; }
R0=$(restarts); N0=$(npods)
"${K[@]}" apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClientFlowBinding
metadata:
  name: e2e-bad-alias
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: stepup-binding-e2e
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: krateo
  clientId: stepup-test
  type: browser
  flowAlias: no-such-flow
---
apiVersion: $G/v1
kind: KeycloakClientFlowBinding
metadata:
  name: e2e-bad-client
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: stepup-binding-e2e
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: krateo
  clientId: no-such-client
  type: direct_grant
  flowAlias: stepup-browser
YAML
for c in "e2e-bad-alias|no-such-flow" "e2e-bad-client|no-such-client"; do
  n=${c%%|*}; w=${c##*|}
  want_reason "$n" "$w"
  res 5 $? "$n: the not-Ready condition names the missing object ($(why "$n"))"
  rdy=$("${K[@]}" get "$B/$n" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
  echo "    $n Ready condition: $("${K[@]}" get "$B/$n" -o jsonpath='{.status.conditions[?(@.type=="Ready")]}')"
  [ "$rdy" != True ]
  res 5 $? "$n is not Ready (Ready=${rdy:-absent})"
done
sleep 60
R1=$(restarts); N1=$(npods)
[ "$N0" -ge 1 ] && [ "$R1" = "$R0" ] && [ "$N1" = "$N0" ]
res 5 $? "the KeycloakClientFlowBinding controller did not restart ($N0 running pod(s), restarts $R0 -> $R1)"
probe show
echo "$P" | jq -e ".overrides.browser == \"$FLOW0\" and (.overrides | has(\"direct_grant\") | not)" >/dev/null
res 5 $? "the bad bindings wrote nothing: browser still the flow, no direct_grant key"
"${K[@]}" delete "$B" e2e-bad-alias e2e-bad-client --wait=true --timeout="${WAIT_S}s" >/dev/null 2>&1
res 5 $? "both bad bindings delete cleanly (finalizer released with nothing to clear)"

echo "== $(now) 6: a KeycloakClient that declares the same override key is a second writer: detected, not fought over"
"${K[@]}" patch "keycloakclient.$G" stepup-test --type merge \
  -p "{\"spec\":{\"authenticationFlowBindingOverrides\":{\"browser\":\"$FLOW0\"}}}" >/dev/null
res 6 $? "the KeycloakClient now declares authenticationFlowBindingOverrides.browser (the same flow id)"
want_reason stepup-test-browser "also declares authenticationFlowBindingOverrides.browser"
res 6 $? "the binding's reason names the conflicting KeycloakClient ($(why stepup-test-browser | cut -c1-260))"
rdy=$("${K[@]}" get "$B/stepup-test-browser" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
[ "$rdy" != True ]
res 6 $? "the binding is not Ready while both declare the key (Ready=${rdy:-absent})"
STABLE=0
for n in 1 2 3; do
  probe show
  echo "    read $n at $(now): browser override $(pj '.overrides.browser // "(none)"')"
  [ "$(pj '.overrides.browser // ""')" = "$FLOW0" ] || STABLE=1
  [ "$n" = 3 ] || sleep 100
done
res 6 "$STABLE" "Keycloak's override did not move over three reads about 100 s apart (no flapping)"
"${K[@]}" patch "keycloakclient.$G" stepup-test --type merge -p '{"spec":{"authenticationFlowBindingOverrides":null}}' >/dev/null
res 6 $? "the key is removed from the KeycloakClient"
"${K[@]}" wait --for=condition=Ready "$B/stepup-test-browser" --timeout="${WAIT_S}s" >/dev/null 2>&1
res 6 $? "the binding becomes Ready again"
probe show
echo "$P" | jq -e ".overrides.browser == \"$FLOW0\"" >/dev/null
res 6 $? "and the override is still the flow"

echo "== $(now) 2a: an override that points at another flow is re-pointed with no manual step"
probe set-override browser browser
echo "$P" | jq -e '.overrides.browser == .flows["browser"] and .overrides.browser != .flows["stepup-browser"]' >/dev/null
res 2 $? "fault injection: the client's browser override now points at the built-in browser flow ($(pj '.overrides.browser'))"
T0=$(date +%s)
until_probe ".overrides.browser == \"$FLOW0\""
RC=$?; SECS=$(elapsed "$T0")
res 2 "$RC" "the browser override is the flow stepup-browser again ($FLOW0), $SECS s after it was changed out of band, within WAIT_S=$WAIT_S"

echo "== $(now) 2b: the flow is lost from Keycloak and recreated by its CR; the binding follows"
probe lose-flow stepup-browser
res 2 $? "fault injection: the flow (and the client's override on it) removed from Keycloak out of band"
T0=$(date +%s)
until_probe "(.overrides.browser // \"\") != \"\" and .overrides.browser == .flows[\"stepup-browser\"]"
RC=$?; NEWID=$(pj '.overrides.browser // "(none)"'); SECS=$(elapsed "$T0")
res 2 "$RC" "the client's browser override is the recreated flow's id ($NEWID; the flow was $FLOW0), $SECS s after the flow was lost, within WAIT_S=$WAIT_S"
echo "    the recreated flow has $( [ "$NEWID" = "$FLOW0" ] && echo "the same id as before" || echo "a NEW id" )"
echo "    binding status: $("${K[@]}" get "$B/stepup-test-browser" -o jsonpath="{.status}")"
echo "    waiting for the ladder CRs to settle after the recreate"
for t in keycloakauthenticationflow keycloakauthenticationexecution keycloakclient keycloakclientflowbinding; do
  "${K[@]}" wait --for=condition=Ready "$t.$G" -l app.kubernetes.io/part-of=stepup-ladder-krateo --timeout="${WAIT_S}s" >/dev/null 2>&1
  res 2 $? "$t Ready after the recreate"
done
( cd "$DEMO" && ./run.sh accept ) > "$OUT/accept-after-recreate.log" 2>&1
res 2 $? "run.sh accept passes on the recreated flow ($(grep -c '^CHECK .* PASS' "$OUT/accept-after-recreate.log") checks PASS)"

echo "== $(now) 3: deleting the binding clears ONLY its key"
probe show
FLOW1=$(pj '.flows["stepup-browser"]')
probe set-override direct_grant direct+grant
DG=$(pj '.overrides.direct_grant // ""')
[ -n "$DG" ]
res 3 $? "fixture: the client also holds a direct_grant override ($DG), set out of band"
"${K[@]}" delete "$B" stepup-test-browser --wait=true --timeout="${WAIT_S}s" >/dev/null 2>&1
res 3 $? "the binding object deletes (finalizer released after Keycloak confirms the key is gone)"
probe show
echo "    after the delete: overrides=$(pj '.overrides') clientExists=$(pj '.clientExists')"
echo "$P" | jq -e '(.overrides | has("browser") | not)' >/dev/null
res 3 $? "the browser override key is cleared"
echo "$P" | jq -e ".overrides.direct_grant == \"$DG\"" >/dev/null
res 3 $? "the other override key (direct_grant) is untouched"
echo "$P" | jq -e ".clientExists == true and .flows[\"stepup-browser\"] == \"$FLOW1\"" >/dev/null
res 3 $? "the client still exists, and flow stepup-browser still exists with the same id"

echo "== $(now) 7: ordering. The binding is applied BEFORE its realm, client and flow exist (one chart install does this)"
"${K[@]}" apply -f "$DEMO/ci/ordering-binding.yaml" >/dev/null && "${K[@]}" apply -f "$DEMO/ci/ordering-rest.yaml" >/dev/null
res 7 $? "applied the binding first, then the realm, the client and the flow (a realm that Keycloak does not have yet at the binding's first reconcile)"
sleep 3
echo "    binding right after the apply: $(why ordering-e2e-binding)"
ordering_outcome 7 "$WAIT_S"
"${K[@]}" delete "$B/ordering-e2e-binding" "keycloakclient.$G/ordering-e2e-client" "keycloakauthenticationflow.$G/ordering-e2e-browser" "keycloakrealm.$G/ordering-e2e" \
  --wait=true --timeout="${WAIT_S}s" >/dev/null 2>&1
res 7 $? "the ordering objects delete cleanly (binding, client, flow, realm)"
"${K[@]}" delete -f "$DEMO/ci/ordering-binding.yaml" -f "$DEMO/ci/ordering-rest.yaml" --ignore-not-found >/dev/null 2>&1

echo "E2E SUMMARY FAILS=$FAILS"
exit "$FAILS"
