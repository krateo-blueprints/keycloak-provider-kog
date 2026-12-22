#!/usr/bin/env bash
# Compatibility check of oasgen-provider and rest-dynamic-controller releases against this KOG and the released krateo-keycloak-realm chart,
# on a throwaway kind cluster with a real Keycloak. Public charts and images only.
#
#   OASGEN_FROM=1.16.0 OASGEN_TO=1.19.0 KOG_VERSION=0.27.0 tests/oasgen-compat/run.sh      # upgrade with everything in place
#   OASGEN_FROM=1.19.0 KOG_VERSION=0.27.0 tests/oasgen-compat/run.sh                        # fresh install of the new release
#   KOG_VERSION=local ...                                                                    # the chart of this checkout instead of a release
# Acceptance lines (PASS/FAIL): every RestDefinition generates its CRD and its controller becomes Ready; the released realm chart is completely
# Ready; the controllers run the image tag of the oasgen release; after an upgrade nothing is recreated (UIDs of RestDefinitions, controllers, CRDs and
# custom resources compared) and Keycloak's admin events stay the same across the upgrade and two polls; a real change does produce an event (positive
# control); no controller logs a write after the upgrade; no pod of the namespace restarts.
set -uo pipefail
FROMV=${OASGEN_FROM:?OASGEN_FROM} TOV=${OASGEN_TO:-$FROMV} KOG_VERSION=${KOG_VERSION:-0.27.0} AUTHNV=${AUTHN_VERSION:-0.81.0} SNOWV=${SNOWPLOW_VERSION:-1.12.96} KCCHARTV=${KC_CHART_VERSION:-0.12.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-oasgen-compat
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
REALM=compat
PF_PID=
KD=
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-controller$'); do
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

step "kind cluster (oasgen $FROMV, authn $AUTHNV, snowplow $SNOWV)"
echo "start $(now) load: $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "pull charts"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/oasgen-provider-crds $FROMV; pull $P/oasgen-provider $FROMV
[ "$TOV" != "$FROMV" ] && { pull $P/oasgen-provider-crds $TOV; pull $P/oasgen-provider $TOV; }
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm ${REALM_CHART_VERSION:-0.24.0}
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
if [ "$KOG_VERSION" = local ]; then
  KOGV=0.0.0-ci
  cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
  sed -i.bak "s/CHART_VERSION/$KOGV/g" $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
  hm package $WK/kog-src -d $WK/pull > /dev/null && echo "keycloak-config-kog $KOGV (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
else
  KOGV=$KOG_VERSION; pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi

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

step "authn $AUTHNV, snowplow $SNOWV, oasgen-provider $FROMV"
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
hm install oasgen-provider-crds ./oasgen-provider-crds-$FROMV.tgz -n krateo-system --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$FROMV.tgz -n krateo-system -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

step "keycloak-config-kog $KOGV (every kind)"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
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



# ======================================================================================================================
# the compatibility checks
# ======================================================================================================================
REALMV=${REALM_CHART_VERSION:-0.24.0}
RELEASE_REALM=compat
step "the released krateo-keycloak-realm chart $REALMV, installed once, at oasgen $FROMV"
cat > $WK/realm-values.yaml <<YAML
realm:
  name: $RELEASE_REALM
  displayName: Compat
  adminEvents:
    enabled: true
    includeRepresentation: true
configuration:
  name: keycloak-admin
oidcConfig:
  enabled: false
groups:
  - name: admins
  - name: tenants
    children:
      - name: team-a
      - name: team-b
parentClient:
  enabled: true
  clientId: compat-portal
  name: Compat portal
  redirectUris:
    - http://127.0.0.1:65500/callback
YAML
hm install krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-$REALMV.tgz -n $NS -f $WK/realm-values.yaml > $WK/realm.log 2>&1 \
  && pass "krateo-keycloak-realm $REALMV installed" || { fail "realm chart"; tail -20 $WK/realm.log; exit 1; }
KOGKINDS() { kc api-resources --api-group=keycloak.ogen.krateo.io --namespaced=true -o name 2>/dev/null | grep -v configurations; }
notready() { # every KOG object of the release that does NOT have Ready=True: a missing condition counts as not ready (a new object has none yet)
  for res in $(KOGKINDS); do
    kc -n $NS get $res -o json 2>/dev/null | jq -r --arg r "$res" '.items[] | select(([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length) == 0) | "\($r)/\(.metadata.name)(\(if ([.status.conditions[]? | select(.type=="Ready")] | length) == 0 then "no Ready condition" else "Ready=" + (.status.conditions[] | select(.type=="Ready") | .status) end))"'
  done
  kc -n $NS get restdefinitions -o json | jq -r '.items[] | select(([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length) == 0) | "restdefinition/\(.metadata.name)"'
}
allready() { [ -z "$(notready)" ]; }
until_cmd 30 10 allready && pass "the whole release is Ready: every KOG object has Ready=True (a missing condition would count as not ready), and every RestDefinition" || { fail "not Ready: $(notready | tr '\n' ' ')"; kc -n $NS get pods; }
echo "KOG objects of the release, by kind:"; for res in $(KOGKINDS); do n=$(kc -n $NS get $res -o name 2>/dev/null | wc -l); [ "$n" -gt 0 ] && echo "  $res: $n"; done
RDN=$(kc -n $NS get restdefinitions -o name | wc -l)
CTL=$(kc -n $NS get deploy -o json | jq '[.items[] | select(.metadata.name | test("-controller$")) | select((.status.readyReplicas // 0) >= 1)] | length')
echo "RestDefinitions: $RDN; Ready controller Deployments: $CTL"
[ "$RDN" = "$CTL" ] && [ "$RDN" -gt 0 ] && pass "every kind: $RDN RestDefinitions, $RDN controllers Ready" || fail "RestDefinitions $RDN, Ready controllers $CTL"
CRDN=$(kc get crd -o name | grep -c keycloak.ogen.krateo.io)
echo "CRDs of the group: $CRDN"
[ "$CRDN" -ge "$RDN" ] && pass "every RestDefinition generated its CRD ($CRDN CRDs for $RDN RestDefinitions, Configuration CRDs included)" || fail "CRDs $CRDN < RestDefinitions $RDN"

step "admin events of realm $RELEASE_REALM: declared by the chart's values, so nothing is changed behind the controller's back"
ev=$(curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$RELEASE_REALM" | jq -r '"\(.adminEventsEnabled) \(.adminEventsDetailsEnabled)"')
[ "$ev" = "true true" ] && pass "admin events and their details are on, from the chart's values" || fail "admin events: $ev"
evrep() { # what each UPDATE REALM event wrote: time and the scalar fields of its representation (names matching secret|password|key|token|smtp left out)
  curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$RELEASE_REALM/admin-events?max=5000&resourceTypes=REALM&operationTypes=UPDATE" | jq -r 'if type=="array" then .[] | "  UPDATE REALM at \(.time/1000|floor|todate): \((.representation // "{}") | fromjson? // {} | to_entries | map(select((.value|type)!="object" and (.value|type)!="array" and (.key|test("secret|password|key|token|smtp";"i")|not))) | map("\(.key)=\(.value|tostring|.[0:40])") | join(" "))" else "unreadable" end'
}
events() { curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$RELEASE_REALM/admin-events?max=5000" | jq 'if type=="array" then length else -1 end'; }
evkinds() { curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$RELEASE_REALM/admin-events?max=5000" | jq -r 'if type=="array" then [.[] | "\(.operationType) \(.resourceType)"] | group_by(.) | map("\(length) x \(.[0])") | .[] else "unreadable" end'; }
sleep 20; E0=$(events); echo "events after switching on: $E0"
snap() { # snap FILE: what must not change
  {
    for r in restdefinitions deployments; do kc -n $NS get $r -o json | jq -r '.items[] | "\(.kind) \(.metadata.name) \(.metadata.uid)"'; done
    for res in $(KOGKINDS); do kc -n $NS get $res -o json 2>/dev/null | jq -r '.items[] | "\(.kind) \(.metadata.name) \(.metadata.uid)"'; done
    kc get crd -o json | jq -r '.items[] | select(.metadata.name | endswith("keycloak.ogen.krateo.io")) | "CRD \(.metadata.name) \(.metadata.uid)"'
  } | sort > "$1"
}
restarts() { kc -n $NS get pods -o json | jq -r '.items[] | "\(.metadata.name | sub("-[a-z0-9]+-[a-z0-9]+$"; "")) \([.status.containerStatuses[]?.restartCount] | add // 0)"' | sort; }
images() { kc -n $NS get deploy -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.template.spec.containers[0].image)"' | sort; }
snap $WK/snap-before.txt; restarts > $WK/rs-before.txt; images > $WK/img-before.txt
echo "objects recorded: $(wc -l < $WK/snap-before.txt); images before:"; grep -E "oasgen-provider|snowplow|realm-controller|-controller " $WK/img-before.txt | head -4

if [ "$FROMV" != "$TOV" ]; then
  step "upgrade oasgen-provider $FROMV -> $TOV with everything in place"
  T_UP=$(now); kc -n $NS logs deploy/oasgen-provider --tail=1 >/dev/null 2>&1
  hm upgrade oasgen-provider-crds ./oasgen-provider-crds-$TOV.tgz -n $NS --wait > $WK/up1.log 2>&1 && pass "oasgen-provider-crds $TOV" || { fail "crds upgrade"; tail $WK/up1.log; exit 1; }
  hm upgrade oasgen-provider ./oasgen-provider-$TOV.tgz -n $NS -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/up2.log 2>&1 && pass "oasgen-provider $TOV" || { fail "oasgen upgrade"; tail $WK/up2.log; exit 1; }
  # the generated controllers are rolled to the new tag by oasgen-provider: wait until every controller runs it and is Ready
  rolled() { images | grep -E -- '-controller ' | grep -vq -- ":\(v\)\?$TOV\b" && return 1; kc -n $NS get deploy -o json | jq -e '[.items[] | select(.metadata.name | test("-controller$")) | select((.status.updatedReplicas // 0) != (.spec.replicas // 1) or (.status.readyReplicas // 0) < 1)] | length == 0' >/dev/null; }
  until_cmd 120 10 rolled && pass "every generated controller runs the $TOV image and is Ready" || { fail "controllers not on $TOV"; images | grep -- '-controller ' | head; }
else
  T_UP=$(now)
  echo "fresh mode: oasgen $FROMV, no upgrade"
fi
until_cmd 30 10 allready && pass "after the upgrade every KOG object has Ready=True again, and every RestDefinition" || fail "not Ready: $(notready | tr '\n' ' ')"
echo "images now:"; images | grep -E "oasgen-provider|-controller " | head -4
images | grep -- '-controller ' | grep -q -- "$TOV" && pass "the controllers' image tag is the oasgen release's ($TOV)" || fail "controller images: $(images | grep -- '-controller ' | head -2)"
snap $WK/snap-after.txt
diff $WK/snap-before.txt $WK/snap-after.txt > $WK/snap.diff && pass "nothing was recreated: the same $(wc -l < $WK/snap-after.txt) objects with the same UIDs (RestDefinitions, controllers, CRDs, custom resources)" || { fail "objects recreated or removed"; head -20 $WK/snap.diff; }

step "no write while nothing changes: admin events over at least two polls"
iv=180
echo "poll interval assumed: ${iv}s; waiting $(( iv * 2 + 60 ))s"
E1=$(events); sleep $(( iv + 30 )); E2=$(events); sleep $(( iv + 30 )); E3=$(events)
echo "admin events: after the upgrade $E1, one poll later $E2, two polls later $E3 (baseline before the upgrade $E0)"
[ "$E0" = "$E1" ] && [ "$E1" = "$E2" ] && [ "$E2" = "$E3" ] && pass "admin events unchanged across the upgrade and two polls ($E3)" || { fail "admin events changed: $E0 -> $E1 -> $E2 -> $E3"; evkinds | head; evrep; }
W=0; for d in $(kc -n $NS get deploy -o name | grep -E -- '-controller$'); do n=$(kc -n $NS logs $d --since-time=$T_UP 2>/dev/null | grep -cE '"event":"(create|update|delete)"'); W=$((W + n)); [ "$n" != 0 ] && echo "  $d: $n write events since $T_UP"; done
echo "controller write events since the upgrade: $W"
[ "$W" = 0 ] && pass "no controller logged a create, update or delete since the upgrade" || fail "controllers logged $W writes"

step "positive control: a real change produces an event"
kc -n $NS patch keycloakrealm $RELEASE_REALM --type merge -p '{"spec":{"displayName":"Compat changed"}}' >/dev/null
events_up() { [ "$(events)" -gt "$E3" ]; }
until_cmd 40 10 events_up || true
E4=$(events)
echo "admin events after the change: $E4"
[ "$E4" -gt "$E3" ] && pass "a real change produced $((E4 - E3)) admin event(s)" || fail "no event after a real change ($E3 -> $E4)"
evkinds | tail -3

step "no restart loop"
restarts > $WK/rs-after.txt
echo "restart counts before:"; cat $WK/rs-before.txt | head -40; echo "after:"; cat $WK/rs-after.txt | head -40
MAXR=$(awk '{ if ($2 > m) m = $2 } END { print m + 0 }' $WK/rs-after.txt)
[ "$MAXR" = 0 ] && pass "no pod of $NS restarted (oasgen-provider, controllers, snowplow, authn: all 0)" || fail "a pod restarted: max restart count $MAXR"
echo; echo "TABLE oasgen $FROMV -> $TOV, kog $KOG_VERSION, realm chart $REALMV, Keycloak $KCVER"
echo "TABLE RestDefinitions Ready / controllers Ready / CRDs of the group: $RDN / $CTL / $CRDN"
echo "TABLE objects compared before/after (same UIDs): $(wc -l < $WK/snap-after.txt)"
echo "TABLE admin events of realm $RELEASE_REALM: baseline $E0, after the upgrade $E1, +1 poll $E2, +2 polls $E3; after the positive control $E4"
echo "TABLE controller write events since the upgrade: $W"
echo "TABLE highest pod restart count in $NS: $MAXR"
echo "SUMMARY oasgen $FROMV -> $TOV kog=$KOG_VERSION realm-chart=$REALMV fails=$FAILS keycloak=$KCVER"
exit $FAILS
