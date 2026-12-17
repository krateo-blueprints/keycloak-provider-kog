#!/usr/bin/env bash
# CI proof, on a throwaway kind cluster with a real Keycloak, that KeycloakRealm declares a realm's password policy and brute-force
# protection, and that a CR which does not declare them leaves what the realm holds alone:
#
#   OASGEN_VERSION=1.15.0 tests/realm-password-policy/run.sh
#
# Acceptance, each a PASS/FAIL line (the measured value is printed as "measured: ..." before it):
#   compat   a realm whose CR omits all ten fields: a KOG update (displayName) sends a real PUT (the controller log shows it) and leaves
#            Keycloak's defaults as they were; a policy and brute force set out of band (TEST only) survive 2.5 poll intervals and a
#            second update; declaring bruteForceProtected:false then DOES switch it off (control: the test sees an overwrite) while
#            the other omitted fields stay untouched
#   (a)      a realm declaring the baseline passwordPolicy string plus brute force reads back, field by field, through the admin API
#            and stays Ready with no update call across 2.5 polls (Keycloak's stored form equals the declared one: no drift loop)
#   (b)      a weak password is refused with Keycloak's policy error, a strong one accepted, on two paths:
#              - the KOG path: KeycloakUser credentials[].valueSecretRef holding a weak password leaves the CR not Ready and the user
#                absent; the same Secret switched to a strong password makes the CR Ready, the user present, and the login work
#              - the admin API reset-password (the policy check every password change goes through): weak refused with 400, reuse of
#                the current password refused by passwordHistory, a strong new password accepted with 204
#   (c)      lockout: after 5 wrong passwords (password grant on a client declared through KeycloakClient) the correct password is
#            refused while the user is locked and accepted after the wait (waitIncrementSeconds is 10 here)
#   (d)      expiry (forceExpiredPasswordChange(90) counts DAYS from the credential's created_date): the password credential is
#            backdated in Keycloak's database (a TEST-only edit that stands in for elapsed time; there is no API to set it), 89 days
#            old signs in, 91 days old is sent to the update-password page (the browser flow; the password grant does not evaluate it, recorded), by Keycloak's own evaluation
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated inside the run and handed to
# the cluster through a Secret; none is printed. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-realm-pwdpolicy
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
KR=keycloakrealm.keycloak.ogen.krateo.io
REALM=master  # admin API realm for api(); set to the realm under test by the arms
PF_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KR -o yaml > "$OUT/crs.yaml" 2>&1
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(realm|client|user)-controller$'); do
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
ready() { [ "$(kc -n $NS get $KR "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
rfield() { api GET "" | jq -r ".$1"; }   # rfield FIELD: a field of the realm under test, read from Keycloak itself
rset() { # rset JQ-FILTER: read-modify-write of the realm through the admin API, an out-of-band change
  local body; body=$(api GET "" | jq -c "$1")
  api PUT "" -d "$body" -o /dev/null -w '%{http_code}'
}
until_rval() { # until_rval TRIES FIELD WANT: poll Keycloak every 10 s
  local t=$1 f=$2 w=$3 v
  for _ in $(seq 1 "$t"); do v=$(rfield "$f"); [ "$v" = "$w" ] && return 0; sleep 10; done
  return 1
}

step "kind cluster (oasgen $OASGENV)"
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
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
# The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
hm package $WK/kog-src -d $WK/pull > /dev/null && ls $WK/pull/keycloak-config-kog-0.0.0-ci.tgz > /dev/null && echo "keycloak-config-kog 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
# Only the realm, client and user RestDefinitions are needed; every other kind is switched off, from the keys of the chart being installed.
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('realm', 'client', 'user')))"; }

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
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt

step "oasgen-provider $OASGENV (stock: no snowplow or authn is needed by the realm kind)"
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

KOGTGZ=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOGLABEL=0.0.0-ci
step "keycloak-config-kog $KOGLABEL (realm, client and user kinds only)"
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_kinds "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 && pass "keycloak-config-kog $KOGLABEL" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready" || { fail "RD not Ready"; kc -n $NS get restdefinitions; exit 1; }

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }

# The interval comes from the controller itself: the rest-dynamic-controller logs its flags at start-up.
interval_secs() {
  local dep line v num unit total=0
  dep=$(kc -n $NS get deploy -o name | grep -E -- '-realm-controller$' | head -1)
  [ -n "$dep" ] || { echo "no keycloakrealm controller deployment: $(kc -n $NS get deploy -o name | tr '\n' ' ')" >&2; return 1; }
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



step "configurations"
for k in Realm Client User; do
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: Keycloak${k}Configuration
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
done
KU=keycloakuser.keycloak.ogen.krateo.io
KCL=keycloakclient.keycloak.ogen.krateo.io
for crd in keycloakrealms keycloakclients keycloakusers; do
  waitfor 60 kc get crd $crd.keycloak.ogen.krateo.io && pass "$crd CRD served" || { fail "no $crd CRD"; kc get crd | grep -i keycloak; exit 1; }
done
for f in passwordPolicy bruteForceProtected permanentLockout maxTemporaryLockouts failureFactor waitIncrementSeconds maxFailureWaitSeconds minimumQuickLoginWaitSeconds quickLoginCheckMilliSeconds maxDeltaTimeSeconds; do
  t=$(kc get crd keycloakrealms.keycloak.ogen.krateo.io -o json | jq -r ".spec.versions[].schema.openAPIV3Schema.properties.spec.properties.$f.type")
  case "$f:$t" in passwordPolicy:string|bruteForceProtected:boolean|permanentLockout:boolean|*:integer) pass "the generated CRD types spec.$f as $t";; *) fail "spec.$f is typed '$t' in the generated CRD";; esac
done
echo "measured: Keycloak $(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)"

BASELINE='length(12) and upperCase(1) and lowerCase(1) and digits(1) and specialChars(1) and notUsername and notEmail and passwordHistory(5) and forceExpiredPasswordChange(90)'
realm_cr() { # realm_cr NAME DISPLAYNAME [extra spec lines]
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealm
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $1
  enabled: true
  displayName: $2
${3:-}
YAML
}
snap() { api GET "" | jq -cS '{passwordPolicy,bruteForceProtected,permanentLockout,maxTemporaryLockouts,failureFactor,waitIncrementSeconds,maxFailureWaitSeconds,minimumQuickLoginWaitSeconds,quickLoginCheckMilliSeconds,maxDeltaTimeSeconds}'; }
uready() { [ "$(kc -n $NS get $KU "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
rdep() { kc -n $NS get deploy -o name | grep -E -- '-realm-controller$' | head -1; }
upd_since() { # upd_since DEPLOYMENT TIME NAME: update calls the controller logged for NAME since TIME
  kc -n $NS logs "$1" --since-time="$2" 2>/dev/null | grep -F "\"name\":\"$3\"" | grep -c '"event":"update"' || true
}

realm_cr pp-compat "never sets them" | kc apply -f - >/dev/null
realm_cr pp-decl "declares them" "  passwordPolicy: \"$BASELINE\"
  bruteForceProtected: true
  permanentLockout: false
  maxTemporaryLockouts: 3
  failureFactor: 5
  waitIncrementSeconds: 10
  maxFailureWaitSeconds: 60
  minimumQuickLoginWaitSeconds: 1
  quickLoginCheckMilliSeconds: 1
  maxDeltaTimeSeconds: 600" | kc apply -f - >/dev/null
for r in pp-compat pp-decl; do waitfor 60 ready $r && pass "KeycloakRealm $r Ready" || { fail "KeycloakRealm $r not Ready"; kc -n $NS get $KR $r -o yaml | tail -40; exit 1; }; done
iv=$(interval_secs) || { fail "cannot read the controller poll interval from its log"; iv=180; }
echo "controller poll interval read from its log: ${iv}s"
TRIES=$(( (iv * 5 / 2) / 10 + 1 ))
dep=$(rdep)

# ------------------------------------------------------------------ compat
step "compat: a CR that omits the ten fields leaves the realm's values alone"
REALM=pp-compat
S0=$(snap); echo "measured: Keycloak defaults of a realm created without them: $S0"
t0=$(now)
kc -n $NS patch $KR pp-compat --type merge -p '{"spec":{"displayName":"edited once"}}' >/dev/null
until_rval $TRIES displayName "edited once" && pass "compat: control: the first displayName edit reached Keycloak" || fail "compat: control: the first displayName edit never reached Keycloak"
u=$(upd_since "$dep" "$t0" pp-compat); echo "measured: update calls for pp-compat since $t0: $u"
[ "$u" -ge 1 ] && pass "compat: control: the log shows a real update call, so the lines below are across a PUT" || fail "compat: control: no update call in the log"
S1=$(snap); echo "measured: after the update: $S1"
[ "$S1" = "$S0" ] && pass "compat: Keycloak's defaults are unchanged by an update from a CR that omits the fields" || fail "compat: the update changed $S0 -> $S1"

echo "setting, out of band (TEST only), a policy and brute force: HTTP $(rset '.passwordPolicy="length(8)" | .bruteForceProtected=true | .failureFactor=7 | .permanentLockout=false | .maxTemporaryLockouts=2 | .waitIncrementSeconds=33') at $(now)"
S2=$(snap); echo "measured: the hand-set values: $S2"
[ "$(echo "$S2" | jq -r .bruteForceProtected)" = true ] && [ "$(echo "$S2" | jq -r .passwordPolicy)" = "length(8)" ] && pass "compat: positive control: the out-of-band values took" || fail "compat: the out-of-band values did not take: $S2"
sleep $(( iv * 5 / 2 ))
S3=$(snap); echo "measured: after 2.5 poll intervals: $S3"
[ "$S3" = "$S2" ] && pass "compat: the hand-set policy and brute force survived 2.5 poll intervals" || fail "compat: they changed: $S2 -> $S3"
ready pp-compat && pass "compat: pp-compat is Ready with the fields hand-set (no drift on undeclared fields)" || fail "compat: pp-compat is not Ready"
t1=$(now)
kc -n $NS patch $KR pp-compat --type merge -p '{"spec":{"displayName":"edited twice"}}' >/dev/null
until_rval $TRIES displayName "edited twice" && pass "compat: control: the second displayName edit reached Keycloak" || fail "compat: control: the second displayName edit never reached Keycloak"
u=$(upd_since "$dep" "$t1" pp-compat); echo "measured: update calls for pp-compat since $t1: $u"
[ "$u" -ge 1 ] && pass "compat: control: the log shows the update call, so the survival below is across a real PUT" || fail "compat: control: no update call in the log"
S4=$(snap); echo "measured: after the update: $S4"
[ "$S4" = "$S2" ] && pass "compat: an update of an unrelated field left the hand-set policy and brute force enabled" || fail "compat: the update changed $S2 -> $S4"

echo "control: declaring bruteForceProtected:false on the CR"
kc -n $NS patch $KR pp-compat --type merge -p '{"spec":{"bruteForceProtected":false}}' >/dev/null
until_rval $TRIES bruteForceProtected false && pass "compat: control: a declared bruteForceProtected:false IS applied (so the survival above is not a test that cannot see an overwrite)" || fail "compat: control: Keycloak still holds bruteForceProtected=$(rfield bruteForceProtected) after a declared false"
S5=$(snap); echo "measured: after declaring only bruteForceProtected:false: $S5"
[ "$(echo "$S5" | jq -r '.failureFactor, .passwordPolicy, .waitIncrementSeconds' | tr '\n' ' ')" = "7 length(8) 33 " ] && pass "compat: the other omitted fields (failureFactor, passwordPolicy, waitIncrementSeconds) stayed as hand-set" || fail "compat: omitted fields changed: $S5"

echo "measured, not asserted: declaring passwordPolicy \"\" (the empty policy)"
kc -n $NS patch $KR pp-compat --type merge -p '{"spec":{"passwordPolicy":""}}' >/dev/null
for _ in $(seq 1 $TRIES); do [ -z "$(rfield passwordPolicy | sed 's/^null$//')" ] && break; sleep 10; done
echo "measured: passwordPolicy after declaring \"\": '$(rfield passwordPolicy)'"

# ------------------------------------------------------------------ declared path
step "(a) the declared baseline reads back through the admin API"
REALM=pp-decl
S=$(snap); echo "measured: $S"
chk() { [ "$(echo "$S" | jq -r ".$1")" = "$2" ] && pass "(a) $1 = $2" || fail "(a) $1 is '$(echo "$S" | jq -r ".$1")', declared $2"; }
chk passwordPolicy "$BASELINE"
chk bruteForceProtected true; chk permanentLockout false; chk maxTemporaryLockouts 3; chk failureFactor 5
chk waitIncrementSeconds 10; chk maxFailureWaitSeconds 60; chk minimumQuickLoginWaitSeconds 1; chk quickLoginCheckMilliSeconds 1; chk maxDeltaTimeSeconds 600
t2=$(now); sleep $(( iv * 5 / 2 ))
u=$(upd_since "$dep" "$t2" pp-decl); echo "measured: update calls for pp-decl across 2.5 polls: $u"
[ "$u" = 0 ] && ready pp-decl && pass "(a) pp-decl is Ready and no update call ran across 2.5 polls (the stored form equals the declared one)" || fail "(a) pp-decl is flapping or not Ready: $u update call(s)"

step "declaring the test client and users through KOG"
cat <<YAML | kc apply -f - >/dev/null
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClient
metadata:
  name: pwtest
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: pp-decl
  clientId: pwtest
  enabled: true
  publicClient: true
  standardFlowEnabled: true
  directAccessGrantsEnabled: true
  redirectUris:
    - http://localhost/cb
YAML
waitfor 60 sh -c "[ \"\$(kubectl --kubeconfig $KCFG -n $NS get $KCL pwtest -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" && pass "KeycloakClient pwtest Ready" || { fail "KeycloakClient pwtest not Ready"; kc -n $NS get $KCL pwtest -o yaml | tail -30; exit 1; }
strongpw() { printf 'Aa1!%s' "$(openssl rand -hex 8)"; }
setsecret() { # setsecret NAME VALUE: the value goes through stdin, never through an argument or a log
  printf %s "$2" | kc -n $NS create secret generic "$1" --from-file=password=/dev/stdin --dry-run=client -o yaml | kc apply -f - >/dev/null
}
secretpw() { kc -n $NS get secret "$1" -o jsonpath='{.data.password}' | base64 -d; }
user_cr() { # user_cr NAME SECRET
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
  realm: pp-decl
  username: $1
  enabled: true
  firstName: Test
  lastName: User
  email: $1@example.invalid
  requiredActions: []
  credentials:
    - type: password
      temporary: false
      applyOn: create
      valueSecretRef:
        name: $2
        key: password
YAML
}
kuser() { api GET "/users?username=$1&exact=true" | jq -c '.[0]'; }   # null when absent
kuid() { kuser "$1" | jq -r '.id // empty'; }
pgrant() { # pgrant USER PASS: the HTTP code; the body (tokens) stays in a file and is never printed
  curl -sS -o $WK/grant.json -w '%{http_code}' "$LOCAL/realms/$REALM/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=pwtest --data-urlencode "username=$1" --data-urlencode "password=$2"
}
gerr() { jq -r '[.error, .error_description] | map(select(. != null)) | join(": ")' $WK/grant.json; }
kc_pwreset() { # kc_pwreset USER PASS: HTTP code of the admin reset-password; the response body is in $WK/reset.json
  curl -sS -o $WK/reset.json -w '%{http_code}' -X PUT -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' \
    "$LOCAL/admin/realms/$REALM/users/$(kuid "$1")/reset-password" \
    -d "$(jq -cn --arg v "$2" '{type:"password",temporary:false,value:$v}')"
}

LOCKPW=$(strongpw); EXPPW=$(strongpw)
setsecret pw-lock "$LOCKPW"; setsecret pw-exp "$EXPPW"; setsecret pw-weak "weakpw1"
user_cr ulock pw-lock | kc apply -f - >/dev/null
user_cr uexp pw-exp | kc apply -f - >/dev/null
user_cr uweak pw-weak | kc apply -f - >/dev/null
for u in ulock uexp; do waitfor 72 uready $u && pass "KeycloakUser $u (strong password) Ready" || { fail "KeycloakUser $u not Ready"; kc -n $NS get $KU $u -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; }; done

step "(b) KOG path: a weak password in credentials[].valueSecretRef is refused"
for _ in $(seq 1 36); do
  [ "$(kc -n $NS get $KU uweak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = False ] && break; sleep 5
done
msg=$(kc -n $NS get $KU uweak -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null | cut -c1-400)
echo "measured: uweak Ready condition: $(kc -n $NS get $KU uweak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) '$msg'"
uready uweak && fail "(b) KOG: uweak is Ready with a weak password" || pass "(b) KOG: the KeycloakUser with a weak password is not Ready"
echo "measured: uweak in Keycloak: $(kuser uweak | jq -c '{username, enabled}')"
[ -z "$(kuid uweak)" ] && pass "(b) KOG: the user with a weak password was not created in Keycloak" || fail "(b) KOG: Keycloak holds the user uweak"
echo "$msg" | grep -q 'status: 400' && pass "(b) KOG: the create is refused by Keycloak with HTTP 400 (the controller does not surface the response body; the policy error itself is read from the admin API below)" || fail "(b) KOG: the condition is not an HTTP 400 refusal"
echo "control: the same Secret now holds a strong password"
setsecret pw-weak "$(strongpw)"
waitfor 72 uready uweak && pass "(b) KOG control: with a strong password uweak becomes Ready" || { fail "(b) KOG control: uweak did not become Ready"; kc -n $NS get $KU uweak -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; }
[ -n "$(kuid uweak)" ] && pass "(b) KOG control: the user exists in Keycloak" || fail "(b) KOG control: the user is absent"
c=$(pgrant uweak "$(secretpw pw-weak)"); [ "$c" = 200 ] && pass "(b) KOG control: the strong password logs in (HTTP 200)" || fail "(b) KOG control: login HTTP $c: $(gerr)"

step "(b) admin reset-password: the policy check every password change goes through"
c=$(kc_pwreset uexp "weakpw1"); echo "measured: weak reset HTTP $c: $(jq -c . $WK/reset.json | cut -c1-300)"
[ "$c" = 400 ] && jq -c . $WK/reset.json | grep -qiE 'password|policy' && pass "(b) a weak password is refused with 400 and the policy error" || fail "(b) the weak reset answered HTTP $c"
c=$(kc_pwreset uexp "$EXPPW"); echo "measured: reuse of the current password HTTP $c: $(jq -c . $WK/reset.json | cut -c1-300)"
[ "$c" = 400 ] && pass "(b) reusing the current password is refused by passwordHistory(5)" || fail "(b) reuse answered HTTP $c"
EXPPW2=$(strongpw)
c=$(kc_pwreset uexp "$EXPPW2"); [ "$c" = 204 ] && pass "(b) control: a strong new password is accepted (HTTP 204)" || fail "(b) control: the strong reset answered HTTP $c: $(cat $WK/reset.json | cut -c1-200)"
c=$(pgrant uexp "$EXPPW2"); [ "$c" = 200 ] && pass "(b) control: the new password logs in" || fail "(b) control: login HTTP $c: $(gerr)"

step "(c) lockout after 5 wrong passwords"
REALM=pp-decl
c=$(pgrant ulock "$LOCKPW"); [ "$c" = 200 ] && pass "(c) control: the correct password logs in before any failure" || fail "(c) control: HTTP $c: $(gerr)"
codes=
for i in 1 2 3 4 5; do codes="$codes $(pgrant ulock "wrong-$i-password")"; done
echo "measured: HTTP codes of 5 wrong passwords:$codes"
case "$codes" in *200*) fail "(c) a wrong password was accepted";; *) pass "(c) the 5 wrong passwords were refused";; esac
bf=$(curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/pp-decl/attack-detection/brute-force/users/$(kuid ulock)")
echo "measured: attack-detection: $(echo "$bf" | jq -c .)"
c=$(pgrant ulock "$LOCKPW"); echo "measured: the correct password while locked: HTTP $c $(gerr)"
[ "$c" != 200 ] && pass "(c) the correct password is refused while the user is locked (HTTP $c)" || fail "(c) the correct password was accepted while locked"
[ "$(echo "$bf" | jq -r .disabled)" = true ] && pass "(c) Keycloak reports the user as temporarily locked" || fail "(c) attack-detection does not report a lockout"
ok=
for _ in $(seq 1 12); do
  sleep 5; c=$(pgrant ulock "$LOCKPW"); [ "$c" = 200 ] && { ok=1; break; }
done
[ -n "$ok" ] && pass "(c) after the wait the correct password is accepted again (within 60 s of a 10 s lockout)" || fail "(c) still refused after 60 s: HTTP $c $(gerr)"

step "(d) forced password change after 90 days"
REALM=pp-decl
pgsql() { kc -n keycloak-system exec deploy/keycloak-postgres -- psql -U keycloak -d keycloak -tA -c "$1" 2>&1 | head -3; }
backdate() { # backdate DAYS: the password credential of uexp gets a created_date DAYS in the past (TEST-only database edit)
  local r
  r=$(pgsql "UPDATE credential SET created_date = (extract(epoch from now())*1000)::bigint - $1::bigint*86400000 WHERE type='password' AND user_id=(SELECT id FROM user_entity WHERE username='uexp' AND realm_id=(SELECT id FROM realm WHERE name='pp-decl'))")
  echo "backdated the password credential of uexp to $1 days old (test-only database edit): $r"
  [ "$r" = "UPDATE 1" ] || return 1
  # a no-op-sized admin write evicts the cached user so the next login reads the stored credential
  kc_pwreset_touch
}
kc_pwreset_touch() { local id body; id=$(kuid uexp); body=$(api GET "/users/$id" | jq -c '.attributes.touch=[(now|tostring)]'); api PUT "/users/$id" -d "$body" -o /dev/null -w ''; }
echo "measured: created_date of uexp's password now: $(pgsql "SELECT to_char(to_timestamp(created_date/1000), 'YYYY-MM-DD') FROM credential WHERE type='password' AND user_id=(SELECT id FROM user_entity WHERE username='uexp' AND realm_id=(SELECT id FROM realm WHERE name='pp-decl'))") (today $(date -u +%F))"
backdate 89 || fail "(d) could not backdate the credential"
browser() { PASSWORD="$EXPPW2" python3 -I "$HERE/browser_login.py" "$LOCAL" "$KC_PUBLIC_URL" pp-decl pwtest http://localhost/cb uexp; }
backdate 89 || fail "(d) could not backdate the credential"
b=$(browser); echo "measured: browser sign-in, password 89 days old: $b"
[ "$(echo "$b" | jq -c .prompts)" = '["password"]' ] && [ "$(echo "$b" | jq -r .code)" = true ] && pass "(d) control: a password 89 days old (< 90) signs in with the password page only and an authorization code is issued" || fail "(d) control: 89 days old: $b"
backdate 91 || fail "(d) could not backdate the credential"
b=$(browser); echo "measured: browser sign-in, password 91 days old: $b"
[ "$(echo "$b" | jq -c .prompts)" = '["password","update-password"]' ] && [ "$(echo "$b" | jq -r .code)" = false ] && pass "(d) a password 91 days old (> 90) is sent to the update-password page and no authorization code is issued" || fail "(d) 91 days old: $b"
echo "measured: required actions of uexp after that sign-in: $(kuser uexp | jq -c .requiredActions)"
# Not asserted, recorded: the password grant (direct access) does not run required-action triggers.
backdate 91 >/dev/null; c=$(pgrant uexp "$EXPPW2"); echo "measured, not asserted: password grant with a 91-day-old password after the page above: HTTP $c $(gerr)"

step "cleanup"
REALM=master
out=$(kc -n $NS delete $KU ulock uexp uweak --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
kc -n $NS delete $KCL pwtest --ignore-not-found --wait=false >/dev/null 2>&1
out=$(kc -n $NS delete $KR pp-compat pp-decl --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
for r in pp-compat pp-decl; do [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$r")" = 404 ] && pass "$r removed from Keycloak" || fail "$r still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
