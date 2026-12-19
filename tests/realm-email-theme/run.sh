#!/usr/bin/env bash
# CI proof, on a throwaway kind cluster with a real Keycloak, that KeycloakRealm.spec.emailTheme behaves like loginTheme:
#
#   OASGEN_VERSION=1.15.0 tests/realm-email-theme/run.sh
#
# Acceptance, each a PASS/FAIL line, with the measured value printed ("measured: ...") before it:
#   - the generated CRD types spec.emailTheme as a string;
#   - create: a realm created with emailTheme: keycloak holds it in Keycloak;
#   - update: spec.emailTheme -> base reaches Keycloak by an update call the controller log shows;
#   - drift: emailTheme changed out of band to keycloak is repaired back to base, twice;
#   - unset: a realm whose CR omits emailTheme keeps a value set out of band for 2.5 poll intervals, stays Ready, and keeps
#     it across an update (displayName edit) that the log shows was sent.
# "keycloak" and "base" are the two stock email themes every Keycloak ships.
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside
# the cluster; nothing here prints or stores one. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-realm-emailtheme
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
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-realm-controller$'); do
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
# Only the realm RestDefinition is needed; every other kind is switched off, from the keys of the chart being installed.
only_realm() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k != 'realm'))"; }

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
step "keycloak-config-kog $KOGLABEL (realm kind only)"
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_realm "$2") \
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


step "realms"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakRealmConfiguration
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
realm_cr() { # realm_cr NAME DISPLAYNAME [EMAILTHEME]: emailTheme is omitted entirely when not given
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
$([ -n "${3:-}" ] && echo "  emailTheme: $3")
YAML
}
waitfor 60 kc get crd keycloakrealms.keycloak.ogen.krateo.io && pass "KeycloakRealm CRD served" || { fail "no KeycloakRealm CRD"; kc get crd | grep -i keycloak; exit 1; }
kc get crd keycloakrealms.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.emailTheme.type == "string"' >/dev/null \
  && pass "the generated CRD types spec.emailTheme as a string" || fail "spec.emailTheme is not in the generated CRD"

# Two stock themes that exist on every Keycloak, so a realm accepts them: "keycloak" and "base".
realm_cr emt-set "set at create" keycloak | kc apply -f - >/dev/null
realm_cr emt-unset "never sets it" | kc apply -f - >/dev/null
for r in emt-set emt-unset; do waitfor 60 ready $r && pass "KeycloakRealm $r Ready" || { fail "KeycloakRealm $r not Ready"; kc -n $NS get $KR $r -o yaml | tail -40; exit 1; }; done

iv=$(interval_secs) || { fail "cannot read the controller poll interval from its log"; iv=180; }
echo "controller poll interval read from its log: ${iv}s"
TRIES=$(( (iv * 5 / 2) / 10 + 1 ))
dep=$(kc -n $NS get deploy -o name | grep -E -- '-realm-controller$' | head -1)

step "create: emailTheme set on create is applied"
REALM=emt-set
echo "measured: Keycloak emailTheme after create = '$(rfield emailTheme)'"
[ "$(rfield emailTheme)" = keycloak ] && pass "create: emt-set emailTheme=keycloak is applied in Keycloak" || fail "create: Keycloak holds '$(rfield emailTheme)', want keycloak"
[ "$(kc -n $NS get $KR emt-set -o jsonpath='{.spec.emailTheme}')" = keycloak ] && pass "create: the CR keeps spec.emailTheme=keycloak" || fail "create: the CR lost spec.emailTheme"

step "update: changing spec.emailTheme updates Keycloak"
t0=$(now)
out=$(kc -n $NS patch $KR emt-set --type merge -p '{"spec":{"emailTheme":"base"}}' 2>&1) && echo "patched: $out" || fail "update: patch rejected: $out"
until_rval $TRIES emailTheme base && pass "update: Keycloak emailTheme is now base" || fail "update: Keycloak still holds '$(rfield emailTheme)' after 2.5 polls"
upd=$(kc -n $NS logs "$dep" --since-time="$t0" 2>/dev/null | grep -F '"name":"emt-set"' | grep -c '"event":"update"' || true)
echo "measured: update calls for emt-set since $t0: $upd"
[ "$upd" -ge 1 ] && pass "update: the controller log shows the update call" || fail "update: no update call in the controller log"
waitfor $(( (iv + 60) / 5 )) ready emt-set && pass "update: Ready after the edit" || fail "update: not Ready after the edit"

step "drift: a different value in Keycloak is repaired"
echo "setting emailTheme=keycloak out of band: HTTP $(rset '.emailTheme="keycloak"') at $(now)"
[ "$(rfield emailTheme)" = keycloak ] && pass "drift: Keycloak holds keycloak after the out-of-band change" || fail "drift: the out-of-band change did not take"
until_rval $TRIES emailTheme base && pass "drift: the controller repaired Keycloak back to base (spec.emailTheme)" || fail "drift: Keycloak still holds '$(rfield emailTheme)' after 2.5 polls"
echo "setting emailTheme=keycloak out of band a second time: HTTP $(rset '.emailTheme="keycloak"') at $(now)"
until_rval $TRIES emailTheme base && pass "drift: repaired a second time" || fail "drift: second drift not repaired, Keycloak holds '$(rfield emailTheme)'"

step "unset: a CR that omits emailTheme leaves Keycloak's value alone"
REALM=emt-unset
echo "measured: emailTheme of a realm created without it = '$(rfield emailTheme)'"
echo "setting emailTheme=base out of band: HTTP $(rset '.emailTheme="base"') at $(now)"
[ "$(rfield emailTheme)" = base ] && pass "unset: Keycloak holds base after the out-of-band change" || fail "unset: the out-of-band change did not take"
sleep $(( iv * 5 / 2 ))
echo "measured: emailTheme after 2.5 polls = '$(rfield emailTheme)'"
[ "$(rfield emailTheme)" = base ] && pass "unset: emailTheme stayed base across 2.5 poll intervals" || fail "unset: emailTheme became '$(rfield emailTheme)'"
ready emt-unset && pass "unset: emt-unset is Ready (no drift reported on an undeclared field)" || fail "unset: emt-unset is not Ready"
# An update that DOES run (displayName edit) must not wipe it: the control that an update was sent and the field survived it.
t1=$(now)
kc -n $NS patch $KR emt-unset --type merge -p '{"spec":{"displayName":"edited"}}' >/dev/null
until_rval $TRIES displayName edited && pass "unset: control: the displayName edit reached Keycloak" || fail "unset: control: the displayName edit never reached Keycloak"
upd=$(kc -n $NS logs "$dep" --since-time="$t1" 2>/dev/null | grep -F '"name":"emt-unset"' | grep -c '"event":"update"' || true)
echo "measured: update calls for emt-unset since $t1: $upd"
[ "$upd" -ge 1 ] && pass "unset: control: the log shows the update call, so the survival below is across a real PUT" || fail "unset: control: no update call in the log"
echo "measured: emailTheme after an update that omitted it = '$(rfield emailTheme)'"
[ "$(rfield emailTheme)" = base ] && pass "unset: emailTheme survived an update that omitted it" || fail "unset: the update changed emailTheme to '$(rfield emailTheme)'"

step "cleanup realms"
REALM=master
out=$(kc -n $NS delete $KR emt-set emt-unset --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
for r in emt-set emt-unset; do [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$r")" = 404 ] && pass "$r removed from Keycloak" || fail "$r still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
