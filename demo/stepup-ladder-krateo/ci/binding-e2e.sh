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
#   8  the second-writer guard works in namespaces other than the release namespace and across namespaces, on a fresh install (the stage
#      writes snowplow's cell first): the binding, its client and flow in e2e-tenant-a reach bound with the override on the real
#      client (positive); a rival KeycloakClient that exists before the binding (in e2e-tenant-b, or in another namespace than the
#      binding's), is created or is updated after the binding was bound is named in the reason and the override is not rewritten
#      (negatives, each paired with a positive control and the real client read back; REQUIRED), and so is a NEW rival after a snowplow
#      restart. XNS_PHASE=pre|post runs the scenarios in the arm "upgraded from 0.20.1": right after the helm upgrade, with snowplow
#      not restarted, they are a KNOWN DEFECT (snowplow#1815): "E2E 8 KNOWN-FAIL (snowplow#1815): ..." is not counted; if one PASSES
#      it prints "KNOWN, passed this time" and is not counted either: whether the stale list shows is a matter of timing in a snowplow
#      below the fix, so neither result may decide the run. From snowplow 1.12.98 on every such row is REQUIRED. After one snowplow restart the rivals of before the upgrade and a new one are REQUIRED. With the controller's ClusterRoleBinding removed the check cannot run, the binding says so,
#      does NOT bind and an out-of-band wrong override stays wrong (negative, paired with the same binding re-pointing the
#      override once the ClusterRoleBinding is back)
#   3  (runs last, after a fresh accept, so the short-lived authn Secret that rehearse.sh checks next is still there) deleting the binding clears ONLY its key: the client, the flow and the other override key remain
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



# ---- section 8 scenarios, as functions so the upgrade arm can run them after the helm upgrade. RA is the assertion function for the
# cross-namespace rival assertions: res (required) on a fresh install, kres (KNOWN DEFECT snowplow#1815) after an upgrade from 0.20.1 or a
# snowplow restart.
kres() {
  # Below the fix whether the list is stale depends on timing: a pass and a failure are both reported and neither is counted. Where the fix is
  # present RA is res, and the row is required.
  if [ "$2" = 0 ]; then echo "E2E $1 KNOWN, passed this time (snowplow#1815, not counted): $3"; else echo "E2E $1 KNOWN-FAIL (snowplow#1815, not counted): $3"; fi
}
# snowplow 1.12.98 is the first version that fixes the cluster-wide lists that stay stale (snowplow#1815). The versions are compared as numbers
# (1.12.100 is above 1.12.98), never as text. SNOWPLOW_VERSION must reach this script (ci/rehearse.sh passes it): where it is missing or is not
# MAJOR.MINOR.PATCH the run FAILS and does not guess.
SNOW_FIX=1.12.98
vge() { # vge A B: success when version A is at or above B (both MAJOR.MINOR.PATCH, numbers); 2 when either is not that
  local a=${1#v} b=${2#v} i x y IFS=.
  [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$b" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 2
  local -a A B; read -ra A <<<"$a"; read -ra B <<<"$b"
  for i in 0 1 2; do x=${A[i]}; y=${B[i]}; [ "$((10#$x))" -gt "$((10#$y))" ] && return 0; [ "$((10#$x))" -lt "$((10#$y))" ] && return 1; done
  return 0
}
snow_fixed() { # success when the snowplow of this run has the fix; FAILS and exit when its version is not known
  vge "${SNOWPLOW_VERSION:-}" "$SNOW_FIX"; local rc=$?
  if [ $rc = 2 ]; then echo "E2E 8 FAIL SNOWPLOW_VERSION is missing or not MAJOR.MINOR.PATCH ('${SNOWPLOW_VERSION:-}'): the KNOWN-FAIL marking depends on it and is not guessed"; exit $((FAILS+1)); fi
  return $rc
}
# The time lines: one line each, UTC time stamped, for the two things the fix is about. XNS_ARM names the arm and the side of the restart.
XNS_ARM=${XNS_ARM:-unset}
xtime_named() { # xtime_named <rival> <what>: poll every second, at most 900 s, until the binding's reason names the rival
  local t0 n; t0=$(date +%s)
  while [ "$(elapsed "$t0")" -lt 900 ]; do
    case "$(xwhy)" in *"KeycloakClient $1 also declares"*) echo "XNS-TIME $(date -u +%H:%M:%SZ) [$XNS_ARM] snowplow ${SNOWPLOW_VERSION:-?}: $1 $2 -> named in the binding's reason after $(elapsed "$t0") s"; return 0 ;; esac
    sleep 1
  done
  echo "XNS-TIME $(date -u +%H:%M:%SZ) [$XNS_ARM] snowplow ${SNOWPLOW_VERSION:-?}: $1 $2 -> not named within 900 s"; return 1
}
xtime_unnamed() { # xtime_unnamed <rival>: the rival is gone from the API server now; poll every second, at most 900 s, until the reason does not name it
  local t0; t0=$(date +%s)
  while [ "$(elapsed "$t0")" -lt 900 ]; do
    case "$(xwhy)" in *"KeycloakClient $1 also declares"*) ;; *) echo "XNS-TIME $(date -u +%H:%M:%SZ) [$XNS_ARM] snowplow ${SNOWPLOW_VERSION:-?}: $1 gone from the API server -> no longer named after $(elapsed "$t0") s"; return 0 ;; esac
    sleep 1
  done
  echo "XNS-TIME $(date -u +%H:%M:%SZ) [$XNS_ARM] snowplow ${SNOWPLOW_VERSION:-?}: $1 gone from the API server -> still named after 900 s (not within 900 s)"; return 1
}
KT=(kubectl -n e2e-tenant-a)
KB=(kubectl -n e2e-tenant-b)
XB="keycloakclientflowbinding.$G/xns-e2e-binding"
xwhy() { "${KT[@]}" get "$XB" -o jsonpath='{.status.reason} | {.status.conditions[*].reason} | {.status.conditions[*].message}' 2>/dev/null; }
# One line of the binding's state, so that the time line of a wait can be read from the log (when it was bound, when it was named).
xdiag() { echo "    XNS-DIAG $(date -u +%H:%M:%SZ)${XNS_T0:+ T0+$(elapsed "$XNS_T0")s} $1 bound=$(xbound) ready=$(xready) why=$(xwhy | cut -c1-200)"; }
# What the binding's observe lists, read the same way (every KeycloakClient of the cluster and whether it declares an override), and what
# snowplow says about its cache; printed when a required wait gives up.
xdump() {
  echo "    XNS-DIAG dump $(date -u +%H:%M:%SZ): $1"
  "${KT[@]}" get "$XB" -o jsonpath='{.status}' 2>&1 | cut -c1-1500; echo
  kubectl get keycloakclient.$G -A -o json 2>&1 | jq -r '.items[] | "    XNS-DIAG client \(.metadata.namespace)/\(.metadata.name) clientId=\(.spec.clientId) browserOverride=\(.spec.authenticationFlowBindingOverrides.browser // "none")"' 2>&1 | head -20
  "${K[@]}" logs deploy/snowplow --tail=400 2>&1 | grep -i -E "declin|cache|kclients|restaction|stale|dirty|evict" | tail -25 | cut -c1-260
}
xwant() { # xwant <substring> [seconds]
  local t0 last=0; t0=$(date +%s)
  while [ "$(elapsed "$t0")" -lt "${2:-300}" ]; do
    case "$(xwhy)" in *"$1"*) xdiag "xwant '$1' satisfied after $(elapsed "$t0") s"; return 0 ;; esac
    [ $(( $(elapsed "$t0") - last )) -ge 60 ] && { last=$(elapsed "$t0"); xdiag "xwant '$1' $last s"; }
    sleep 10
  done
  xdiag "xwant '$1' gave up after ${2:-300} s"
  return 1
}
xbound() { "${KT[@]}" get "$XB" -o jsonpath='{.status.bound}' 2>/dev/null; }
xwaitbound() { # xwaitbound: status.bound true (Ready alone is not enough: an observe that finds no client is Ready too)
  local t0 last=-60; t0=$(date +%s)
  while [ "$(elapsed "$t0")" -lt "$WAIT_S" ]; do
    [ "$(xbound)" = true ] && [ "$(xready)" = True ] && { xdiag "xwaitbound satisfied after $(elapsed "$t0") s"; return 0; }
    [ $(( $(elapsed "$t0") - last )) -ge 60 ] && { last=$(elapsed "$t0"); xdiag "xwaitbound $last s"; }
    sleep 10
  done
  xdump "xwaitbound gave up after $WAIT_S s"
  return 1
}
STALE_RIVAL=""
xstale() { # xstale <rival>: only where the list may be stale (RA=kres), and only when the reason names exactly this rival
  [ "$RA" = kres ] || return 1
  case "$(xwhy)" in "KeycloakClient $1 also declares "*) return 0 ;; *) return 1 ;; esac
}
xgone() { # xgone <rival> [strict]: the rival was deleted: it is gone from the API server (required), and the binding is bound and Ready again
  # The second half reads snowplow's list. Where that list may be stale (RA=kres, snowplow#1815) it can name the deleted rival until snowplow
  # restarts: that, and only that (this rival, gone from the API server, still in the reason), is the known defect. Any other reason
  # fails. With "strict" nothing is tolerated (the list is fresh after a restart). xns_restart_check REQUIRES the binding to be bound
  # again before it makes its own rival.
  local rc e b
  e=$("${KT[@]}" get "keycloakclient.$G/$1" -o name 2>&1)
  case "$e" in *"(NotFound)"*) rc=0 ;; *) rc=1 ;; esac
  res 8 $rc "$1 is gone from the API server"
  xtime_unnamed "$1"; b=$?
  [ $b -eq 0 ] && { xwaitbound; b=$?; }
  if [ "${2:-}" != strict ] && [ $b -ne 0 ] && [ $rc -eq 0 ] && xstale "$1"; then
    STALE_RIVAL=$1; echo "E2E 8 KNOWN-FAIL (snowplow#1815): the binding still names $1, which is gone from the API server"; return 0
  fi
  res 8 $b "POSITIVE CONTROL: the binding is bound and Ready again once $1 is gone"
}
xready() { "${KT[@]}" get "$XB" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }

xns_setup_b() {
kubectl apply -f "$DEMO/ci/crossns-b-flow.yaml" >/dev/null
res 8 $? "applied namespace e2e-tenant-b and the flow xns-b-browser in it"
kubectl -n e2e-tenant-b wait --for=condition=Ready keycloakauthenticationflow.$G/xns-b-browser --timeout="${WAIT_S}s" >/dev/null 2>&1
res 8 $? "the flow xns-b-browser is Ready"
PROBE_CLIENT=xns-e2e-client-b probe show
BF=$(pj '.flows["xns-b-browser"] // ""')
[ -n "$BF" ]
res 8 $? "the id of flow xns-b-browser is read from Keycloak ($BF)"
sed "s|FLOW_ID_PLACEHOLDER|$BF|" "$DEMO/ci/crossns-b.yaml" | kubectl apply -f - >/dev/null
res 8 $? "applied the KeycloakClient xns-b-client, which declares authenticationFlowBindingOverrides.browser = that flow (the second writer)"
kubectl -n e2e-tenant-b wait --for=condition=Ready keycloakclient.$G/xns-b-client --timeout="${WAIT_S}s" >/dev/null 2>&1
res 8 $? "the rival KeycloakClient is Ready"
PROBE_CLIENT=xns-e2e-client-b probe show
echo "$P" | jq -e ".clientExists == true and .overrides.browser == \"$BF\"" >/dev/null
res 8 $? "CONTROL: Keycloak shows client xns-e2e-client-b with the override its own KeycloakClient wrote ($(pj '.overrides.browser // "none"'))"
kubectl -n e2e-tenant-b get keycloakclients.$G -o name | grep -q xns-b-client
res 8 $? "the rival is listed in e2e-tenant-b through the API before the binding exists: $(kubectl -n e2e-tenant-b get keycloakclients.$G -o name | tr '\n' ' ')"
sleep 10
}
xns_b_binding() {
kubectl apply -f "$DEMO/ci/crossns-b-binding.yaml" >/dev/null
res 8 $? "applied the binding xns-b-binding (asking for the built-in browser flow) AFTER the rival existed"
BB="keycloakclientflowbinding.$G/xns-b-binding"
t0=$(date +%s); BOK=1
while [ "$(elapsed "$t0")" -lt 400 ]; do
  case "$("${KB[@]}" get "$BB" -o jsonpath='{.status.reason}' 2>/dev/null)" in *"KeycloakClient xns-b-client also declares authenticationFlowBindingOverrides.browser"*) BOK=0; break ;; esac
  sleep 10
done
"$RA" 8 $BOK "NEGATIVE: the binding in e2e-tenant-b names the rival KeycloakClient ($("${KB[@]}" get "$BB" -o jsonpath='{.status.reason}' | cut -c1-200))"
[ "$("${KB[@]}" get "$BB" -o jsonpath='{.status.bound}')" = false ] && [ "$("${KB[@]}" get "$BB" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" != True ]
BU=$?
# When the rival was not named, a binding that has simply not applied yet is also unbound: that says nothing about the guard.
if [ "$BOK" != 0 ] && [ "$RA" = kres ]; then kres 8 1 "NEGATIVE: status.bound is false and the binding is not Ready (not evaluated: the rival was not named)"; else "$RA" 8 $BU "NEGATIVE: status.bound is false and the binding is not Ready"; fi
sleep 90
PROBE_CLIENT=xns-e2e-client-b probe show
echo "$P" | jq -e ".overrides.browser == \"$BF\"" >/dev/null
BW=$?
if [ "$BOK" != 0 ] && [ "$RA" = kres ]; then kres 8 1 "NEGATIVE: the binding wrote nothing (not evaluated: the rival was not named; override now $(pj '.overrides.browser // "none"'), rival wrote $BF)"; else "$RA" 8 $BW "NEGATIVE: the binding wrote nothing: the rival's override is unchanged ($(pj '.overrides.browser // "none"'))"; fi
echo "    status: $("${KB[@]}" get "$BB" -o jsonpath='{.status}' | cut -c1-500)"

}
xns_x_check() {
# A rival that already exists in ANOTHER namespace than the binding (the guard lists cluster-wide): a binding in e2e-tenant-a for
# the client xns-e2e-client-b, whose KeycloakClient xns-b-client in e2e-tenant-b declares the key.
kubectl apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClientFlowBinding
metadata:
  name: xns-x-binding
  namespace: e2e-tenant-a
  labels:
    app.kubernetes.io/part-of: stepup-xns-e2e
spec:
  configurationRef:
    name: xns-admin
    namespace: krateo-system
  realm: xns-e2e
  clientId: xns-e2e-client-b
  type: browser
  flowAlias: browser
YAML
XX="keycloakclientflowbinding.$G/xns-x-binding"
t0=$(date +%s); XOK=1
while [ "$(elapsed "$t0")" -lt 300 ]; do
  case "$("${KT[@]}" get "$XX" -o jsonpath='{.status.reason}' 2>/dev/null)" in *"KeycloakClient xns-b-client also declares authenticationFlowBindingOverrides.browser"*) XOK=0; break ;; esac
  sleep 10
done
"$RA" 8 $XOK "NEGATIVE: a binding in e2e-tenant-a names a rival KeycloakClient that already exists in ANOTHER namespace (e2e-tenant-b) ($("${KT[@]}" get "$XX" -o jsonpath='{.status.reason}' | cut -c1-200))"
"${KT[@]}" delete "$XX" --wait=true --timeout="${WAIT_S}s" >/dev/null 2>&1
res 8 $? "the binding xns-x-binding is deleted (only its key is cleared)"

}
# The rival KeycloakClients of these scenarios name a Configuration that does not exist, ON PURPOSE (so that the controller never touches
# Keycloak with them). rest-dynamic-controller does not release an object whose Configuration is missing: on delete it cannot load the
# client info and holds the finalizer and retries, so a plain delete never finishes (CannotDeleteExternalResource in the events). That is the
# controller's design, not something to wait for: the object is deleted FIRST, then the finalizers are removed (the API server
# refuses a new finalizer on an object that is being deleted; in the other order the controller can put its own back in between), and that it is gone within
# 60 s is a check of its own. XNS_T0 is the moment it was gone: the binding is measured from there (xdiag prints T0+N s).
XNS_T0=
xobj() { "${KT[@]}" get keycloakclient.$G/"$1" -o jsonpath='deletionTimestamp={.metadata.deletionTimestamp} finalizers={.metadata.finalizers} ready={.status.conditions[?(@.type=="Ready")].status} reason={.status.conditions[?(@.type=="Ready")].reason} message={.status.conditions[?(@.type=="Ready")].message}' 2>&1 | cut -c1-400; }
xdelrival() { # xdelrival NAME
  local t0 rc left; t0=$(date +%s)
  echo "    XNS-DIAG $(date -u +%H:%M:%SZ) delete $1: before: $(xobj "$1")"
  "${KT[@]}" delete keycloakclient.$G/"$1" --ignore-not-found --wait=false >/dev/null 2>&1
  "${KT[@]}" patch keycloakclient.$G "$1" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
  rc=1; for _ in $(seq 1 60); do # gone = the API server answered (exit 0) and has no such object; an error is not "gone"
    left=$("${KT[@]}" get keycloakclient.$G/"$1" -o name --ignore-not-found 2>/dev/null) && [ -z "$left" ] && { rc=0; break; }; sleep 1
  done
  [ "$rc" = 0 ]
  res 8 $? "the rival $1 is gone within 60 s once its finalizers are removed (the controller cannot release it: its Configuration is missing on purpose); took $(elapsed "$t0") s"
  XNS_T0=$(date +%s)
  echo "    XNS-DIAG $(date -u +%H:%M:%SZ) T0: $1 is gone; the cluster holds: $(kubectl get keycloakclient.$G -A -o name 2>&1 | tr '\n' ' ')"
}
xns_late_new() {
# A rival created after the binding was bound .
kubectl apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClient
metadata:
  name: xns-rival-new
  namespace: e2e-tenant-a
  labels:
    app.kubernetes.io/part-of: stepup-xns-e2e
spec:
  configurationRef:
    name: xns-no-such-configuration
    namespace: krateo-system
  realm: xns-e2e
  clientId: xns-e2e-client
  enabled: true
  protocol: openid-connect
  authenticationFlowBindingOverrides:
    browser: 00000000-0000-0000-0000-000000000000
YAML
xtime_named xns-rival-new "created"
"$RA" 8 $? "NEGATIVE: a rival KeycloakClient CREATED in e2e-tenant-a after the binding was bound is named in the binding's reason within 900 s (reason: $(xwhy | cut -c1-120))"
xdelrival xns-rival-new
xgone xns-rival-new
}
xns_late_upd() {
# A KeycloakClient that is listed WITHOUT the key and is UPDATED to declare it after the binding was bound.
if [ -n "$STALE_RIVAL" ]; then
  echo "E2E 8 KNOWN-FAIL (snowplow#1815): NEGATIVE: a listed KeycloakClient UPDATED to declare the key (not evaluated: the binding still names the deleted $STALE_RIVAL)"
  return 0
fi
kubectl apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClient
metadata:
  name: xns-rival-upd
  namespace: e2e-tenant-a
  labels:
    app.kubernetes.io/part-of: stepup-xns-e2e
spec:
  configurationRef:
    name: xns-no-such-configuration
    namespace: krateo-system
  realm: xns-e2e
  clientId: xns-e2e-client
  enabled: true
  protocol: openid-connect
YAML
sleep 200
[ "$(xbound)" = true ]
res 8 $? "POSITIVE CONTROL: with xns-rival-upd listed and declaring no key the binding stays bound"
kubectl -n e2e-tenant-a patch keycloakclient.$G xns-rival-upd --type merge -p '{"spec":{"authenticationFlowBindingOverrides":{"browser":"00000000-0000-0000-0000-000000000000"}}}' >/dev/null
xtime_named xns-rival-upd "updated to declare the key"
"$RA" 8 $? "NEGATIVE: a listed KeycloakClient UPDATED to declare the key after the binding was bound is named in the reason within 900 s (reason: $(xwhy | cut -c1-120))"
xdelrival xns-rival-upd
xgone xns-rival-upd

}
xns_restart_check() {
  XNS_ARM="${XNS_ARM%-before-restart}-after-restart"
  "${K[@]}" rollout restart deploy/snowplow >/dev/null
  "${K[@]}" rollout status deploy/snowplow --timeout=600s >/dev/null 2>&1
  res 8 $? "snowplow was restarted and is Ready again"
  sleep 60
  xwaitbound
  res 8 $? "after the restart, before a new rival exists, the binding is bound and Ready: no deleted rival is named (reason: $(xwhy | cut -c1-120))"
  kubectl apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClient
metadata:
  name: xns-rival-restart
  namespace: e2e-tenant-a
  labels:
    app.kubernetes.io/part-of: stepup-xns-e2e
spec:
  configurationRef:
    name: xns-no-such-configuration
    namespace: krateo-system
  realm: xns-e2e
  clientId: xns-e2e-client
  enabled: true
  protocol: openid-connect
  authenticationFlowBindingOverrides:
    browser: 00000000-0000-0000-0000-000000000000
YAML
  xtime_named xns-rival-restart "created after the restart"
  "$RA" 8 $? "NEGATIVE: after a snowplow restart a NEW rival KeycloakClient in e2e-tenant-a is named in the binding's reason within 900 s (reason: $(xwhy | cut -c1-120))"
  xdelrival xns-rival-restart
  xgone xns-rival-restart strict
}
xns_after_restart_recheck() {
  local t0 R
  t0=$(date +%s); R=1
  while [ "$(elapsed "$t0")" -lt 420 ]; do
    case "$("${KB[@]}" get "$BB" -o jsonpath='{.status.reason}' 2>/dev/null)" in *"KeycloakClient xns-b-client also declares authenticationFlowBindingOverrides.browser"*) R=0; break ;; esac
    sleep 10
  done
  res 8 $R "after the restart the rival-first binding in e2e-tenant-b (rival created before the upgrade) names the rival ($("${KB[@]}" get "$BB" -o jsonpath='{.status.reason}' | cut -c1-160))"
  RA=res
  xns_x_check
}
# XNS_PHASE=pre|post: the upgrade arm (kog local upgraded from 0.20.1). pre runs on the OLD chart, post after the helm upgrade with
# snowplow NOT restarted; only these run, then the script exits.
xns_phase_pre() {
  export PROBE_REALM=xns-e2e PROBE_CLIENT=xns-e2e-client
  kubectl apply -f "$DEMO/ci/crossns.yaml" >/dev/null
  res 8 $? "pre-upgrade: applied the binding, its client, flow and realm in e2e-tenant-a"
  xwaitbound
  res 8 $? "pre-upgrade: the binding in e2e-tenant-a is bound and Ready on the old chart"
  RA=res; xns_setup_b
  echo "    pre-upgrade: letting the old chart's stage reconcile (about 2 polls)"
  sleep 420
  echo "    pre-upgrade binding status: $("${KT[@]}" get "$XB" -o jsonpath='{.status}' | cut -c1-300)"
}
xns_phase_post() {
  XNS_ARM=upgrade-before-restart
  export PROBE_REALM=xns-e2e PROBE_CLIENT=xns-e2e-client
  PROBE_CLIENT=xns-e2e-client-b probe show
  BF=$(pj '.flows["xns-b-browser"] // ""')
  xwaitbound
  res 8 $? "post-upgrade: the binding in e2e-tenant-a is bound and Ready (snowplow not restarted)"
  # snowplow#1815 (a stale cluster-wide KeycloakClient list cell) only arises when the chart before the upgrade wrote that cell with 0.20.1's
  # ITERATOR stage. A cluster that already ran 0.20.2 or later had the plain cluster-scope stage write it first, so the cell is fresh and the
  # rival is detected without a snowplow restart: for those starting versions the assertions are REQUIRED. Derived from the starting chart
  # version (XNS_FROM_VERSION), never from the arm's name; an unknown version keeps the conservative KNOWN-FAIL marking.
  # From snowplow 1.12.98 on the list is not stale whatever the starting chart: every row is REQUIRED, without a restart.
  if snow_fixed; then
    echo "    snowplow $SNOWPLOW_VERSION is at or above $SNOW_FIX (snowplow#1815 fixed): the cross-namespace rival assertions are REQUIRED, no KNOWN-FAIL marking"
    RA=res
  elif [ -n "${XNS_FROM_VERSION:-}" ] && [ "$(printf '%s\n0.20.2\n' "${XNS_FROM_VERSION#v}" | sort -V | head -1)" = 0.20.2 ]; then
    echo "    starting chart $XNS_FROM_VERSION >= 0.20.2: the cross-namespace rival assertions are REQUIRED (no snowplow#1815 stale cell)"
    RA=res
  else
    RA=kres
  fi
  xns_b_binding
  xns_x_check
  xns_late_new
  xns_late_upd
  echo "== $(now) 8-restart in the upgrade arm: after one snowplow restart the rivals created BEFORE the upgrade and a new one are named (REQUIRED)"
  RA=res
  xns_restart_check
  # The "listed client UPDATED to declare the key" scenario is skipped while a stale rival is still named (xns_late_upd). After the restart the list
  # is fresh, so it runs once more, REQUIRED (RA=res), and only when it was skipped.
  if [ -n "$STALE_RIVAL" ]; then
    STALE_RIVAL=""; ra_saved=$RA; RA=res
    xns_late_upd
    RA=$ra_saved
  fi
  xns_after_restart_recheck
}
if [ -n "${XNS_PHASE:-}" ]; then xns_phase_$XNS_PHASE; exit "$FAILS"; fi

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

echo "== $(now) 8: the second-writer guard in namespaces other than the release namespace"
CRBJSON="$OUT/xns-clusterrolebinding.json"
CRB=$(kubectl get clusterrolebinding -o json | jq -r '[.items[] | select(.metadata.name | endswith("-clientflowbinding-list-clients")) | .metadata.name] | first // ""')
[ -n "$CRB" ] && kubectl get clusterrolebinding "$CRB" -o json > "$CRBJSON"
res 8 $? "fixture: the chart's ClusterRoleBinding for the flow-binding controller exists (${CRB:-none})"
echo "    subjects: $(jq -c '.subjects' "$CRBJSON" 2>/dev/null)"
jq -e '.subjects | length == 1 and .[0].kind == "User"' "$CRBJSON" >/dev/null 2>&1
res 8 $? "it binds ONE subject, a User (not the shared group)"
restore_crb() { [ -n "$CRB" ] && ! kubectl get clusterrolebinding "$CRB" >/dev/null 2>&1 && jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' "$CRBJSON" | kubectl create -f - >/dev/null; }
trap 'restore_crb; kubectl delete namespace e2e-tenant-a e2e-tenant-b --ignore-not-found --wait=false >/dev/null 2>&1;
      "${K[@]}" delete job,configmap -l app.kubernetes.io/part-of=stepup-binding-e2e --ignore-not-found >/dev/null 2>&1;
      "${K[@]}" delete configmap stepup-binding-probe --ignore-not-found >/dev/null 2>&1;
      "${K[@]}" delete "$B" -l app.kubernetes.io/part-of=stepup-binding-e2e --ignore-not-found --wait=false >/dev/null 2>&1' EXIT
export PROBE_REALM=xns-e2e PROBE_CLIENT=xns-e2e-client
kubectl apply -f "$DEMO/ci/crossns.yaml" >/dev/null
res 8 $? "applied the binding, its client, flow and realm in namespace e2e-tenant-a (the release namespace is krateo-system)"
T0=$(date +%s)
xwaitbound
res 8 $? "POSITIVE: the binding in e2e-tenant-a is Ready with status.bound true $(elapsed "$T0") s after the apply"
echo "    binding status: $("${KT[@]}" get "$XB" -o jsonpath='{.status}')"
probe show
XF=$(pj '.flows["xns-e2e-browser"] // ""')
echo "$P" | jq -e '(.overrides.browser // "") != "" and .overrides.browser == .flows["xns-e2e-browser"]' >/dev/null
res 8 $? "POSITIVE: the real Keycloak client xns-e2e-client carries the browser override equal to the id of flow xns-e2e-browser ($(pj '.overrides.browser // "none"'))"

echo "== $(now) 8b: a rival KeycloakClient in the binding's own non-release namespace (e2e-tenant-b), fresh install (the stage writes snowplow's cell first)"
XNS_ARM=fresh-before-restart
snow_fixed; : # fails the run when SNOWPLOW_VERSION is not known
RA=res
xns_setup_b
xns_b_binding
xns_x_check
xns_late_new
xns_late_upd
echo "== $(now) 8-restart: after a snowplow restart (a new rival is still named)"
RA=res
xns_restart_check

echo "== $(now) 8c: the controller cannot list KeycloakClients: fail closed, visibly"
kubectl delete clusterrolebinding "$CRB" >/dev/null
res 8 $? "the ClusterRoleBinding $CRB is deleted: the controller's identity may no longer list keycloakclients"
xwant "cannot check for a second writer: listing KeycloakClients (cluster-wide) failed"
res 8 $? "NEGATIVE: the binding says it cannot check for a second writer ($(xwhy | cut -c1-300))"
case "$(xwhy)" in *"not applied yet"*) false ;; *) true ;; esac
res 8 $? "the misleading 'not applied yet' reason is not shown"
[ "$(xbound)" = false ] && [ "$(xready)" != True ]
res 8 $? "NEGATIVE: status.bound is false and the binding is not Ready (Ready=$(xready))"
probe set-override browser browser
echo "$P" | jq -e '.overrides.browser == .flows["browser"] and .overrides.browser != .flows["xns-e2e-browser"]' >/dev/null
res 8 $? "fixture (set after the check failed closed, so the controller cannot have repaired it first): the client's browser override is out of band the built-in flow, not xns-e2e-browser ($(pj '.overrides.browser'))"
sleep 90
probe show
echo "$P" | jq -e '.overrides.browser == .flows["browser"] and .overrides.browser != .flows["xns-e2e-browser"]' >/dev/null
res 8 $? "NEGATIVE: 90 s later the binding still wrote nothing: the override is still the wrong flow ($(pj '.overrides.browser'))"
restore_crb
res 8 $? "POSITIVE CONTROL: the ClusterRoleBinding is back"
T0=$(date +%s)
xwaitbound
res 8 $? "POSITIVE CONTROL: the binding is bound and Ready again $(elapsed "$T0") s after the grant came back"
probe show
echo "$P" | jq -e ".overrides.browser == \"$XF\"" >/dev/null
res 8 $? "POSITIVE CONTROL: and it re-pointed the client's override to xns-e2e-browser, so the earlier 'wrote nothing' was the missing grant"

echo "== $(now) 8d: deleting does not depend on the list"
kubectl delete clusterrolebinding "$CRB" >/dev/null
res 8 $? "the ClusterRoleBinding is removed again"
{ "${KB[@]}" delete "$BB" --wait=true --timeout="${WAIT_S}s" \
  && "${KB[@]}" delete keycloakclient.$G/xns-b-client keycloakauthenticationflow.$G/xns-b-browser --wait=true --timeout="${WAIT_S}s" \
  && "${KT[@]}" delete "$XB" --wait=true --timeout="${WAIT_S}s" \
  && "${KT[@]}" delete keycloakclient.$G/xns-e2e-client keycloakauthenticationflow.$G/xns-e2e-browser --wait=true --timeout="${WAIT_S}s" \
  && "${KT[@]}" delete keycloakrealm.$G/xns-e2e --wait=true --timeout="${WAIT_S}s" \
  && kubectl delete -f "$DEMO/ci/crossns.yaml" -f "$DEMO/ci/crossns-b-flow.yaml" --ignore-not-found --wait=true --timeout=300s; } >/dev/null 2>&1
res 8 $? "both namespaces' bindings, clients, flows, the realm and the namespaces delete (in order) with the list forbidden (the delete clears only its key)"
restore_crb
res 8 $? "the ClusterRoleBinding is restored for the rest of the run"
unset PROBE_REALM PROBE_CLIENT

echo "== $(now) 3-pre: refresh the authn step-up Secret (it is short-lived, and ci/rehearse.sh checks it exists right before cleanup)"
( cd "$DEMO" && ./run.sh accept ) > "$OUT/accept-before-delete.log" 2>&1
res 3 $? "run.sh accept passes again before the binding is deleted ($(grep -c '^CHECK .* PASS' "$OUT/accept-before-delete.log") checks PASS)"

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

echo "E2E SUMMARY FAILS=$FAILS"
exit "$FAILS"
