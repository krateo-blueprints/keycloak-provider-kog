#!/usr/bin/env bash
# Shared CI stack for the tests that run the keycloak-config-kog chart of THIS checkout against a real Keycloak on a throwaway
# kind cluster. Source it, set the inputs, call stack_up:
#
#   NAME=kc-something OASGEN_VERSION=1.15.0 KOG_KINDS="realm client user" . tests/lib/kind-stack.sh; stack_up
#
# Inputs   NAME (kind cluster name), OASGEN_VERSION, KOG_KINDS (the restDefinitions keys to enable; every other one is switched
#          off from the keys of the chart being installed), optional KC_CHART_VERSION, KC_LOG_LEVEL, OUT, ROOT, NS, CLEANUP_HOOK (a function
#          called by the exit trap before the cluster is deleted, to collect extra logs), KOG_PUBLISHED (start with this
#          published chart version; move to the checkout with kog_install upgrade "$KOG_CHECKOUT"), BEFORE_KOG_HOOK (a function called just
#          before the chart is installed, for example to start something KC_URL points to).
# Provides kc, hm, now, step, pass, fail, FAILS, waitfor, until_cmd, ready, gen, secret, api_admin, admin_token, LOCAL, KC_URL,
#          KC_PUBLIC_URL and the port-forward to Keycloak. Stock oasgen-provider: no snowplow or authn, so only the kinds that are
#          plain OAS verbs (no apiRef delegation) can be enabled through KOG_KINDS.
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside the
# cluster; nothing here prints or stores one.
: "${NAME:?NAME}" "${OASGEN_VERSION:?OASGEN_VERSION}" "${KOG_KINDS:?KOG_KINDS}"
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
OASGENV=$OASGEN_VERSION
ROOT=${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}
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
NS=${NS:-krateo-system}
PF_PID=

stack_cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    [ -n "${CLEANUP_HOOK:-}" ] && "$CLEANUP_HOOK"
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc -n keycloak-system logs statefulset/keycloak --tail=400 > "$OUT/keycloak.log" 2>&1 \
      || kc -n keycloak-system logs -l app=keycloak --tail=400 > "$OUT/keycloak.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  df -h / | tail -1
  rm -f "$KCFG"
}
trap stack_cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
until_cmd() { local t=$1 s=$2; shift 2; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done; return 1; }
ready() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
gen() { openssl rand -hex 16 | tr -d '\n'; }
secret() { # secret NAME VALUE: the value goes in through stdin, never an argument or a log
  printf %s "$2" | kc -n $NS create secret generic "$1" --from-file=password=/dev/stdin >/dev/null
}
# The admin token is minted per call from the blueprint's bootstrap service account (60 s lifespan); never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
api_admin() { # api_admin METHOD PATH-UNDER-/admin/realms [curl args]
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"
}

kog_install() { # kog_install install|upgrade TGZ: the chart with only KOG_KINDS switched on
  local off
  off=$(hm show values "$2" | KINDS="$KOG_KINDS" python3 -c "
import os, sys, yaml
v = yaml.safe_load(sys.stdin)
want = os.environ['KINDS'].split()
bad = [k for k in want if k not in v['restDefinitions']]
assert not bad, 'unknown restDefinitions keys: %s' % bad
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in want))")
  hm "$1" keycloak-config-kog "$2" -n $NS $off \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}

stack_up() {
  step "kind cluster (oasgen $OASGENV)"
  echo "start $(now) load: $(uptime); kind $(kind version); helm $(helm version --short)"
  kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
  kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
  [ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

  step "pull charts"
  mkdir -p $WK/pull && cd $WK/pull
  : > $OUT/versions.txt
  pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
  local P=oci://ghcr.io/krateo-platformops/charts
  pull $P/oasgen-provider-crds $OASGENV; pull $P/oasgen-provider $OASGENV
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
  pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
  # The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
  cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
  hm package $WK/kog-src -d $WK/pull > /dev/null && echo "keycloak-config-kog 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt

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
  # KC_LOG_LEVEL (optional): a Keycloak log-level option value, e.g. "INFO,org.keycloak.broker.saml:debug", set through the chart's additionalOptions
  if [ -n "${KC_LOG_LEVEL:-}" ]; then printf 'keycloak:\n  additionalOptions:\n    - name: log-level\n      value: "%s"\n' "$KC_LOG_LEVEL" > $WK/kc-extra.yaml; fi
  hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system ${KC_LOG_LEVEL:+-f $WK/kc-extra.yaml} \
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

  step "oasgen-provider $OASGENV (stock: no snowplow or authn)"
  hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
  hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

  KOG_CHECKOUT=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOG_START=$KOG_CHECKOUT
  if [ -n "${KOG_PUBLISHED:-}" ]; then pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOG_PUBLISHED; KOG_START=$WK/pull/keycloak-config-kog-$KOG_PUBLISHED.tgz; fi
  [ -n "${BEFORE_KOG_HOOK:-}" ] && "$BEFORE_KOG_HOOK"
  step "keycloak-config-kog ${KOG_PUBLISHED:-0.0.0-ci} (kinds: $KOG_KINDS)"
  kog_install install "$KOG_START" > $WK/k1.log 2>&1 \
    && pass "keycloak-config-kog ${KOG_PUBLISHED:-0.0.0-ci}" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
  waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
  waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
  kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
    && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"

  step "port-forward to Keycloak for the out-of-band admin API"
  kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
  waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
  [ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }
}
