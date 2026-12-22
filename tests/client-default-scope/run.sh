#!/usr/bin/env bash
# CI proof of KeycloakClientDefaultClientScope, on a throwaway kind cluster with a real Keycloak and the FULL delegation stack
# (snowplow + authn wired into the rest-dynamic-controller, as the delegated kinds need):
#
#   OASGEN_VERSION=1.15.0 KC_CHART_VERSION=0.10.0 tests/client-default-scope/run.sh   # Keycloak 26.8.3 (enforces the Admin API scope)
#   OASGEN_VERSION=1.15.0 KC_CHART_VERSION=0.4.2  tests/client-default-scope/run.sh   # Keycloak 26.6.3 (no kc-admin-api scope)
#
# Every credential is generated inside this script and never printed; tokens are decoded for claims only. Acceptance lines (PASS/FAIL):
#   create       the CR assigns the scope as a DEFAULT scope of an EXISTING client, and the client's other default scopes are unchanged
#   idempotent   re-applying the CR changes nothing
#   drift        the assignment removed by hand is re-added on the next reconcile
#   optional     a scope the client holds as OPTIONAL: what Keycloak does (measured and printed), and the CR's outcome
#   missing      a scope that does not exist, and a client that does not exist: the CR is not Ready, no error loop, other CRs unaffected
#   delete       deleting the CR removes that ONE scope and leaves every other default scope
#   admin-api    (Keycloak >= 26.8.2 only) a service-account client with realm-management view-users: GET /admin/realms/R/users is 401
#                before the CR (no kc-admin-api in the token's scope), 200 after it, and the token's scope and aud carry the scope
#                and the Admin API audience. After the CR is deleted it is 401 again.
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-client-default-scope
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
REALM=dscope
PF_PID=
KD=keycloakclientdefaultclientscope.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-clientdefaultclientscope-controller$'); do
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
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/snowplow-candidate.sh" || exit 1   # the candidate image, when SNOWPLOW_IMAGE_TAR is set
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

step "keycloak-config-kog $KOGV (the clientdefaultclientscope kind only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('clientdefaultclientscope',)))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakclientdefaultclientscopes.keycloak.ogen.krateo.io && pass "KeycloakClientDefaultClientScope CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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

step "configuration"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakClientDefaultClientScopeConfiguration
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

kcurl() { # kcurl METHOD PATH [curl args]: the Admin API under /admin/realms (any realm), status code only on stderr-free output
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"
}
step "realm, clients and scopes, created out of band (the kind only ever touches an EXISTING client)"
kcurl POST "" -d "{\"realm\":\"$REALM\",\"enabled\":true}" -o /dev/null
SVC_SEC=$(gen); APP_SEC=$(gen)
mkclient() { # mkclient CLIENTID SECRET: confidential, service account on; the secret goes in through stdin
  jq -n --arg id "$1" --arg s "$2" '{clientId:$id,publicClient:false,serviceAccountsEnabled:true,standardFlowEnabled:false,secret:$s}' \
    | api POST /clients -d @- -o /dev/null
}
mkclient svc "$SVC_SEC"; mkclient app "$APP_SEC"
cuid() { api GET "/clients?clientId=$1" | jq -r '.[0].id // empty'; }
suid() { api GET "/client-scopes" | jq -r --arg n "$1" '[.[]|select(.name==$n)][0].id // empty'; }
SVCID=$(cuid svc); APPID=$(cuid app)
[ -n "$SVCID" ] && [ -n "$APPID" ] && pass "realm $REALM with clients svc and app" || { fail "clients not created"; exit 1; }
for s in extra-a extra-b extra-opt; do api POST /client-scopes -d "{\"name\":\"$s\",\"protocol\":\"openid-connect\"}" -o /dev/null; done
api PUT "/clients/$APPID/default-client-scopes/$(suid extra-b)" -o /dev/null          # a bystander default scope
api PUT "/clients/$APPID/optional-client-scopes/$(suid extra-opt)" -o /dev/null       # held as OPTIONAL
# svc: realm-management view-users on its service account (what identity-lifecycle-like Admin API callers hold)
RM=$(cuid realm-management)
VU=$(api GET "/clients/$RM/roles/view-users")
SAU=$(api GET "/clients/$SVCID/service-account-user" | jq -r .id)
api POST "/users/$SAU/role-mappings/clients/$RM" -d "[$VU]" -o /dev/null
dflt() { api GET "/clients/$1/default-client-scopes" | jq -c '[.[].name] | sort'; }
optl() { api GET "/clients/$1/optional-client-scopes" | jq -c '[.[].name] | sort'; }
cds() { # cds NAME CLIENTID SCOPE
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientDefaultClientScope
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  clientId: $2
  clientScope: $3
YAML
}
has() { dflt "$1" | jq -e --arg s "$2" 'index($s) != null' >/dev/null; }
hasnt() { ! has "$1" "$2"; }

step "a. create: extra-a becomes a DEFAULT scope of the existing client app; the other default scopes are unchanged"
BASE=$(dflt $APPID); echo "baseline default scopes of app: $BASE"
cds cds-a app extra-a | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD cds-a && pass "CR Ready" || { fail "CR not Ready"; kc -n $NS get $KD cds-a -o yaml | sed -n '/status:/,$p'; }
WANT=$(echo "$BASE" | jq -c '. + ["extra-a"] | sort')
[ "$(dflt $APPID)" = "$WANT" ] && pass "default scopes are exactly the baseline plus extra-a: $(dflt $APPID)" || fail "default scopes are $(dflt $APPID), want $WANT"

step "b. idempotent: re-applying the unchanged CR changes nothing"
cds cds-a app extra-a | kc apply -f - >/dev/null; sleep 20
[ "$(dflt $APPID)" = "$WANT" ] && ready $KD cds-a && pass "unchanged and still Ready" || fail "re-apply changed something: $(dflt $APPID)"

step "c. drift: the assignment removed by hand is re-added by the next reconcile"
api DELETE "/clients/$APPID/default-client-scopes/$(suid extra-a)" -o /dev/null
hasnt $APPID extra-a && echo "removed by hand: $(dflt $APPID)"
T0=$(date +%s)
until_cmd 120 5 has $APPID extra-a && pass "re-added after $(( $(date +%s) - T0 )) s" || fail "not re-added within 600 s"

step "d. the scope is currently OPTIONAL on the client: measure what happens"
echo "before: default=$(dflt $APPID) optional=$(optl $APPID)"
cds cds-opt app extra-opt | kc apply -f - >/dev/null
sleep 75
echo "MEASURED optional->default: default=$(dflt $APPID) optional=$(optl $APPID) Ready=$(ready $KD cds-opt && echo True || echo not-ready)"
if hasnt $APPID extra-opt; then
  pass "Keycloak does NOT move an optional scope to default (PUT is a no-op); the CR stays not Ready, as the optional kind does for a default scope"
  ready $KD cds-opt && fail "CR Ready although the scope is not a default scope" || pass "CR not Ready"
  api DELETE "/clients/$APPID/optional-client-scopes/$(suid extra-opt)" -o /dev/null
  until_cmd 90 5 has $APPID extra-opt && pass "once the optional assignment is removed, the CR assigns it as default" || fail "not assigned after the optional assignment was removed"
else
  echo "NOTE: Keycloak moved the scope: default=$(dflt $APPID) optional=$(optl $APPID)"
  optl $APPID | jq -e 'index("extra-opt") == null' >/dev/null && pass "Keycloak moved it (no longer optional)" || echo "NOTE: Keycloak kept it in both lists"
fi
until_cmd 60 5 ready $KD cds-opt && pass "CR Ready" || fail "CR not Ready"

step "e. a scope or a client that does not exist: not Ready, no crash"
cds cds-nosc app no-such-scope | kc apply -f - >/dev/null
cds cds-nocl no-such-client extra-a | kc apply -f - >/dev/null
sleep 60
for n in cds-nosc cds-nocl; do ready $KD $n && fail "$n is Ready" || pass "$n is not Ready"; done
[ "$(dflt $APPID)" = "$(echo "$BASE" | jq -c '. + ["extra-a","extra-opt"] | sort')" ] && pass "nothing else changed" || fail "default scopes changed: $(dflt $APPID)"
RST=$(kc -n $NS get pods -o json | jq '[.items[] | select(.metadata.name | test("clientdefaultclientscope")) | .status.containerStatuses[]?.restartCount] | add // 0')
[ "$RST" = 0 ] && pass "the controller did not restart" || fail "controller restarts: $RST"
echo "status of cds-nosc: $(kc -n $NS get $KD cds-nosc -o json | jq -c '{found: .status.found, conditions: [.status.conditions[]? | {type, status, reason, message}]}')"

step "f. delete: removes that ONE scope and leaves every other default scope"
kc -n $NS delete $KD cds-a --timeout=300s >/dev/null && pass "cds-a deleted" || fail "cds-a delete hung"
[ "$(dflt $APPID)" = "$(echo "$BASE" | jq -c '. + ["extra-opt"] | sort')" ] && pass "only extra-a removed: $(dflt $APPID)" || fail "after delete: $(dflt $APPID)"
kc -n $NS delete $KD cds-opt cds-nosc cds-nocl --timeout=300s >/dev/null && pass "the others deleted" || fail "delete hung"
hasnt $APPID extra-opt && pass "extra-opt removed" || fail "extra-opt still default"

# --- token helpers (claims only; no token or secret is ever printed)
svc_token() {
  curl -sS "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id=svc \
    --data-urlencode "client_secret=$SVC_SEC" | jq -r '.access_token // empty'
}
claims() { # claims TOKEN -> the payload JSON
  local p; p=$(printf %s "$1" | cut -d. -f2 | tr '_-' '/+'); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
  printf %s "$p" | base64 -d 2>/dev/null
}
users_code() { curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "$LOCAL/admin/realms/$REALM/users?username=x&exact=true"; }

step "g. the Admin API proof: a service account with realm-management view-users"
T=$(svc_token); [ -n "$T" ] || { fail "no service-account token"; exit 1; }
echo "token before the CR: scope=$(claims "$T" | jq -r .scope) aud=$(claims "$T" | jq -c .aud)"
C0=$(users_code "$T")
if [ "$ADMINAPI" = 1 ]; then
  [ "$C0" = 401 ] && pass "before the CR: GET /users -> 401 (no kc-admin-api in the token)" || fail "before the CR: GET /users -> $C0, want 401"
  claims "$T" | jq -e '(.scope // "") | split(" ") | index("kc-admin-api") == null' >/dev/null && pass "token scope lacks kc-admin-api" || fail "token already carries kc-admin-api"
  cds cds-admin svc kc-admin-api | kc apply -f - >/dev/null
  until_cmd 90 5 ready $KD cds-admin && pass "CR Ready" || { fail "kc-admin-api CR not Ready"; kc -n $NS get $KD cds-admin -o yaml | sed -n '/status:/,$p'; }
  T=$(svc_token)
  echo "token after the CR:  scope=$(claims "$T" | jq -r .scope) aud=$(claims "$T" | jq -c .aud)"
  C1=$(users_code "$T")
  [ "$C1" = 200 ] && pass "after the CR: GET /users -> 200" || fail "after the CR: GET /users -> $C1, want 200"
  claims "$T" | jq -e '(.scope // "") | split(" ") | index("kc-admin-api") != null' >/dev/null && pass "token scope contains kc-admin-api" || fail "token scope lacks kc-admin-api"
  claims "$T" | jq -e --arg r "/admin/realms/$REALM" '[.aud] | flatten | map(select(endswith($r))) | length > 0' >/dev/null && pass "token aud contains the realm's Admin API URL" || fail "token aud lacks the Admin API URL"
  kc -n $NS delete $KD cds-admin --timeout=300s >/dev/null
  T=$(svc_token); C2=$(users_code "$T")
  [ "$C2" = 401 ] && pass "after deleting the CR: GET /users -> 401 again" || fail "after deleting the CR: $C2, want 401"
else
  echo "Keycloak $KCVER has no Admin API scope check: GET /users before any CR -> $C0"
  [ "$C0" = 200 ] && pass "no scope check on $KCVER: 200 without kc-admin-api" || fail "unexpected $C0"
  [ -z "$(suid kc-admin-api)" ] && pass "the kc-admin-api scope does not exist on $KCVER" || fail "kc-admin-api exists on $KCVER"
  cds cds-admin svc kc-admin-api | kc apply -f - >/dev/null; sleep 45
  ready $KD cds-admin && fail "CR for a missing scope is Ready" || pass "a CR naming kc-admin-api is not Ready on $KCVER (scope missing), no error"
  kc -n $NS delete $KD cds-admin --timeout=300s >/dev/null && pass "and it deletes cleanly"
fi

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER"
exit $FAILS
