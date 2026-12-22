#!/usr/bin/env bash
# CONTROL: the recipe of snowplow#800 (five object types, one trial each) on a kind cluster with only authn and snowplow.
# (The measurement of the flow-binding guard is run.sh.) Measures how fast the second-writer guard of KeycloakClientFlowBinding sees a KeycloakClient that is created, or removed,
# after an upgrade from keycloak-config-kog 0.20.1 to a published chart, on a throwaway kind cluster with a real Keycloak and
# the delegation stack. The guard lists KeycloakClients cluster-wide through snowplow (snowplow#1815: after such an upgrade
# snowplow may keep answering the list from a cell written by the older chart's stage).
#
#   OASGEN_VERSION=1.16.0 SNOWPLOW_VERSION=1.12.96 KOG_FROM=0.20.1 KOG_TO=0.30.0 tests/snowplow-list-proof/run.sh
#
# SNOWPLOW_IMAGE_TAR=<docker save archive> (optional): that image replaces snowplow's image after the chart install
# (SNOWPLOW_IMAGE_NAME is the tag inside the archive). Every credential is generated here and never printed.
# Result lines: "MEASURE <what> ..." (seconds until the binding names the rival / is bound again, or MISSED after the cap).
set -uo pipefail
export LC_ALL=C
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.96} KCCHARTV=${KC_CHART_VERSION:-0.10.0}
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
kc create ns krateo-system >/dev/null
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

step "a user who may list everything and read /debug (basic login at authn), and snowplow on a local port"
UPW=$(openssl rand -hex 12)
printf %s "$UPW" | kc -n $NS create secret generic proof-admin-password --from-file=password=/dev/stdin >/dev/null
kc apply -f - >/dev/null <<YAML
apiVersion: basic.authn.krateo.io/v1alpha1
kind: User
metadata:
  name: proof-admin
  namespace: $NS
spec:
  displayName: proof admin
  avatarURL: ""
  groups: [proof-admins]
  passwordRef:
    name: proof-admin-password
    namespace: $NS
    key: password
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: proof-admins
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects:
  - {apiGroup: rbac.authorization.k8s.io, kind: Group, name: proof-admins}
YAML
kc -n $NS port-forward svc/authn 18082:8082 > $WK/pfa.log 2>&1 & PFA=$!
kc -n $NS port-forward svc/snowplow 18081:8081 > $WK/pfs.log 2>&1 & PFS=$!
trap 'kill $PFA $PFS 2>/dev/null; cleanup' EXIT
waitfor 24 curl -sS -o /dev/null http://127.0.0.1:18082/strategies && pass "authn reachable" || { fail "authn port-forward"; cat $WK/pfa.log; exit 1; }
TOKEN=""
for _ in $(seq 1 12); do
  TOKEN=$(curl -sS -u "proof-admin:$UPW" http://127.0.0.1:18082/basic/login | jq -r '.accessToken // empty' 2>/dev/null)
  [ -n "$TOKEN" ] && break; sleep 5
done
[ -n "$TOKEN" ] && pass "token from basic login" || { fail "no token from authn"; exit 1; }
sleep 10
curl -sS -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18081/debug/vars | jq -e 'type == "object"' >/dev/null && pass "/debug/vars readable with that token" || { fail "/debug/vars not readable"; curl -sS -i -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18081/debug/vars | head -5; exit 1; }
echo "waiting 5 minutes after snowplow is Ready (boot work)"; sleep 300
export KUBECONFIG=$KCFG CTX=kind-$NAME BASE=http://127.0.0.1:18081 TOKEN
cp "$HERE/setup800.sh" "$HERE/trial800.sh" $WK/
bash $WK/setup800.sh 2>&1 | tail -3
sleep 120
for n in 1 2 3 4 5; do
  step "control trial $n"
  bash $WK/trial800.sh $n 2>&1 | tee -a $OUT/control.log
done
echo
grep -h "^RESULT" $OUT/control.log
exit 0
