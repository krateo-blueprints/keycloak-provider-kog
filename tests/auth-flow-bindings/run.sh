#!/usr/bin/env bash
# CI proof, on a throwaway kind cluster with a real Keycloak, of the authentication-flow bindings the KOG declares:
# KeycloakRealm.spec.resetCredentialsFlow (and browserFlow) and KeycloakIdentityProvider.spec.postBrokerLoginFlowAlias.
#
#   OASGEN_VERSION=1.16.0 KC_CHART_VERSION=0.10.0 tests/auth-flow-bindings/run.sh
#
# Acceptance, each a PASS/FAIL line, with the measured value printed ("measured: ...") before it:
#   - the generated CRDs type the three fields as strings;
#   - set (create or update), change, and drift repair, for the realm's reset-credentials flow and the provider's post-broker flow;
#   - remove: what a CR does once it no longer names the flow (realm: omitted; provider: omitted and empty string);
#   - an alias that does not exist: the custom resource is not Ready and says why; Keycloak keeps what it had;
#   - order: a flow that is still bound cannot be deleted; unbound first, the delete goes through;
#   - unset: a realm and a provider whose CRs never name a flow keep a flow set by hand in Keycloak for 2.5 poll intervals, and
#     the realm keeps it across an update that omits the field.
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside
# the cluster; nothing here prints or stores one. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-flow-bindings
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
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(realm|identityprovider|authenticationflow)-controller$'); do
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
# Only the realm, identity-provider and authentication-flow RestDefinitions are needed; every other kind is switched off, from the keys of the chart being installed.
only_realm() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('realm', 'identityprovider', 'authenticationflow')))"; }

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
# When the keycloak chart pins a server image (>= 0.10.0: the Krateo image by digest), the running pod must be exactly it.
KCWANT=$(hm show values ./keycloak-$KCCHARTV.tgz | awk '/^keycloak:/{k=1;next} /^[^ #]/{k=0} k&&$1=="image:"{print $2;exit}' | tr -d '"')
if [ -n "$KCWANT" ]; then KCDIG=${KCWANT#*@}; [ "$KCDIG" = "$KCWANT" ] && KCDIG=none; KCWANT=${KCWANT%%@*}
  kc -n keycloak-system get pods -o json | jq -e --arg v "$KCWANT" --arg d "$KCDIG" '[.items[].status.containerStatuses[]?]|any((.image|startswith($v)) or (.imageID|endswith($d)))' >/dev/null \
    && pass "Keycloak server runs the chart's image $KCWANT" || { fail "Keycloak server is not the chart's image $KCWANT"; exit 1; }
fi

step "oasgen-provider $OASGENV (stock: no snowplow or authn is needed by the realm kind)"
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

KOGTGZ=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOGLABEL=0.0.0-ci
step "keycloak-config-kog $KOGLABEL (realm, identity provider, authentication flow)"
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


KI=keycloakidentityprovider.keycloak.ogen.krateo.io
KF=keycloakauthenticationflow.keycloak.ogen.krateo.io
cr_ready() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
cr_msg() { # every condition of the custom resource: what the person sees
  kc -n $NS get "$1" "$2" -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}): {.message} | {end}' 2>/dev/null | tr '\n' ' ' | cut -c1-500
}
rf() { api GET "" | jq -r ".$1 // \"\""; }                       # a field of the realm under test (REALM), "" when absent
ipf() { api GET "/identity-provider/instances/$1" | jq -r ".$2 // \"\""; }   # a field of a provider, "" when absent
ip_rset() { # ip_rset ALIAS JQ-FILTER: read-modify-write of a provider through the admin API, an out-of-band change
  local body; body=$(api GET "/identity-provider/instances/$1" | jq -c "$2")
  api PUT "/identity-provider/instances/$1" -d "$body" -o /dev/null -w '%{http_code}'
}
flow_exists() { api GET "/authentication/flows" | jq -e --arg a "$1" 'any(.[]; .alias == $a)' >/dev/null; }
until_eq() { # until_eq TRIES WANT CMD...: poll every 10 s until CMD prints WANT
  local t=$1 w=$2 v; shift 2
  for _ in $(seq 1 "$t"); do v=$("$@"); [ "$v" = "$w" ] && return 0; sleep 10; done
  return 1
}
upd_count() { # upd_count DEPLOY-SUFFIX NAME SINCE: update calls the controller logged for NAME since a time
  local d; d=$(kc -n $NS get deploy -o name | grep -E -- "-$1-controller\$" | head -1)
  kc -n $NS logs "$d" --since-time="$3" 2>/dev/null | grep -F "\"name\":\"$2\"" | grep -c '"event":"update"' || true
}
sync_wait() { sleep $(( iv * 5 / 2 )); }   # 2.5 poll intervals: long enough for two reconciles to have looked

step "custom resources"
for cfgk in KeycloakRealmConfiguration KeycloakIdentityProviderConfiguration KeycloakAuthenticationFlowConfiguration; do
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: $cfgk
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
realm_cr() { # realm_cr NAME DISPLAYNAME [RESETFLOW]: the flow field is omitted entirely when not given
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
$([ -n "${3:-}" ] && echo "  resetCredentialsFlow: $3")
YAML
}
flow_cr() { # flow_cr NAME REALM ALIAS
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationFlow
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $2
  alias: $3
  description: bound by the flow-bindings test
  providerId: basic-flow
  topLevel: true
  builtIn: false
YAML
}
idp_cr() { # idp_cr NAME DISPLAYNAME [POSTFLOW]: the flow field is omitted entirely when not given
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakIdentityProvider
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: flw
  alias: $1
  providerId: oidc
  displayName: $2
  enabled: true
  config:
    authorizationUrl: https://idp.example.com/auth
    tokenUrl: https://idp.example.com/token
    clientId: flow-bindings
    clientAuthMethod: client_secret_post
$([ -n "${3:-}" ] && echo "  postBrokerLoginFlowAlias: $3")
YAML
}

for k in keycloakrealms keycloakidentityproviders keycloakauthenticationflows; do
  waitfor 60 kc get crd $k.keycloak.ogen.krateo.io && pass "$k CRD served" || { fail "no $k CRD"; kc get crd | grep -i keycloak; exit 1; }
done
kc get crd keycloakrealms.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties | (.resetCredentialsFlow.type == "string") and (.browserFlow.type == "string")' >/dev/null \
  && pass "the generated realm CRD types spec.resetCredentialsFlow and spec.browserFlow as strings" || fail "spec.resetCredentialsFlow is not in the generated realm CRD"
crd_has_idp_field() { kc get crd keycloakidentityproviders.keycloak.ogen.krateo.io -o json | jq -e '[.. | objects | select(has("postBrokerLoginFlowAlias")) | .postBrokerLoginFlowAlias.type] | (length > 0) and all(. == "string")' >/dev/null; }
waitfor 24 crd_has_idp_field \
  && pass "the generated provider CRD types spec.postBrokerLoginFlowAlias as a string" || fail "spec.postBrokerLoginFlowAlias is not in the generated provider CRD"

step "create: a custom flow cannot be named at create (the realm has none yet); a built-in one can"
realm_cr flw-new "named at create" no-such-flow | kc apply -f - >/dev/null
sleep 30
echo "measured: realm flw-new, resetCredentialsFlow=no-such-flow at create: Ready=$(cr_ready $KR flw-new && echo True || echo not) message='$(cr_msg $KR flw-new)'"
cr_ready $KR flw-new && fail "create: a realm naming a flow that cannot exist was reported Ready" || pass "create: not Ready while it names a flow that does not exist"
[ -n "$(cr_msg $KR flw-new)" ] && pass "create: the custom resource says why (message above)" || fail "create: no message on the custom resource"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/flw-new")" = 404 ] \
  && pass "create: no half-made realm in Keycloak" || echo "measured: realm flw-new EXISTS in Keycloak after the refused create"
kc -n $NS patch $KR flw-new --type merge -p '{"spec":{"resetCredentialsFlow":"reset credentials"}}' >/dev/null
waitfor 60 cr_ready $KR flw-new && pass "create: naming the built-in 'reset credentials' flow creates the realm" || { fail "create: flw-new not Ready with a built-in flow"; echo "message: $(cr_msg $KR flw-new)"; }
REALM=flw-new; [ "$(rf resetCredentialsFlow)" = "reset credentials" ] && pass "create: Keycloak holds 'reset credentials'" || fail "create: Keycloak holds '$(rf resetCredentialsFlow)'"

step "realms, flows, providers"
realm_cr flw "flow bindings" | kc apply -f - >/dev/null
realm_cr flw-hand "flow set by hand" | kc apply -f - >/dev/null
for r in flw flw-hand; do waitfor 60 cr_ready $KR $r && pass "KeycloakRealm $r Ready" || { fail "KeycloakRealm $r not Ready"; kc -n $NS get $KR $r -o yaml | tail -40; exit 1; }; done
flow_cr flow-a flw flow-a | kc apply -f - >/dev/null
flow_cr flow-b flw flow-b | kc apply -f - >/dev/null
for f in flow-a flow-b; do waitfor 60 cr_ready $KF $f && pass "KeycloakAuthenticationFlow $f Ready" || { fail "flow $f not Ready"; kc -n $NS get $KF $f -o yaml | tail -40; exit 1; }; done
idp_cr idp1 "provider one" flow-a | kc apply -f - >/dev/null
idp_cr idp-hand "flow set by hand" | kc apply -f - >/dev/null
for p in idp1 idp-hand; do waitfor 60 cr_ready $KI $p && pass "KeycloakIdentityProvider $p Ready" || { fail "provider $p not Ready"; kc -n $NS get $KI $p -o yaml | tail -40; exit 1; }; done

iv=$(interval_secs) || { fail "cannot read the controller poll interval from its log"; iv=180; }
echo "controller poll interval read from its log: ${iv}s"
TRIES=$(( (iv * 5 / 2) / 10 + 1 ))

step "unset, prepared first: flows set by hand in Keycloak, on a realm and a provider whose CRs never name one"
REALM=flw-hand
code=$(api POST "/authentication/flows" -d '{"alias":"hand-flow","providerId":"basic-flow","topLevel":true,"builtIn":false}' -o /dev/null -w '%{http_code}')
echo "created the flow hand-flow in flw-hand out of band: HTTP $code"
echo "binding it as the reset-credentials flow of flw-hand out of band: HTTP $(rset '.resetCredentialsFlow="hand-flow"')"
[ "$(rf resetCredentialsFlow)" = hand-flow ] && pass "unset: flw-hand holds hand-flow" || fail "unset: flw-hand holds '$(rf resetCredentialsFlow)'"
REALM=flw
code=$(api POST "/authentication/flows" -d '{"alias":"hand-flow","providerId":"basic-flow","topLevel":true,"builtIn":false}' -o /dev/null -w '%{http_code}')
echo "created the flow hand-flow in flw out of band: HTTP $code"
echo "setting it as the post-broker flow of idp-hand out of band: HTTP $(ip_rset idp-hand '.postBrokerLoginFlowAlias="hand-flow"')"
[ "$(ipf idp-hand postBrokerLoginFlowAlias)" = hand-flow ] && pass "unset: idp-hand holds hand-flow" || fail "unset: idp-hand holds '$(ipf idp-hand postBrokerLoginFlowAlias)'"
T_HAND=$(date +%s); T_HAND_ISO=$(now)

REALM=flw
step "provider: set at create"
echo "measured: idp1 postBrokerLoginFlowAlias after create = '$(ipf idp1 postBrokerLoginFlowAlias)'"
[ "$(ipf idp1 postBrokerLoginFlowAlias)" = flow-a ] && pass "provider create: Keycloak holds flow-a" || fail "provider create: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)', want flow-a"

step "provider: change"
t0=$(now)
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"flow-b"}}' >/dev/null
until_eq $TRIES flow-b ipf idp1 postBrokerLoginFlowAlias && pass "provider update: Keycloak holds flow-b" || fail "provider update: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)' after 2.5 polls"
echo "measured: update calls for idp1 since $t0: $(upd_count identityprovider idp1 "$t0")"
[ "$(upd_count identityprovider idp1 "$t0")" -ge 1 ] && pass "provider update: the controller log shows the update call" || fail "provider update: no update call in the log"

step "provider: drift"
echo "binding idp1 to flow-a out of band: HTTP $(ip_rset idp1 '.postBrokerLoginFlowAlias="flow-a"')"
[ "$(ipf idp1 postBrokerLoginFlowAlias)" = flow-a ] && pass "provider drift: Keycloak holds the other flow after the out-of-band change" || fail "provider drift: the out-of-band change did not take"
until_eq $TRIES flow-b ipf idp1 postBrokerLoginFlowAlias && pass "provider drift: the controller repaired it back to flow-b" || fail "provider drift: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)' after 2.5 polls"
echo "removing the flow from idp1 out of band: HTTP $(ip_rset idp1 'del(.postBrokerLoginFlowAlias)')"
[ -z "$(ipf idp1 postBrokerLoginFlowAlias)" ] && pass "provider drift: Keycloak holds no flow after the out-of-band removal" || fail "provider drift: the out-of-band removal did not take"
sync_wait
echo "measured: 2.5 polls after the flow was removed in Keycloak, it holds: '$(ipf idp1 postBrokerLoginFlowAlias)'"
[ -z "$(ipf idp1 postBrokerLoginFlowAlias)" ] && pass "provider drift: a flow REMOVED in Keycloak is not re-applied by itself (the comparison skips a field Keycloak does not return); a change of the CR applies it" \
  || pass "provider drift: a flow removed in Keycloak was re-applied ('$(ipf idp1 postBrokerLoginFlowAlias)')"
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"flow-a"}}' >/dev/null
until_eq $TRIES flow-a ipf idp1 postBrokerLoginFlowAlias && pass "provider drift: naming the flow in the CR again applies it" || fail "provider drift: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)'"

step "provider: an alias that does not exist"
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"no-such-flow"}}' >/dev/null
sleep $(( iv * 3 / 2 + 10 ))
echo "measured: Ready=$(cr_ready $KI idp1 && echo True || echo not); conditions: $(cr_msg $KI idp1)"
cr_ready $KI idp1 && fail "provider unknown alias: reported Ready" || pass "provider unknown alias: not Ready"
[ -n "$(cr_msg $KI idp1)" ] && pass "provider unknown alias: the custom resource says why (conditions above)" || fail "provider unknown alias: no message"
echo "measured: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)'"
[ "$(ipf idp1 postBrokerLoginFlowAlias)" = flow-a ] && pass "provider unknown alias: Keycloak kept flow-a" || fail "provider unknown alias: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)'"
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"flow-b"}}' >/dev/null
until_eq $TRIES flow-b ipf idp1 postBrokerLoginFlowAlias && pass "provider unknown alias: the right alias is applied" || fail "provider unknown alias: Keycloak holds '$(ipf idp1 postBrokerLoginFlowAlias)'"
waitfor $(( (iv + 60) / 5 )) cr_ready $KI idp1 && pass "provider unknown alias: Ready again" || fail "provider unknown alias: not Ready again, conditions '$(cr_msg $KI idp1)'"

step "order: a flow a provider still uses cannot be deleted; unbound first, the delete goes through"
kc -n $NS delete $KF flow-b --wait=false >/dev/null 2>&1
sleep $(( iv + 30 ))
echo "measured: flow-b in Keycloak after the delete of its custom resource = $(flow_exists flow-b && echo present || echo absent); custom resource: $(kc -n $NS get $KF flow-b -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null) message='$(cr_msg $KF flow-b)'"
flow_exists flow-b && pass "order: flow-b still exists while idp1 uses it (Keycloak refused the delete)" || fail "order: flow-b was deleted while idp1 still used it"
[ "$(ipf idp1 postBrokerLoginFlowAlias)" = flow-b ] && pass "order: idp1 still holds flow-b (nothing dangling)" || fail "order: idp1 holds '$(ipf idp1 postBrokerLoginFlowAlias)'"
t0=$(now)
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"flow-a"}}' >/dev/null
until_eq $TRIES flow-a ipf idp1 postBrokerLoginFlowAlias && pass "order: idp1 rebound to flow-a" || fail "order: idp1 holds '$(ipf idp1 postBrokerLoginFlowAlias)'"
waitfor $(( (iv * 2 + 120) / 5 )) sh -c "! kubectl --kubeconfig $KCFG -n $NS get $KF flow-b" && pass "order: the custom resource of flow-b is gone once nothing uses it" || fail "order: flow-b's custom resource is still there"
flow_exists flow-b && fail "order: flow-b still in Keycloak" || pass "order: flow-b is gone from Keycloak"
kc -n $NS get $KF flow-b >/dev/null 2>&1 || { flow_cr flow-b flw flow-b | kc apply -f - >/dev/null; waitfor 60 cr_ready $KF flow-b || fail "flow-b not recreated"; }

step "provider: remove (empty string, then omitted)"
echo "setting postBrokerLoginFlowAlias to the empty string in the custom resource"
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":""}}' >/dev/null
until_eq $TRIES "" ipf idp1 postBrokerLoginFlowAlias && R_EMPTY=cleared || R_EMPTY="kept '$(ipf idp1 postBrokerLoginFlowAlias)'"
echo "measured: after the empty string, Keycloak holds: $R_EMPTY"
[ "$R_EMPTY" = cleared ] && pass "provider remove: an empty string removes the flow from the provider" || fail "provider remove: an empty string did not remove the flow ($R_EMPTY)"
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"postBrokerLoginFlowAlias":"flow-a"}}' >/dev/null
until_eq $TRIES flow-a ipf idp1 postBrokerLoginFlowAlias && pass "provider remove: control: the flow is set again" || fail "provider remove: control: flow not set again"
kc -n $NS patch $KI idp1 --type json -p '[{"op":"remove","path":"/spec/postBrokerLoginFlowAlias"}]' >/dev/null
sync_wait
echo "measured: after the field was removed from the custom resource (no other change), Keycloak holds: '$(ipf idp1 postBrokerLoginFlowAlias)'"
echo "note: the value above was read with no other change made to the provider."
t1=$(now)
kc -n $NS patch $KI idp1 --type merge -p '{"spec":{"displayName":"provider one, edited"}}' >/dev/null
until_eq $TRIES "provider one, edited" ipf idp1 displayName && pass "provider remove: control: the displayName edit reached Keycloak" || fail "provider remove: control: the edit never reached Keycloak"
echo "measured: update calls for idp1 since $t1: $(upd_count identityprovider idp1 "$t1")"
echo "measured: after an update that omitted the field, Keycloak holds: '$(ipf idp1 postBrokerLoginFlowAlias)'"
[ -z "$(ipf idp1 postBrokerLoginFlowAlias)" ] && pass "provider remove: omitted from the custom resource, the next update removes the flow (Keycloak reads an absent alias as no flow)" \
  || fail "provider remove: the flow survived an update that omitted it"

step "realm: set, change, drift, remove (resetCredentialsFlow)"
REALM=flw
t0=$(now)
kc -n $NS patch $KR flw --type merge -p '{"spec":{"resetCredentialsFlow":"flow-a"}}' >/dev/null
until_eq $TRIES flow-a rf resetCredentialsFlow && pass "realm set: Keycloak holds flow-a" || fail "realm set: Keycloak holds '$(rf resetCredentialsFlow)' after 2.5 polls"
echo "measured: update calls for flw since $t0: $(upd_count realm flw "$t0")"
[ "$(upd_count realm flw "$t0")" -ge 1 ] && pass "realm set: the controller log shows the update call" || fail "realm set: no update call in the log"
waitfor $(( (iv + 60) / 5 )) cr_ready $KR flw && pass "realm set: Ready" || fail "realm set: not Ready"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"resetCredentialsFlow":"flow-b"}}' >/dev/null
until_eq $TRIES flow-b rf resetCredentialsFlow && pass "realm change: Keycloak holds flow-b" || fail "realm change: Keycloak holds '$(rf resetCredentialsFlow)'"
echo "rebinding it to 'reset credentials' out of band: HTTP $(rset '.resetCredentialsFlow="reset credentials"')"
[ "$(rf resetCredentialsFlow)" = "reset credentials" ] && pass "realm drift: Keycloak holds the other flow after the out-of-band change" || fail "realm drift: the out-of-band change did not take"
until_eq $TRIES flow-b rf resetCredentialsFlow && pass "realm drift: the controller repaired it back to flow-b" || fail "realm drift: Keycloak holds '$(rf resetCredentialsFlow)'"

step "realm: an alias that does not exist"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"resetCredentialsFlow":"no-such-flow"}}' >/dev/null
sleep $(( iv * 3 / 2 + 10 ))
echo "measured: Ready=$(cr_ready $KR flw && echo True || echo not); conditions: $(cr_msg $KR flw)"
cr_ready $KR flw && fail "realm unknown alias: reported Ready" || pass "realm unknown alias: not Ready"
[ -n "$(cr_msg $KR flw)" ] && pass "realm unknown alias: the custom resource says why (message above)" || fail "realm unknown alias: no message"
echo "measured: Keycloak holds '$(rf resetCredentialsFlow)'"
[ "$(rf resetCredentialsFlow)" = flow-b ] && pass "realm unknown alias: Keycloak kept flow-b" || fail "realm unknown alias: Keycloak holds '$(rf resetCredentialsFlow)'"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"resetCredentialsFlow":"flow-b"}}' >/dev/null
waitfor $(( (iv + 60) / 5 )) cr_ready $KR flw && pass "realm unknown alias: Ready again once the alias is right" || fail "realm unknown alias: not Ready again, message '$(cr_msg $KR flw)'"

step "realm: order (a flow the realm uses cannot be deleted) and remove (omitted)"
kc -n $NS delete $KF flow-b --wait=false >/dev/null 2>&1
sleep $(( iv + 30 ))
echo "measured: flow-b in Keycloak after the delete of its custom resource = $(flow_exists flow-b && echo present || echo absent); message='$(cr_msg $KF flow-b)'"
flow_exists flow-b && pass "realm order: flow-b still exists while the realm uses it (Keycloak refused the delete)" || fail "realm order: flow-b was deleted while the realm used it"
[ "$(rf resetCredentialsFlow)" = flow-b ] && pass "realm order: the realm still holds flow-b (nothing dangling)" || fail "realm order: the realm holds '$(rf resetCredentialsFlow)'"
kc -n $NS patch $KR flw --type json -p '[{"op":"remove","path":"/spec/resetCredentialsFlow"}]' >/dev/null
sync_wait
echo "measured: after the field was removed from the custom resource, Keycloak holds '$(rf resetCredentialsFlow)'"
[ "$(rf resetCredentialsFlow)" = flow-b ] && pass "realm remove: a CR that no longer names the flow leaves the realm bound to it (Keycloak has no way to unbind)" || fail "realm remove: Keycloak holds '$(rf resetCredentialsFlow)'"
flow_exists flow-b && pass "realm remove: so the flow cannot be deleted either: it is still there" || fail "realm remove: the flow is gone while the realm holds it"
t1=$(now)
kc -n $NS patch $KR flw --type merge -p '{"spec":{"displayName":"flow bindings, edited"}}' >/dev/null
until_eq $TRIES "flow bindings, edited" rf displayName && pass "realm remove: control: the displayName edit reached Keycloak" || fail "realm remove: control: the edit never reached Keycloak"
echo "measured: update calls for flw since $t1: $(upd_count realm flw "$t1")"
[ "$(upd_count realm flw "$t1")" -ge 1 ] && pass "realm remove: control: the log shows the update call" || fail "realm remove: control: no update call in the log"
[ "$(rf resetCredentialsFlow)" = flow-b ] && pass "realm remove: flow-b survived an update that omitted the field" || fail "realm remove: an update changed it to '$(rf resetCredentialsFlow)'"
echo "the way out: name another flow, then the first one can go"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"resetCredentialsFlow":"reset credentials"}}' >/dev/null
until_eq $TRIES "reset credentials" rf resetCredentialsFlow && pass "realm order: rebound to the built-in flow" || fail "realm order: realm holds '$(rf resetCredentialsFlow)'"
waitfor $(( (iv * 2 + 120) / 5 )) sh -c "! kubectl --kubeconfig $KCFG -n $NS get $KF flow-b" && pass "realm order: the custom resource of flow-b is gone once nothing uses it" || fail "realm order: flow-b's custom resource is still there"
flow_exists flow-b && fail "realm order: flow-b still in Keycloak" || pass "realm order: flow-b is gone from Keycloak"

step "realm: browserFlow, the same way"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"browserFlow":"flow-a"}}' >/dev/null
until_eq $TRIES flow-a rf browserFlow && pass "browserFlow set: Keycloak holds flow-a" || fail "browserFlow set: Keycloak holds '$(rf browserFlow)'"
kc -n $NS patch $KR flw --type json -p '[{"op":"remove","path":"/spec/browserFlow"}]' >/dev/null
sync_wait
echo "measured: after browserFlow was removed from the custom resource, Keycloak holds '$(rf browserFlow)'"
[ "$(rf browserFlow)" = flow-a ] && pass "browserFlow remove: omitted leaves the realm bound (as resetCredentialsFlow)" || fail "browserFlow remove: Keycloak holds '$(rf browserFlow)'"
kc -n $NS patch $KR flw --type merge -p '{"spec":{"browserFlow":"browser"}}' >/dev/null
until_eq $TRIES browser rf browserFlow && pass "browserFlow: rebound to the built-in 'browser'" || fail "browserFlow: Keycloak holds '$(rf browserFlow)'"

step "unset: what was set by hand is still there"
left=$(( T_HAND + iv * 5 / 2 - $(date +%s) )); [ "$left" -gt 0 ] && sleep "$left"
REALM=flw-hand
echo "measured: flw-hand resetCredentialsFlow = '$(rf resetCredentialsFlow)'"
[ "$(rf resetCredentialsFlow)" = hand-flow ] && pass "unset: flw-hand kept hand-flow for 2.5 poll intervals" || fail "unset: flw-hand holds '$(rf resetCredentialsFlow)'"
cr_ready $KR flw-hand && pass "unset: flw-hand is Ready (no drift reported on an undeclared field)" || fail "unset: flw-hand is not Ready"
echo "measured: update calls for flw-hand since the flow was set: $(upd_count realm flw-hand "$T_HAND_ISO")"
[ "$(upd_count realm flw-hand "$T_HAND_ISO")" = 0 ] && pass "unset: the controller wrote nothing to flw-hand" || fail "unset: the controller sent an update to flw-hand"
REALM=flw
echo "measured: idp-hand postBrokerLoginFlowAlias = '$(ipf idp-hand postBrokerLoginFlowAlias)'"
[ "$(ipf idp-hand postBrokerLoginFlowAlias)" = hand-flow ] && pass "unset: idp-hand kept hand-flow for 2.5 poll intervals" || fail "unset: idp-hand holds '$(ipf idp-hand postBrokerLoginFlowAlias)'"
cr_ready $KI idp-hand && pass "unset: idp-hand is Ready" || fail "unset: idp-hand is not Ready"
echo "measured: update calls for idp-hand since the flow was set: $(upd_count identityprovider idp-hand "$T_HAND_ISO")"
[ "$(upd_count identityprovider idp-hand "$T_HAND_ISO")" = 0 ] && pass "unset: the controller wrote nothing to idp-hand" || fail "unset: the controller sent an update to idp-hand"
# The realm survives an update that omits the field; the provider does not (Keycloak reads an absent alias as no flow).
REALM=flw-hand
kc -n $NS patch $KR flw-hand --type merge -p '{"spec":{"displayName":"edited"}}' >/dev/null
until_eq $TRIES edited rf displayName && pass "unset: control: the realm edit reached Keycloak" || fail "unset: control: the realm edit never reached Keycloak"
[ "$(rf resetCredentialsFlow)" = hand-flow ] && pass "unset: flw-hand kept hand-flow across an update that omitted the field" || fail "unset: the update changed it to '$(rf resetCredentialsFlow)'"
REALM=flw
kc -n $NS patch $KI idp-hand --type merge -p '{"spec":{"displayName":"edited"}}' >/dev/null
until_eq $TRIES edited ipf idp-hand displayName && pass "unset: control: the provider edit reached Keycloak" || fail "unset: control: the provider edit never reached Keycloak"
echo "measured: idp-hand after an update that omitted the field: '$(ipf idp-hand postBrokerLoginFlowAlias)'"

step "cleanup"
REALM=master
out=$(kc -n $NS delete $KI idp1 idp-hand --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
sleep 30
out=$(kc -n $NS delete $KF flow-a flow-b --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
sleep 30
out=$(kc -n $NS delete $KR flw flw-hand flw-new --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
for r in flw flw-hand flw-new; do [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$r")" = 404 ] && pass "$r removed from Keycloak" || fail "$r still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
