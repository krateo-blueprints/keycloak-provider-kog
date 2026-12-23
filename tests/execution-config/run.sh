#!/usr/bin/env bash
# CI proof of the authenticator CONFIG VALUES of KeycloakAuthenticationExecution, on a throwaway kind cluster with a real Keycloak and the FULL
# delegation stack (snowplow + authn wired into the rest-dynamic-controller): the CR ADOPTS two steps of a realm's built-in flow "reset credentials"
# (the sub-flow "Reset - Conditional OTP" and the step reset-credential-email) and
#   adopt        the step with no config gets the declared one; the sub-flow's requirement is set; no step is recreated (priority, index, ids kept)
#   value        a value-only change of spec.config (force-login "true" -> "false") is applied (before: presence-only drift, never applied)
#   repair       the config changed behind the controller's back is put back at the next resync
#   steady       nothing flaps: the config id and the value stay, the CR stays Ready
#   requirement  the sub-flow DISABLED -> CONDITIONAL converges
#   orphan       deleting the CRs (deletion-policy orphan) leaves the steps and the config in Keycloak
#
#   OASGEN_VERSION=1.17.0 KC_CHART_VERSION=0.12.0 tests/execution-config/run.sh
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
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-execution-config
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
REALM=execcfg
PF_PID=
KD=keycloakauthenticationexecution.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-authenticationexecution-controller$'); do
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

step "keycloak-config-kog $KOGV (the authenticationexecution kind only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('authenticationexecution',)))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakauthenticationexecutions.keycloak.ogen.krateo.io && pass "KeycloakAuthenticationExecution CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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

step "configuration"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakAuthenticationExecutionConfiguration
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


kcurl() { # kcurl METHOD PATH [curl args]: the Admin API under /admin/realms (any realm)
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"
}
step "a realm with Keycloak's own flows, created out of band (the CRs only ever ADOPT steps of its built-in flow)"
kcurl POST "" -d "{\"realm\":\"$REALM\",\"enabled\":true}" -o /dev/null
FLOW='reset%20credentials'
steps() { api GET "/authentication/flows/$FLOW/executions"; }
snap() { steps | jq -c '[.[] | {name: .displayName, provider: .providerId, level, index, priority, requirement, id}]'; }
cfgof() { steps | jq -r --arg p "$1" '[.[] | select(.providerId == $p)][0].authenticationConfig // empty'; }
cfgval() { local c; c=$(cfgof reset-credential-email); [ -n "$c" ] && api GET "/authentication/config/$c" | jq -r '.config["force-login"] // "unset"' || echo none; }
subreq() { steps | jq -r '[.[] | select(.displayName == "Reset - Conditional OTP")][0].requirement'; }
BEFORE=$(snap)
echo "$BEFORE" | jq -c '.[]' | sed 's/^/  before: /'
[ "$(subreq)" = CONDITIONAL ] && [ "$(cfgval)" = none ] && pass "Keycloak's original: Reset - Conditional OTP is CONDITIONAL and Send Reset Email has no config" || fail "the realm's flow is not Keycloak's original"
poll() { until_cmd "$1" 5 "${@:2}"; }

mkexec() { # mkexec NAME BODY-LINES(stdin): a KeycloakAuthenticationExecution adopting a built-in step; orphan always
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $1
  namespace: $NS
  annotations:
    krateo.io/deletion-policy: orphan
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: ${FLOWALIAS:-reset credentials}
YAML
  cat
}
email_cr() { # email_cr FORCE-LOGIN-VALUE
  mkexec ex-email <<YAML
  provider: reset-credential-email
  requirement: REQUIRED
  configAlias: ex-email-config
  config:
    force-login: "$1"
YAML
}
otp_cr() { # otp_cr REQUIREMENT
  mkexec ex-otp <<YAML
  subFlow: true
  alias: Reset - Conditional OTP
  requirement: $1
YAML
}
ready_ex() { ready $KD "$1"; }
force_is() { [ "$(cfgval)" = "$1" ]; }
sub_is() { [ "$(subreq)" = "$1" ]; }

step "a. adopt: the step with no config gets the declared config, the sub-flow is DISABLED, no step is recreated"
email_cr true | kc apply -f - >/dev/null; otp_cr DISABLED | kc apply -f - >/dev/null
poll 60 force_is true && pass "a: Send Reset Email now holds force-login true" || fail "a: force-login is $(cfgval)"
poll 60 sub_is DISABLED && pass "a: Reset - Conditional OTP is DISABLED" || fail "a: the sub-flow is $(subreq)"
poll 60 ready_ex ex-email && poll 60 ready_ex ex-otp && pass "a: both CRs are Ready" || fail "a: a CR is not Ready"
AFTER=$(snap)
[ "$(echo "$BEFORE" | jq -c '[.[] | {id, name, level, index, priority}]')" = "$(echo "$AFTER" | jq -c '[.[] | {id, name, level, index, priority}]')" ] \
  && pass "a: every step kept its id, index and priority (adopted in place, not recreated)" || { fail "a: a step was recreated or moved"; echo "$AFTER" | jq -c '.[]'; }
[ "$(echo "$AFTER" | jq -c '[.[] | select(.name != "Reset - Conditional OTP") | .requirement]')" = "$(echo "$BEFORE" | jq -c '[.[] | select(.name != "Reset - Conditional OTP") | .requirement]')" ] \
  && pass "a: no other step's requirement changed" || fail "a: another requirement changed"
CFGID=$(cfgof reset-credential-email); echo "config id attached: ${CFGID:0:8}..."

step "b. value: spec.config force-login true -> false is applied (a VALUE-only change)"
email_cr false | kc apply -f - >/dev/null
poll 60 force_is false && pass "b: Keycloak now holds force-login false after the CR changed" || fail "b: force-login stays $(cfgval) (a value-only change was not applied)"
[ "$(cfgof reset-credential-email)" = "$CFGID" ] && pass "b: the same config object was updated in place (id kept)" || fail "b: the config id changed"
poll 60 ready_ex ex-email && pass "b: the CR is Ready" || fail "b: not Ready"

step "c. repair: the config changed behind the controller's back (force-login true, plus an undeclared key) is put back at the next resync"
api PUT "/authentication/config/$CFGID" -d "{\"id\":\"$CFGID\",\"alias\":\"ex-email-config\",\"config\":{\"force-login\":\"true\",\"extra\":\"y\"}}" -o /dev/null
force_is true && echo "  changed out of band: force-login true"
poll 160 force_is false && pass "c: the controller put force-login back to false (a resync, no CR edit)" || fail "c: force-login stayed $(cfgval) for 13 minutes"
echo "  config now: $(api GET "/authentication/config/$CFGID" | jq -c .config)"

step "d. steady: no flapping"
sleep 90
force_is false && [ "$(cfgof reset-credential-email)" = "$CFGID" ] && ready_ex ex-email && ready_ex ex-otp && pass "d: after 90 s more the value, the config id and both Ready conditions are unchanged" || fail "d: the state moved"

step "e. requirement: the sub-flow DISABLED -> CONDITIONAL converges"
otp_cr CONDITIONAL | kc apply -f - >/dev/null
poll 60 sub_is CONDITIONAL && pass "e: Reset - Conditional OTP is CONDITIONAL again" || fail "e: the sub-flow is $(subreq)"
[ "$(snap | jq -c '[.[] | {requirement, id, priority}]')" = "$(echo "$BEFORE" | jq -c '[.[] | {requirement, id, priority}]')" ] && pass "e: every step's requirement, id and priority equals the original (only the config differs)" || fail "e: a step differs from the original"

step "f. orphan: deleting the CRs leaves the steps and the config in Keycloak"
kc -n $NS delete $KD ex-email ex-otp --wait=true --timeout=180s >/dev/null 2>&1 && pass "f: both CRs deleted (finalizers released)" || fail "f: delete did not complete"
[ "$(snap | jq -c '[.[] | {id, name}]')" = "$(echo "$BEFORE" | jq -c '[.[] | {id, name}]')" ] && force_is false && pass "f: every step of the flow is still there, with its config (orphan)" || fail "f: a step or the config is gone"

step "g. secret: a step with a secret setting (the registration form's reCAPTCHA step) never shows the secret in the status, and is not compared"
SFLOW='registration%20form'
sapi() { api GET "/authentication/flows/$SFLOW/executions"; }
scfg() { sapi | jq -r '[.[] | select(.providerId == "registration-recaptcha-action")][0].authenticationConfig // empty'; }
sval() { local c; c=$(scfg); [ -n "$c" ] && api GET "/authentication/config/$c" | jq -r --arg k "$1" '.config[$k] // "unset"' || echo none; }
captcha_cr() { # captcha_cr SITE-KEY SECRET
  mkexec ex-captcha <<YAML
  provider: registration-recaptcha-action
  requirement: DISABLED
  configAlias: ex-captcha-config
  config:
    site.key: "$1"
    secret.key: "$2"
YAML
}
FLOWALIAS="registration form" captcha_cr site-one example-secret-one | kc apply -f - >/dev/null
site_is() { [ "$(sval site.key)" = "$1" ]; }
poll 60 site_is site-one && pass "g: the step holds the declared site.key" || fail "g: site.key is $(sval site.key)"
poll 60 ready_ex ex-captcha && pass "g: the CR is Ready" || fail "g: not Ready"
ST=$(kc -n $NS get $KD ex-captcha -o json)
[ "$(echo "$ST" | jq -r '.status.configValues["site.key"] // "unset"')" = site-one ] && pass "g: a setting that is not secret IS in status.configValues" || fail "g: site.key is not in status.configValues"
[ "$(echo "$ST" | jq -c '.status.configValues | has("secret.key")')" = false ] && pass "g: the secret setting is NOT in status.configValues" || fail "g: status.configValues has the secret setting"
[ "$(echo "$ST" | jq -c '.status.configNotCompared')" = '["secret.key"]' ] && pass "g: status.configNotCompared names it" || fail "g: configNotCompared is $(echo "$ST" | jq -c '.status.configNotCompared')"
[ "$(echo "$ST" | jq '.status | tostring | contains("example-secret")')" = false ] && pass "g: no value of the secret appears anywhere in .status" || fail "g: the secret appears in .status"
CAPID=$(scfg)
sleep 90
site_is site-one && [ "$(scfg)" = "$CAPID" ] && ready_ex ex-captcha && pass "g: after 90 s more nothing moved (a secret that is not compared does not flap)" || fail "g: the state moved"
FLOWALIAS="registration form" captcha_cr site-two example-secret-two | kc apply -f - >/dev/null
poll 60 site_is site-two && pass "g: a change of a setting that is compared (site.key) is applied" || fail "g: site.key stays $(sval site.key)"
[ "$(scfg)" = "$CAPID" ] && pass "g: the config was updated in place" || fail "g: the config id changed"
[ "$(kc -n $NS get $KD ex-captcha -o json | jq '.status | tostring | contains("example-secret")')" = false ] && pass "g: still no value of the secret in .status" || fail "g: the secret appears in .status"
kc -n $NS delete $KD ex-captcha --wait=true --timeout=180s >/dev/null 2>&1 && pass "g: the CR is deleted" || fail "g: delete did not complete"

step "h. waitFor: a sub-flow added to a flow stays DISABLED until its own steps are there, then it is switched on by itself"
WF=wait-flow
api POST /authentication/flows -d "{\"alias\":\"$WF\",\"providerId\":\"basic-flow\",\"topLevel\":true,\"builtIn\":false}" -o /dev/null
wreq() { api GET "/authentication/flows/$WF/executions" | jq -r --arg n "$1" '[.[] | select(.displayName == $n)][0].requirement // "absent"'; }
wreq_is() { [ "$(wreq wait-block)" = "$1" ]; }
FLOWALIAS=$WF mkexec ex-wait <<'YAML' | sed '/annotations:/,/deletion-policy/d' | kc apply -f - >/dev/null
  subFlow: true
  alias: wait-block
  requirement: CONDITIONAL
  priority: 10
  waitFor:
    executions: 2
    configured: 1
YAML
poll 60 wreq_is DISABLED && pass "h: the sub-flow exists and is DISABLED" || fail "h: the sub-flow is $(wreq wait-block)"
wmsg() { kc -n $NS get $KD ex-wait -o json | jq -e --arg m "$1" '[.status.conditions[]? | .message // ""] | any(contains($m))'; }
poll 24 wmsg "0 of 2 steps, 0 of 1 configured" && pass "h: the conditions say how far it is" || fail "h: conditions: $(kc -n $NS get $KD ex-wait -o json | jq -c '[.status.conditions[]? | {type, status, message}]')"
FLOWALIAS=wait-block mkexec ex-wait-cond <<'YAML' | sed '/annotations:/,/deletion-policy/d' | kc apply -f - >/dev/null
  provider: conditional-user-attribute
  requirement: REQUIRED
  priority: 10
  configAlias: ex-wait-cond-config
  config:
    attribute_name: "x"
    attribute_expected_value: "y"
YAML
poll 60 wmsg "1 of 2 steps, 1 of 1 configured" && pass "h: with one of two steps it still waits and says so" || fail "h: conditions: $(kc -n $NS get $KD ex-wait -o json | jq -c '[.status.conditions[]? | {type, status, message}]')"
wreq_is DISABLED && ! ready_ex ex-wait && pass "h: it is still DISABLED and not Ready" || fail "h: the sub-flow is $(wreq wait-block)"
T0=$(date +%s)
FLOWALIAS=wait-block mkexec ex-wait-otp <<'YAML' | sed '/annotations:/,/deletion-policy/d' | kc apply -f - >/dev/null
  provider: auth-otp-form
  requirement: REQUIRED
  priority: 20
YAML
poll 80 wreq_is CONDITIONAL && pass "h: complete: switched on by itself" || fail "h: the sub-flow stays $(wreq wait-block)"
echo "MEASURED h: $(( $(date +%s) - T0 )) s from the last step's object to the sub-flow being on"
poll 60 ready_ex ex-wait && pass "h: the CR is Ready" || fail "h: not Ready"
kc -n $NS delete $KD ex-wait-otp --wait=true --timeout=180s >/dev/null 2>&1 || fail "h: deleting the step did not complete"
kc -n $NS annotate $KD ex-wait e2e/touch=1 >/dev/null; sleep 60
[ "$(wreq wait-block)" = CONDITIONAL ] && pass "h: a step is removed later: the sub-flow stays on" || fail "h: the sub-flow is $(wreq wait-block)"
kc -n $NS delete $KD ex-wait-cond ex-wait --wait=true --timeout=180s >/dev/null 2>&1 && [ "$(wreq wait-block)" = absent ] && pass "h: the CRs and the sub-flow are deleted" || fail "h: delete did not complete, the sub-flow is $(wreq wait-block)"

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER oasgen=$OASGENV authn=$AUTHNV snowplow=$SNOWV keycloak-chart=$KCCHARTV"
exit $FAILS
