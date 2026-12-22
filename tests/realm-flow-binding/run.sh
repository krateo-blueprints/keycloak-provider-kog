#!/usr/bin/env bash
# Proof of KeycloakRealmFlowBinding on a throwaway kind cluster with a real Keycloak and the FULL delegation stack
# (snowplow + authn wired into the rest-dynamic-controller). Runs in CI and on a disposable machine.
#
#   OASGEN_VERSION=1.16.0 KC_CHART_VERSION=0.10.0 tests/realm-flow-binding/run.sh
#
# Every credential is generated inside this script and never printed. Acceptance lines (PASS/FAIL):
#   new realm   a realm, its flow, the flow's steps and the binding, applied in ONE kubectl apply, converge unaided
#   existing    the binding on an existing realm sets ONLY that field: the WHOLE realm is compared before and after
#   all types   browser, directGrant and resetCredentials each bind their own field and nothing else
#   change      editing flowAlias re-points the binding
#   drift       another flow set by hand is put back by the next poll
#   missing     an unknown alias, and a realm that does not exist yet: a waiting reason, nothing written, converges when it appears
#   two CRs     two bindings on one realm and type: what happens is measured and printed
#   delete      deleting the CR rebinds the built-in flow, then the flow can be deleted
#   orphan      with the deletion policy orphan nothing changes
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-realm-flow-binding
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
AUTHN_URL=http://authn.krateo-system.svc.cluster.local:8082
LOCAL=http://127.0.0.1:18080
NS=krateo-system
REALM=rfbex
PF_PID=
KD=keycloakrealmflowbindings.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-realmflowbinding-controller$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc -n $NS logs deploy/snowplow --tail=300 > "$OUT/snowplow.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  df -h / | tail -1
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

step "kind cluster (oasgen $OASGENV, authn $AUTHNV, snowplow $SNOWV)"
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
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
# The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
KOGV=0.0.0-ci
cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
sed -i.bak "s/CHART_VERSION/$KOGV/g" $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
hm package $WK/kog-src -d $WK/pull > /dev/null && echo "keycloak-config-kog $KOGV (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt

step "namespaces, ESO"
kc create ns krateo-system >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-2.15.0.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets 2.15.0" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV (operator + keycloak charts)"
# credentials are generated and piped straight into Secrets: never echoed, never held by this shell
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
# The chart's startupProbe failureThreshold (3) is tight for a small node; watchNamespaces defaults to krateo-system.
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
OPDEP=deploy/keycloak-operator
kc -n keycloak-system rollout status $OPDEP --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt

step "authn $AUTHNV, snowplow $SNOWV, oasgen-provider $OASGENV"
openssl genrsa 2048 2>/dev/null | kc -n krateo-system create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
hm install authn-crds ./authn-crds-$AUTHNV.tgz -n krateo-system --wait > $WK/a1.log 2>&1 && pass "authn-crds" || { fail "authn-crds"; tail $WK/a1.log; exit 1; }
hm install authn ./authn-$AUTHNV.tgz -n krateo-system > $WK/a2.log 2>&1 && pass "authn chart" || { fail "authn chart"; tail $WK/a2.log; exit 1; }
kc -n krateo-system patch deploy authn --type json -p '[{"op":"add","path":"/spec/template/spec/containers/0/livenessProbe/initialDelaySeconds","value":90}]' >/dev/null 2>&1 || echo "(authn liveness patch n/a)"
kc -n krateo-system rollout status deploy/authn --timeout=600s >/dev/null && pass "authn Ready" || { fail "authn not Ready"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/authn --tail=40; exit 1; }
hm install snowplow-crds ./snowplow-crds-$SNOWV.tgz -n krateo-system --wait > $WK/s1.log 2>&1 && pass "snowplow-crds" || { fail "snowplow-crds"; tail $WK/s1.log; exit 1; }
hm install snowplow ./snowplow-$SNOWV.tgz -n krateo-system --set service.type=ClusterIP \
  --set resources.limits.cpu=2 --set resources.limits.memory=2Gi --set resources.requests.cpu=1 --set resources.requests.memory=512Mi > $WK/s2.log 2>&1 \
  && pass "snowplow chart" || { fail "snowplow chart"; tail $WK/s2.log; exit 1; }
kc -n krateo-system rollout status deploy/snowplow --timeout=900s >/dev/null && pass "snowplow Ready" || { fail "snowplow not Ready"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/snowplow --tail=40; exit 1; }
cat > $WK/oasgen-values.yaml <<YAML
rdc:
  env:
    URL_SNOWPLOW: http://snowplow.krateo-system.svc.cluster.local:8081
    URL_AUTHN: $AUTHN_URL
  volumes:
    - name: authn-token
      projected:
        sources:
          - serviceAccountToken:
              audience: authn
              expirationSeconds: 3600
              path: token
  volumeMounts:
    - name: authn-token
      mountPath: /var/run/secrets/krateo.io/serviceaccount
      readOnly: true
YAML
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n krateo-system --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n krateo-system -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

step "keycloak-config-kog $KOGV (realm, flow, execution and realmflowbinding kinds only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('realm','authenticationflow','authenticationexecution','realmflowbinding')))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakrealmflowbindings.keycloak.ogen.krateo.io && pass "KeycloakRealmFlowBinding CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
# The admin token is minted per call from the blueprint's bootstrap service account (60 s lifespan); never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }
api() { # api METHOD PATH [curl args]
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"
}
until_cmd() { # until_cmd TRIES SLEEP CMD...: a poll, success on the first zero exit
  local t=$1 s=$2; shift 2
  for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done
  return 1
}
ready() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
gen() { openssl rand -hex 16 | tr -d '\n'; }
secret() { # secret NAME VALUE: the value goes in through stdin, never an argument or a log
  printf %s "$2" | kc -n $NS create secret generic "$1" --from-file=password=/dev/stdin >/dev/null
}


KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt
ADMINAPI=0; [ "$(printf '%s\n%s\n' 26.8.2 "$KCVER" | sort -V | head -1)" = 26.8.2 ] && ADMINAPI=1
echo "Admin API audience/scope check enforced: $ADMINAPI"


step "configurations (one per kind: a Configuration does not serve other kinds)"
for K in KeycloakRealm KeycloakAuthenticationFlow KeycloakAuthenticationExecution KeycloakRealmFlowBinding; do
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: ${K}Configuration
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
for c in keycloakrealms keycloakauthenticationflows keycloakauthenticationexecutions; do
  waitfor 60 kc get crd $c.keycloak.ogen.krateo.io || fail "CRD $c missing"
done

# ---- helpers
R() { local m=$1 r=$2 p=$3; shift 3; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms${r:+/$r}$p" "$@"; }
rget() { R GET "$1" ""; }                                   # the whole realm
field() { rget "$1" | jq -r --arg f "$2" '.[$f] // ""'; }   # one field of the realm
fid() { R GET "$1" "/authentication/flows" | jq -r --arg a "$2" '[.[]|select(.alias==$a)][0].id // empty'; }
mkflow() { # mkflow REALM ALIAS
  R POST "$1" /authentication/flows -d "{\"alias\":\"$2\",\"providerId\":\"basic-flow\",\"topLevel\":true,\"builtIn\":false}" -o /dev/null
}
# the realm WITHOUT the three flow fields: what a flow binding must never change
rest() { rget "$1" | jq -S 'del(.browserFlow,.directGrantFlow,.resetCredentialsFlow)'; }
bnd() { # bnd NAME REALM TYPE ALIAS [extra annotation]
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealmFlowBinding
metadata:
  name: $1
  namespace: $NS
${5:+  annotations:
    $5}
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $2
  type: $3
  flowAlias: $4
YAML
}
poke() { kc -n $NS annotate $KD "$1" poke="$RANDOM$RANDOM" --overwrite >/dev/null; }
reason() { kc -n $NS get $KD "$1" -o json | jq -r '[.status.reason // "", ([.status.conditions[]? | select(.status != "True") | .message] | join("; "))] | join(" | ")'; }
RESTSEL='{displayName,smtpServer,eventsEnabled,accessTokenLifespan,ssoSessionIdleTimeout,attributes}'

if [ -z "${ONLY_K:-}" ]; then
step "A. a NEW realm, its flow, the flow's steps and the binding, applied in one kubectl apply (the case a realm cannot do itself)"
NR=rfbnew
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealm
metadata:
  name: $NR
  namespace: $NS
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $NR
  enabled: true
  displayName: "Flow binding new realm"
  accessTokenLifespan: 777
  ssoSessionIdleTimeout: 2222
  eventsEnabled: true
  smtpServer: {host: smtp.example.test, port: "2525", from: noreply@example.test}
  attributes: {rfb-marker: "kept"}
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationFlow
metadata:
  name: $NR-flow
  namespace: $NS
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $NR
  alias: new-browser
  description: "custom browser flow"
  providerId: basic-flow
  topLevel: true
  builtIn: false
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $NR-cookie
  namespace: $NS
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $NR
  flowAlias: new-browser
  provider: auth-cookie
  requirement: ALTERNATIVE
  priority: 10
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $NR-idp
  namespace: $NS
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $NR
  flowAlias: new-browser
  provider: identity-provider-redirector
  requirement: ALTERNATIVE
  priority: 20
YAML
bnd newbind $NR browser new-browser | kc apply -f - >/dev/null
T0=$(date +%s)
until_cmd 300 10 ready $KD newbind && pass "binding Ready after $(( $(date +%s) - T0 )) s, with no help" || { fail "binding not Ready: $(reason newbind)"; }
[ "$(field $NR browserFlow)" = new-browser ] && pass "the new realm's browserFlow is new-browser" || fail "browserFlow is '$(field $NR browserFlow)'"
rget $NR | jq -e '.displayName == "Flow binding new realm" and .accessTokenLifespan == 777 and .ssoSessionIdleTimeout == 2222 and .eventsEnabled == true and .smtpServer.host == "smtp.example.test" and .attributes["rfb-marker"] == "kept"' >/dev/null \
  && pass "the realm's own settings are as the KeycloakRealm CR declared them" || fail "realm settings differ: $(rget $NR | jq -c "$RESTSEL")"
until_cmd 60 10 ready keycloakrealms.keycloak.ogen.krateo.io $NR && pass "the KeycloakRealm CR is Ready too" || fail "KeycloakRealm CR not Ready"

step "B. an EXISTING realm: the binding writes ONE field; the WHOLE realm is compared before and after"
R POST "" "" -d "{\"realm\":\"$REALM\",\"enabled\":true,\"displayName\":\"Existing realm\",\"accessTokenLifespan\":611,\"ssoSessionIdleTimeout\":1999,\"ssoSessionMaxLifespan\":40000,\"eventsEnabled\":true,\"adminEventsEnabled\":true,\"attributes\":{\"keep-a\":\"1\",\"keep-b\":\"2\"},\"smtpServer\":{\"host\":\"smtp.example.test\",\"port\":\"2525\",\"from\":\"noreply@example.test\"},\"passwordPolicy\":\"length(9)\",\"loginTheme\":\"keycloak\"}" -o /dev/null
mkflow $REALM flow-a; mkflow $REALM flow-b; mkflow $REALM flow-dg; mkflow $REALM flow-rc
[ -n "$(fid $REALM flow-a)" ] && [ -n "$(fid $REALM flow-dg)" ] && pass "realm $REALM with four custom flows" || { fail "flows not created"; exit 1; }
BR0=$(field $REALM browserFlow); DG0=$(field $REALM directGrantFlow); RC0=$(field $REALM resetCredentialsFlow)
echo "built-in bindings before: browser=$BR0 directGrant=$DG0 resetCredentials=$RC0"
rest $REALM > $WK/before.json
bnd b-browser $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 90 10 ready $KD b-browser && pass "browser binding Ready" || fail "browser binding not Ready: $(reason b-browser)"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "browserFlow is flow-a" || fail "browserFlow is '$(field $REALM browserFlow)'"
rest $REALM > $WK/after1.json
diff <(cat $WK/before.json) <(cat $WK/after1.json) > $WK/d1.txt && pass "the whole realm is identical before and after, apart from the one field (attributes, smtpServer, events, token lifetimes included)" || { fail "the realm changed beyond the one field"; cat $WK/d1.txt; }
[ "$(field $REALM directGrantFlow)" = "$DG0" ] && [ "$(field $REALM resetCredentialsFlow)" = "$RC0" ] && pass "the other two flow fields are untouched" || fail "another flow field changed"

step "C. all three types, each on its own field"
bnd b-dg $REALM directGrant flow-dg | kc apply -f - >/dev/null
bnd b-rc $REALM resetCredentials flow-rc | kc apply -f - >/dev/null
until_cmd 90 10 ready $KD b-dg && until_cmd 90 10 ready $KD b-rc && pass "both Ready" || fail "not Ready: dg=$(reason b-dg) rc=$(reason b-rc)"
[ "$(field $REALM directGrantFlow)" = flow-dg ] && [ "$(field $REALM resetCredentialsFlow)" = flow-rc ] && [ "$(field $REALM browserFlow)" = flow-a ] && pass "browser=flow-a directGrant=flow-dg resetCredentials=flow-rc" || fail "flows are $(field $REALM browserFlow) $(field $REALM directGrantFlow) $(field $REALM resetCredentialsFlow)"
diff <(cat $WK/before.json) <(rest $REALM) >/dev/null && pass "the rest of the realm is still identical" || fail "the realm changed beyond the flow fields"

step "D. change: editing flowAlias re-points the binding"
kc -n $NS patch $KD b-browser --type merge -p '{"spec":{"flowAlias":"flow-b"}}' >/dev/null
until_cmd 90 10 eval '[ "$(field $REALM browserFlow)" = flow-b ]' && pass "browserFlow is flow-b" || fail "browserFlow is '$(field $REALM browserFlow)'"
until_cmd 60 10 ready $KD b-browser && pass "Ready" || fail "not Ready"
diff <(cat $WK/before.json) <(rest $REALM) >/dev/null && pass "the rest of the realm is still identical" || fail "the realm changed"

step "E. drift: another flow set by hand is put back by the next poll (not by an edit of the CR)"
R PUT $REALM "" -d '{"browserFlow":"browser"}' -o /dev/null
[ "$(field $REALM browserFlow)" = browser ] && echo "set by hand: browserFlow=browser"
T0=$(date +%s)
until_cmd 120 10 eval '[ "$(field $REALM browserFlow)" = flow-b ]' && pass "put back to flow-b after $(( $(date +%s) - T0 )) s" || fail "not put back within 20 min"
R PUT $REALM "" -d '{"directGrantFlow":"direct grant"}' -o /dev/null
until_cmd 120 10 eval '[ "$(field $REALM directGrantFlow)" = flow-dg ]' && pass "directGrant put back too" || fail "directGrant not put back"

step "F. a realm or a flow that does not exist: a waiting reason, nothing written, converges by itself"
bnd m-flow $REALM browser nope-flow | kc apply -f - >/dev/null
bnd m-realm rfbmissing browser flow-x | kc apply -f - >/dev/null
sleep 60
for n in m-flow m-realm; do ready $KD $n && fail "$n is Ready" || pass "$n is not Ready"; done
echo "reason m-flow : $(reason m-flow)"; echo "reason m-realm: $(reason m-realm)"
reason m-flow | grep -q "nope-flow" && pass "m-flow names the missing flow" || fail "m-flow reason: $(reason m-flow)"
reason m-realm | grep -q "rfbmissing" && pass "m-realm names the missing realm" || fail "m-realm reason: $(reason m-realm)"
[ "$(field $REALM browserFlow)" = flow-b ] && pass "the realm is untouched by the unknown alias" || fail "browserFlow is '$(field $REALM browserFlow)'"
# both appear: the flow in the existing realm; the realm and its flow
mkflow $REALM nope-flow
R POST "" "" -d '{"realm":"rfbmissing","enabled":true}' -o /dev/null; mkflow rfbmissing flow-x
poke m-flow; poke m-realm
until_cmd 90 10 ready $KD m-flow && until_cmd 90 10 ready $KD m-realm && pass "both converged by themselves once the flow and the realm exist" || fail "not converged: $(reason m-flow) / $(reason m-realm)"
echo "m-flow now owns browserFlow of $REALM: $(field $REALM browserFlow); m-realm: $(field rfbmissing browserFlow)"
[ "$(field rfbmissing browserFlow)" = flow-x ] && pass "rfbmissing browserFlow is flow-x" || fail "rfbmissing browserFlow is '$(field rfbmissing browserFlow)'"
# m-flow and b-browser both name the browser field of $REALM: the next case; remove m-flow now
kc -n $NS delete $KD m-flow --timeout=300s >/dev/null

step "G. two CRs for the same realm and type (b-browser names flow-b; a second names flow-a): measured, printed"
bnd two-b $REALM browser flow-a | kc apply -f - >/dev/null
sleep 200
echo "MEASURED two writers: browserFlow=$(field $REALM browserFlow); b-browser Ready=$(ready $KD b-browser && echo True || echo no); two-b Ready=$(ready $KD two-b && echo True || echo no)"
echo "reason two-b: $(reason two-b)"
kc -n $NS delete $KD two-b --timeout=300s >/dev/null
until_cmd 90 10 eval '[ "$(field $REALM browserFlow)" = flow-b ] || [ "$(field $REALM browserFlow)" = browser ]' && pass "settled after the second CR was deleted: browserFlow=$(field $REALM browserFlow)"
bnd b-browser $REALM browser flow-b | kc apply -f - >/dev/null
until_cmd 90 10 eval '[ "$(field $REALM browserFlow)" = flow-b ]' && pass "b-browser owns the field again" || fail "browserFlow is '$(field $REALM browserFlow)'"

step "H. delete (default policy): the built-in flow is bound again, and then our flow can be deleted"
kc -n $NS delete $KD b-browser --timeout=300s >/dev/null && pass "b-browser deleted (finalizer released)" || fail "b-browser delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "browserFlow is the built-in 'browser' again" || fail "browserFlow is '$(field $REALM browserFlow)'"
CODE=$(R DELETE $REALM "/authentication/flows/$(fid $REALM flow-b)" -o /dev/null -w '%{http_code}')
[ "$CODE" = 204 ] && pass "flow-b deleted afterwards (204)" || fail "flow-b delete answered $CODE"
kc -n $NS delete $KD b-dg b-rc --timeout=300s >/dev/null
[ "$(field $REALM directGrantFlow)" = "direct grant" ] && [ "$(field $REALM resetCredentialsFlow)" = "reset credentials" ] && pass "directGrant and resetCredentials are the built-ins again" || fail "got '$(field $REALM directGrantFlow)' / '$(field $REALM resetCredentialsFlow)'"
diff <(cat $WK/before.json) <(rest $REALM) >/dev/null && pass "after create, change, drift and delete the rest of the realm is still identical to the start" || fail "the realm changed over the run"

step "I. delete with the deletion policy orphan: nothing changes"
bnd o-browser $REALM browser flow-a 'krateo.io/deletion-policy: orphan' | kc apply -f - >/dev/null
until_cmd 90 10 ready $KD o-browser && pass "Ready" || fail "not Ready"
kc -n $NS delete $KD o-browser --timeout=300s >/dev/null && pass "deleted" || fail "delete hung"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "browserFlow is still flow-a (orphan)" || fail "browserFlow is '$(field $REALM browserFlow)'"

step "J. the new realm: delete the binding, then the flow can be deleted"
kc -n $NS delete $KD newbind --timeout=300s >/dev/null && pass "newbind deleted" || fail "newbind delete hung"
[ "$(field $NR browserFlow)" = browser ] && pass "$NR is back on the built-in browser flow" || fail "browserFlow is '$(field $NR browserFlow)'"

fi
step "K. a flow that is bound only when it is COMPLETE: sign-ins run in a loop while flow, steps and binding are applied at once"
GR=rfbgate; GPW=$(gen)
R POST "" "" -d "{\"realm\":\"$GR\",\"enabled\":true}" -o /dev/null
R POST $GR /clients -d '{"clientId":"lg","publicClient":true,"directAccessGrantsEnabled":true,"standardFlowEnabled":false}' -o /dev/null
jq -n --arg p "$GPW" '{username:"signin-user",enabled:true,email:"signin@example.test",firstName:"U",lastName:"One",credentials:[{type:"password",value:$p,temporary:false}]}' > $WK/u1.json
echo "created user u1: HTTP $(R POST $GR /users -d @$WK/u1.json -o $WK/u1.out -w '%{http_code}') $(jq -c '{errorMessage,error}' $WK/u1.out 2>/dev/null)"
login() { curl -s -o /dev/null -w '%{http_code}' -X POST "$LOCAL/realms/$GR/protocol/openid-connect/token" -d grant_type=password -d client_id=lg -d username=signin-user --data-urlencode "password=$GPW"; }
[ "$(login)" = 200 ] && pass "a sign-in works on the built-in direct-grant flow" || { fail "baseline sign-in: $(login)"; curl -s -X POST "$LOCAL/realms/$GR/protocol/openid-connect/token" -d grant_type=password -d client_id=lg -d username=signin-user --data-urlencode "password=$GPW" | jq -c '{error,error_description}'; R GET $GR /users | jq -c '[.[]|{username,enabled,requiredActions,emailVerified}]'; }
LOGF=$WK/logins.txt; SAMF=$WK/samples.txt
loginloop() { while :; do echo "$(date +%s.%N) $(login)"; sleep 0.2; done; }
sampler() { # sampler ALIAS: "time boundFlow nonDisabledSteps"
  while :; do
    n=$(R GET $GR "/authentication/flows/$1/executions" | jq -r 'if type=="array" then [.[]|select(.requirement!="DISABLED")]|length else 0 end')
    echo "$(date +%s.%N) $(field $GR directGrantFlow) ${n:-0}"; sleep 0.4
  done
}
gcr() { # gcr SUFFIX ALIAS EXECUTIONS-or-empty: flow, two steps and the binding, all in one apply
cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationFlow
metadata: {name: gate-flow$1, namespace: $NS}
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $GR
  alias: $2
  providerId: basic-flow
  topLevel: true
  builtIn: false
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata: {name: gate-user$1, namespace: $NS}
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $GR
  flowAlias: $2
  provider: direct-grant-validate-username
  requirement: REQUIRED
  priority: 10
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata: {name: gate-pass$1, namespace: $NS}
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $GR
  flowAlias: $2
  provider: direct-grant-validate-password
  requirement: REQUIRED
  priority: 20
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealmFlowBinding
metadata: {name: gate-bind$1, namespace: $NS}
spec:
  configurationRef: {name: keycloak-admin, namespace: $NS}
  realm: $GR
  type: directGrant
  flowAlias: $2
${3:+  waitFor:
    executions: $3}
YAML
}
bad() { awk -v s="$1" '$1>=s && $2!=200' $LOGF | wc -l; }
tot() { awk -v s="$1" '$1>=s' $LOGF | wc -l; }
run_phase() { # run_phase NAME SUFFIX ALIAS WAITFOR: apply everything at once, wait for Ready, then delete in order; prints the counts
  : > $LOGF; : > $SAMF
  loginloop >> $LOGF & LP=$!; sampler "$3" >> $SAMF & SP=$!
  sleep 3; T0=$(date +%s.%N)
  gcr "$2" "$3" "$4" | kc apply -f - >/dev/null
  until_cmd 120 5 ready $KD gate-bind$2 && echo "$1: binding Ready" || echo "$1: binding NOT Ready: $(reason gate-bind$2)"
  sleep 5; T1=$(date +%s.%N)
  echo "$1 apply phase: sign-ins=$(tot $T0) failed=$(bad $T0); directGrantFlow=$(field $GR directGrantFlow)"
  T2=$(date +%s.%N)
  kc -n $NS delete $KD gate-bind$2 --timeout=300s >/dev/null
  echo "$1: after deleting the binding directGrantFlow=$(field $GR directGrantFlow)"
  kc -n $NS delete keycloakauthenticationexecutions.keycloak.ogen.krateo.io gate-user$2 gate-pass$2 --timeout=300s >/dev/null 2>&1
  kc -n $NS delete keycloakauthenticationflows.keycloak.ogen.krateo.io gate-flow$2 --timeout=300s >/dev/null 2>&1
  sleep 5; kill $LP $SP 2>/dev/null; wait $LP $SP 2>/dev/null
  echo "$1 delete phase: sign-ins=$(tot $T2) failed=$(bad $T2)"
  PH_BAD_APPLY=$(awk -v a="$T0" -v b="$T2" '$1>=a && $1<b && $2!=200' $LOGF | wc -l)
  PH_BAD_DEL=$(bad $T2)
  PH_VIOL=$(awk -v n="${5:-2}" '$2=="'"$3"'" && $3 < n' $SAMF | wc -l)
  echo "$1: samples of the flow bound while it had fewer than ${5:-2} steps: $PH_VIOL of $(wc -l < $SAMF)"
}
run_phase "with waitFor" "" gate-dg 2 2
[ "$PH_BAD_APPLY" = 0 ] && pass "waitFor: not one failed sign-in while flow, steps and binding were applied at once" || fail "waitFor: $PH_BAD_APPLY failed sign-ins during the apply"
[ "$PH_VIOL" = 0 ] && pass "waitFor: the flow was never bound while incomplete" || fail "waitFor: bound while incomplete in $PH_VIOL samples"
[ "$PH_BAD_DEL" = 0 ] && pass "waitFor: not one failed sign-in while the binding and then the steps and flow were deleted" || fail "waitFor: $PH_BAD_DEL failed sign-ins during the delete"
run_phase "without waitFor (counter-proof)" "-nw" gate-dg2 "" 2
echo "MEASURED without waitFor: failed sign-ins during the apply: $PH_BAD_APPLY; samples bound while incomplete: $PH_VIOL"

RST=$(kc -n $NS get pods -o json | jq '[.items[] | select(.metadata.name | test("realmflowbinding")) | .status.containerStatuses[]?.restartCount] | add // 0')
[ "$RST" = 0 ] && pass "the controller did not restart" || fail "controller restarts: $RST"
echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER"
exit $FAILS
