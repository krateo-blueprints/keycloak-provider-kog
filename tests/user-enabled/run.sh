#!/usr/bin/env bash
# CI proof that KeycloakUser.enabled is create-only (krateo-blueprints/keycloak-provider-kog#111) on a throwaway kind
# cluster with a real Keycloak:
#
#   MODE=fresh   OASGEN_VERSION=1.15.0 tests/user-enabled/run.sh   # the chart from this checkout, installed fresh
#   MODE=upgrade OASGEN_VERSION=1.15.0 tests/user-enabled/run.sh   # published 0.17.2, then upgraded to this checkout
#
# Acceptance, each a PASS/FAIL line:
#   - a KeycloakUser created with enabled:true is enabled in Keycloak; one created with enabled:false is disabled;
#   - disabling the user out of band, as identity-lifecycle does through the admin API, STAYS disabled across two
#     controller poll intervals (the interval is read from the controller's start-up log line and printed);
#   - a profile field (firstName) changed out of band is still reverted, twice, which both proves the controller polled
#     twice after the disable (a positive control for the drift loop) and that other fields keep reconciling;
#   - requiredActions is create-only too: [UPDATE_PASSWORD] cleared out of band stays [] for 2.5 polls with no update call in
#     the controller log, and a firstName drift IS repaired by an update the same probe sees (the control);
#   - editing spec.enabled on the CR after create changes nothing in Keycloak while another field edit is applied;
#   - upgrade mode: on published 0.17.2 the same out-of-band disable IS reverted (the control that this test detects
#     the conflict), the upgrade to this checkout (no --reuse-values) keeps the user, its id and its state, and the new
#     semantics then apply.
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside
# the cluster; nothing here prints or stores one. Exit status: number of FAIL lines.
set -uo pipefail
MODE=${MODE:?MODE=fresh|upgrade}
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
PUBLISHED=${PUBLISHED_KOG_VERSION:-0.17.2}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-user-enabled
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
KC_PUBLIC_URL=https://keycloak.example.com
KC_URL=http://keycloak-service.keycloak-system.svc.cluster.local:8080
LOCAL=http://127.0.0.1:18080
NS=krateo-system
REALM=master
PF_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KU -o yaml > "$OUT/crs.yaml" 2>&1
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-user-controller$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  echo "kind clusters now: [$(kind get clusters 2>&1 | tr '\n' ' ')]"
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

# ---- Keycloak admin API, from the runner through a port-forward. The token is minted per call from the
# ---- blueprint's bootstrap service account (60 s lifespan); it is never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
api() { # api METHOD PATH [curl args]
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"
}
kc_user() { api GET "/users?username=$1&exact=true" | jq -c '.[0]'; }              # kc_user NAME -> representation
kc_field() { kc_user "$1" | jq -r ".$2"; }                                          # kc_field NAME FIELD
kc_set() { # kc_set NAME JQ-FILTER: read-modify-write through the admin API, as identity-lifecycle does
  local id body; id=$(kc_field "$1" id)
  body=$(api GET "/users/$id" | jq -c "$2")
  api PUT "/users/$id" -d "$body" -o /dev/null -w '%{http_code}'
}
KU=keycloakuser.keycloak.ogen.krateo.io
cr_patch() { # cr_patch NAME JSON: a rejected or lost patch is a FAIL with the apiserver's own message, never silent
  local out; out=$(kc -n $NS patch $KU "$1" --type merge -p "$2" 2>&1) || { fail "patch of $1 $2 was rejected: $out"; return 1; }
  echo "patched $1 $2 -> $out (generation $(kc -n $NS get $KU "$1" -o jsonpath='{.metadata.generation}'), firstName '$(kc -n $NS get $KU "$1" -o jsonpath='{.spec.firstName}')')"
}
ready() { [ "$(kc -n $NS get keycloakuser.keycloak.ogen.krateo.io "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
until_val() { # until_val TRIES NAME FIELD WANT: poll the admin API every 10 s
  local t=$1 n=$2 f=$3 w=$4 v
  for _ in $(seq 1 "$t"); do v=$(kc_field "$n" "$f"); [ "$v" = "$w" ] && return 0; sleep 10; done
  return 1
}

step "kind cluster ($MODE, oasgen $OASGENV)"
echo "start $(now) load: $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "pull charts"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/oasgen-provider-crds $OASGENV; pull $P/oasgen-provider $OASGENV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
if [ -n "${KC_BLUEPRINT_REF:-}" ]; then # the keycloak and keycloak-operator charts from a git ref of the blueprint repo instead of the published $KCCHARTV
  git clone -q --depth 1 --branch "$KC_BLUEPRINT_REF" https://github.com/krateo-blueprints/krateo-keycloak-blueprint $WK/blueprint \
    && sed -i "s/^version: CHART_VERSION/version: $KCCHARTV/" $WK/blueprint/helm/*/Chart.yaml \
    && hm package $WK/blueprint/helm/keycloak-operator $WK/blueprint/helm/keycloak --version $KCCHARTV --destination . > $WK/bp.log 2>&1 || { fail "blueprint chart $KC_BLUEPRINT_REF"; cat $WK/bp.log; exit 1; }
  echo "blueprint charts from git ref $KC_BLUEPRINT_REF $(git -C $WK/blueprint rev-parse HEAD)" | tee -a $OUT/versions.txt
fi
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
# The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
hm package $WK/kog-src -d $WK/pull > /dev/null && ls $WK/pull/keycloak-config-kog-0.0.0-ci.tgz > /dev/null && echo "keycloak-config-kog 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
[ "$MODE" = upgrade ] && pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $PUBLISHED
# Only the user RestDefinition is needed; every other kind is switched off, from the keys of the chart being installed.
only_user() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k != 'user'))"; }

step "namespaces, ESO, Postgres, Keycloak $KCCHARTV"
kc create ns $NS >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-2.15.0.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets 2.15.0" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f - >/dev/null <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: keycloak-postgres
spec:
  selector:
    matchLabels:
      app: keycloak-postgres
  template:
    metadata:
      labels:
        app: keycloak-postgres
    spec:
      containers:
        - name: postgres
          image: postgres:17-alpine
          env:
            - name: POSTGRES_USER
              value: keycloak
            - name: POSTGRES_DB
              value: keycloak
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: keycloak-db
                  key: password
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata
          ports:
            - containerPort: 5432
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql/data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: keycloak-postgres
spec:
  selector:
    app: keycloak-postgres
  ports:
    - port: 5432
YAML
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 ${KC_VERSION:+--set keycloakImage=quay.io/keycloak/keycloak:$KC_VERSION} ${KC_OPERATOR_VERSION:+--set image.tag=$KC_OPERATOR_VERSION} > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; kc -n keycloak-system describe pod -l app.kubernetes.io/name=keycloak-operator | tail -30; kc -n keycloak-system logs deploy/keycloak-operator --tail=80; kc -n keycloak-system logs deploy/keycloak-operator --previous --tail=80; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db ${KC_IMAGE:+--set keycloak.image=$KC_IMAGE} > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt
KCWANT=${KC_IMAGE:-${KC_VERSION:+quay.io/keycloak/keycloak:$KC_VERSION}}; KCDIG=${KCWANT#*@}; [ "$KCDIG" = "$KCWANT" ] && KCDIG=none; KCWANT=${KCWANT%%@*}
if [ -n "$KCWANT" ]; then kc -n keycloak-system get pods -o json | jq -e --arg v "$KCWANT" --arg d "$KCDIG" '[.items[].status.containerStatuses[]?]|any((.image|startswith($v)) or (.imageID|endswith($d)))' >/dev/null && pass "Keycloak server runs $KCWANT" || { fail "Keycloak server is not $KCWANT"; exit 1; }; fi
step "oasgen-provider $OASGENV (stock: no snowplow or authn is needed by the user kind)"
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

if [ "$MODE" = upgrade ]; then KOGTGZ=$WK/pull/keycloak-config-kog-$PUBLISHED.tgz; KOGLABEL=$PUBLISHED; else KOGTGZ=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOGLABEL=0.0.0-ci; fi
step "keycloak-config-kog $KOGLABEL (user kind only)"
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_user "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 && pass "keycloak-config-kog $KOGLABEL" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready" || { fail "RD not Ready"; kc -n $NS get restdefinitions; exit 1; }

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }

step "users"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakUserConfiguration
metadata:
  name: keycloak-admin
  namespace: $NS
spec:
  authentication:
    bearer:
      tokenRef:
        name: keycloak-admin-token
        namespace: $NS
        key: token
YAML
user_cr() { # user_cr NAME ENABLED FIRSTNAME [REQUIREDACTIONS as a flow sequence, default empty]
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $1
  enabled: $2
  firstName: $3
  lastName: Test
  email: $1@example.invalid
  requiredActions: ${4:-[]}
YAML
}
USERCRD=keycloakusers.keycloak.ogen.krateo.io
waitfor 60 kc get crd $USERCRD && pass "KeycloakUser CRD served" || { fail "no KeycloakUser CRD"; kc get crd | grep -i keycloak; exit 1; }
user_cr uon true before | kc apply -f - >/dev/null
user_cr uoff false before | kc apply -f - >/dev/null
user_cr uedit true before | kc apply -f - >/dev/null
user_cr ureq true before '[UPDATE_PASSWORD]' | kc apply -f - >/dev/null
for u in uon uoff uedit ureq; do waitfor 60 ready $u && pass "KeycloakUser $u Ready" || { fail "KeycloakUser $u not Ready"; kc -n $NS get $KU $u -o yaml | tail -40; exit 1; }; done
[ "$(kc_user ureq | jq -c .requiredActions)" = '["UPDATE_PASSWORD"]' ] && pass "ureq (requiredActions [UPDATE_PASSWORD]) holds it in Keycloak" || fail "ureq does not hold [UPDATE_PASSWORD]: $(kc_user ureq | jq -c .requiredActions)"
UON_ID=$(kc_field uon id); UON_UID=$(kc -n $NS get $KU uon -o jsonpath='{.metadata.uid}')
[ "$(kc_field uon enabled)" = true ] && pass "uon (enabled:true) is enabled in Keycloak" || fail "uon is not enabled in Keycloak"
[ "$(kc_field uoff enabled)" = false ] && pass "uoff (enabled:false) is disabled in Keycloak" || fail "uoff is not disabled in Keycloak"
[ "$(kc_field uedit enabled)" = true ] && pass "uedit (enabled:true) is enabled in Keycloak" || fail "uedit is not enabled in Keycloak"

# The interval comes from the controller itself: the rest-dynamic-controller logs its flags at start-up.
interval_secs() {
  local dep line v num unit total=0
  dep=$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1)
  [ -n "$dep" ] || { echo "no keycloakuser controller deployment: $(kc -n $NS get deploy -o name | tr '\n' ' ')" >&2; return 1; }
  line=$(kc -n $NS logs "$dep" --tail=-1 2>/dev/null | grep -m1 'resyncInterval') || true
  [ -n "$line" ] || { echo "no resyncInterval line in the log of $dep" >&2; return 1; }
  echo "controller $dep: $(echo "$line" | grep -o '"\?resyncInterval"\?[=:] \?"\?[0-9a-z.]*"\?')" >&2
  v=$(echo "$line" | sed -nE 's/.*resyncInterval"?[=:] ?"?([0-9a-z.]+)"?.*/\1/p')
  [ -n "$v" ] || { echo "cannot parse resyncInterval from: $line" >&2; return 1; }
  python3 - "$v" <<'PY'
import re, sys
s = sys.argv[1]
t = 0.0
if s.isdigit():  # a logger that renders a time.Duration as integer nanoseconds
    print(int(s) // 10**9)
    sys.exit(0)
for n, u in re.findall(r'([0-9.]+)(h|ms|m|s)', s):
    t += float(n) * {'h': 3600, 'm': 60, 's': 1, 'ms': 0.001}[u]
print(int(t))
PY
}

# One experiment: the leaver deactivation, then two firstName drifts, with enabled checked after each poll.
leaver_window() { # leaver_window TAG EXPECT(stays|reverted)
  local tag=$1 expect=$2 iv
  iv=$(interval_secs) || { fail "$tag: cannot read the controller poll interval from its log"; return 1; }
  echo "$tag: controller poll interval read from its log: ${iv}s"
  [ "$iv" -ge 1 ] || { fail "$tag: poll interval is ${iv}s"; return 1; }
  [ "$(kc_field uon enabled)" = true ] || { fail "$tag: uon is not enabled before the deactivation"; return 1; }
  echo "$tag: deactivating uon out of band, as identity-lifecycle does (admin API PUT enabled=false): HTTP $(kc_set uon '.enabled=false') at $(now)"
  if [ "$expect" = reverted ]; then
    # The control: a controller that owns `enabled` re-enables it at its next poll.
    if until_val $(( (iv * 5 / 2) / 10 + 1 )) uon enabled true; then pass "$tag: the controller re-enabled uon within 2.5 poll intervals (the conflict this change removes)"
    else fail "$tag: uon was not re-enabled within 2.5 poll intervals, so this test does not detect the conflict"; fi
    return
  fi
  # Positive control, round 1: firstName changed out of band alongside the deactivation is reverted at a poll.
  echo "$tag: setting firstName=drift1 out of band: HTTP $(kc_set uon '.firstName="drift1"') at $(now)"
  if until_val $(( (iv * 5 / 2) / 10 + 1 )) uon firstName before; then pass "$tag: poll 1: firstName drift reverted by the controller ($(now))"
  else fail "$tag: poll 1: firstName drift was not reverted within 2.5 poll intervals"; fi
  [ "$(kc_field uon enabled)" = false ] && pass "$tag: after poll 1 uon is still disabled" || fail "$tag: after poll 1 uon was re-enabled"
  echo "$tag: setting firstName=drift2 out of band: HTTP $(kc_set uon '.firstName="drift2"') at $(now)"
  if until_val $(( (iv * 5 / 2) / 10 + 1 )) uon firstName before; then pass "$tag: poll 2: firstName drift reverted again by the controller ($(now))"
  else fail "$tag: poll 2: firstName drift was not reverted within 2.5 poll intervals"; fi
  [ "$(kc_field uon enabled)" = false ] && pass "$tag: after poll 2 uon is still disabled" || fail "$tag: after poll 2 uon was re-enabled"
  # One full interval of margin after the second revert, then the verdict.
  sleep "$iv"
  [ "$(kc_field uon enabled)" = false ] && pass "$tag: uon STAYED disabled across 2 polls plus a margin interval (>= $(( iv * 3 ))s)" || fail "$tag: uon was re-enabled"
  ready uon && pass "$tag: uon is Ready while disabled out of band (no drift reported on enabled)" || fail "$tag: uon is not Ready"
}

# requiredActions is sent on create only: Keycloak clears an action when the user completes it, and the controller must
# not push it back (the user would be asked again at every resync).
required_actions_arm() {
  local iv id t0 t1 puts
  iv=$(interval_secs) || { fail "requiredActions: cannot read the controller poll interval from its log"; return 1; }
  dep=$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1)
  id=$(kc_field ureq id)
  t0=$(now)
  echo "requiredActions: poll interval ${iv}s; clearing ureq's required actions out of band, as Keycloak does on completion: HTTP $(kc_set ureq '.requiredActions=[]') at $t0"
  [ "$(kc_user ureq | jq -c .requiredActions)" = '[]' ] && pass "requiredActions: Keycloak holds [] after the clear" || fail "requiredActions: the clear did not take"
  sleep $(( iv * 5 / 2 ))
  [ "$(kc_user ureq | jq -c .requiredActions)" = '[]' ] && pass "requiredActions: still [] after 2.5 poll intervals ($(( iv * 5 / 2 ))s)" || fail "requiredActions: the controller pushed $(kc_user ureq | jq -c .requiredActions) back"
  puts=$(kc -n $NS logs "$dep" --since-time="$t0" 2>/dev/null | grep -F '"name":"ureq"' | grep -c '"event":"update"' || true)
  echo "requiredActions: update calls for ureq in the controller log since $t0 (the INFO line \"Successfully requested update\"): $puts"
  [ "$puts" = 0 ] && pass "requiredActions: the controller log shows no update call for ureq across 2.5 polls" || fail "requiredActions: $puts update call(s) for ureq in the controller log"
  ready ureq && pass "requiredActions: ureq is Ready with the field cleared (no drift reported on it)" || fail "requiredActions: ureq is not Ready"
  # Positive control: a compared field drifted the same way IS repaired, by a PUT the same log probe sees.
  t1=$(now)
  echo "requiredActions: control: setting firstName=drift out of band: HTTP $(kc_set ureq '.firstName="drift"') at $t1"
  until_val $(( (iv * 5 / 2) / 10 + 1 )) ureq firstName before && pass "requiredActions: control: firstName drift repaired by the controller" || fail "requiredActions: control: firstName drift was not repaired"
  puts=$(kc -n $NS logs "$dep" --since-time="$t1" 2>/dev/null | grep -F '"name":"ureq"' | grep -c '"event":"update"' || true)
  echo "requiredActions: control: update calls for ureq since $t1: $puts"
  [ "$puts" -ge 1 ] && pass "requiredActions: control: the log probe sees the repairing update, so the earlier 0 is a real 0" || fail "requiredActions: control: the repairing update is not visible in the log, the probe proves nothing"
  [ "$(kc_user ureq | jq -c .requiredActions)" = '[]' ] && pass "requiredActions: the repairing update did not re-send the cleared actions" || fail "requiredActions: the repairing update re-sent $(kc_user ureq | jq -c .requiredActions)"
}

if [ "$MODE" = upgrade ]; then
  step "BEFORE the upgrade: CRs already edited on the published chart (a live cluster is in this state)"
  # upre: created with [UPDATE_PASSWORD], then edited to [] (generation 2). upen: created enabled:true, then edited to false.
  # On the published chart both fields are compared and sent, so the edit is applied and recorded; after the upgrade
  # they are outside compareScope, and oasgen must NOT read the already-applied edit as a dropped one.
  user_cr upre true before '[UPDATE_PASSWORD]' | kc apply -f - >/dev/null
  user_cr upen true before | kc apply -f - >/dev/null
  for u in upre upen; do waitfor 60 ready $u && pass "$u Ready (created on $PUBLISHED)" || fail "$u not Ready"; done
  cr_patch upre '{"spec":{"requiredActions":[]}}'
  cr_patch upen '{"spec":{"enabled":false}}'
  until_val 36 upre requiredActions '[]' >/dev/null 2>&1
  [ "$(kc_user upre | jq -c .requiredActions)" = '[]' ] && pass "upre: the edit to [] was applied by $PUBLISHED" || fail "upre: the edit was not applied before the upgrade"
  until_val 36 upen enabled false && pass "upen: the edit to enabled:false was applied by $PUBLISHED" || fail "upen: the edit was not applied before the upgrade"
  for u in upre upen; do waitfor 60 ready $u && pass "$u Ready after its edit (generation $(kc -n $NS get $KU $u -o jsonpath='{.metadata.generation}'))" || fail "$u not Ready after its edit"; done
  echo "annotations before the upgrade: $(kc -n $NS get $KU upre -o jsonpath='{.metadata.annotations.krateo\.io/applied-spec-digest}')"
  step "BEFORE the upgrade: published $PUBLISHED re-enables the user (the conflict)"
  leaver_window "published-$PUBLISHED" reverted
  step "upgrade $PUBLISHED -> this checkout, without --reuse-values"
  kog_install upgrade $WK/pull/keycloak-config-kog-0.0.0-ci.tgz > $WK/k2.log 2>&1 && pass "helm upgrade to 0.0.0-ci" || { fail "helm upgrade"; tail -20 $WK/k2.log; exit 1; }
  waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready after the upgrade" || fail "RD not Ready after the upgrade"
  # the RD's resource hash changes with the OAS: wait for the controller to be rolled and Ready
  sleep 20
  kc -n $NS rollout status $(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1) --timeout=300s >/dev/null && pass "KeycloakUser controller rolled out" || fail "controller not rolled out"
  for u in uon uoff uedit ureq; do waitfor 60 ready $u && pass "KeycloakUser $u Ready after the upgrade" || fail "KeycloakUser $u not Ready after the upgrade"; done
  [ "$(kc -n $NS get $KU uon -o jsonpath='{.metadata.uid}')" = "$UON_UID" ] && [ "$(kc_field uon id)" = "$UON_ID" ] \
    && pass "the upgrade kept the CR (uid) and the Keycloak user (id)" || fail "the CR or the Keycloak user changed across the upgrade"
  [ "$(kc_field uon enabled)" = true ] && pass "uon is enabled after the upgrade (state kept)" || fail "uon changed across the upgrade"
  [ "$(kc_field uoff enabled)" = false ] && pass "uoff is still disabled after the upgrade (state kept)" || fail "uoff changed across the upgrade"
  step "AFTER the upgrade: the CRs edited before it stay Ready, with no spec-change condition, and Keycloak is unchanged"
  iv=$(interval_secs) || fail "cannot read the poll interval"
  for phase in "right after the upgrade" "after one full poll interval (${iv}s)"; do
    [ "$phase" != "right after the upgrade" ] && sleep $(( iv + 20 ))
    for u in upre upen; do
      waitfor 36 ready $u && pass "$u Ready $phase" || { fail "$u not Ready $phase"; kc -n $NS get $KU $u -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; }
      r=$(kc -n $NS get $KU $u -o jsonpath='{.status.conditions[?(@.reason=="SpecChangeOutsideCompareScope")].reason}')
      [ -z "$r" ] && pass "$u has no SpecChangeOutsideCompareScope condition $phase" || fail "$u carries SpecChangeOutsideCompareScope $phase"
    done
    [ "$(kc_user upre | jq -c .requiredActions)" = '[]' ] && pass "upre: Keycloak requiredActions unchanged ($phase)" || fail "upre: Keycloak requiredActions changed $phase"
    [ "$(kc_field upen enabled)" = false ] && pass "upen: Keycloak enabled unchanged ($phase)" || fail "upen: Keycloak enabled changed $phase"
  done
  echo "annotation after the upgrade (digests only): $(kc -n $NS get $KU upre -o jsonpath='{.metadata.annotations.krateo\.io/applied-spec-digest}')"
  step "AFTER the upgrade: the new semantics"
  leaver_window "after-upgrade" stays
else
  step "the leaver window (fresh install of this checkout)"
  leaver_window "fresh" stays
fi
step "requiredActions is create-only"
required_actions_arm

step "editing the CR after create"
# A: an edit of a compared field is applied. B: an edit of the create-only field changes nothing in Keycloak, and oasgen
# >= 1.8.1 (issue 1050) says so loudly: Ready=False/SpecChangeOutsideCompareScope naming the field, until it is reverted.
dump_uedit() { kc -n $NS get $KU uedit -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; kc -n $NS get $KU uedit -o jsonpath='{.metadata.generation} {.metadata.annotations}{"\n"}'; }
cr_patch uedit '{"spec":{"firstName":"edited"}}'
until_val 30 uedit firstName edited && pass "uedit: the firstName edit reached Keycloak (an update ran)" || { fail "uedit: the firstName edit never reached Keycloak"; dump_uedit; }
# After an update the CR reads Ready=False/Updating until the controller's next observe, which is the next resync (measured on 0.98.0:
# update at 09:57:25, Ready again at the 10:00:21 observe), so allow one full interval plus a minute.
iv=$(interval_secs) || iv=180
waitfor $(( (iv + 60) / 5 )) ready uedit && pass "uedit: Ready after the applied edit (within one resync interval)" || { fail "uedit: not Ready after the applied edit"; dump_uedit; }
cr_patch uedit '{"spec":{"enabled":false}}'
sleep 30
[ "$(kc_field uedit enabled)" = true ] && pass "uedit: spec.enabled=false on the CR after create left Keycloak's enabled=true alone" || fail "uedit: Keycloak's enabled changed from a CR edit"
if [ "$(printf '%s\n1.8.1\n' "$OASGENV" | sort -V | head -1)" = 1.8.1 ]; then
  for _ in $(seq 1 36); do
    r=$(kc -n $NS get $KU uedit -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}'); [ "$r" = SpecChangeOutsideCompareScope ] && break; sleep 5
  done
  m=$(kc -n $NS get $KU uedit -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')
  [ "$r" = SpecChangeOutsideCompareScope ] && echo "$m" | grep -q 'spec.enabled' \
    && pass "uedit: oasgen $OASGENV reports the ignored edit: Ready=False/SpecChangeOutsideCompareScope naming spec.enabled" \
    || { fail "uedit: expected Ready=False/SpecChangeOutsideCompareScope naming spec.enabled, got reason '$r'"; dump_uedit; }
else
  echo "uedit: oasgen $OASGENV predates the spec-change report (1.8.1): the ignored edit is silent here"
fi
cr_patch uedit '{"spec":{"enabled":true}}'
waitfor 36 ready uedit && pass "uedit: reverting spec.enabled makes it Ready again" || { fail "uedit: not Ready after reverting spec.enabled"; dump_uedit; }

step "conditions on the user (informational)"
kc -n $NS get $KU uon -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}' | tee $OUT/uon-conditions.txt

step "cleanup users"
out=$(kc -n $NS delete $KU uon uoff uedit ureq upre upen --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
# deletion may wait for the controller's next resync (3 min) on an older oasgen: give it two
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KU -o name)\" ]" || { echo "still present after 6 min:"; kc -n $NS get $KU -o jsonpath='{range .items[*]}{.metadata.name} deletionTimestamp={.metadata.deletionTimestamp} finalizers={.metadata.finalizers}{"\n"}{end}'; }
for u in uon uoff uedit ureq $([ "$MODE" = upgrade ] && echo upre upen); do [ "$(kc_user $u)" = null ] && pass "$u removed from Keycloak" || fail "$u still in Keycloak"; done
echo "SUMMARY MODE=$MODE oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
