#!/usr/bin/env bash
# CI rehearsal of the step-up ladder demo on a throwaway kind cluster: installs the stack at the versions below,
# then runs the demo's own run.sh (apply, accept), the Ready-flap log, a second accept, and cleanup.
#
#   KOG_VERSION=local OASGEN_VERSION=1.11.0 ./ci/rehearse.sh
#
# Env: KOG_VERSION (a published chart version, or `local` to package helm/keycloak-config-kog of this checkout as
# 0.19.0-ci: the demo needs KeycloakClientFlowBinding, which no published chart ships yet), OASGEN_VERSION (required); REALM_VERSION (0.7.5), SNOWPLOW_VERSION (1.12.90), AUTHN_VERSION
# (0.61.0; >= 0.63.0 exercises spec.listed), KC_CHART_VERSION (0.4.2: Keycloak is that chart's default image), OUT (artifact dir, ./out).
# Needs kind, kubectl, helm, jq, openssl, docker. Every credential is generated inside the cluster and piped into a
# Secret; nothing here prints or stores one.
# Exit status: non-zero only if the stack or a CR does not settle or an acceptance check fails. A Ready flap under
# edit is RECORDED (out/ready-flap.log, out/flap-summary.txt), never a failure.
set -uo pipefail
DEMO=$(cd "$(dirname "$0")/.." && pwd)
NAME=kc-stepup-rehearsal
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
# The public hostname is an https URL (the chart's schema requires it, and demo's is one); nothing serves it here.
# Every in-cluster call goes to the http Service URL, which Keycloak serves too (httpEnabled), and the issuer is
# read from discovery or configured with explicit endpoints, so the issuer has demo's shape.
KC_PUBLIC_URL=https://keycloak.example.com
KC_URL=http://keycloak-service.keycloak-system.svc.cluster.local:8080
AUTHN_URL=http://authn.krateo-system.svc.cluster.local:8082
KOGV=${KOG_VERSION:?KOG_VERSION} REALMV=${REALM_VERSION:-0.7.5} OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} SNOWV=${SNOWPLOW_VERSION:-1.12.90} AUTHNV=${AUTHN_VERSION:-0.61.0} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ $rc != 0 ] && [ -s "$KCFG" ]; then
    kc get pods -A -o wide > $OUT/diag-pods.txt 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -150 > $OUT/diag-events.txt
    kc get pods -A -o json 2>/dev/null | jq -r '.items[]|.metadata.namespace as $ns|.metadata.name as $n|(.status.containerStatuses // [])[]|select(.restartCount>0 or (.lastState.terminated.reason // "") != "")|[$ns,$n,.name,(.restartCount|tostring),(.lastState.terminated.reason // "-")]|@tsv' > $OUT/diag-restarts-oom.tsv
    kc -n keycloak-system logs deploy/keycloak-operator --tail=80 > $OUT/diag-keycloak-operator.log 2>&1
    kc describe pods -A 2>/dev/null | grep -E "^Name:|Warning|OOMKilled|Insufficient|FailedScheduling" > $OUT/diag-describe-warnings.txt
  fi
  for ns in krateo-system keycloak-system; do
    kc -n $ns get pods -o wide > $OUT/final-pods-$ns.txt 2>&1
  done
  kc -n krateo-system logs deploy/authn --tail=300 > $OUT/authn.log 2>&1
  kc -n krateo-system logs deploy/oasgen-provider --tail=300 > $OUT/oasgen.log 2>&1
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  echo "kind clusters now: [$(kind get clusters 2>&1 | tr '\n' ' ')]"
  echo "containers named $NAME: [$(docker ps -a --filter name=$NAME --format '{{.Names}}')]"
  df -h / | tail -1
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

step "unit test: the authn Secret ownership predicate"
"$DEMO/ci/test-claim.sh" 2>&1 | tee "$OUT/test-claim.log"; [ "${PIPESTATUS[0]}" = 0 ] && pass "claim predicate unit test" || fail "claim predicate unit test"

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
if [ "$KOGV" = local ]; then
  KOGV=0.19.0-ci
  cp -r "$DEMO/../../helm/keycloak-config-kog" $WK/kogsrc && sed -i "s/CHART_VERSION/$KOGV/g" $WK/kogsrc/Chart.yaml \
    && helm package $WK/kogsrc -d $WK/pull > $WK/pkg.log 2>&1 || { fail "package the local chart"; cat $WK/pkg.log; exit 1; }
  echo "keycloak-config-kog $KOGV packaged from the checkout (helm/keycloak-config-kog)" | tee -a $OUT/versions.txt
else
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi
# UPGRADE_FROM=<published version>: install THAT chart first, apply the demo as it was before this change (the two-step
# apply), then helm upgrade to the chart above without --reuse-values and check nothing moved.
INSTALLV=$KOGV
# STUCK_FROM_REF=<git ref>: install the chart of THAT commit first (a chart whose binding could be left create-pending),
# reproduce the stuck binding, then helm upgrade to the chart above and check that it recovers by itself.
if [ -n "${STUCK_FROM_REF:-}" ]; then
  INSTALLV=0.19.0-old
  # The commit lives on the history of a merged pull request: make sure it is fetched, whatever the checkout fetched.
  git -C "$DEMO/../.." cat-file -e "$STUCK_FROM_REF^{commit}" 2>/dev/null || git -C "$DEMO/../.." fetch -q origin "$STUCK_FROM_REF" || { fail "fetch $STUCK_FROM_REF"; exit 1; }
  mkdir -p $WK/oldchart && git -C "$DEMO/../.." archive "$STUCK_FROM_REF:helm/keycloak-config-kog" | tar -x -C $WK/oldchart \
    && sed -i "s/CHART_VERSION/$INSTALLV/g" $WK/oldchart/Chart.yaml && helm package $WK/oldchart -d $WK/pull > $WK/pkgold.log 2>&1 \
    || { fail "package the chart of $STUCK_FROM_REF"; cat $WK/pkgold.log; exit 1; }
  echo "keycloak-config-kog $INSTALLV packaged from $STUCK_FROM_REF" | tee -a $OUT/versions.txt
fi
if [ -n "${UPGRADE_FROM:-}" ]; then INSTALLV=$UPGRADE_FROM; pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $INSTALLV; fi
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm $REALMV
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

step "keycloak-config-kog $INSTALLV, krateo-keycloak-realm $REALMV"
hm install keycloak-config-kog ./keycloak-config-kog-$INSTALLV.tgz -n krateo-system \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $INSTALLV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n krateo-system get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n krateo-system get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n krateo-system wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n krateo-system get restdefinitions; }
waitfor 60 kc -n krateo-system wait --for=condition=Ready pods --all --timeout=5s || kc -n krateo-system get pods
if [ -n "${STUCK_FROM_REF:-}" ]; then
  exec > >(tee -a $OUT/stuck.log) 2>&1
  export KUBECONFIG=$KCFG KEYCLOAK_URL=$KC_PUBLIC_URL KC_INTERNAL_URL=$KC_URL
  step "STUCK: the binding of $STUCK_FROM_REF applied BEFORE its realm exists"
  OBJ=keycloakclientflowbinding.keycloak.ogen.krateo.io/ordering-e2e-binding
  kc apply -f "$DEMO/ci/ordering-binding.yaml" >/dev/null || { fail "apply the binding"; exit 1; }
  T0=$(date +%s); PEND=""
  while [ $(( $(date +%s) - T0 )) -lt 300 ]; do
    PEND=$(kc -n krateo-system get $OBJ -o jsonpath='{.metadata.annotations.krateo\.io/external-create-pending}' 2>/dev/null)
    [ -n "$PEND" ] && break; sleep 10
  done
  echo "binding on the old chart: pending=${PEND:-none}; $(kc -n krateo-system get $OBJ -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason} {.status.conditions[?(@.type=="Ready")].message}' | cut -c1-300)"
  [ -n "$PEND" ] && echo "STUCK PASS reproduced: the binding carries krateo.io/external-create-pending ($PEND) on $STUCK_FROM_REF" || echo "STUCK FAIL not reproduced: no create-pending annotation within 5 min on $STUCK_FROM_REF"
  kc apply -f "$DEMO/ci/ordering-rest.yaml" >/dev/null || { fail "apply the realm, client and flow"; exit 1; }
  for t in keycloakrealm keycloakclient keycloakauthenticationflow; do
    kc -n krateo-system wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=stepup-ordering-e2e --timeout=300s >/dev/null 2>&1 \
      && echo "STUCK PASS $t Ready" || { echo "STUCK FAIL $t not Ready"; FAILS=$((FAILS+1)); }
  done
  sleep 120
  RDY=$(kc -n krateo-system get $OBJ -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
  echo "STUCK INFO 2 min after the realm, client and flow are Ready, the binding on the old chart has Ready=${RDY:-absent}, pending=$(kc -n krateo-system get $OBJ -o jsonpath='{.metadata.annotations.krateo\.io/external-create-pending}')"
  step "STUCK: helm upgrade $STUCK_FROM_REF -> $KOGV (no --reuse-values)"
  if hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n krateo-system \
      --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k3.log 2>&1; then
    echo "STUCK PASS helm upgrade"
    E2E_ONLY=ordering E2E_N=8 WAIT_S=900 OUT=$OUT "$DEMO/ci/binding-e2e.sh" 2>&1 | sed 's/^E2E 8/STUCK recovery/' | tee $OUT/stuck-recovery.log
    [ "${PIPESTATUS[0]}" = 0 ] && echo "STUCK PASS the stuck binding recovered after the upgrade, with nobody touching its annotations" || { echo "STUCK FAIL the stuck binding did not recover"; FAILS=$((FAILS+1)); }
  else
    # Measured: the chart of that commit and this one disagree on the RestDefinition's additionalStatusFields (found became bound), and the
    # RestDefinition CRD refuses to change an existing entry once the CRD has been generated. That commit never shipped in a release.
    echo "STUCK INFO helm upgrade refused: $(grep -o 'AdditionalStatusFields is append-only[^"]*' $WK/k3.log | head -1)"
    echo "STUCK INFO what an operator can still do to the stuck binding without touching annotations: delete it (180 s)"
    if kc -n krateo-system delete $OBJ --wait=true --timeout=180s > $WK/del.log 2>&1; then echo "STUCK INFO the stuck binding deleted cleanly"; else echo "STUCK INFO the stuck binding did NOT delete in 180 s: $(tail -2 $WK/del.log | cut -c1-300)"; fi
    echo "STUCK INFO binding after the attempt: $(kc -n krateo-system get $OBJ -o jsonpath='{.metadata.deletionTimestamp} pending={.metadata.annotations.krateo\.io/external-create-pending} Ready={.status.conditions[?(@.type=="Ready")].reason}' 2>&1 | cut -c1-200)"
  fi
  echo "SUMMARY FAILS=$FAILS $(now)"
  exit $FAILS
fi
cat > $WK/realm-values.yaml <<'YAML'
oidcConfig:
  enabled: false
parentClient:
  redirectUris:
    - https://portal.example.com/auth?kind=oidc
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
YAML
hm install krateo-keycloak-realm ./krateo-keycloak-realm-$REALMV.tgz -n krateo-system -f $WK/realm-values.yaml > $WK/r1.log 2>&1 \
  && pass "krateo-keycloak-realm $REALMV" || { fail "realm chart"; tail -20 $WK/r1.log; exit 1; }
waitfor 120 kc -n krateo-system wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io/krateo keycloakclient.keycloak.ogen.krateo.io/krateo-krateo-portal --timeout=5s && pass "realm CR Ready" || { fail "realm CR not Ready"; kc -n krateo-system get keycloakrealm,keycloakclient -o wide; }
kc -n krateo-system get keycloakrealm,keycloakclient,keycloakgroup 2>&1 | tee $OUT/realm-chart-crs.txt
kc -n krateo-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' >> $OUT/versions.txt

export KUBECONFIG=$KCFG KEYCLOAK_URL=$KC_PUBLIC_URL KC_INTERNAL_URL=$KC_URL
if [ -n "${UPGRADE_FROM:-}" ]; then
  exec > >(tee -a $OUT/upgrade.log) 2>&1
  step "UPGRADE $UPGRADE_FROM -> $KOGV: the demo as it was before this change, applied on $UPGRADE_FROM"
  # The last demo that applies on a chart without KeycloakClientFlowBinding: the two-step apply, as it was on main just before
  # the binding kind landed.
  BASE=${UPGRADE_DEMO_REF:-19a863f1a15da3925a16fdccaaafb3a5df377f60}
  git -C "$DEMO/../.." cat-file -e "$BASE^{commit}" 2>/dev/null || git -C "$DEMO/../.." fetch -q origin "$BASE" || { fail "fetch $BASE"; exit 1; }
  mkdir -p $WK/olddemo && git -C "$DEMO/../.." archive "$BASE:demo/stepup-ladder-krateo" | tar -x -C $WK/olddemo && [ -x $WK/olddemo/run.sh ] || { fail "extract the demo at $BASE"; exit 1; }
  ( cd $WK/olddemo && ./run.sh apply ) 2>&1 | tee $OUT/upgrade-apply-old.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "old demo applied on $UPGRADE_FROM (base ${BASE:0:7})" || { fail "old demo apply"; exit 1; }
  step "snapshot (hack/check-version-move.sh --snapshot)"
  VM=$DEMO/../../hack/check-version-move.sh
  CTXN=kind-$NAME
  SNAP=$WK/snap.json
  "$VM" --context $CTXN --kubeconfig "$KCFG" --snapshot $SNAP --namespace krateo-system 2>&1 | tee $OUT/upgrade-snapshot.log
  [ "${PIPESTATUS[0]}" = 0 ] && pass "snapshot recorded" || { fail "snapshot"; exit 1; }
  step "helm upgrade keycloak-config-kog $UPGRADE_FROM -> $KOGV (no --reuse-values)"
  hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n krateo-system \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k2.log 2>&1 \
    && echo "UPGRADE PASS helm upgrade $UPGRADE_FROM -> $KOGV" || { echo "UPGRADE FAIL helm upgrade"; tail -20 $WK/k2.log; fail "helm upgrade"; exit 1; }
  T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  waitfor 120 kc get crd keycloakclientflowbindings.keycloak.ogen.krateo.io && echo "UPGRADE PASS the KeycloakClientFlowBinding CRD exists" || { echo "UPGRADE FAIL no KeycloakClientFlowBinding CRD"; FAILS=$((FAILS+1)); }
  kc -n krateo-system wait --for=condition=Ready restdefinition/keycloak-config-kog-clientflowbinding --timeout=600s >/dev/null 2>&1 \
    && echo "UPGRADE PASS the new RestDefinition keycloak-config-kog-clientflowbinding is Ready" || { echo "UPGRADE FAIL the new RestDefinition is not Ready"; FAILS=$((FAILS+1)); kc -n krateo-system get restdefinitions; }
  "$VM" --context $CTXN --kubeconfig "$KCFG" --expect-chart-version $KOGV --verify $SNAP --namespace krateo-system --since $T0 \
    --require krateo-system/stepup-test,krateo-system/stepup-browser 2>&1 | tee $OUT/upgrade-verify.log
  # Exit 3 (NOT-EXERCISED) is accepted for exactly ONE arm, by design: arm 6, the findby pagination arm. A KeycloakUser whose
  # identifier is already in status is read by get, never by findby, so a read after the move cannot show whether a user
  # beyond the first findby page would be adopted; only a NEW user could, and an upgrade of an existing install has none.
  # Anything else (a different arm not exercised, a second one, a FAIL, a REFUSED, or exit 1 or 2) fails.
  VMRC=${PIPESTATUS[0]}
  NEX=$(grep -c "^NOT-EXERCISED " $OUT/upgrade-verify.log)
  echo "UPGRADE INFO the NOT-EXERCISED line: $(grep "^NOT-EXERCISED " $OUT/upgrade-verify.log | cut -c1-160)"
  if { [ "$VMRC" = 0 ] || { [ "$VMRC" = 3 ] && [ "$NEX" = 1 ] && grep -q "^NOT-EXERCISED KeycloakUser count read" $OUT/upgrade-verify.log; }; } \
     && grep -q "REFUSED 0, FAIL 0" $OUT/upgrade-verify.log && grep -q "^PASS .*snapshot custom resources are present with unchanged identifiers" $OUT/upgrade-verify.log; then
    echo "UPGRADE PASS hack/check-version-move.sh --verify (exit $VMRC): every snapshot CR still Ready with an unchanged identifier, all RestDefinitions Ready, no event regressions; the single NOT-EXERCISED arm is the findby pagination one"
  else echo "UPGRADE FAIL check-version-move --verify (exit $VMRC, $NEX not-exercised arm(s))"; FAILS=$((FAILS+1)); fi
  for t in keycloakclient keycloakauthenticationflow keycloakauthenticationexecution; do
    kc -n krateo-system wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=stepup-ladder-krateo --timeout=300s >/dev/null 2>&1 \
      && echo "UPGRADE PASS $t still Ready after the upgrade" || { echo "UPGRADE FAIL $t not Ready after the upgrade"; FAILS=$((FAILS+1)); }
  done
  echo "SUMMARY FAILS=$FAILS $(now)"
  exit $FAILS
fi
step "DEMO SET: run.sh apply"
cd "$DEMO"
./run.sh apply 2>&1 | tee $OUT/apply.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "run.sh apply" || fail "run.sh apply"
grep -qE "^guard: recorded [1-9][0-9]* protected object" $OUT/apply.log && pass "guard recorded protected objects" || fail "guard did not record any protected object"
step "control OIDCConfig (listed): the positive control of the /strategies check, removed after the second accept"
kc -n krateo-system apply -f - >/dev/null <<YAML
apiVersion: oidc.authn.krateo.io/v1alpha1
kind: OIDCConfig
metadata:
  name: strategies-control
  namespace: krateo-system
  labels:
    app.kubernetes.io/part-of: stepup-rehearsal-control
spec:
  issuer: $KC_PUBLIC_URL/realms/krateo
  authorizationURL: $KC_PUBLIC_URL/realms/krateo/protocol/openid-connect/auth
  tokenURL: $KC_URL/realms/krateo/protocol/openid-connect/token
  userInfoURL: $KC_URL/realms/krateo/protocol/openid-connect/userinfo
  clientID: strategies-control
  clientSecret:
    name: stepup-test-client
    namespace: krateo-system
    key: secret
  redirectURI: https://strategies-control.invalid/callback
  graphics:
    displayName: Strategies control
    icon: key
    backgroundColor: "#6b7280"
    textColor: "#ffffff"
YAML
[ "$(kc -n krateo-system get oidcconfig strategies-control -o name 2>/dev/null)" ] && pass "control OIDCConfig created" || fail "control OIDCConfig not created"
step "DEMO SET: run.sh accept"
./run.sh accept 2>&1 | tee $OUT/accept.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "run.sh accept" || fail "run.sh accept"
grep -qE '^CHECK strategies PASS +controls present \(.*strategies-control' $OUT/accept.log \
  && pass "GET /strategies lists the control OIDCConfig" || fail "authn $AUTHNV: the control OIDCConfig is not in /strategies"
# authn >= 0.63.0 (chart and crds) must take the unlisted path; older must take the WARN path.
if [ "$(printf '%s\n0.63.0\n' "$AUTHNV" | sort -V | head -1)" = 0.63.0 ]; then
  grep -q '^unlisted: spec.listed=false read back' $OUT/accept.log && ! grep -q '^WARN: ' $OUT/accept.log \
    && pass "OIDCConfig unlisted (read-back false)" || fail "authn $AUTHNV: expected the unlisted read-back"
  grep -qE '^CHECK strategies PASS +stepup-demo absent$' $OUT/accept.log \
    && pass "GET /strategies does not name stepup-demo" || fail "authn $AUTHNV: expected /strategies to omit stepup-demo"
else
  grep -q '^WARN: .*spec.listed' $OUT/accept.log && ! grep -q '^unlisted:' $OUT/accept.log \
    && pass "WARN path (CRD lacks spec.listed)" || fail "authn $AUTHNV: expected the WARN path"
  grep -qE '^CHECK strategies PASS +stepup-demo listed' $OUT/accept.log \
    && pass "GET /strategies names stepup-demo (expected before 0.63.0)" || fail "authn $AUTHNV: expected /strategies to name stepup-demo"
fi

step "READY-FLAP log (3 min)"
./scripts/ready-flap.sh 180 2 2>&1 | tee $OUT/ready-flap.log
{ echo "transitions (a change of a CR's Ready, first sightings excluded): $(grep -c ' Ready .* -> ' $OUT/ready-flap.log | tr -d ' ') total, $(grep ' Ready .* -> ' $OUT/ready-flap.log | grep -vc '(first seen)')"; grep ' Ready .* -> ' $OUT/ready-flap.log | grep -v '(first seen)'; } > $OUT/flap-summary.txt; cat $OUT/flap-summary.txt
step "settle after the edits: every demo CR Ready again (10 min window; a CR that never settles fails the run)"
T0=$(date +%s)
for t in keycloakclient keycloakauthenticationflow keycloakauthenticationexecution keycloakuser keycloakrequiredaction; do
  kc -n krateo-system wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=stepup-ladder-krateo --timeout=600s >/dev/null 2>&1 \
    && pass "$t Ready" || fail "$t not Ready within 10 min after the edits"
done
echo "settled $(( $(date +%s) - T0 )) s after the end of the flap log" | tee -a $OUT/flap-summary.txt
step "accept again after the flap (state still good?)"
./run.sh accept 2>&1 | tee $OUT/accept-after-flap.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "accept after flap" || fail "accept after flap"
step "KeycloakClientFlowBinding e2e (ci/binding-e2e.sh)"
WAIT_S=900 OUT=$OUT "$DEMO/ci/binding-e2e.sh" 2>&1 | tee $OUT/binding-e2e.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "binding e2e" || fail "binding e2e"
kc -n krateo-system delete oidcconfig -l app.kubernetes.io/part-of=stepup-rehearsal-control --ignore-not-found >/dev/null && pass "control OIDCConfig removed" || fail "control OIDCConfig not removed"
step "cleanup via run.sh"
# The authn Secrets exist before cleanup (accept made them; names only), else the assertion below proves nothing.
kc -n krateo-system get secret stepup-demo-clientconfig-stepup -o name >/dev/null 2>&1 \
  && pass "authn step-up Secret exists before cleanup" || fail "authn step-up Secret does not exist before cleanup"
./run.sh cleanup 2>&1 | tee $OUT/cleanup.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "run.sh cleanup exits 0" || fail "run.sh cleanup exits non-zero"
for sn in stepup-demo-clientconfig-stepup stepup-demo-clientconfig; do
  kc -n krateo-system get secret $sn -o name >/dev/null 2>&1 && fail "authn Secret $sn still exists after cleanup" || pass "authn Secret $sn gone after cleanup"
done
grep -q "^deleted: secret/stepup-demo-clientconfig-stepup " $OUT/cleanup.log && pass "step-up Secret deleted by claim match" || fail "step-up Secret not deleted by claim match"
grep -q '^nothing left: ' $OUT/cleanup.log && ! grep -q '^left: ' $OUT/cleanup.log && pass "cleanup reports nothing left" || fail "cleanup reports objects left"
grep -q "^guard: keycloak-admin uid unchanged\|^guard: keycloakuserconfiguration/keycloak-admin uid unchanged" $OUT/cleanup.log && pass "guard: keycloak-admin uid unchanged after cleanup" || fail "guard did not confirm keycloak-admin"
echo "SUMMARY FAILS=$FAILS $(now)"
exit $FAILS
