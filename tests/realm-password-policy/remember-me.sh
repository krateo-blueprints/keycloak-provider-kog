#!/usr/bin/env bash
# CI measurement, on a throwaway kind cluster with a real Keycloak: what happens to an EXISTING Remember-me session when the realm's
# Remember-me settings change?
#
#   OASGEN_VERSION=1.11.0 tests/realm-password-policy/remember-me.sh
#
# Three realms declared through KOG (SSO idle 60 s, max 120 s), each with Remember me on and Remember-me caps 600/900 s set out of
# band (TEST only; the KeycloakRealm CR omits those fields, and an omitted field is not sent, so the KOG never touches them). A user
# declared through KOG signs in through the browser form with "Remember me" ticked; the admin API's session list confirms the session is a
# Remember-me one. Right after sign-in the realm is changed out of band:
#   arm A  rememberMe false and both Remember-me caps 0
#   arm B  rememberMe false, caps left at 600/900            (control)
#   arm C  nothing changed                                    (positive control for the instrument)
# and the refresh token is refreshed every 20 s until refused. The result lines are "MEASURED"; the CHECK lines assert the measurement.
# Passwords and tokens are never printed. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-remember-me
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
uready() { [ "$(kc -n $NS get $KU "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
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

step "Keycloak version and the three arms' realms, clients and users, declared through KOG"
KVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "MEASURED keycloak version: $KVER"
apir() { local r=$1 m=$2 p=$3; shift 3; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$r$p" "$@"; }
for x in a b c; do
  realm_cr rm-$x "remember me $x" "  ssoSessionIdleTimeout: 60
  ssoSessionMaxLifespan: 120" | kc apply -f - >/dev/null
done
for x in a b c; do waitfor 60 ready rm-$x && pass "KeycloakRealm rm-$x Ready" || { fail "KeycloakRealm rm-$x not Ready"; exit 1; }; done
PW=$(strongpw); setsecret pw-rm "$PW"
for x in a b c; do
  cat <<YAML | kc apply -f - >/dev/null
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClient
metadata:
  name: rmtest-$x
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: rm-$x
  clientId: rmtest
  enabled: true
  publicClient: true
  standardFlowEnabled: true
  redirectUris:
    - http://localhost/cb
YAML
  user_cr rmu-$x pw-rm rm-$x | kc apply -f - >/dev/null
done
for x in a b c; do
  waitfor 72 sh -c "[ \"\$(kubectl --kubeconfig $KCFG -n $NS get $KCL rmtest-$x -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" && pass "KeycloakClient rmtest-$x Ready" || fail "KeycloakClient rmtest-$x not Ready"
  waitfor 72 uready rmu-$x && pass "KeycloakUser rmu-$x Ready" || fail "KeycloakUser rmu-$x not Ready"
done
for x in a b c; do
  b=$(apir rm-$x GET "" | jq -c '.rememberMe=true | .ssoSessionIdleTimeoutRememberMe=600 | .ssoSessionMaxLifespanRememberMe=900')
  echo "rm-$x out-of-band Remember-me settings (TEST only): HTTP $(apir rm-$x PUT "" -d "$b" -o /dev/null -w '%{http_code}')"
  echo "MEASURED rm-$x: $(apir rm-$x GET "" | jq -c '{rememberMe,ssoSessionIdleTimeout,ssoSessionMaxLifespan,ssoSessionIdleTimeoutRememberMe,ssoSessionMaxLifespanRememberMe}')"
done

step "the three arms, in parallel (refresh every 20 s until refused, at most 1000 s)"
arm() { # arm LABEL REALM USER JQ-FILTER: everything it measures goes to stdout, with UTC times and seconds since sign-in
  local L=$1 R=$2 U=$3 F=$4 f=$WK/rt-$1 cf=$WK/code-$1 j=$WK/j-$1.json c b id t0 el nxt=20 lim=1000 sess
  rm -f "$cf"
  PASSWORD="$PW" REMEMBER_ME=1 CODE_OUT="$cf" python3 -I "$HERE/browser_login.py" "$LOCAL" "$KC_PUBLIC_URL" "$R" rmtest http://localhost/cb "$U" > $WK/bl-$L.json
  echo "[$L] $(date -u +%T)Z browser sign-in with Remember me ticked: $(cat $WK/bl-$L.json)"
  [ -s "$cf" ] || { echo "[$L] FAIL no authorization code"; return 1; }
  c=$(curl -sS -o $j -w '%{http_code}' "$LOCAL/realms/$R/protocol/openid-connect/token" -d grant_type=authorization_code -d client_id=rmtest --data-urlencode "redirect_uri=http://localhost/cb" --data-urlencode "code@$cf")
  jq -j .refresh_token $j > $f; t0=$(date +%s)
  echo "[$L] $(date -u +%T)Z code exchange HTTP $c (t0)"
  id=$(apir "$R" GET "/users?username=$U&exact=true" | jq -r '.[0].id')
  echo "[$L] sessions before the change: $(apir "$R" GET "/users/$id/sessions" | jq -c '[.[]|{rememberMe}]')"
  b=$(apir "$R" GET "" | jq -c "$F")
  c=$(apir "$R" PUT "" -d "$b" -o /dev/null -w '%{http_code}')
  echo "[$L] $(date -u +%T)Z t+$(( $(date +%s) - t0 ))s realm PUT ($F) HTTP $c; now: $(apir "$R" GET "" | jq -c '{rememberMe,ssoSessionIdleTimeoutRememberMe,ssoSessionMaxLifespanRememberMe}')"
  while :; do
    el=$(( $(date +%s) - t0 ))
    if [ "$el" -ge "$nxt" ]; then
      c=$(curl -sS -o $j -w '%{http_code}' "$LOCAL/realms/$R/protocol/openid-connect/token" -d grant_type=refresh_token -d client_id=rmtest --data-urlencode "refresh_token@$f")
      echo "[$L] $(date -u +%T)Z t+${el}s refresh HTTP $c"
      if [ "$c" = 200 ]; then jq -j .refresh_token $j > $f; else echo "[$L] REFUSED t+${el}s: $(jq -r '[.error,.error_description]|join(": ")' $j)"; echo "$el" > $WK/refused-$L; break; fi
      nxt=$(( nxt + 20 ))
    fi
    [ "$el" -gt "$lim" ] && { echo "[$L] NOT REFUSED within ${lim}s"; echo never > $WK/refused-$L; break; }
    sleep 1
  done
  echo "[$L] sessions listed by the admin API after the end: $(apir "$R" GET "/users/$id/sessions" | jq -c '[.[]|{rememberMe}]')"
}
ARMPIDS=
arm A rm-a rmu-a '.rememberMe=false | .ssoSessionIdleTimeoutRememberMe=0 | .ssoSessionMaxLifespanRememberMe=0' > $WK/arm-A.out 2>&1 & ARMPIDS="$ARMPIDS $!"
arm B rm-b rmu-b '.rememberMe=false' > $WK/arm-B.out 2>&1 & ARMPIDS="$ARMPIDS $!"
arm C rm-c rmu-c '.' > $WK/arm-C.out 2>&1 & ARMPIDS="$ARMPIDS $!"
for p in $ARMPIDS; do wait $p; done   # not a bare wait: the port-forward is a background job too and never ends
for x in A B C; do cat $WK/arm-$x.out; done | tee $OUT/remember-me-arms.log
step "result"
for x in A B C; do
  grep -q 'sessions before the change: \[{"rememberMe":true}\]' $WK/arm-$x.out && pass "CHECK arm $x: before the change the admin API lists one session, and it is a Remember-me session" || fail "CHECK arm $x: the session before the change is not a single Remember-me session"
  echo "MEASURED arm $x refused at t+$(cat $WK/refused-$x 2>/dev/null || echo unknown)s on Keycloak $KVER"
done

step "cleanup"
REALM=master
kc -n $NS delete $KU rmu-a rmu-b rmu-c --ignore-not-found --wait=false >/dev/null 2>&1
kc -n $NS delete $KCL rmtest-a rmtest-b rmtest-c --ignore-not-found --wait=false >/dev/null 2>&1
kc -n $NS delete $KR rm-a rm-b rm-c --ignore-not-found --wait=false >/dev/null 2>&1
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
echo "SUMMARY remember-me oasgen=$OASGENV keycloak=$KVER FAILS=$FAILS $(now)"
exit $FAILS
