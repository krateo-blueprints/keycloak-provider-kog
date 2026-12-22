#!/usr/bin/env bash
# Measures how fast the second-writer guard of KeycloakClientFlowBinding sees a KeycloakClient that is created, or removed,
# after an upgrade from keycloak-config-kog 0.20.1 to a published chart, on a throwaway kind cluster with a real Keycloak and
# the delegation stack. The guard lists KeycloakClients cluster-wide through snowplow (snowplow#1815: after such an upgrade
# snowplow may keep answering the list from a cell written by the older chart's stage).
#
#   OASGEN_VERSION=1.18.0 AUTHN_VERSION=0.81.0 SNOWPLOW_VERSION=1.12.96 KOG_FROM=0.20.1 KOG_TO=0.30.0 tests/snowplow-list-proof/run.sh
#
# SNOWPLOW_IMAGE_TAR=<docker save archive> (optional): that image replaces snowplow's image after the chart install
# (SNOWPLOW_IMAGE_NAME is the tag inside the archive). Every credential is generated here and never printed.
# Result lines: "MEASURE <what> ..." (seconds until the binding names the rival / is bound again, or MISSED after the cap).
set -uo pipefail
export LC_ALL=C
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.96} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
KOGFROM=${KOG_FROM:-0.20.1} KOGTO=${KOG_TO:?KOG_TO}
CAP=${CAP_S:-420}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-snowplow-list-proof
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
NS=krateo-system
G=keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS logs deploy/snowplow --tail=400 > "$OUT/snowplow.log" 2>&1
    kc -n $NS get keycloakclientflowbindings.$G -A -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/bindings.yaml"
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
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGFROM
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGTO
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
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
if [ -n "${SNOWPLOW_IMAGE_TAR:-}" ]; then
  step "snowplow image from $SNOWPLOW_IMAGE_TAR"
  kind load image-archive "$SNOWPLOW_IMAGE_TAR" --name $NAME > $WK/load.log 2>&1 && pass "image loaded into kind" || { fail "kind load"; tail $WK/load.log; exit 1; }
  CN=$(kc -n $NS get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].name}')
  kc -n $NS set image deploy/snowplow "$CN=${SNOWPLOW_IMAGE_NAME:?SNOWPLOW_IMAGE_NAME}" >/dev/null
  kc -n $NS patch deploy snowplow --type json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/imagePullPolicy\",\"value\":\"Never\"}]" >/dev/null
  kc -n $NS rollout status deploy/snowplow --timeout=600s >/dev/null && pass "snowplow Ready with the loaded image" || { fail "snowplow not Ready with the loaded image"; kc -n $NS get pods; kc -n $NS logs deploy/snowplow --tail=40; exit 1; }
fi
echo "snowplow running image: $(kc -n $NS get pods -l app.kubernetes.io/name=snowplow -o json 2>/dev/null | jq -r '.items[0].status.containerStatuses[0] | "\(.image) \(.imageID)"')" | tee -a $OUT/versions.txt
kc -n $NS get pods -o json | jq -r '.items[]|select(.metadata.name|startswith("snowplow"))|.metadata.name as $n|.status.containerStatuses[]?|"\($n) \(.image) \(.imageID)"' | tee -a $OUT/versions.txt
kc -n $NS logs deploy/snowplow --tail=400 2>/dev/null | grep -iE "build|commit|version" | head -3 | cut -c1-300 | sed 's/^/snowplow log: /' | tee -a $OUT/versions.txt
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
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('realm','client','clientflowbinding','authenticationflow')))"; }
cat > $WK/adm.yaml <<'YAML'
admission:
  allowedNamespaces:
    - e2e-tenant-a
YAML
step "keycloak-config-kog $KOGFROM (realm, client, flow and client-flow-binding kinds only)"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGFROM.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGFROM.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGFROM" || { fail "KOG chart $KOGFROM"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists" || { fail "no admin token"; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc get crd keycloakclientflowbindings.$G && pass "KeycloakClientFlowBinding CRD served" || { fail "CRD missing"; exit 1; }

XB="keycloakclientflowbinding.$G/xns-e2e-binding"
KT=(kubectl --kubeconfig "$KCFG" -n e2e-tenant-a)
xwhy() { "${KT[@]}" get "$XB" -o jsonpath='{.status.reason} | {.status.conditions[*].message}' 2>/dev/null; }
xbound() { [ "$("${KT[@]}" get "$XB" -o jsonpath='{.status.bound}' 2>/dev/null)" = true ] && [ "$("${KT[@]}" get "$XB" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
t_since() { echo $(( $(date +%s) - $1 )); }
# poll every 5 s: "named" = the binding's reason names a rival, "bound" = bound and Ready again. Prints the seconds, or MISSED after CAP.
until_state() { # until_state named|bound LABEL
  local t0 s; t0=$(date +%s)
  while [ "$(t_since "$t0")" -lt "$CAP" ]; do
    if [ "$1" = named ]; then case "$(xwhy)" in *"also declares authenticationFlowBindingOverrides.browser"*) s=$(t_since "$t0"); echo "MEASURE $2 detect_s=$s listed_by_api=$(listed)"; return 0 ;; esac
    else xbound && { s=$(t_since "$t0"); echo "MEASURE $2 clear_s=$s listed_by_api=$(listed)"; return 0; }; fi
    sleep 5
  done
  echo "MEASURE $2 MISSED within ${CAP}s listed_by_api=$(listed) reason=$(xwhy | cut -c1-120)"; return 1
}
listed() { kubectl --kubeconfig "$KCFG" get keycloakclients.$G -A -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.name | startswith("xns-rival"))] | length'; }
rival() { # rival NAME [declare]
  kubectl --kubeconfig "$KCFG" apply -f - >/dev/null <<YAML
apiVersion: $G/v1
kind: KeycloakClient
metadata:
  name: $1
  namespace: e2e-tenant-a
  labels:
    app.kubernetes.io/part-of: snowplow-list-proof
spec:
  configurationRef:
    name: xns-no-such-configuration
    namespace: $NS
  realm: xns-e2e
  clientId: xns-e2e-client
  enabled: true
  protocol: openid-connect
$( [ "${2:-}" = declare ] && printf '  authenticationFlowBindingOverrides:\n    browser: 00000000-0000-0000-0000-000000000000\n' )
YAML
}
rm_rival() {
  "${KT[@]}" delete keycloakclient.$G/$1 --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 \
    || { "${KT[@]}" patch keycloakclient.$G $1 --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; "${KT[@]}" delete keycloakclient.$G/$1 --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1; }
}

step "fixture on $KOGFROM: realm, client, flow and binding in e2e-tenant-a"
kubectl --kubeconfig "$KCFG" apply -f "$ROOT/demo/stepup-ladder-krateo/ci/crossns.yaml" >/dev/null && pass "fixture applied" || { fail "fixture"; exit 1; }
T0=$(date +%s); until xbound; do [ "$(t_since "$T0")" -gt 900 ] && break; sleep 10; done
xbound && pass "the binding is bound and Ready on $KOGFROM after $(t_since "$T0") s" || { fail "binding not bound on $KOGFROM: $(xwhy)"; exit 1; }
echo "letting the old chart's stage reconcile (about 2 polls)"; sleep 420

step "helm upgrade keycloak-config-kog $KOGFROM -> $KOGTO (no --reuse-values); snowplow is NOT restarted"
hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGTO.tgz -n $NS -f $WK/adm.yaml $(only_kinds ./keycloak-config-kog-$KOGTO.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k2.log 2>&1 \
  && pass "helm upgrade" || { fail "helm upgrade"; tail -20 $WK/k2.log; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready after the upgrade" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; }
T0=$(date +%s); until xbound; do [ "$(t_since "$T0")" -gt 900 ] && break; sleep 10; done
xbound && pass "the binding is bound and Ready on $KOGTO after $(t_since "$T0") s" || { fail "binding not bound on $KOGTO: $(xwhy)"; exit 1; }
sleep 60
echo "snowplow pods at the start of the measurements: $(kc -n $NS get pods -o json | jq -r '[.items[]|select(.metadata.name|startswith("snowplow"))|"\(.metadata.name) restarts=\(.status.containerStatuses[0].restartCount)"]|join(", ")')"

step "M1. a KeycloakClient that declares the binding's override key is CREATED after the upgrade"
rival xns-rival-new declare
until_state named "create-after-upgrade"
rm_rival xns-rival-new
until_state bound "removal-of-that-rival"
step "M2. a KeycloakClient that is listed WITHOUT the key is UPDATED to declare it"
rival xns-rival-upd
sleep 120
xbound && echo "CONTROL listed rival without a key: binding stays bound" || echo "CONTROL FAILED: binding not bound with a rival that declares nothing: $(xwhy | cut -c1-160)"
"${KT[@]}" patch keycloakclient.$G xns-rival-upd --type merge -p '{"spec":{"authenticationFlowBindingOverrides":{"browser":"00000000-0000-0000-0000-000000000000"}}}' >/dev/null
until_state named "update-to-declare"
rm_rival xns-rival-upd
until_state bound "removal-of-the-updated-rival"
step "M3. a second new rival, created later"
rival xns-rival-two declare
until_state named "second-create"
rm_rival xns-rival-two
until_state bound "removal-of-the-second-rival"
step "summary"
echo "SUMMARY snowplow=${SNOWPLOW_LABEL:-$SNOWV} chart $KOGFROM->$KOGTO done $(now)"
exit 0
