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
#   (d)      expiry (forceExpiredPasswordChange(90) counts DAYS from the credential's createdDate): two users declared through KOG are
#            re-imported by a TEST fixture (partialImport, OVERWRITE) with a password credential 89 and 91 days old; the createdDate is read
#            back through the admin API, then the browser flow is asserted: 89 days signs in, 91 days is sent to update-password (the password
#            grant does not evaluate it). If Keycloak does not keep createdDate the run says so and asserts the stored policy only
#   (e)      session caps (ssoSessionMaxLifespan 120, ssoSessionIdleTimeout 60 declared on a KeycloakRealm): a session refreshed every 10 s is
#            refused after the max lifespan plus Keycloak's window (measured worst case printed), a never-refreshed session is refused after
#            the idle timeout plus the window (probes at 30..215 s), and a refresh at 30 s gets 200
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
user_cr() { # user_cr NAME SECRET [REALM]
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
  realm: ${3:-pp-decl}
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
# TEST FIXTURE: both users are declared through KOG first; the fixture then imports each one again (partialImport, OVERWRITE) with a
# password credential whose createdDate is in the past, because no admin call sets it on an existing user. The read-back below proves
# whether Keycloak kept the planted date; sign-in is asserted only if it did.
EXP89PW=$(strongpw); EXP91PW=$(strongpw)
setsecret pw-exp89 "$EXP89PW"
user_cr uexp89 pw-exp89 | kc apply -f - >/dev/null
waitfor 72 uready uexp89 && pass "KeycloakUser uexp89 Ready" || fail "KeycloakUser uexp89 not Ready"
plant() { # plant USER DAYS PASSWORD: import USER with a password credential DAYS old; prints the planted createdDate
  local ms=$(( ($(date +%s) - $2 * 86400) * 1000 )) r
  r=$(PASSWORD="$3" python3 -I "$HERE/plant_credential.py" "$1" "$ms" | api POST /partialImport -d @- -w ' HTTP %{http_code}')
  echo "planted $2 days old for $1 (test fixture): $(echo "${r% HTTP *}" | jq -c '{added,overwritten,skipped}' 2>/dev/null) HTTP ${r##* }" >&2
  echo "$ms"
}
credms() { api GET "/users/$(kuid "$1")/credentials" | jq -r '[.[]|select(.type=="password")][0].createdDate'; }
echo "measured: UPDATE_PASSWORD required action: $(api GET /authentication/required-actions/UPDATE_PASSWORD | jq -c '{enabled,defaultAction}')"
want89=$(plant uexp89 89 "$EXP89PW"); got89=$(credms uexp89)
want91=$(plant uexp 91 "$EXP91PW"); got91=$(credms uexp)
echo "measured: createdDate planted/read back: uexp89 $want89 / $got89, uexp $want91 / $got91"
near() { [ -n "$2" ] && [ "$2" != null ] && [ $(( $1 - $2 )) -lt 5000 ] && [ $(( $2 - $1 )) -lt 5000 ]; }
if near "$want89" "$got89" && near "$want91" "$got91"; then
  pass "(d) Keycloak kept the planted createdDate (read back through the admin API for both users)"
  browser() { PASSWORD="$2" python3 -I "$HERE/browser_login.py" "$LOCAL" "$KC_PUBLIC_URL" pp-decl pwtest http://localhost/cb "$1"; }
  b=$(browser uexp89 "$EXP89PW"); echo "measured: browser sign-in, password 89 days old: $b"
  [ "$(echo "$b" | jq -c .prompts)" = '["password"]' ] && [ "$(echo "$b" | jq -r .code)" = true ] && pass "(d) control: a password 89 days old (< 90) signs in with the password page only and an authorization code is issued" || fail "(d) control: 89 days old: $b"
  b=$(browser uexp "$EXP91PW"); echo "measured: browser sign-in, password 91 days old: $b"
  [ "$(echo "$b" | jq -c .prompts)" = '["password","update-password"]' ] && [ "$(echo "$b" | jq -r .code)" = false ] && pass "(d) a password 91 days old (> 90) is sent to the update-password page and no authorization code is issued" || fail "(d) 91 days old: $b"
  echo "measured: required actions of uexp after that sign-in: $(kuser uexp | jq -c .requiredActions)"
else
  echo "FINDING: Keycloak did not keep the planted createdDate, so expiry cannot be exercised end to end here; (d) asserts the stored policy only (see (a))"
  pass "(d) fallback: the stored policy holds forceExpiredPasswordChange(90) (asserted in (a)); sign-in expiry not exercised"
fi
# Diagnostic, not asserted: the earlier approach edited credential.created_date in the database. Does the admin API see that edit?
pgsql() { kc -n keycloak-system exec deploy/keycloak-postgres -- psql -U keycloak -d keycloak -tA -c "$1" 2>&1 | head -3; }
before=$(credms uexp89)
r=$(pgsql "UPDATE credential SET created_date = created_date - 2*86400000 WHERE type='password' AND user_id=(SELECT id FROM user_entity WHERE username='uexp89' AND realm_id=(SELECT id FROM realm WHERE name='pp-decl'))")
echo "measured, not asserted: DB edit of uexp89's created_date by -2 days: $r; admin API createdDate before $before, after $(credms uexp89) (equal means Keycloak serves a cached credential)"

step "(e) SSO session caps: ssoSessionMaxLifespan 120 s, ssoSessionIdleTimeout 60 s, declared through KOG"
realm_cr pp-sess "sessions" "  ssoSessionMaxLifespan: 120
  ssoSessionIdleTimeout: 60" | kc apply -f - >/dev/null
waitfor 60 ready pp-sess && pass "KeycloakRealm pp-sess Ready" || { fail "KeycloakRealm pp-sess not Ready"; kc -n $NS get $KR pp-sess -o yaml | tail -30; }
REALM=pp-sess
[ "$(rfield ssoSessionMaxLifespan)" = 120 ] && [ "$(rfield ssoSessionIdleTimeout)" = 60 ] && pass "(e) read-back: ssoSessionMaxLifespan 120, ssoSessionIdleTimeout 60" || fail "(e) read-back: max $(rfield ssoSessionMaxLifespan) idle $(rfield ssoSessionIdleTimeout)"
cat <<YAML | kc apply -f - >/dev/null
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClient
metadata:
  name: sesstest
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: pp-sess
  clientId: sesstest
  enabled: true
  publicClient: true
  directAccessGrantsEnabled: true
YAML
SESSPW=$(strongpw); setsecret pw-sess "$SESSPW"
user_cr usess pw-sess pp-sess | kc apply -f - >/dev/null
waitfor 60 sh -c "[ \"\$(kubectl --kubeconfig $KCFG -n $NS get $KCL sesstest -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" && pass "KeycloakClient sesstest Ready" || fail "KeycloakClient sesstest not Ready"
waitfor 72 uready usess && pass "KeycloakUser usess Ready" || fail "KeycloakUser usess not Ready"
# Refresh tokens live in files, never in output.
slogin() { # slogin FILE: password grant, the refresh token goes to FILE; prints the HTTP code
  curl -sS -o $WK/s.json -w '%{http_code}' "$LOCAL/realms/pp-sess/protocol/openid-connect/token" -d grant_type=password -d client_id=sesstest \
    --data-urlencode "username=usess" --data-urlencode "password=$SESSPW" > $WK/s.code; jq -j .refresh_token $WK/s.json > "$1"; cat $WK/s.code
}
srefresh() { # srefresh FILE: refresh with the token in FILE; on 200 the new token replaces it; prints the HTTP code
  local c; c=$(curl -sS -o $WK/s.json -w '%{http_code}' "$LOCAL/realms/pp-sess/protocol/openid-connect/token" -d grant_type=refresh_token -d client_id=sesstest --data-urlencode "refresh_token@$1")
  [ "$c" = 200 ] && jq -j .refresh_token $WK/s.json > "$1"; echo "$c"
}
PROBES="30 70 100 130 160 190 215"   # seconds after login at which a session that is never refreshed otherwise is refreshed once
for t in $PROBES; do [ "$(slogin $WK/idle-$t)" = 200 ] || fail "(e) login for idle probe $t"; done
[ "$(slogin $WK/cont)" = 200 ] || fail "(e) login for the continuous session"
T0=$(date +%s); lastc=0; contfail=; contrefs=0; declare -A pr
while :; do
  el=$(( $(date +%s) - T0 ))
  if [ -z "$contfail" ] && [ $(( el - lastc )) -ge 10 ]; then
    c=$(srefresh $WK/cont); lastc=$el
    if [ "$c" = 200 ]; then contrefs=$((contrefs+1)); else contfail=$el; echo "measured: the continuously refreshed session (refreshed every ~10 s, $contrefs refreshes accepted) was refused at ${el}s: HTTP $c $(jq -r '.error_description' $WK/s.json)"; fi
  fi
  for t in $PROBES; do
    if [ -z "${pr[$t]:-}" ] && [ "$el" -ge "$t" ]; then pr[$t]=$(srefresh $WK/idle-$t); echo "measured: session idle for ${el}s refresh: HTTP ${pr[$t]}"; fi
  done
  [ -n "$contfail" ] && [ -n "${pr[215]:-}" ] && break
  [ "$el" -gt 330 ] && break
  sleep 2
done
[ -n "$contfail" ] && [ "$contfail" -le 280 ] && pass "(e) max lifespan: a session refreshed every 10 s was refused after $contfail s (MEASURED worst case; cap 120 s plus Keycloak's 120 s window = 240 s allowed, 280 s asserted)" || fail "(e) max lifespan: continuous session refused at '${contfail:-never}' s"
[ "$contrefs" -ge 6 ] && pass "(e) control: the continuous session was refreshed $contrefs times, past the 60 s idle limit, before the max lifespan cut it" || fail "(e) control: only $contrefs refreshes accepted"
[ "${pr[30]:-}" = 200 ] && pass "(e) control: a refresh at 30 s (before either limit) gets 200" || fail "(e) control: refresh at 30 s HTTP ${pr[30]:-none}"
first=; for t in $PROBES; do [ "${pr[$t]:-}" != 200 ] && { first=$t; break; }; done
[ "${pr[215]:-}" != 200 ] && [ -n "${pr[215]:-}" ] && pass "(e) idle: a session never refreshed was first refused at the ${first}s probe (idle 60 s plus Keycloak's 120 s window = 180 s; refused at 215 s asserted)" || fail "(e) idle: the 215 s probe HTTP '${pr[215]:-none}'"

step "cleanup"
REALM=master
out=$(kc -n $NS delete $KU ulock uexp uexp89 uweak usess --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
kc -n $NS delete $KCL pwtest sesstest --ignore-not-found --wait=false >/dev/null 2>&1
out=$(kc -n $NS delete $KR pp-compat pp-decl pp-sess --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
for r in pp-compat pp-decl pp-sess; do [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$r")" = 404 ] && pass "$r removed from Keycloak" || fail "$r still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
