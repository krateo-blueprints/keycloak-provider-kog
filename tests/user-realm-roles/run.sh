#!/usr/bin/env bash
# CI proof of two chart features, on a throwaway kind cluster with a real Keycloak and the FULL delegation stack
# (snowplow + authn wired into the rest-dynamic-controller, as the delegated kinds need):
#
#   KeycloakUserRealmRoleMapping   the exact set of REALM roles of one user, by (realm, username)
#   KeycloakUser credentials[].applyOn: create   the password is sent on create only, never on update
#
#   OASGEN_VERSION=1.15.0 tests/user-realm-roles/run.sh
#   OASGEN_VERSION=1.16.0 STAMP_EXPECT=fixed tests/user-realm-roles/run.sh   # the first release with the oasgen#1282 fix
#
# Every credential is generated inside this script, piped into a Secret and never printed. Acceptance, each a PASS/FAIL line:
#   user         a master-realm user created with credentials applyOn=create, temporary=true, valueSecretRef and
#                requiredActions [UPDATE_PASSWORD, CONFIGURE_TOTP] exists in master and holds both required actions;
#                a second user with temporary=true and NO requiredActions holds UPDATE_PASSWORD (temporary reaches Keycloak on create)
#   mapping      realm role admin through KeycloakUserRealmRoleMapping: the user's realm mappings, minus the realm's default
#                role, are exactly [admin], and the default role is still held
#   create-only  the password is changed out of band (admin API reset-password) and the required actions cleared, then a
#                KeycloakUser update (firstName) is observed in Keycloak: the out-of-band password STILL logs in (direct grant
#                against master with admin-cli), the CR's password does not, and the password credential id and createdDate
#                are unchanged. NEGATIVE CONTROL: with applyOn=always the same steps reset the password
#   exact        a role added by hand is removed by the controller; the default role is not
#   waiting      a mapping for a user that does not exist yet is not Ready and is not an error; once the user exists it converges
#   missing role a declared role that does not exist keeps the mapping not Ready, and status.reason (composed by the observe from
#                the spec in its request extras and Keycloak) names it, identically on 5 consecutive reads; creating the role clears the reason and
#                makes the CR Ready
#   spec edit    dropping the missing role from spec.roles clears the reason and makes the CR Ready within a stated bound (the
#                measured seconds are printed): the observe follows a spec edit through its request extras
#   delete       deleting the mapping removes admin and leaves the default role and the user
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-user-realm-roles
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
REALM=master
PF_PID=
KU=keycloakuser.keycloak.ogen.krateo.io
KM=keycloakuserrealmrolemapping.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KU,$KM -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(user|userrealmrolemapping)-controller$'); do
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
if [ -n "${KC_BLUEPRINT_REF:-}" ]; then # the keycloak and keycloak-operator charts from a git ref of the blueprint repo instead of the published $KCCHARTV
  git clone -q --depth 1 --branch "$KC_BLUEPRINT_REF" https://github.com/krateo-blueprints/krateo-keycloak-blueprint $WK/blueprint \
    && sed -i "s/^version: CHART_VERSION/version: $KCCHARTV/" $WK/blueprint/helm/*/Chart.yaml \
    && hm package $WK/blueprint/helm/keycloak-operator $WK/blueprint/helm/keycloak --version $KCCHARTV --destination . > $WK/bp.log 2>&1 || { fail "blueprint chart $KC_BLUEPRINT_REF"; cat $WK/bp.log; exit 1; }
  echo "blueprint charts from git ref $KC_BLUEPRINT_REF $(git -C $WK/blueprint rev-parse HEAD)" | tee -a $OUT/versions.txt
fi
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
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 ${KC_VERSION:+--set keycloakImage=quay.io/keycloak/keycloak:$KC_VERSION} ${KC_OPERATOR_VERSION:+--set image.tag=$KC_OPERATOR_VERSION} > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
OPDEP=deploy/keycloak-operator
kc -n keycloak-system rollout status $OPDEP --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; kc -n keycloak-system describe pod -l app.kubernetes.io/name=keycloak-operator | tail -30; kc -n keycloak-system logs deploy/keycloak-operator --tail=80; kc -n keycloak-system logs deploy/keycloak-operator --previous --tail=80; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db ${KC_IMAGE:+--set keycloak.image=$KC_IMAGE} > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt
KCWANT=${KC_IMAGE:-${KC_VERSION:+quay.io/keycloak/keycloak:$KC_VERSION}}; KCDIG=${KCWANT#*@}; [ "$KCDIG" = "$KCWANT" ] && KCDIG=none; KCWANT=${KCWANT%%@*}
if [ -n "$KCWANT" ]; then kc -n keycloak-system get pods -o json | jq -e --arg v "$KCWANT" --arg d "$KCDIG" '[.items[].status.containerStatuses[]?]|any((.image|startswith($v)) or (.imageID|endswith($d)))' >/dev/null && pass "Keycloak server runs $KCWANT" || { fail "Keycloak server is not $KCWANT"; exit 1; }; fi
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

step "keycloak-config-kog $KOGV (the user and userrealmrolemapping kinds only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('user', 'userrealmrolemapping')))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakusers.keycloak.ogen.krateo.io keycloakuserrealmrolemappings.keycloak.ogen.krateo.io && pass "KeycloakUser and KeycloakUserRealmRoleMapping CRDs served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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
uid_of() { api GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
kc_field() { api GET "/users?username=$1&exact=true" | jq -r ".[0].$2"; }
req_actions() { api GET "/users/$(uid_of "$1")" | jq -c '.requiredActions | sort'; }
# Realm-role mappings of a user, names only, sorted. The realm's default role is reported separately.
DEFROLE=default-roles-$REALM
held() { api GET "/users/$(uid_of "$1")/role-mappings/realm" | jq -c '[.[].name] | sort'; }
held_managed() { held "$1" | jq -c --arg d "$DEFROLE" 'map(select(. != $d))'; }
pwcred() { api GET "/users/$(uid_of "$1")/credentials" | jq -c '[.[] | select(.type == "password")] | map({id, createdDate}) | .[0]'; }
dgrant() { # dgrant USER PASSWORD -> HTTP status of a direct grant against master with admin-cli (the password is never printed)
  curl -sS -o /dev/null -w '%{http_code}' -X POST "$LOCAL/realms/master/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$1" --data-urlencode "password=$2"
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

step "configurations and Secrets (passwords generated here, never printed)"
for k in KeycloakUser KeycloakUserRealmRoleMapping; do
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: ${k}Configuration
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
PW_CR=$(gen); PW_OOB=$(gen); PW_CTL=$(gen); PW_OOB2=$(gen); PW_TMP=$(gen); PW_ROT=$(gen); PW_ROT2=$(gen)
secret madmin-pw "$PW_CR"; secret mctl-pw "$PW_CTL"; secret mtemp-pw "$PW_TMP"; secret mrot-pw "$PW_ROT"

user_cr() { # user_cr NAME APPLYON TEMPORARY FIRSTNAME REQUIREDACTIONS(block of yaml list items or "[]") SECRET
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
  enabled: true
  emailVerified: true
  firstName: $4
  lastName: Test
  email: $1@example.invalid
  requiredActions: $5
  credentials:
    - type: password
      temporary: $3
$([ "$2" = none ] || echo "      applyOn: $2")
      valueSecretRef:
        name: $6
        key: password
YAML
}
map_cr() { # map_cr NAME USERNAME ROLE...
  local n=$1 u=$2; shift 2
  { cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserRealmRoleMapping
metadata:
  name: $n
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $u
  roles:
YAML
    for r in "$@"; do echo "    - $r"; done; }
}
RA='
    - UPDATE_PASSWORD
    - CONFIGURE_TOTP'

step "a. the master-realm user, applyOn=create, temporary=true, required actions"
user_cr madmin create true before "$RA" madmin-pw | kc apply -f - >/dev/null
user_cr mctl always false before '[]' mctl-pw | kc apply -f - >/dev/null
user_cr mtemp create true before '[]' mtemp-pw | kc apply -f - >/dev/null
user_cr mrot none false before '[]' mrot-pw | kc apply -f - >/dev/null
for u in madmin mctl mtemp mrot; do until_cmd 72 5 ready $KU $u && pass "KeycloakUser $u Ready" || { fail "KeycloakUser $u not Ready"; kc -n $NS get $KU $u -o yaml | tail -40; exit 1; }; done
[ -n "$(uid_of madmin)" ] && pass "madmin exists in realm $REALM" || fail "madmin is not in realm $REALM"
[ "$(req_actions madmin)" = '["CONFIGURE_TOTP","UPDATE_PASSWORD"]' ] && pass "madmin holds requiredActions [CONFIGURE_TOTP, UPDATE_PASSWORD]: $(req_actions madmin)" || fail "madmin requiredActions: $(req_actions madmin)"
[ "$(req_actions mtemp)" = '["UPDATE_PASSWORD"]' ] && pass "mtemp (temporary=true, requiredActions []) holds UPDATE_PASSWORD, so temporary reaches Keycloak on create" || fail "mtemp requiredActions: $(req_actions mtemp)"
[ "$(req_actions mctl)" = '[]' ] && pass "mctl (temporary=false, requiredActions []) holds no required action" || fail "mctl requiredActions: $(req_actions mctl)"
[ "$(dgrant mctl "$PW_CTL")" = 200 ] && pass "mctl: the CR's password logs in (direct grant, HTTP 200): the secretRef value reached Keycloak" || fail "mctl: direct grant with the CR's password did not return 200"
[ "$(dgrant madmin "$PW_CR")" != 200 ] && pass "madmin: direct grant is refused while UPDATE_PASSWORD and CONFIGURE_TOTP are pending (so the test clears them later)" || fail "madmin: direct grant succeeded with required actions pending"

step "b. KeycloakUserRealmRoleMapping admin; c. realm mappings are exactly [admin] (default role aside)"
echo "madmin realm mappings before the mapping: $(held madmin)"
[ "$(held madmin | jq -r --arg d "$DEFROLE" 'index($d) != null')" = true ] && pass "madmin holds the realm default role $DEFROLE as a direct mapping before the mapping CR (the case the default-role rule exists for)" || fail "madmin does not hold $DEFROLE: $(held madmin)"
map_cr madmin-roles madmin admin | kc apply -f - >/dev/null
until_cmd 72 5 ready $KM madmin-roles && pass "KeycloakUserRealmRoleMapping madmin-roles Ready" || { fail "madmin-roles not Ready"; kc -n $NS get $KM madmin-roles -o yaml | tail -40; }
echo "madmin realm mappings after: $(held madmin)"
[ "$(held_managed madmin)" = '["admin"]' ] && pass "madmin realm mappings minus the default role == [admin]: $(held_managed madmin)" || fail "madmin managed realm mappings: $(held_managed madmin)"
[ "$(held madmin | jq -r --arg d "$DEFROLE" 'index($d) != null')" = true ] && pass "the default role $DEFROLE is still held" || fail "the default role was removed: $(held madmin)"
kc -n $NS get $KM madmin-roles -o jsonpath='{.status}' | jq -c '{found, userId: "(set)", defaultRole, heldRoles}' 2>/dev/null
[ "$(kc -n $NS get $KM madmin-roles -o jsonpath='{.status.found}')" = true ] && pass "mapping status.found=true, defaultRole=$(kc -n $NS get $KM madmin-roles -o jsonpath='{.status.defaultRole}')" || fail "mapping status.found is not true"
echo "madmin-roles conditions: $(kc -n $NS get $KM madmin-roles -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason} {end}')"

step "d. create-only: a password changed out of band survives a KeycloakUser update (applyOn=create)"
C0=$(pwcred madmin); echo "madmin password credential after create: $C0"
reset_pw() { # reset_pw USER PASSWORD
  api PUT "/users/$(uid_of "$1")/reset-password" -d "$(jq -cn --arg v "$2" '{type: "password", value: $v, temporary: false}')" -o /dev/null -w '%{http_code}'
}
clear_actions() { # clear_actions USER: out of band, so that a direct grant is possible
  local id; id=$(uid_of "$1")
  api PUT "/users/$id" -d "$(api GET "/users/$id" | jq -c '.requiredActions = []')" -o /dev/null -w '%{http_code}'
}
echo "madmin out-of-band reset-password: HTTP $(reset_pw madmin "$PW_OOB")"
echo "madmin out-of-band required actions cleared: HTTP $(clear_actions madmin)"
C1=$(pwcred madmin); echo "madmin password credential after the out-of-band reset: $C1"
[ "$C1" != "$C0" ] && pass "the out-of-band reset replaced the password credential (createdDate/id differ), so the comparison below can tell a reset" || fail "the out-of-band reset did not change the credential"
[ "$(dgrant madmin "$PW_OOB")" = 200 ] && pass "precondition: the out-of-band password logs in (direct grant 200)" || fail "precondition: the out-of-band password does not log in"
[ "$(dgrant madmin "$PW_CR")" != 200 ] && pass "precondition: the CR's password does not log in" || fail "precondition: the CR's password still logs in"
kc -n $NS patch $KU madmin --type merge -p '{"spec":{"firstName":"after"}}' >/dev/null && echo "patched madmin firstName=after at $(now)"
fn_after() { [ "$(kc_field madmin firstName)" = after ]; }
until_cmd 120 10 fn_after
FN=$(kc_field madmin firstName)
[ "$FN" = after ] && pass "the KeycloakUser update reached Keycloak (firstName=$FN): a PUT was sent" || fail "the update did not reach Keycloak within 20 min (firstName=$FN)"
sleep 20
[ "$(dgrant madmin "$PW_OOB")" = 200 ] && pass "applyOn=create: after the update the out-of-band password STILL logs in (direct grant 200, realm master, admin-cli)" || fail "applyOn=create: the out-of-band password no longer logs in"
[ "$(dgrant madmin "$PW_CR")" != 200 ] && pass "applyOn=create: the CR's password was NOT re-applied (direct grant refused)" || fail "applyOn=create: the CR's password logs in again, so the update reset it"
C2=$(pwcred madmin)
[ "$C2" = "$C1" ] && pass "applyOn=create: the password credential id and createdDate are unchanged by the update ($C2)" || fail "applyOn=create: the credential changed: before $C1, after $C2"
[ "$(req_actions madmin)" = '[]' ] && pass "requiredActions stay create-only: still [] after the update (not pushed back)" || fail "requiredActions after the update: $(req_actions madmin)"

step "d'. NEGATIVE CONTROL: the same steps with applyOn=always DO reset the password"
D0=$(pwcred mctl)
echo "mctl out-of-band reset-password: HTTP $(reset_pw mctl "$PW_OOB2")"
D1=$(pwcred mctl)
[ "$D1" != "$D0" ] && [ "$(dgrant mctl "$PW_OOB2")" = 200 ] && [ "$(dgrant mctl "$PW_CTL")" != 200 ] && pass "control precondition: mctl now logs in with the out-of-band password only" || fail "control precondition not met"
kc -n $NS patch $KU mctl --type merge -p '{"spec":{"firstName":"after"}}' >/dev/null && echo "patched mctl firstName=after at $(now)"
mctl_back() { [ "$(dgrant mctl "$PW_CTL")" = 200 ]; }
until_cmd 120 10 mctl_back && pass "applyOn=always: the update RE-APPLIED the CR's password (direct grant with it is 200 again): the detector sees a reset" || fail "applyOn=always: the CR's password was not re-applied within 20 min, so the create-only assertion above proves nothing"
[ "$(dgrant mctl "$PW_OOB2")" != 200 ] && pass "applyOn=always: the out-of-band password no longer logs in" || fail "applyOn=always: the out-of-band password still logs in"
[ "$(pwcred mctl)" != "$D1" ] && pass "applyOn=always: the password credential was replaced (createdDate/id changed)" || fail "applyOn=always: the credential is unchanged"

step "d''. an existing-style user (NO applyOn at all) still rotates on update, as before this field"
kc -n $NS get $KU mrot -o jsonpath='{.spec.credentials[0]}' | jq -e 'has("applyOn") | not' >/dev/null && pass "mrot carries no applyOn in its spec (nothing was defaulted into it)" || fail "mrot has an applyOn in its spec"
echo "mrot out-of-band reset-password: HTTP $(reset_pw mrot "$PW_ROT2")"
[ "$(dgrant mrot "$PW_ROT2")" = 200 ] && [ "$(dgrant mrot "$PW_ROT")" != 200 ] && pass "mrot precondition: only the out-of-band password logs in" || fail "mrot precondition not met"
kc -n $NS patch $KU mrot --type merge -p '{"spec":{"firstName":"after"}}' >/dev/null
mrot_back() { [ "$(dgrant mrot "$PW_ROT")" = 200 ]; }
until_cmd 120 10 mrot_back && pass "absent applyOn behaves as always: the update re-applied the CR's password" || fail "absent applyOn: the CR's password was not re-applied within 20 min"

step "e. a role added by hand is removed; the default role is not"
RCR=$(api GET "/roles/create-realm" | jq -c '[{id, name}]')
echo "adding create-realm to madmin by hand: HTTP $(api POST "/users/$(uid_of madmin)/role-mappings/realm" -d "$RCR" -o /dev/null -w '%{http_code}')"
echo "madmin mappings now: $(held madmin)"
[ "$(held_managed madmin)" = '["admin","create-realm"]' ] && pass "the hand-added role is present before the controller acts" || fail "hand-added role not present: $(held_managed madmin)"
managed_is_admin() { [ "$(held_managed madmin)" = '["admin"]' ]; }
until_cmd 120 10 managed_is_admin && pass "the controller removed the hand-added create-realm: mappings minus the default role == [admin]" || fail "the hand-added role was not removed within 20 min: $(held_managed madmin)"
[ "$(held madmin | jq -r --arg d "$DEFROLE" 'index($d) != null')" = true ] && pass "the default role is still held after the removal" || fail "the default role was removed"
until_cmd 36 5 ready $KM madmin-roles && pass "madmin-roles is Ready again" || fail "madmin-roles not Ready"

step "f. a mapping for a user that does not exist yet waits; a missing role is named"
map_cr late-roles late-user offline_access | kc apply -f - >/dev/null
sleep 60
[ "$(kc -n $NS get $KM late-roles -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" != True ] && pass "late-roles (user does not exist) is not Ready, and not deleted or failed hard" || fail "late-roles is Ready with no user"
echo "late-roles conditions: $(kc -n $NS get $KM late-roles -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason} {end}')"
user_cr late-user always false late '[]' mtemp-pw | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU late-user && pass "late-user created" || fail "late-user not Ready"
late_ok() { ready $KM late-roles && [ "$(held_managed late-user)" = '["offline_access"]' ]; }
until_cmd 120 10 late_ok && pass "once the user exists the mapping converges: late-user holds [offline_access] and the CR is Ready" || fail "late-roles did not converge: $(held_managed late-user)"
map_cr bad-roles mtemp admin-does-not-exist | kc apply -f - >/dev/null
# status.reason is composed by the observe alone, from the spec.roles in its request extras and one GET /roles/<name> per declared role.
# Everything below prints the WHOLE message, never a cut one.
cr_json() { kc -n $NS get $KM "$1" -o json; }
reason_of() { cr_json "$1" | jq -r '.status.reason // ""'; }
ready_of() { cr_json "$1" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "none"'; }
full_of() { cr_json "$1" | jq -r '"status.reason: \(.status.reason // "")\n" + ([.status.conditions[]? | "\(.type)=\(.status) \(.reason): \(.message)"] | join("\n"))'; }
# reason_names TEXT ROLE: the assertion itself, so the paired control below runs the very same function
reason_names() { printf %s "$1" | grep -qF -- "$2"; }
reason_names "realm role(s) not found in realm master: " admin-does-not-exist && fail "control: the assertion accepted a reason that lacks the role name" || pass "control: the assertion rejects a reason that does not name the role"
reason_names "realm role(s) not found in realm master: admin-does-not-exist" admin-does-not-exist && pass "control: the assertion accepts a reason that names the role" || fail "control: the assertion rejects a reason that names the role"
bad_named() { reason_names "$(reason_of bad-roles)" admin-does-not-exist && [ "$(ready_of bad-roles)" != True ]; }
until_cmd 60 10 bad_named && pass "a missing role keeps the mapping not Ready and status.reason names it" || fail "bad-roles: not Ready with the role named in status.reason"
echo "bad-roles, full status message:"; full_of bad-roles
WANT_REASON="realm role(s) not found in realm master: admin-does-not-exist"
[ "$(reason_of bad-roles)" = "$WANT_REASON" ] && pass "bad-roles reason is exactly: $WANT_REASON" || fail "bad-roles reason is not the expected text: $(reason_of bad-roles)"
[ "$(held_managed mtemp)" = '[]' ] && pass "nothing was granted to mtemp" || fail "mtemp holds $(held_managed mtemp)"
# STABILITY control: the reason is one pure function of the spec and Keycloak, so it is identical on every read, never cleared between.
# Ready samples are classified by tests/lib/ready-samples.sh: Ready=True while status.reason is non-empty is a FAIL, unless it is the known
# oasgen#1282 window (Available set right after a delegated update), proven by the controller's own update log line.
. "$HERE/../lib/ready-samples.sh"
RS_K=kc; RS_NS=$NS; RS_KIND=$KM; RS_CTRL=keycloak-config-kog-userrealmrolemapping-controller; RS_CRD=keycloakuserrealmrolemappings.keycloak.ogen.krateo.io
rs_crd_schema
R0=$(reason_of bad-roles); SAME=1
for i in 1 2 3 4 5; do
  [ "$i" -gt 1 ] && sleep 10
  Ri=$(reason_of bad-roles)
  rs_sample bad-roles stability "$i" || true
  [ "$Ri" = "$R0" ] && [ -n "$Ri" ] || SAME=0
done
[ "$SAME" = 1 ] && pass "STABILITY: status.reason was identical and non-empty on 5 consecutive reads 10 s apart" || fail "STABILITY: status.reason changed or was empty between reads"
rs_summary stability
[ "$RS_FAIL" = 0 ] && pass "READY: no Ready=True sample outside the known oasgen#1282 window ($RS_KNOWN known of $RS_TOTAL${STAMP_EXPECT:+, STAMP_EXPECT=$STAMP_EXPECT})" || fail "READY: $RS_FAIL sample(s) were Ready=True with a non-empty status.reason and no matching update in the controller log"
# STAMP-CYCLES (oasgen#1282, deterministic): keep bad-roles in drift for several controller updates (~90 s apart), sampling the Ready
# condition (status and lastTransitionTime) every 5 s, then judge each update cycle against the controller log (tests/lib/stamp_cycles.py).
# The first update after the CR's creation is excluded and a cycle needs a Ready=False sample before its update, so the window must hold
# at least 3 updates: STAMP_WINDOW seconds (300, five minutes) are added to the run. The check FAILS when nothing was judged, on an
# unexplained stamp, and (STAMP_EXPECT unset) when no cycle shows the defect: the positive control. With STAMP_EXPECT=fixed (set by the workflow matrix for oasgen >= 1.16.0, the first release with the fix) the defect must be
# absent instead, here and in the READY samples above.
STAMP_WINDOW=300
: > "$WK/stamp-samples.txt"
SW0=$(date +%s)
while [ $(( $(date +%s) - SW0 )) -lt $STAMP_WINDOW ]; do
  echo "$(date -u +%Y-%m-%dT%H:%M:%S.%NZ) $(cr_json bad-roles | jq -r '[.status.conditions[]? | select(.type == "Ready")][0] | "\(.status // "none") \(.lastTransitionTime // "-")"')" >> "$WK/stamp-samples.txt"
  sleep 5
done
kc -n $NS logs deploy/keycloak-config-kog-userrealmrolemapping-controller --tail=-1 > "$OUT/stamp-controller.log" 2>&1
cp "$WK/stamp-samples.txt" "$OUT/stamp-samples.txt"
python3 "$HERE/../lib/stamp_cycles.py" bad-roles "$OUT/stamp-controller.log" "$OUT/stamp-samples.txt" | tee "$OUT/stamp-cycles.txt"
[ "${PIPESTATUS[0]}" = 0 ] && pass "STAMP-CYCLES: judged cycles, none unexplained, and $([ "${STAMP_EXPECT:-}" = fixed ] && echo 'the oasgen#1282 window never opened (XPASS, STAMP_EXPECT=fixed)' || echo 'the oasgen#1282 positive control holds')" || fail "STAMP-CYCLES failed (see the STAMP-CYCLES lines above)"
# POSITIVE control: create the missing role in Keycloak; the reason must go to "" and the CR must become Ready.
echo "creating realm role admin-does-not-exist: HTTP $(api POST "/roles" -d '{"name":"admin-does-not-exist"}' -o /dev/null -w '%{http_code}')"
T0=$(date +%s)
bad_fixed() { [ -z "$(reason_of bad-roles)" ] && [ "$(ready_of bad-roles)" = True ]; }
until_cmd 60 5 bad_fixed && pass "POSITIVE: after the role exists the reason is empty and the CR is Ready ($(( $(date +%s) - T0 )) s)" || { fail "POSITIVE: the reason did not clear / the CR is not Ready within 300 s"; full_of bad-roles; }
rs_og_control bad-roles
[ "$(held_managed mtemp)" = '["admin-does-not-exist"]' ] && pass "mtemp now holds [admin-does-not-exist]" || fail "mtemp holds $(held_managed mtemp)"

step "f2. spec-edit control: dropping the missing role from spec.roles clears the reason (the observe follows a spec edit through its request extras)"
user_cr medit always false medit '[]' mtemp-pw | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU medit && pass "medit created" || fail "medit not Ready"
map_cr edit-roles medit offline_access edit-missing-role | kc apply -f - >/dev/null
edit_named() { reason_names "$(reason_of edit-roles)" edit-missing-role; }
until_cmd 60 10 edit_named && pass "edit-roles: reason names edit-missing-role: $(reason_of edit-roles)" || fail "edit-roles: the missing role is not named"
full_of edit-roles
SPECEDIT_BOUND=300
kc -n $NS patch $KM edit-roles --type merge -p '{"spec":{"roles":["offline_access"]}}' >/dev/null && echo "edit-roles spec.roles edited to [offline_access] at $(now)"
T0=$(date +%s)
edit_fixed() { [ -z "$(reason_of edit-roles)" ] && [ "$(ready_of edit-roles)" = True ]; }
until_cmd $((SPECEDIT_BOUND/5)) 5 edit_fixed; EDIT_RC=$?
SPECEDIT_S=$(( $(date +%s) - T0 ))
echo "SPECEDIT seconds=$SPECEDIT_S bound=${SPECEDIT_BOUND}s"
[ $EDIT_RC = 0 ] && pass "SPEC-EDIT: after the spec edit the reason is empty and the CR is Ready in $SPECEDIT_S s (bound ${SPECEDIT_BOUND} s)" || { fail "SPEC-EDIT: reason/Ready did not follow the spec edit within ${SPECEDIT_BOUND} s: the observe did not follow the edited spec"; full_of edit-roles; }

step "g. deleting the mapping removes admin"
kc -n $NS delete $KM madmin-roles --wait=false >/dev/null
gone_cr() { [ -z "$(kc -n $NS get $KM madmin-roles -o name 2>/dev/null)" ]; }
until_cmd 120 10 gone_cr && pass "the mapping CR is gone (the finalizer was released after the delete verified)" || { fail "madmin-roles was not released in 20 min"; kc -n $NS get $KM madmin-roles -o yaml | tail -30; }
[ "$(held_managed madmin)" = '[]' ] && pass "admin was removed from madmin: mappings minus the default role == []" || fail "madmin still holds $(held_managed madmin)"
[ "$(held madmin | jq -r --arg d "$DEFROLE" 'index($d) != null')" = true ] && pass "the default role is still held and the user still exists" || fail "default role or user lost: $(held madmin)"
kc -n $NS delete $KM late-roles bad-roles edit-roles --wait=false >/dev/null 2>&1

step "cleanup users"
kc -n $NS delete $KU madmin mctl mtemp mrot medit late-user --ignore-not-found --wait=false >/dev/null 2>&1
all_gone() { [ -z "$(kc -n $NS get $KU,$KM -o name 2>/dev/null)" ]; }
until_cmd 72 5 all_gone || { echo "still present:"; kc -n $NS get $KU,$KM -o name; }
for u in madmin mctl mtemp mrot medit late-user; do [ -z "$(uid_of $u)" ] && pass "$u removed from Keycloak" || fail "$u still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
