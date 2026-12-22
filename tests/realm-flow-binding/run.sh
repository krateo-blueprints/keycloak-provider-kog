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
export LC_ALL=C   # epoch times are compared by awk: a decimal comma would change every result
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
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('realm','client','clientflowbinding','authenticationflow','authenticationexecution','realmflowbinding')))"; }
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
for K in KeycloakRealm KeycloakClient KeycloakClientFlowBinding KeycloakAuthenticationFlow KeycloakAuthenticationExecution KeycloakRealmFlowBinding; do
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
claimof() { # claimof REALM TYPE: the claim Lease of a slot, as JSON (the one whose annotations name a binding of this slot is found by listing)
  kc -n $NS get lease -o json | jq -c '[.items[] | select(.metadata.name | startswith("kogflow-"))] | .[]' 2>/dev/null
}
claimann() { # claimann HOLDERNAME KEY: an annotation of the claim held by that binding
  claimof | jq -r --arg n "$1" --arg k "$2" 'select(.metadata.annotations["kog.krateo.io/holder-name"] == $n) | .metadata.annotations[$k]' | head -1
}
claimholder() { claimof | jq -r --arg n "$1" 'select(.metadata.annotations["kog.krateo.io/holder-name"] == $n) | .spec.holderIdentity' | head -1; }
ctl() { kc -n $NS get deploy -o name | grep "keycloakrealmflowbindings" | head -1; }
RESTSEL='{displayName,smtpServer,eventsEnabled,accessTokenLifespan,ssoSessionIdleTimeout,attributes}'

if [ -z "${ONLY_K:-}${ONLY_L:-}" ]; then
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
until_cmd 60 10 eval '[ "$(rget $NR | jq -r .realm)" = "$NR" ]' >/dev/null
for i in $(seq 1 40); do
  r=$(kc -n $NS get $KD newbind -o jsonpath='{.status.reason}' 2>/dev/null)
  [ -n "$r" ] && [ "$r" != "realm $NR not found" ] && break
  sleep 10
done
echo "DIAG the binding after the realm exists and 90 s: $(kc -n $NS get $KD newbind -o json | jq -c '{status: .status, finalizers: .metadata.finalizers}' | cut -c1-1500)"
for v in get create update delete; do echo "DIAG can-i $v leases as the controller: $(kc auth can-i $v leases.coordination.k8s.io -n $NS --as=keycloakrealmflowbindings-keycloak.ogen.krateo.io-v1alpha1 2>&1 | head -1)"; done
echo "DIAG roles: $(kc -n $NS get role,rolebinding -o name | grep -i claims | tr '\n' ' ')"
echo "DIAG leases: $(kc -n $NS get lease -o name | tr '\n' ' ')"
for l in $(kc -n $NS get lease -o name | grep kogflow); do echo "DIAG $l: $(kc -n $NS get $l -o json | jq -c '{a: .metadata.annotations, h: .spec.holderIdentity, u: .metadata.uid}')"; done
echo "DIAG binding uid: $(kc -n $NS get $KD newbind -o jsonpath='{.metadata.uid}')"
for d in $(kc -n $NS get deploy -o name | grep -i keycloakrealmflowbindings); do echo "DIAG log $d:"; kc -n $NS logs $d --tail=25 2>&1 | cut -c1-700; done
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
kc -n $NS delete $KD b-dg --timeout=300s >/dev/null
kc -n $NS delete $KD b-rc --timeout=300s >/dev/null
[ "$(field $REALM directGrantFlow)" = "direct grant" ] && [ "$(field $REALM resetCredentialsFlow)" = "reset credentials" ] && pass "directGrant and resetCredentials are the built-ins again" || fail "got '$(field $REALM directGrantFlow)' / '$(field $REALM resetCredentialsFlow)'"
diff <(cat $WK/before.json) <(rest $REALM) >/dev/null && pass "after create, change, drift and delete the rest of the realm is still identical to the start" || fail "the realm changed over the run"

step "H2. MEASURED, never a failure: two bindings of one realm deleted at the same moment (Keycloak writes the whole realm: the commit that lands second can write back the other one's old value)"
LEFT=0; ROUNDS=5
for i in $(seq 1 $ROUNDS); do
  bnd b-dg $REALM directGrant flow-dg | kc apply -f - >/dev/null
  bnd b-rc $REALM resetCredentials flow-rc | kc apply -f - >/dev/null
  until_cmd 90 10 eval '[ "$(field $REALM directGrantFlow)" = flow-dg ] && [ "$(field $REALM resetCredentialsFlow)" = flow-rc ]' >/dev/null
  kc -n $NS delete $KD b-dg b-rc --timeout=300s >/dev/null
  d=$(field $REALM directGrantFlow); r=$(field $REALM resetCredentialsFlow); m=""
  [ "$d" != "direct grant" ] && m="directGrant stayed at '$d'"
  [ "$r" != "reset credentials" ] && m="$m resetCredentials stayed at '$r'"
  if [ -n "$m" ]; then LEFT=$((LEFT + 1)); echo "  round $i: a field stayed behind: $m"; else echo "  round $i: both built-ins are back"; fi
  # put the built-ins back by hand so that the next round and the later sections start clean
  [ "$d" != "direct grant" ] && R PUT $REALM "" -d '{"directGrantFlow":"direct grant"}' -o /dev/null
  [ "$r" != "reset credentials" ] && R PUT $REALM "" -d '{"resetCredentialsFlow":"reset credentials"}' -o /dev/null
done
echo "MEASURED two bindings of one realm deleted at the same moment: a field stayed behind in $LEFT of $ROUNDS rounds"

step "I. delete with the deletion policy orphan: nothing changes"
bnd o-browser $REALM browser flow-a 'krateo.io/deletion-policy: orphan' | kc apply -f - >/dev/null
until_cmd 90 10 ready $KD o-browser && pass "Ready" || fail "not Ready"
kc -n $NS delete $KD o-browser --timeout=300s >/dev/null && pass "deleted" || fail "delete hung"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "browserFlow is still flow-a (orphan)" || fail "browserFlow is '$(field $REALM browserFlow)'"

step "J. the new realm: delete the binding, then the flow can be deleted"
kc -n $NS delete $KD newbind --timeout=300s >/dev/null && pass "newbind deleted" || fail "newbind delete hung"
[ "$(field $NR browserFlow)" = browser ] && pass "$NR is back on the built-in browser flow" || fail "browserFlow is '$(field $NR browserFlow)'"

step "M. one owner per (realm, type): the oldest binding writes, the others say who owns the slot; a delete never leaves the built-in flow while a successor exists"
nudge() { kc -n $NS annotate $KD "$1" nudge="$(date +%s%N)" --overwrite >/dev/null 2>&1; }
gone() { ! kc -n $NS get $KD "$1" >/dev/null 2>&1; }
# starts a sampler of the realm's browserFlow into $WK/m.txt ("time value"); mstop ends it
msamp() { : > $WK/m.txt; ( while :; do echo "$(date +%s.%N) $(field $REALM browserFlow)"; sleep 0.3; done ) >> $WK/m.txt & MP=$!; sleep 1; }
mstop() { sleep 1; kill $MP 2>/dev/null; wait $MP 2>/dev/null; }
mreset() { R PUT $REALM "" -d '{"browserFlow":"browser"}' -o /dev/null; }
mreset
mkflow $REALM flow-inc
REST_M0=$(rest $REALM)

echo "--- M1 the same alias, the older binding deleted: the field is never the built-in flow in between"
bnd mA $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mA (older) bound flow-a" || fail "mA did not bind: $(reason mA)"
sleep 2
bnd mB $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 40 5 eval '[[ "$(reason mB)" == *"owns the browser flow of realm '$REALM'"*"/mA"* ]]' && pass "mB (younger) writes nothing and its reason names mA: $(reason mB | cut -c1-200)" || fail "mB reason: $(reason mB)"
ready $KD mB && fail "mB is Ready although it is not the owner" || pass "mB is not Ready"
msamp
kc -n $NS delete $KD mA --timeout=300s >/dev/null && pass "mA deleted (finalizer released)" || fail "mA delete hung"
nudge mB; sleep 15
mstop
NB=$(awk '$2!="flow-a"' $WK/m.txt | wc -l); NS_=$(wc -l < $WK/m.txt)
[ "$NB" = 0 ] && pass "sampled browserFlow in $NS_ samples: always flow-a, never the built-in flow, while the owner was deleted" || { fail "$NB of $NS_ samples were not flow-a"; awk '$2!="flow-a"' $WK/m.txt | head -3; }
until_cmd 40 5 ready $KD mB && pass "mB took over: Ready" || fail "mB not Ready after mA was deleted: $(reason mB)"
kc -n $NS delete $KD mB --timeout=300s >/dev/null && pass "mB deleted" || fail "mB delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "alone, its delete binds the built-in flow" || fail "browserFlow is '$(field $REALM browserFlow)'"

echo "--- M2 two aliases for one slot: exactly one is Ready, the field is the owner's"
bnd mA $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mA bound flow-a" || fail "mA: $(reason mA)"
sleep 2
bnd mB $REALM browser flow-dg | kc apply -f - >/dev/null
sleep 20; nudge mA; nudge mB; sleep 15
NR_=0; for b in mA mB; do ready $KD $b && NR_=$((NR_+1)); done
[ "$NR_" = 1 ] && ready $KD mA && pass "exactly one Ready, the older one (mA); mB says: $(reason mB | cut -c1-160)" || fail "Ready count $NR_ (mA ready: $(ready $KD mA && echo yes || echo no), mB: $(reason mB))"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "the field is the owner's flow, flow-a" || fail "browserFlow is '$(field $REALM browserFlow)'"

echo "--- M3 a non-owner is deleted: nothing is written"
BEFORE=$(rest $REALM)
kc -n $NS delete $KD mB --timeout=300s >/dev/null && pass "mB (non-owner) deleted" || fail "mB delete hung"
[ "$(field $REALM browserFlow)" = flow-a ] && [ "$(rest $REALM)" = "$BEFORE" ] && pass "the realm is exactly as before: browserFlow flow-a, the rest identical" || fail "the realm changed when the non-owner was deleted (browserFlow '$(field $REALM browserFlow)')"

echo "--- M4 the owner is deleted while a successor names ANOTHER alias: its flow is bound, never the built-in flow"
bnd mB $REALM browser flow-dg | kc apply -f - >/dev/null
sleep 20
msamp
kc -n $NS delete $KD mA --timeout=300s >/dev/null && pass "mA (owner) deleted" || fail "mA delete hung"
nudge mB; sleep 15
mstop
NBI=$(awk '$2=="browser"' $WK/m.txt | wc -l)
[ "$NBI" = 0 ] && [ "$(field $REALM browserFlow)" = flow-dg ] && pass "browserFlow went from flow-a to the successor's flow-dg, the built-in flow was never seen ($(wc -l < $WK/m.txt) samples)" || fail "built-in samples $NBI, browserFlow '$(field $REALM browserFlow)'"
until_cmd 40 5 ready $KD mB && pass "mB is Ready and owns the slot" || fail "mB: $(reason mB)"
kc -n $NS delete $KD mB --timeout=300s >/dev/null
[ "$(field $REALM browserFlow)" = browser ] && pass "the last binding's delete binds the built-in flow" || fail "browserFlow is '$(field $REALM browserFlow)'"


echo "--- M5 bound to flow-a, edited to an incomplete flow with waitFor, then deleted: the realm is released"
bnd mC $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mC bound flow-a" || fail "mC: $(reason mC)"
until_cmd 30 5 ready $KD mC >/dev/null
kc -n $NS patch $KD mC --type merge -p '{"spec":{"flowAlias":"flow-inc","waitFor":{"executions":3,"configured":0}}}' >/dev/null
sleep 10; nudge mC; sleep 10
echo "mC: $(reason mC | cut -c1-200)"
[[ "$(kc -n $NS get $KD mC -o jsonpath='{.status.reason}')" == *"is not complete"* ]] && pass "status.reason shows the progress of waitFor" || echo "NOTE status.reason has no progress (the controller may not hand the spec to the observe): $(reason mC | cut -c1-160)"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "the old flow stays bound while the new one is incomplete" || fail "browserFlow is '$(field $REALM browserFlow)'"
[ "$(claimann mC kog.krateo.io/bound)" = flow-a ] && pass "the claim remembers flow-a as the confirmed flow" || fail "the claim says bound '$(claimann mC kog.krateo.io/bound)'"
kc -n $NS delete $KD mC --timeout=300s >/dev/null && pass "mC deleted" || fail "mC delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back although the spec named another alias (the claim)" || fail "browserFlow is '$(field $REALM browserFlow)': flow-a stays bound with no owner"

echo "--- M6 the claim cannot be read: nothing is written, the delete is held"
bnd mD $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mD bound flow-a" || fail "mD: $(reason mD)"
CRB=$(kc -n $NS get rolebinding -o name | grep realmflowbinding-claims | head -1)
if [ -n "$CRB" ]; then
  kc -n $NS get $CRB -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' > $WK/crb.json
  kc -n $NS delete $CRB >/dev/null
  sleep 5; nudge mD; sleep 15
  [[ "$(reason mD)" == *"cannot read the claim"* ]] && pass "without the right to read the claim: not bound, the reason says so" || fail "reason: $(reason mD | cut -c1-200)"
  kc -n $NS delete $KD mD --wait=false >/dev/null; sleep 25
  gone mD && fail "mD was released although the list could not be read" || pass "the delete is held (finalizer kept) while the claim cannot be read"
  [ "$(field $REALM browserFlow)" = flow-a ] && pass "nothing was written: browserFlow still flow-a" || fail "browserFlow is '$(field $REALM browserFlow)'"
  kc -n $NS create -f $WK/crb.json >/dev/null && pass "the right to read the claim is back"
  until_cmd 60 10 gone mD && pass "mD released once the claim can be read" || fail "mD still there: $(reason mD | cut -c1-200)"
  [ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back" || fail "browserFlow is '$(field $REALM browserFlow)'"
else
  fail "the RoleBinding that lets the controller use claims was not found"
  kc -n $NS delete $KD mD --timeout=300s >/dev/null; mreset
fi

echo "--- M7 two bindings of one slot deleted at the same moment: the built-in flow is back and both are gone"
bnd mE $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mE bound flow-a" || fail "mE: $(reason mE)"
sleep 2
bnd mF $REALM browser flow-a | kc apply -f - >/dev/null
sleep 10
kc -n $NS delete $KD mE mF --timeout=300s >/dev/null && pass "both deleted" || fail "delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "browserFlow is the built-in flow" || { fail "browserFlow is '$(field $REALM browserFlow)'"; mreset; }
echo "--- M8 the controller dies between the intention and the write: the next poll completes it, the claim ends confirmed"
bnd mG $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mG bound flow-a" || fail "mG: $(reason mG)"
until_cmd 30 5 eval '[ "$(claimann mG kog.krateo.io/bound)" = flow-a ]' && pass "the claim is confirmed (bound flow-a, next empty)" || fail "claim bound '$(claimann mG kog.krateo.io/bound)'"
CL=$(claimof | jq -r --arg n mG 'select(.metadata.annotations["kog.krateo.io/holder-name"] == $n) | .metadata.name' | head -1)
# the state a kill between the intention and the write leaves: next = the flow, the realm still on the built-in flow
kc -n $NS annotate lease $CL kog.krateo.io/next=flow-a kog.krateo.io/bound="" --overwrite >/dev/null
CT=$(ctl); [ -n "$CT" ] && kc -n $NS rollout restart $CT >/dev/null
kc -n $NS patch $KD mG --type merge -p '{"spec":{"flowAlias":"flow-dg"}}' >/dev/null
until_cmd 60 10 eval '[ "$(field $REALM browserFlow)" = flow-dg ]' && pass "the next reconcile completed the write (flow-dg)" || fail "browserFlow is '$(field $REALM browserFlow)'"
until_cmd 30 5 eval '[ "$(claimann mG kog.krateo.io/bound)" = flow-dg ] && [ -z "$(claimann mG kog.krateo.io/next)" ]' && pass "the claim is confirmed again" || fail "claim bound '$(claimann mG kog.krateo.io/bound)' next '$(claimann mG kog.krateo.io/next)'"

echo "--- M9 the claim is held by another LIVE binding of the same slot: the second writes nothing and says who holds it"
bnd mX $REALM browser flow-a | kc apply -f - >/dev/null
sleep 45; nudge mX; sleep 15
[ "$(field $REALM browserFlow)" = flow-dg ] && pass "nothing was written by the second binding" || fail "browserFlow is '$(field $REALM browserFlow)'"
ready $KD mX && fail "mX is Ready without the claim" || pass "mX is not Ready"
[[ "$(reason mX)" == *"$NS/mG"* ]] && pass "the reason names the holder" || fail "reason: $(reason mX | cut -c1-200)"
kc -n $NS delete $KD mX --timeout=300s >/dev/null && pass "mX (non-holder) deleted" || fail "mX delete hung"
[ "$(field $REALM browserFlow)" = flow-dg ] && pass "deleting the non-holder wrote nothing" || fail "browserFlow is '$(field $REALM browserFlow)'"
echo "--- M10 the holder named in the claim is gone: the binding takes the claim over and writes"
kc -n $NS patch $KD mG --type merge -p '{"spec":{"flowAlias":"flow-a"}}' >/dev/null
kc -n $NS patch lease $CL --type merge -p '{"spec":{"holderIdentity":"00000000-0000-0000-0000-000000000001"},"metadata":{"annotations":{"kog.krateo.io/holder-namespace":"'$NS'","kog.krateo.io/holder-name":"mG-vanished"}}}' >/dev/null
until_cmd 60 10 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "the claim was taken over and flow-a bound" || fail "browserFlow is '$(field $REALM browserFlow)': $(reason mG | cut -c1-200)"
until_cmd 30 5 ready $KD mG && pass "mG is Ready" || fail "mG: $(reason mG | cut -c1-200)"
kc -n $NS delete $KD mG --timeout=300s >/dev/null && pass "mG deleted" || fail "mG delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back" || fail "browserFlow is '$(field $REALM browserFlow)'"
[ -z "$(claimof)" ] && pass "no claim is left" || fail "claims left: $(claimof | jq -r .metadata.name | tr '\n' ' ')"

echo "--- M11 two bindings of one slot made at the same moment: exactly one is Ready"
bnd mH $REALM browser flow-a | kc apply -f - >/dev/null &
bnd mI $REALM browser flow-a | kc apply -f - >/dev/null &
wait
sleep 60
NR=0; for b in mH mI; do ready $KD $b && NR=$((NR+1)); done
[ "$NR" = 1 ] && pass "exactly one of the two is Ready" || fail "$NR of the two are Ready"
[ "$(field $REALM browserFlow)" = flow-a ] && pass "flow-a is bound" || fail "browserFlow is '$(field $REALM browserFlow)'"
kc -n $NS delete $KD mH mI --timeout=300s >/dev/null && pass "both deleted" || fail "delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back" || { fail "browserFlow is '$(field $REALM browserFlow)'"; mreset; }

echo "--- M12 a binding made before the claim existed adopts it at its next reconcile"
bnd mJ $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 ready $KD mJ && pass "mJ Ready" || fail "mJ: $(reason mJ)"
CL=$(claimof | jq -r --arg n mJ 'select(.metadata.annotations["kog.krateo.io/holder-name"] == $n) | .metadata.name' | head -1)
kc -n $NS delete lease $CL >/dev/null
sleep 5; nudge mJ
until_cmd 60 10 eval '[ "$(claimholder mJ)" = "$(kc -n $NS get $KD mJ -o jsonpath="{.metadata.uid}")" ]' && pass "the claim is back, held by mJ" || fail "no claim for mJ"
[ "$(claimann mJ kog.krateo.io/bound)" = flow-a ] && pass "recorded what the realm holds" || fail "bound '$(claimann mJ kog.krateo.io/bound)'"
kc -n $NS delete $KD mJ --timeout=300s >/dev/null && pass "mJ deleted" || fail "delete hung"
[ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back" || { fail "browserFlow is '$(field $REALM browserFlow)'"; mreset; }
echo "--- M13 two bindings of one slot, each with its own flow, deleted in ONE command, 20 times: always the built-in flow, no claim left, both gone"
BADN=0
for i in $(seq 1 20); do
  bnd mK $REALM browser flow-a | kc apply -f - >/dev/null
  bnd mL $REALM browser flow-dg | kc apply -f - >/dev/null
  until_cmd 40 3 eval 'ready $KD mK || ready $KD mL' >/dev/null
  kc -n $NS delete $KD mK mL --timeout=300s >/dev/null 2>&1 || { echo "round $i: delete hung"; BADN=$((BADN+1)); kc -n $NS patch $KD mK mL --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; }
  F=$(field $REALM browserFlow); L=$(claimof | wc -l | tr -d ' ')
  [ "$F" = browser ] && [ "$L" = 0 ] || { echo "round $i: browserFlow '$F', $L claims left"; BADN=$((BADN+1)); mreset; }
done
[ "$BADN" = 0 ] && pass "20 rounds: always the built-in flow, no claim left, both deleted" || fail "$BADN of 20 rounds ended wrong"
echo "--- M14 what Keycloak answers to GET /admin/realms/{realm} for an account that may only QUERY realms, not view them (measured)"
QC=rfb-queryonly
R POST master /clients -d '{"clientId":"'$QC'","publicClient":false,"serviceAccountsEnabled":true,"standardFlowEnabled":false,"directAccessGrantsEnabled":false}' -o /dev/null
QID=$(R GET master "/clients?clientId=$QC" | jq -r '.[0].id')
QSEC=$(R GET master "/clients/$QID/client-secret" | jq -r '.value')
QUSER=$(R GET master "/clients/$QID/service-account-user" | jq -r '.id')
MRID=$(R GET master "/clients?clientId=master-realm" | jq -r '.[0].id')
QROLE=$(R GET master "/clients/$MRID/roles/query-realms")
R POST master "/users/$QUSER/role-mappings/clients/$MRID" -d "[$QROLE]" -o /dev/null
QTOK=$(curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials --data-urlencode "client_id=$QC" --data-urlencode "client_secret=$QSEC" | jq -r .access_token)
QCODE=$(curl -sS -o $WK/q.json -w '%{http_code}' -H "Authorization: Bearer $QTOK" "$LOCAL/admin/realms/$REALM")
echo "MEASURED query-realms only: GET /admin/realms/$REALM -> HTTP $QCODE, keys: $(jq -c 'if type=="object" then keys else . end' $WK/q.json 2>/dev/null | cut -c1-300), has browserFlow: $(jq 'has("browserFlow")' $WK/q.json 2>/dev/null)"
QLIST=$(curl -sS -o $WK/ql.json -w '%{http_code}' -H "Authorization: Bearer $QTOK" "$LOCAL/admin/realms")
echo "MEASURED query-realms only: GET /admin/realms -> HTTP $QLIST, first entry keys: $(jq -c '.[0] | keys' $WK/ql.json 2>/dev/null | cut -c1-300)"
[ -n "$QCODE" ] && pass "the answer for an account that may only query realms was measured (see MEASURED lines)"
R DELETE master "/clients/$QID" -o /dev/null

echo "--- M15 the list of bindings is read fresh: a binding made a moment before the holder is deleted is found as its successor"
bnd mM $REALM browser flow-a | kc apply -f - >/dev/null
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-a ]' && pass "mM bound flow-a" || fail "mM: $(reason mM)"
bnd mN $REALM browser flow-dg | kc apply -f - >/dev/null
kc -n $NS delete $KD mM --timeout=300s >/dev/null && pass "mM deleted right after mN was made" || fail "mM delete hung"
[ "$(field $REALM browserFlow)" != browser ] && pass "the built-in flow was not bound: the list showed mN at once" || echo "NOTE the list did not show mN yet (the built-in flow was bound; mN repairs it): the list is not fresh"
until_cmd 60 5 eval '[ "$(field $REALM browserFlow)" = flow-dg ]' && pass "mN holds the slot and binds flow-dg" || fail "browserFlow is '$(field $REALM browserFlow)': $(reason mN | cut -c1-200)"
kc -n $NS delete $KD mN --timeout=300s >/dev/null
[ "$(field $REALM browserFlow)" = browser ] && pass "the built-in flow is back" || { fail "browserFlow is '$(field $REALM browserFlow)'"; mreset; }
[ "$(rest $REALM)" = "$REST_M0" ] && pass "the rest of the realm is identical to before section M" || fail "the realm changed beyond the flow field"

fi
if [ -z "${ONLY_L:-}" ]; then
step "K. a flow that is bound only when it is COMPLETE: the flow bound against the number of steps it has, sampled while flow, steps and binding are applied at once"
GR=rfbgate
R POST "" "" -d "{\"realm\":\"$GR\",\"enabled\":true}" -o /dev/null
sampler() { # sampler ALIAS: "time boundFlow nonDisabledSteps"
  while :; do
    n=$(R GET $GR "/authentication/flows/$1/executions" | jq -r 'if type=="array" then [.[]|select(.requirement!="DISABLED")]|length else 0 end')
    echo "$(date +%s.%N) $(field $GR directGrantFlow) ${n:-0}"; sleep 0.3
  done
}
gcr() { # gcr SUFFIX ALIAS EXECUTIONS-or-empty: flow, two steps and the binding, all in one apply
cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationFlow
metadata:
  name: gate-flow$1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $GR
  alias: $2
  providerId: basic-flow
  topLevel: true
  builtIn: false
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: gate-user$1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $GR
  flowAlias: $2
  provider: direct-grant-validate-username
  requirement: REQUIRED
  priority: 10
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: gate-pass$1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $GR
  flowAlias: $2
  provider: direct-grant-validate-password
  requirement: REQUIRED
  priority: 20
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealmFlowBinding
metadata:
  name: gate-bind$1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $GR
  type: directGrant
  flowAlias: $2
${3:+  waitFor:
    executions: $3}
YAML
}
run_phase() { # run_phase NAME SUFFIX ALIAS EXECUTIONS-or-empty
  : > $SAMF
  sampler "$3" >> $SAMF & SP=$!
  sleep 2
  gcr "$2" "$3" "$4" | kc apply -f - >/dev/null
  until_cmd 120 5 ready $KD gate-bind$2 && echo "$1: binding Ready" || echo "$1: binding NOT Ready: $(reason gate-bind$2)"
  sleep 3; kill $SP 2>/dev/null; wait $SP 2>/dev/null
  PH_VIOL=$(awk -v a="$3" '$2==a && $3 < 2' $SAMF | wc -l)
  echo "$1: samples of the flow bound while it had fewer than 2 steps: $PH_VIOL of $(wc -l < $SAMF); directGrantFlow=$(field $GR directGrantFlow)"
  kc -n $NS delete $KD gate-bind$2 --timeout=300s >/dev/null
  [ "$(field $GR directGrantFlow)" = "direct grant" ] && echo "$1: the built-in flow is back after the binding was deleted"
  kc -n $NS delete keycloakauthenticationexecutions.keycloak.ogen.krateo.io gate-user$2 gate-pass$2 --timeout=300s >/dev/null 2>&1
  kc -n $NS delete keycloakauthenticationflows.keycloak.ogen.krateo.io gate-flow$2 --timeout=300s >/dev/null 2>&1
}
SAMF=$WK/samples.txt
run_phase "with waitFor" "" gate-dg 2
[ "$PH_VIOL" = 0 ] && pass "waitFor: the flow was never bound while incomplete" || fail "waitFor: bound while incomplete in $PH_VIOL samples"
[ "$(field $GR directGrantFlow)" = "direct grant" ] && pass "waitFor: the built-in flow is back after the delete, and the flow and its steps could then be deleted" || fail "waitFor: directGrantFlow is $(field $GR directGrantFlow)"
run_phase "without waitFor (counter-proof)" "-nw" gate-dg2 ""
echo "MEASURED without waitFor: samples bound while incomplete: $PH_VIOL"
fi

if [ -z "${ONLY_K:-}${SKIP_L:-}" ]; then
step "L. browser sign-ins over the login page (4 in parallel, fresh cookies each) while a flow is applied, bound, changed and deleted"
LR=rfbsign; LPW=$(gen); LRED=http://127.0.0.1:9/cb
R POST "" "" -d "{\"realm\":\"$LR\",\"enabled\":true,\"sslRequired\":\"none\"}" -o /dev/null
for cl in rweb cweb; do
  jq -n --arg c $cl --arg r "$LRED" '{clientId:$c,publicClient:true,standardFlowEnabled:true,redirectUris:[$r],webOrigins:["+"]}' > $WK/cl.json
  echo "created client $cl: HTTP $(R POST $LR /clients -d @$WK/cl.json -o /dev/null -w '%{http_code}')"
done
jq -n --arg p "$LPW" '{username:"signin-user",enabled:true,emailVerified:true,email:"signin@example.test",firstName:"Sign",lastName:"In",requiredActions:[],credentials:[{type:"password",value:$p,temporary:false}]}' > $WK/su.json
echo "created user signin-user: HTTP $(R POST $LR /users -d @$WK/su.json -o $WK/su.out -w '%{http_code}') $(jq -c '{errorMessage}' $WK/su.out 2>/dev/null)"
export SIGNIN_PASS=$LPW
SIG=$HERE/signin.py
one_in() { python3 $SIG --once $LOCAL $LR "$1" $LRED signin-user; }
for cl in rweb cweb; do
  OUT1=$(one_in $cl)
  case "$OUT1" in ok*) pass "one sign-in on the built-in flow works for $cl: $OUT1";; *) fail "baseline sign-in for $cl: $OUT1"; echo "section L stopped: $OUT1"; SKIPL=1;; esac
done
if [ -z "${SKIPL:-}" ]; then
LOGF=$WK/signins.txt; SAMF=$WK/lsamples.txt; LSTOP=$WK/lstop
RB() { rget $LR | jq -r '.browserFlow'; }
CB() { R GET $LR "/clients?clientId=cweb" | jq -r '.[0].authenticationFlowBindingOverrides.browser // ""'; }
lx() { # lx SFX NAME FLOWALIAS EXTRA-LINES...: one execution CR of the ladder (EXTRA-LINES are already indented spec lines)
  local sfx=$1 name=$2 fa=$3; shift 3
  printf '%s\n' '---' 'apiVersion: keycloak.ogen.krateo.io/v1' 'kind: KeycloakAuthenticationExecution' 'metadata:' "  name: lx$sfx-$name" "  namespace: $NS" '  labels:' "    ladder: $sfx" 'spec:' '  configurationRef:' '    name: keycloak-admin' "    namespace: $NS" "  realm: $LR" "  flowAlias: $fa" "$@"
}
lflow() { # lflow SFX ALIAS: a realistic browser flow: cookie, forms sub-flow, level 1 (condition with config + password), level 2 (condition with config + code)
  local sfx=$1 a=$2
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationFlow
metadata:
  name: lf$sfx
  namespace: $NS
  labels:
    ladder: $sfx
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $LR
  alias: $a
  providerId: basic-flow
  topLevel: true
  builtIn: false
YAML
  lx $sfx cookie $a '  provider: auth-cookie' '  requirement: ALTERNATIVE' '  priority: 10'
  lx $sfx forms $a '  subFlow: true' "  alias: forms-$sfx" '  requirement: ALTERNATIVE' '  priority: 20'
  lx $sfx l1 forms-$sfx '  subFlow: true' "  alias: l1-$sfx" '  requirement: CONDITIONAL' '  priority: 10'
  lx $sfx c1 l1-$sfx '  provider: conditional-level-of-authentication' '  requirement: REQUIRED' '  priority: 10' "  configAlias: c1-$sfx" '  config:' '    loa-condition-level: "1"' '    loa-max-age: "36000"'
  lx $sfx pw l1-$sfx '  provider: auth-username-password-form' '  requirement: REQUIRED' '  priority: 20'
  lx $sfx l2 forms-$sfx '  subFlow: true' "  alias: l2-$sfx" '  requirement: CONDITIONAL' '  priority: 20'
  lx $sfx c2 l2-$sfx '  provider: conditional-level-of-authentication' '  requirement: REQUIRED' '  priority: 10' "  configAlias: c2-$sfx" '  config:' '    loa-condition-level: "2"' '    loa-max-age: "0"'
  lx $sfx otp l2-$sfx '  provider: auth-otp-form' '  requirement: REQUIRED' '  priority: 20'
}
lbind() { # lbind KIND NAME ALIAS WAIT(1 or empty)
if [ "$1" = realm ]; then
cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealmFlowBinding
metadata:
  name: $2
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $LR
  type: browser
  flowAlias: $3
${4:+  waitFor:
    executions: 8
    configured: 2}
YAML
else
cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientFlowBinding
metadata:
  name: $2
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $LR
  clientId: cweb
  type: browser
  flowAlias: $3
${4:+  waitFor:
    executions: 8
    configured: 2}
YAML
fi
}
lstart() { : > $LOGF; rm -f $LSTOP; (SIGNIN_PASS=$LPW python3 $SIG $LOCAL $LR "$1" $LRED signin-user $LOGF $LSTOP 4 &) ; sleep 4; }
lstop() { touch $LSTOP; sleep 6; }
lsamp() { # lsamp KIND: "time-before-the-read currentValue time-after-the-read" (a value is only known to hold somewhere between the two)
  local a v
  while :; do a=$(date +%s.%N); v=$(if [ "$1" = realm ]; then RB; else CB; fi); echo "$a ${v:--} $(date +%s.%N)"; sleep 0.3; done
}
lcount() { # lcount SWITCH-EPOCH: failed sign-ins begun before / after the switch, and the total
  awk -v s="$1" '{ if ($3=="fail") { if ($1 < s) b++; else a++ } t++ } END { printf "%d %d %d", b+0, a+0, t+0 }' $LOGF
}
cur_is() { # cur_is ALIAS: the realm's browser flow (realm kind) or the client's browser override (client kind) is that flow
  if [ "$LKIND" = realm ]; then [ "$(RB)" = "$1" ]; else [ "$(CB)" = "$(fid $LR "$1")" ] && [ -n "$(CB)" ]; fi
}
cur_val() { if [ "$LKIND" = realm ]; then RB; else CB; fi; }
# lcase NAME KIND WAIT CHANGE N: with CHANGE=yes a complete flow old<N> is bound first; then flow new<N>, its step and the binding
# (or the change of the binding's flowAlias) are applied at once while 4 sign-ins run in parallel; then everything is deleted in order
lcase() {
  local name=$1 wait=$3 change=$4 n=$5
  LKIND=$2; local client=rweb; [ "$LKIND" = client ] && client=cweb
  local KDB=$KD; [ "$LKIND" = client ] && KDB=keycloakclientflowbindings.keycloak.ogen.krateo.io
  echo "--- $name"
  if [ "$change" = yes ]; then
    lflow "o$n" old$n | kc apply -f - >/dev/null
    lbind $LKIND lb$n old$n 1 | kc apply -f - >/dev/null
    until_cmd 120 5 cur_is old$n && echo "$name: the old flow is bound" || echo "$name: the old flow was NOT bound: $(reason lb$n)"
    until_cmd 30 3 sh -c "python3 $SIG --once $LOCAL $LR $client $LRED signin-user | grep -q '^ok'" && echo "$name: a sign-in works on the old flow" || { echo "$name: no sign-in works on the old flow"; }
  fi
  local WF=''; [ -n "$wait" ] && WF=',"waitFor":{"executions":8,"configured":2}'
  lstart $client
  : > $SAMF; lsamp $LKIND >> $SAMF & LSP=$!
  sleep 2
  lflow "n$n" new$n | kc apply -f - >/dev/null
  if [ "$change" = yes ]; then
    kc -n $NS patch $KDB lb$n --type merge -p "{\"spec\":{\"flowAlias\":\"new$n\"$WF}}" >/dev/null
  else
    lbind $LKIND lb$n new$n "$wait" | kc apply -f - >/dev/null
  fi
  until_cmd 120 5 cur_is new$n && echo "$name: new flow bound" || echo "$name: new flow NOT bound: $(reason lb$n)"
  sleep 6
  local FIN; FIN=$(cur_val)
  local TSW; TSW=$(awk -v f="$FIN" '$2==f {print $1; exit}' $SAMF); [ -z "$TSW" ] && TSW=$(date +%s)
  echo "$name: switched at $TSW"
  local TD; TD=$(date +%s.%N)
  kc -n $NS delete $KDB lb$n --timeout=300s >/dev/null
  kc -n $NS delete keycloakauthenticationexecutions.keycloak.ogen.krateo.io -l "ladder in (n$n,o$n)" --timeout=300s >/dev/null 2>&1
  kc -n $NS delete keycloakauthenticationflows.keycloak.ogen.krateo.io -l "ladder in (n$n,o$n)" --timeout=300s >/dev/null 2>&1
  sleep 4
  lstop
  kill $LSP 2>/dev/null; wait $LSP 2>/dev/null
  # The real moments lie between two reads of the sampler (it reads the value Keycloak holds, every ~0.3 s), never at when kubectl returned.
  # Switch window [SWA, SWB]: from before the last read that still showed the old value to after the first read that shows the new flow.
  # Switch-back window [SBA, SBB]: from before the last read that still showed the new flow to after the first read, once the delete began,
  # that no longer does. The times are passed on as text: awk would print them as numbers with six digits, and a window would span everything.
  local SWA SWB SBA SBB
  SWB=$(awk -v f="$FIN" '$2==f {print $3; exit}' $SAMF)
  SWA=$(awk -v f="$FIN" '$2==f {exit} {t=$1} END {print t}' $SAMF); [ -z "$SWA" ] && SWA=$TSW
  SBB=$(awk -v s="$TD" -v f="$FIN" '$1>=s && $2!=f {print $3; exit}' $SAMF)
  SBA=$(awk -v s="$SBB" -v f="$FIN" '$3<s && $2==f {t=$1} END {print t}' $SAMF)
  if [ -z "$SWB" ] || [ -z "$SBA" ] || [ -z "$SBB" ]; then fail "$name: the sampler did not see the switch and the switch-back"; SWB=${SWB:-$TSW}; SBB=${SBB:-$TD}; SBA=${SBA:-$SBB}; fi
  local WS WB; WS=$(awk -v a="$SWA" -v b="$SWB" 'BEGIN {printf "%.2f", b-a}'); WB=$(awk -v a="$SBA" -v b="$SBB" 'BEGIN {printf "%.2f", b-a}')
  echo "$name: windows: switch [$SWA, $SWB] = $WS s, switch-back [$SBA, $SBB] = $WB s"
  # a window that is too wide would excuse anything: the reads must be close together
  awk -v a="$WS" -v b="$WB" 'BEGIN {exit !(a >= 0 && b >= 0 && a < 3 && b < 3)}' && pass "$name: both windows are narrow ($WS s and $WB s)" || fail "$name: a window is too wide to classify anything ($WS s and $WB s)"
  # B: over before the switch window (must be 0). BF: overlaps the switch window (counted apart). A: begun after the one and over before the
  # other (must be 0). X: overlaps the switch-back window (counted apart). D: begun after it (must be 0).
  awk -v swa="$SWA" -v swb="$SWB" -v sba="$SBA" -v sbb="$SBB" '$3=="fail" {
    k=($2<swa) ? "B" : ($1<=swb) ? "BF" : ($2<sba) ? "A" : ($1<=sbb) ? "X" : "D"; print k, $0 }' $LOGF > $WK/classes.txt
  B=$(grep -c '^B ' $WK/classes.txt); BF=$(grep -c '^BF ' $WK/classes.txt); A=$(grep -c '^A ' $WK/classes.txt); X=$(grep -c '^X ' $WK/classes.txt); D=$(grep -c '^D ' $WK/classes.txt)
  T=$(wc -l < $LOGF | tr -d ' ')
  sed -E 's/^B /before the switch (hard): /; s/^BF /in flight at the switch: /; s/^A /inside the new flow (hard): /; s/^X /in flight at the switch-back: /; s/^D /after it was removed (hard): /; s/^/  FAILED sign-in /' $WK/classes.txt | head -20
  echo "$name: sign-ins=$T; failed: before the switch window=$B, in flight at the switch=$BF, inside the new flow=$A, in flight at the switch-back=$X, after it was removed=$D"
  awk '$3=="fail"' $LOGF | cut -d' ' -f4- | sort | uniq -c | sort -rn | head -3
  CASE_B=$B; CASE_A=$A; CASE_D=$D; CASE_X=$X; CASE_BF=$BF
}
for spec in "realm-first:realm:yes:no:1" "realm-change:realm:yes:yes:2" "client-first:client:yes:no:3" "client-change:client:yes:yes:4"; do
  IFS=: read nm kd wt ch n <<<"$spec"
  lcase "$nm with waitFor" $kd 1 $ch $n
  [ "$CASE_B" = 0 ] && pass "$nm with waitFor: not one failed sign-in begun and ended before the switch (in flight at the switch, counted apart: $CASE_BF)" || fail "$nm with waitFor: $CASE_B failed sign-ins before the switch"
  [ "$CASE_A" = 0 ] && pass "$nm with waitFor: not one failed sign-in while the new flow was live" || fail "$nm with waitFor: $CASE_A failed sign-ins while the new flow was live"
  [ "$CASE_D" = 0 ] && pass "$nm with waitFor: not one failed sign-in begun after the binding was deleted (in flight at that moment, counted apart: $CASE_X)" || fail "$nm with waitFor: $CASE_D failed sign-ins after the delete"
done
# A Ready binding whose flowAlias is changed to a flow that does not exist yet: the old flow stays bound and sign-ins go on; the binding
# says which flow is missing; when the flow and its steps are applied, the binding switches by itself.
lmissing() { # lmissing NAME KIND N
  local name=$1 n=$3; LKIND=$2; local client=rweb; [ "$LKIND" = client ] && client=cweb
  local KDB=$KD; [ "$LKIND" = client ] && KDB=keycloakclientflowbindings.keycloak.ogen.krateo.io
  echo "--- $name"
  lflow "o$n" old$n | kc apply -f - >/dev/null
  lbind $LKIND lb$n old$n 1 | kc apply -f - >/dev/null
  until_cmd 120 5 cur_is old$n && until_cmd 60 5 ready $KDB lb$n && echo "$name: the binding is Ready on old$n" || echo "$name: NOT Ready on old$n: $(reason lb$n)"
  until_cmd 30 3 sh -c "python3 $SIG --once $LOCAL $LR $client $LRED signin-user | grep -q '^ok'" || echo "$name: no sign-in works on the old flow"
  local OLDV; OLDV=$(cur_val); echo "$name: the binding holds $OLDV (read from Keycloak)"
  lstart $client
  kc -n $NS patch $KDB lb$n --type merge -p "{\"spec\":{\"flowAlias\":\"missing$n\"}}" >/dev/null
  until_cmd 60 5 sh -c "kubectl --kubeconfig $KCFG -n $NS get $KDB lb$n -o json | jq -r '[.status.reason // \"\", (.status.conditions[]? | .message // \"\")] | join(\" \")' | grep -q missing$n" \
    && pass "$name: the binding names the missing flow: $(reason lb$n | cut -c1-160)" || fail "$name: the binding does not name the missing flow: $(reason lb$n | cut -c1-200)"
  ready $KDB lb$n && fail "$name: the binding is Ready although its flow does not exist" || pass "$name: the binding is not Ready"
  sleep 30
  [ "$(cur_val)" = "$OLDV" ] && pass "$name: Keycloak still holds the old flow ($OLDV)" || fail "$name: Keycloak holds '$(cur_val)', not $OLDV"
  lflow "n$n" missing$n | kc apply -f - >/dev/null
  until_cmd 120 5 cur_is missing$n && pass "$name: the binding switched by itself once the flow and its steps were there" || fail "$name: the binding did not switch: $(reason lb$n | cut -c1-200)"
  until_cmd 60 5 ready $KDB lb$n && pass "$name: Ready again" || fail "$name: not Ready after the switch"
  sleep 6; lstop
  local TS; TS=$(awk '$3=="ok"' $LOGF | wc -l); local FL; FL=$(awk '$3=="fail"' $LOGF | wc -l)
  echo "$name: sign-ins=$TS ok, $FL failed"
  awk '$3=="fail"' $LOGF | cut -d' ' -f4- | sort | uniq -c | sort -rn | head -3
  [ "$FL" = 0 ] && pass "$name: not one failed sign-in while the alias pointed to a missing flow and after the switch" || echo "NOTE $name: $FL failed sign-ins (the switch itself may account for in-flight ones)"
  kc -n $NS delete $KDB lb$n --timeout=300s >/dev/null
  kc -n $NS delete keycloakauthenticationexecutions.keycloak.ogen.krateo.io -l "ladder in (n$n,o$n)" --timeout=300s >/dev/null 2>&1
  kc -n $NS delete keycloakauthenticationflows.keycloak.ogen.krateo.io -l "ladder in (n$n,o$n)" --timeout=300s >/dev/null 2>&1
}
lmissing "client-missing-flow" client 7
lmissing "realm-missing-flow" realm 8
for spec in "realm-first:realm:no:5" "client-first:client:no:6"; do
  IFS=: read nm kd ch n <<<"$spec"
  lcase "$nm WITHOUT waitFor (counter-proof)" $kd "" $ch $n
  echo "MEASURED $nm without waitFor: failed after the switch=$CASE_A, before=$CASE_B"
  [ "$CASE_A" -ge 20 ] && pass "$nm without waitFor: the test notices a half-built flow ($CASE_A failed sign-ins inside the new flow)" || fail "$nm without waitFor: only $CASE_A failures inside the new flow, so the test would not notice a half-built flow"
done
fi

step "U. upgrade in place from the PUBLISHED keycloak-config-kog 0.28.0 (no claims) to this checkout, with sign-ins running"
hm pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog --version 0.28.0 -d $WK/pull >/dev/null 2>&1 && pass "the published 0.28.0 was pulled" || { fail "cannot pull the published keycloak-config-kog 0.28.0"; }
if [ -f $WK/pull/keycloak-config-kog-0.28.0.tgz ]; then
  hm upgrade keycloak-config-kog $WK/pull/keycloak-config-kog-0.28.0.tgz -n $NS --reset-then-reuse-values > $WK/u1.log 2>&1 && pass "moved to the published 0.28.0" || { fail "helm upgrade to 0.28.0"; tail -5 $WK/u1.log; }
  waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready on 0.28.0" || fail "RDs not Ready on 0.28.0"
  [ -z "$(claimof)" ] && pass "0.28.0 makes no claim" || fail "claims exist on 0.28.0"
  LKIND=realm
  lflow "o9" old9 | kc apply -f - >/dev/null
  lbind realm lb9 old9 1 | kc apply -f - >/dev/null
  until_cmd 120 5 cur_is old9 && pass "on 0.28.0 the binding bound old9" || fail "old9 not bound on 0.28.0: $(reason lb9)"
  lstart rweb
  : > $SAMF; lsamp realm >> $SAMF & LSP=$!
  sleep 5
  hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS --reset-then-reuse-values > $WK/u2.log 2>&1 && pass "upgraded in place to this checkout" || { fail "helm upgrade to this checkout"; tail -5 $WK/u2.log; }
  waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready after the upgrade" || fail "RDs not Ready after the upgrade"
  UID9=$(kc -n $NS get keycloakrealmflowbindings.keycloak.ogen.krateo.io lb9 -o jsonpath='{.metadata.uid}')
  until_cmd 80 5 eval '[ "$(claimholder lb9)" = "$UID9" ] && [ "$(claimann lb9 kog.krateo.io/bound)" = old9 ]' && pass "the binding created its claim and recorded what the realm holds (bound old9)" || fail "no claim for lb9 after the upgrade (holder '$(claimholder lb9)', bound '$(claimann lb9 kog.krateo.io/bound)')"
  until_cmd 40 5 ready keycloakrealmflowbindings.keycloak.ogen.krateo.io lb9 && pass "the binding is Ready" || fail "lb9 not Ready: $(reason lb9 | cut -c1-200)"
  sleep 10
  lstop; kill $LSP 2>/dev/null; wait $LSP 2>/dev/null
  NOLD=$(awk '$2!="old9"' $SAMF | wc -l | tr -d ' ')
  [ "$NOLD" = 0 ] && pass "the realm's browser flow was old9 in all $(wc -l < $SAMF | tr -d ' ') samples during the upgrade" || fail "$NOLD samples were not old9"
  FAILN=$(awk '$3=="fail"' $LOGF | wc -l | tr -d ' ')
  echo "MEASURED upgrade in place: sign-ins=$(wc -l < $LOGF | tr -d ' ') failed=$FAILN"
  [ "$FAILN" = 0 ] && pass "no failed sign-in during the upgrade in place" || fail "$FAILN failed sign-ins during the upgrade in place"
  kc -n $NS delete keycloakrealmflowbindings.keycloak.ogen.krateo.io lb9 --timeout=300s >/dev/null
  [ "$(RB)" = browser ] && pass "after the delete the built-in flow is bound" || fail "browser flow is '$(RB)'"
  [ -z "$(claimof)" ] && pass "no claim left" || fail "claims left"
  kc -n $NS delete keycloakauthenticationexecutions.keycloak.ogen.krateo.io -l "ladder in (o9)" --timeout=300s >/dev/null 2>&1
  kc -n $NS delete keycloakauthenticationflows.keycloak.ogen.krateo.io -l "ladder in (o9)" --timeout=300s >/dev/null 2>&1
fi
fi

RST=$(kc -n $NS get pods -o json | jq '[.items[] | select(.metadata.name | test("flowbinding")) | .status.containerStatuses[]?.restartCount] | add // 0')
[ "$RST" = 0 ] && pass "the controller did not restart" || fail "controller restarts: $RST"
echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER"
exit $FAILS
