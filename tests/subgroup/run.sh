#!/usr/bin/env bash
# CI proof of KeycloakSubGroup, on a throwaway kind cluster with a real Keycloak and the FULL delegation stack
# (snowplow + authn wired into the rest-dynamic-controller, as the delegated kinds need):
#
#   OASGEN_VERSION=1.15.0 KC_CHART_VERSION=0.10.0 tests/subgroup/run.sh   # Keycloak 26.8.3
#   OASGEN_VERSION=1.15.0 KC_CHART_VERSION=0.4.2  tests/subgroup/run.sh   # Keycloak 26.6.3
#
# Every credential is generated inside this script and never printed. Every positive has a negative control (PASS/FAIL lines):
#   create       the CR creates /tenants/team-a under the existing parent (one group, declared attribute set); control: a name nobody declared does not exist
#   adopt        /tenants/team-b created by hand BEFORE the CR: the CR becomes Ready with the SAME id, still one group, nothing changed;
#                control: a CR for a name that did not exist got a NEW id. Declaring an attribute later merges ONLY that key (the hand-set one stays)
#   missing      a CR whose parent does not exist is not Ready, creates nothing, does not restart the controller, status.reason says so;
#                control: once the parent exists the same CR becomes Ready (it retried)
#   drift        the subgroup deleted by hand is re-created; control: it was really gone first. An attribute changed by hand is reverted,
#                an attribute added by hand is kept
#   nested       depth 2 and depth 3 (/tenants/team-a/proj/env); control: nothing lands at the wrong depth
#   delete       deleting a CR removes exactly that subgroup (parent and siblings intact, members stay as users); the subtree goes with it
#                (MEASURED); control: krateo.io/deletion-policy: orphan keeps the group
#   order        a child applied BEFORE its parent exists (what one helm release does): never Ready while status.found is not true when
#                oasgen >= 1.16.0 (STAMP_EXPECT=fixed; on 1.15.0 such a sample is a labelled KNOWN-FAIL, oasgen#1282); it converges once the
#                parent exists, with status.id and status.parentId equal to the ids Keycloak holds; control: an orphan child never becomes Ready
#   immutable    renaming or moving a CR is refused at admission; control: an attribute edit is accepted
#   toplevel     an existing top-level KeycloakGroup CR and a hand-made top-level group are byte-for-byte unaffected (same id, same representation)
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-subgroup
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
REALM=sgrp
PF_PID=
KD=keycloaksubgroup.keycloak.ogen.krateo.io
KG=keycloakgroup.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(subgroup|group)-controller$'); do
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

step "keycloak-config-kog $KOGV (the group and subgroup kinds only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('group', 'subgroup')))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloaksubgroups.keycloak.ogen.krateo.io keycloakgroups.keycloak.ogen.krateo.io && pass "KeycloakGroup and KeycloakSubGroup CRDs served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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



step "configurations (no credentials: the groups carry none)"
for k in KeycloakGroup KeycloakSubGroup; do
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
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

kcurl() { curl -sS -X "$1" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$2" "${@:3}"; }
kcurl POST "" -d "{\"realm\":\"$REALM\",\"enabled\":true}" -o /dev/null
# helpers: paths are given WITHOUT the leading slash
gp() { api GET "/group-by-path/$1"; }
gid() { gp "$1" | jq -r '.id // empty'; }
gattrs() { gp "$1" | jq -cS '.attributes // {}'; }
kids() { local i; i=$(gid "$1"); [ -n "$i" ] && api GET "/groups/$i/children?max=1000" | jq -c '[.[].name] | sort' || echo null; }
nkids() { kids "$1" | jq --arg n "$2" '[.[] | select(. == $n)] | length'; }
mkgroup() { # mkgroup PARENTPATH-or-"" NAME [ATTRS-JSON]
  local a="${3:-}"; [ -n "$a" ] || a='{}'
  local body; body=$(jq -nc --arg n "$2" --argjson a "$a" '{name:$n, attributes:$a}')
  if [ -z "$1" ]; then api POST /groups -d "$body" -o /dev/null; else api POST "/groups/$(gid "$1")/children" -d "$body" -o /dev/null; fi
}
attrs_block() { # attrs_block JSON: the spec.attributes map as block YAML (nothing for empty)
  [ -n "$1" ] && echo "$1" | jq -e 'length > 0' >/dev/null 2>&1 || return 0
  echo "  attributes:"
  echo "$1" | jq -r 'to_entries[] | "    \(.key):", (.value[] | "    - \(.)")'
}
has_group() { [ -n "$(gid "$1")" ]; }
kids_are() { [ "$(kids "$1")" = "$2" ]; }
sg() { # sg CRNAME PARENT NAME [ATTRS-JSON] [ANNOTATE-ORPHAN]
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakSubGroup
metadata:
  name: $1
  namespace: $NS
$( [ -n "${5:-}" ] && printf '  annotations:\n    krateo.io/deletion-policy: orphan\n' )
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  parent: $2
  name: $3
$(attrs_block "${4:-}")
YAML
}
tlg() { # tlg CRNAME NAME: a TOP-LEVEL KeycloakGroup
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakGroup
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  name: $2
YAML
}
rst() { kc -n $NS get pods -o json | jq '[.items[] | select(.metadata.name | test("-(subgroup|group)-controller")) | .status.containerStatuses[]?.restartCount] | add // 0'; }

step "setup: the top-level parent through the existing KeycloakGroup kind, a hand-made bystander group"
tlg g-tenants tenants | kc apply -f - >/dev/null
mkgroup "" bystander '{"owner":["hand"]}'
until_cmd 90 5 ready $KG g-tenants && pass "KeycloakGroup tenants Ready" || { fail "KeycloakGroup not Ready"; kc -n $NS get $KG g-tenants -o yaml | sed -n '/status:/,$p'; exit 1; }
TEN=$(gid tenants); BYS=$(gid bystander)
TL0=$(gp tenants | jq -cS 'del(.subGroupCount,.subGroups)'); BY0=$(gp bystander | jq -cS 'del(.subGroupCount,.subGroups)')
[ -n "$TEN" ] && [ -n "$BYS" ] && pass "top-level groups exist (tenants $TEN)" || { fail "setup"; exit 1; }

step "a. create under an existing parent"
[ "$(nkids tenants team-a)" = 0 ] && pass "control: /tenants/team-a does not exist before the CR" || fail "team-a pre-exists"
sg sg-a /tenants team-a '{"tier":["gold"]}' | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-a && pass "CR Ready" || { fail "sg-a not Ready"; kc -n $NS get $KD sg-a -o yaml | sed -n '/status:/,$p'; }
A_ID=$(gid tenants/team-a)
[ -n "$A_ID" ] && [ "$(nkids tenants team-a)" = 1 ] && pass "exactly one /tenants/team-a ($A_ID)" || fail "team-a count $(nkids tenants team-a)"
[ "$(gattrs tenants/team-a)" = '{"tier":["gold"]}' ] && pass "declared attribute set: $(gattrs tenants/team-a)" || fail "attributes $(gattrs tenants/team-a)"
[ "$(kids tenants)" = '["team-a"]' ] && pass "control: the parent holds exactly [team-a], nothing undeclared was created" || fail "children of tenants: $(kids tenants)"
[ -z "$(gid tenants/team-zzz)" ] && pass "control: an undeclared name does not exist" || fail "undeclared group exists"
echo "status of sg-a: $(kc -n $NS get $KD sg-a -o json | jq -c '.status | {found, id, parentId, attributesInSync, reason}')"
# oasgen < 1.16.0 can say Ready before the next observe has written status.id (oasgen#1282, see j.): there the id gets five minutes to appear, and the
# early Ready is a labelled KNOWN-FAIL. With STAMP_EXPECT=fixed the id must be there at the first read. A wrong id is a FAIL on every version.
sida() { kc -n $NS get $KD sg-a -o jsonpath='{.status.id}'; }
if [ -z "$(sida)" ] && [ "${STAMP_EXPECT:-}" != fixed ]; then
  echo "KNOWN-FAIL (oasgen#1282): sg-a is Ready and status.id is not there yet"; T0=$(date +%s)
  until_cmd 60 5 eval '[ -n "$(sida)" ]' && echo "NOTE  status.id appeared after $(( $(date +%s) - T0 )) s"
fi
SID=$(sida); [ -n "$SID" ] && [ "$SID" = "$A_ID" ] && pass "status.id is the Keycloak id" || fail "status.id is '$SID', the group's id is '$A_ID'"
sg sg-a /tenants team-a '{"tier":["gold"]}' | kc apply -f - >/dev/null; sleep 20
[ "$(gid tenants/team-a)" = "$A_ID" ] && [ "$(nkids tenants team-a)" = 1 ] && pass "idempotent: re-apply changes nothing" || fail "re-apply changed the group"

step "b. adopt: created by hand BEFORE the CR"
mkgroup tenants team-b '{"owner":["hand"]}'
B_ID=$(gid tenants/team-b); [ -n "$B_ID" ] && pass "team-b created by hand ($B_ID)" || fail "hand-made team-b missing"
sg sg-b /tenants team-b | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-b && pass "CR Ready" || { fail "sg-b not Ready"; kc -n $NS get $KD sg-b -o yaml | sed -n '/status:/,$p'; }
sleep 15
[ "$(gid tenants/team-b)" = "$B_ID" ] && [ "$(nkids tenants team-b)" = 1 ] && pass "adopted: still exactly one team-b with the SAME id" || fail "adopt duplicated or replaced: $(kids tenants)"
[ "$(gattrs tenants/team-b)" = '{"owner":["hand"]}' ] && pass "adopted group unchanged: $(gattrs tenants/team-b)" || fail "adopted group changed: $(gattrs tenants/team-b)"
[ "$A_ID" != "$B_ID" ] && pass "control: the CR for a name that did not exist (team-a) got its own id" || fail "same id"
echo "status of sg-b: $(kc -n $NS get $KD sg-b -o json | jq -c '.status | {found, id, attributesInSync, reason}')"
step "b2. declaring an attribute on the adopted group merges ONLY that key"
sg sg-b /tenants team-b '{"tier":["silver"]}' | kc apply -f - >/dev/null
tier_is() { [ "$(gp "$1" | jq -r '.attributes.tier[0] // empty')" = "$2" ]; }
until_cmd 90 5 tier_is tenants/team-b silver && pass "tier=silver written" || fail "tier not written: $(gattrs tenants/team-b)"
[ "$(gattrs tenants/team-b)" = '{"owner":["hand"],"tier":["silver"]}' ] && pass "the hand-set owner attribute survived the merge: $(gattrs tenants/team-b)" || fail "attributes: $(gattrs tenants/team-b)"
[ "$(gid tenants/team-b)" = "$B_ID" ] && pass "same id after the update" || fail "id changed"

step "c. missing parent: not Ready, nothing created, no restart; then the parent appears"
R0=$(rst)
sg sg-orphan /nope child | kc apply -f - >/dev/null
sleep 60
ready $KD sg-orphan && fail "CR with a missing parent is Ready" || pass "not Ready while the parent is missing"
[ -z "$(gid nope)" ] && [ -z "$(gid nope/child)" ] && pass "nothing was created (no parent, no child)" || fail "something was created"
echo "status of sg-orphan: $(kc -n $NS get $KD sg-orphan -o json | jq -c '{found: .status.found, reason: .status.reason, conditions: [.status.conditions[]? | {type, status, reason}]}')"
kc -n $NS get $KD sg-orphan -o json | jq -e '(.status.reason // "") | test("parent group not found")' >/dev/null && pass "status.reason names the missing parent" || fail "no reason"
[ "$(rst)" = "$R0" ] && pass "the controller did not restart" || fail "controller restarts: $R0 -> $(rst)"
mkgroup "" nope
until_cmd 90 5 ready $KD sg-orphan && pass "control: once /nope exists the same CR becomes Ready (it retried)" || fail "CR never recovered"
[ "$(nkids nope child)" = 1 ] && pass "/nope/child created, once" || fail "nope children: $(kids nope)"

step "d. drift: deleted by hand is re-created; attributes reverted, extras kept"
gid tenants/team-a >/dev/null && api DELETE "/groups/$A_ID" -o /dev/null
[ -z "$(gid tenants/team-a)" ] && pass "control: team-a is really gone after the manual delete" || fail "manual delete did not delete"
T0=$(date +%s)
until_cmd 120 5 has_group tenants/team-a && pass "re-created after $(( $(date +%s) - T0 )) s" || fail "not re-created"
NEW_ID=$(gid tenants/team-a); until_cmd 60 5 ready $KD sg-a && pass "Ready again" || fail "not Ready"
[ -n "$NEW_ID" ] && [ "$NEW_ID" != "$A_ID" ] && [ "$(nkids tenants team-a)" = 1 ] && pass "a new group (new id), exactly one" || fail "ids $A_ID -> $NEW_ID"
A_ID=$NEW_ID
[ "$(gattrs tenants/team-a)" = '{"tier":["gold"]}' ] && pass "re-created with the declared attributes" || fail "attributes $(gattrs tenants/team-a)"
api PUT "/groups/$A_ID" -d '{"name":"team-a","attributes":{"tier":["bronze"],"extra":["kept"]}}' -o /dev/null
tier_is tenants/team-a bronze && pass "control: tier really was changed by hand" || fail "manual attribute change failed"
until_cmd 120 5 tier_is tenants/team-a gold && pass "tier reverted to the declared gold" || fail "tier not reverted: $(gattrs tenants/team-a)"
[ "$(gattrs tenants/team-a)" = '{"extra":["kept"],"tier":["gold"]}' ] && pass "an attribute the CR does not declare was kept: $(gattrs tenants/team-a)" || fail "attributes: $(gattrs tenants/team-a)"

step "e. nested depth 2 and 3"
sg sg-proj /tenants/team-a proj | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-proj && pass "depth 2 (/tenants/team-a/proj) Ready" || fail "sg-proj not Ready"
sg sg-env /tenants/team-a/proj env '{"stage":["dev"]}' | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-env && pass "depth 3 (/tenants/team-a/proj/env) Ready" || fail "sg-env not Ready"
[ -n "$(gid tenants/team-a/proj/env)" ] && [ "$(nkids tenants/team-a/proj env)" = 1 ] && pass "env exists under proj, once" || fail "env missing"
[ -z "$(gid tenants/proj)" ] && [ -z "$(gid tenants/env)" ] && [ -z "$(gid tenants/team-a/env)" ] && pass "control: nothing landed at the wrong depth" || fail "a group landed at the wrong depth"
[ "$(gattrs tenants/team-a/proj/env)" = '{"stage":["dev"]}' ] && pass "depth-3 attributes set" || fail "env attributes $(gattrs tenants/team-a/proj/env)"
until_cmd 60 5 kids_are tenants/team-a '["proj"]' && pass "team-a holds exactly [proj]" || fail "team-a children $(kids tenants/team-a)"

step "f. immutable keys are refused at admission; an attribute edit is accepted"
out=$(sg sg-a /tenants team-renamed | kc apply -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q 'immutable' && pass "rename refused: $(echo "$out" | tr '\n' ' ' | cut -c1-160)" || fail "rename was accepted: $out"
out=$(sg sg-a /other team-a | kc apply -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q 'immutable' && pass "move refused" || fail "move was accepted: $out"
out=$(sg sg-a /tenants team-a '{"tier":["gold"],"region":["eu"]}' | kc apply -f - 2>&1) && pass "control: an attribute edit is accepted" || fail "attribute edit refused: $out"
region_is() { [ "$(gp tenants/team-a | jq -r '.attributes.region[0] // empty')" = eu ]; }
until_cmd 90 5 region_is && pass "region=eu written" || fail "region not written"
[ "$(gid tenants/team-a)" = "$A_ID" ] && pass "same group after the edit" || fail "group replaced"

step "g. delete removes exactly that subgroup"
mkgroup tenants team-c
sg sg-c /tenants team-c | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-c || fail "sg-c not Ready"
C_ID=$(gid tenants/team-c); B_ID=$(gid tenants/team-b)
api POST /users -d '{"username":"member1","enabled":true}' -o /dev/null
UID1=$(api GET "/users?username=member1&exact=true" | jq -r '.[0].id')
api PUT "/users/$UID1/groups/$B_ID" -o /dev/null
[ "$(api GET "/users/$UID1/groups" | jq -c '[.[].path]')" = '["/tenants/team-b"]' ] && pass "setup: member1 is a member of /tenants/team-b" || fail "membership setup"
[ "$(kids tenants)" = '["team-a","team-b","team-c"]' ] && pass "before: tenants holds team-a, team-b, team-c" || fail "before: $(kids tenants)"
kc -n $NS delete $KD sg-b --timeout=300s >/dev/null && pass "sg-b deleted (finalizer released)" || fail "sg-b delete hung"
[ -z "$(gid tenants/team-b)" ] && pass "team-b is gone" || fail "team-b still exists"
[ "$(kids tenants)" = '["team-a","team-c"]' ] && pass "siblings intact: $(kids tenants)" || fail "after: $(kids tenants)"
[ "$(gid tenants)" = "$TEN" ] && [ "$(gid tenants/team-a)" = "$A_ID" ] && [ "$(gid tenants/team-c)" = "$C_ID" ] && pass "parent and siblings keep their ids" || fail "an id changed"
[ "$(api GET "/users/$UID1" | jq -r .username)" = member1 ] && [ "$(api GET "/users/$UID1/groups" | jq -c '.')" = '[]' ] && pass "MEASURED: the member stays a user and only loses the membership" || fail "member state: $(api GET "/users/$UID1/groups")"
echo "MEASURED subtree: deleting sg-proj while /tenants/team-a/proj/env exists"
kc -n $NS delete $KD sg-proj --timeout=300s >/dev/null && pass "sg-proj deleted" || fail "sg-proj delete hung"
[ -z "$(gid tenants/team-a/proj)" ] && [ -z "$(gid tenants/team-a/proj/env)" ] && pass "MEASURED: Keycloak removed proj together with its child env (the subtree goes with it)" || fail "proj/env remain"
[ "$(gid tenants/team-a)" = "$A_ID" ] && pass "the parent team-a is intact" || fail "team-a changed"
ready $KD sg-env && echo "NOTE: sg-env still reports Ready" || pass "sg-env (its subtree was removed) is not Ready, no error loop"
kc -n $NS delete $KD sg-env --timeout=300s >/dev/null && pass "sg-env deletes cleanly although its group is already gone" || fail "sg-env delete hung"
sg sg-keep /tenants team-keep '{}' orphan | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-keep || fail "sg-keep not Ready"
K_ID=$(gid tenants/team-keep); [ -n "$K_ID" ] && pass "team-keep created" || fail "team-keep missing"
kc -n $NS delete $KD sg-keep --timeout=300s >/dev/null && pass "sg-keep deleted" || fail "sg-keep delete hung"
[ "$(gid tenants/team-keep)" = "$K_ID" ] && pass "control: krateo.io/deletion-policy orphan kept the group" || fail "orphan annotation not honoured"
kc -n $NS delete $KD sg-orphan --timeout=300s >/dev/null && [ "$(gid nope/child)" = "" ] && pass "sg-orphan deleted its child, the parent /nope stays: $( [ -n "$(gid nope)" ] && echo yes || echo no )" || fail "sg-orphan delete"

step "i. no sibling limit: a child that sorts LAST among 120 siblings, past the first page"
mkgroup "" bulk
BULK=$(gid bulk)
for n in $(seq -w 1 120); do jq -nc --arg n "sib-$n" '{name:$n}' | api POST "/groups/$BULK/children" -d @- -o /dev/null; done
NB=$(api GET "/groups/$BULK/children?max=1000" | jq length)
[ "$NB" = 120 ] && pass "setup: /bulk holds 120 siblings" || fail "bulk holds $NB"
mkgroup bulk zzz-adopt '{"owner":["hand"]}'
Z_ID=$(gid bulk/zzz-adopt)
api GET "/groups/$BULK/children?first=0&max=10" | jq -e 'map(.name) | index("zzz-adopt") == null' >/dev/null \
  && pass "control: zzz-adopt is NOT on the first page (10) of the parent's children" || fail "zzz-adopt is on the first page"
api GET "/groups/$BULK/children?first=100&max=10" | jq -e 'map(.name) | index("zzz-adopt") == null' >/dev/null \
  && pass "control: nor on the page at offset 100 (it sorts after all the sib-* names)" || fail "zzz-adopt is on page 100"
sg sg-last-adopt /bulk zzz-adopt | kc apply -f - >/dev/null
sg sg-last-new /bulk zzz-new '{"tier":["gold"]}' | kc apply -f - >/dev/null
until_cmd 90 5 ready $KD sg-last-adopt && pass "adopt of the last-sorting child: Ready" || fail "sg-last-adopt not Ready"
until_cmd 90 5 ready $KD sg-last-new && pass "create of a new last-sorting child: Ready" || fail "sg-last-new not Ready"
sleep 20
[ "$(nkids bulk zzz-adopt)" = 1 ] && [ "$(gid bulk/zzz-adopt)" = "$Z_ID" ] && pass "adopted past the first page: one group, SAME id, no duplicate" || fail "zzz-adopt: $(nkids bulk zzz-adopt) group(s)"
[ "$(gattrs bulk/zzz-adopt)" = '{"owner":["hand"]}' ] && pass "adopted group unchanged" || fail "adopted group changed: $(gattrs bulk/zzz-adopt)"
[ "$(nkids bulk zzz-new)" = 1 ] && [ "$(gattrs bulk/zzz-new)" = '{"tier":["gold"]}' ] && pass "created past the first page: exactly one, attributes set" || fail "zzz-new: $(nkids bulk zzz-new)"
[ "$(api GET "/groups/$BULK/children?max=1000" | jq length)" = 122 ] && pass "control: the parent holds exactly 122 children (120 + 2), no duplicate of any" || fail "children: $(api GET "/groups/$BULK/children?max=1000" | jq length)"
api DELETE "/groups/$(gid bulk/zzz-new)" -o /dev/null
until_cmd 120 5 has_group bulk/zzz-new && pass "drift past the first page: the deleted last child is re-created" || fail "zzz-new not re-created"
[ "$(nkids bulk zzz-new)" = 1 ] && pass "still exactly one zzz-new" || fail "zzz-new count $(nkids bulk zzz-new)"

step "j. a child applied BEFORE its parent exists converges, and is never Ready while it is absent (oasgen#1282)"
# One read of the CR gives the Ready condition and status.found together, so a pair is never torn. A VIOLATION is Ready=True while
# status.found is not true: a group that does not exist must not report Ready. oasgen 1.15.0 opens that window right after a delegated write
# (the update branch sets Available before the next observe, oasgen#1282; fixed in 1.16.0). With STAMP_EXPECT=fixed it is a FAIL, otherwise a
# labelled KNOWN-FAIL that does not fail the run.
SS_TOTAL=0; SS_BAD=0; SS_ABSENT=0
ready_found() { kc -n $NS get $KD "$1" -o json 2>/dev/null | jq -r '[([.status.conditions[]? | select(.type == "Ready")][0].status // "none"), ((.status.found // "unset") | tostring)] | join(" ")'; }
ss_sample() { # ss_sample TAG CR
  local pair rd fd; pair=$(ready_found "$2"); rd=${pair% *}; fd=${pair#* }
  SS_TOTAL=$((SS_TOTAL+1)); [ "$fd" != true ] && SS_ABSENT=$((SS_ABSENT+1))
  if [ "$rd" = True ] && [ "$fd" != true ]; then
    SS_BAD=$((SS_BAD+1))
    if [ "${STAMP_EXPECT:-}" = fixed ]; then echo "READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd found=$fd VIOLATION (STAMP_EXPECT=fixed)"
    else echo "KNOWN-FAIL (oasgen#1282): READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd found=$fd"; fi
  else echo "READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd found=$fd"; fi
}
ss_run() { # ss_run TAG CR SECONDS INTERVAL [STOPCMD...]: sample until SECONDS elapsed; with a STOPCMD, until it succeeds and then 20 s more
  local tag=$1 cr=$2 secs=$3 iv=$4 t0 stop_at=; shift 4; t0=$(date +%s)
  while :; do
    ss_sample "$tag" "$cr"
    if [ $# -gt 0 ] && [ -z "$stop_at" ] && "$@" >/dev/null 2>&1; then stop_at=$(( $(date +%s) + 20 )); fi
    [ -n "$stop_at" ] && [ "$(date +%s)" -ge "$stop_at" ] && break
    [ $(( $(date +%s) - t0 )) -ge "$secs" ] && break
    sleep "$iv"
  done
}
ss_assert() { # ss_assert TAG
  echo "READY-SAMPLES $1 total=$SS_TOTAL absent=$SS_ABSENT violations=$SS_BAD STAMP_EXPECT=${STAMP_EXPECT:-unset}"
  [ "$SS_TOTAL" -gt 0 ] && [ "$SS_ABSENT" -gt 0 ] || { fail "STRICT-READY $1: the instrument saw no absent sample (total=$SS_TOTAL absent=$SS_ABSENT)"; return; }
  if [ "${STAMP_EXPECT:-}" = fixed ]; then
    [ "$SS_BAD" = 0 ] && pass "STRICT-READY $1: none of $SS_TOTAL samples ($SS_ABSENT with the group absent) had Ready=True while status.found was not true (STAMP_EXPECT=fixed)" || fail "STRICT-READY $1: $SS_BAD of $SS_TOTAL samples had Ready=True while status.found was not true (STAMP_EXPECT=fixed, so oasgen#1282 must not open)"
  else
    pass "READY $1 (relaxed, oasgen < 1.16.0): $SS_BAD of $SS_TOTAL samples had Ready=True while status.found was not true (KNOWN-FAIL oasgen#1282 when > 0)"
  fi
}
sg sg-late-kid /late kid '{"k":["v"]}' | kc apply -f - >/dev/null
sg sg-never-kid /never kid | kc apply -f - >/dev/null
ss_run order-before-parent sg-late-kid 40 2
[ -z "$(gid late)" ] && pass "the child's parent does not exist yet, and the child created nothing (no /late, no /late/kid)" || fail "/late exists before it was created"
T0=$(date +%s)
mkgroup "" late
LATE_ID=$(gid late)
conv() { [ "$(gid late/kid)" != "" ] && ready $KD sg-late-kid; }
ss_run order-after-parent sg-late-kid 330 3 conv
until_cmd 2 1 conv && pass "the child converged $(( $(date +%s) - T0 )) s after its parent appeared (the out-of-order child waits for the resync)" || fail "the child did not converge within 330 s of its parent"
ss_assert order
KID_ID=$(gid late/kid)
[ "$(nkids late kid)" = 1 ] && pass "exactly one /late/kid" || fail "/late/kid count $(nkids late kid)"
[ "$(kc -n $NS get $KD sg-late-kid -o jsonpath='{.status.id}')" = "$KID_ID" ] && [ "$(kc -n $NS get $KD sg-late-kid -o jsonpath='{.status.parentId}')" = "$LATE_ID" ] && pass "Ready only with the right ids: status.id = the group's id and status.parentId = the parent's id" || fail "status ids do not match Keycloak: $(kc -n $NS get $KD sg-late-kid -o jsonpath='{.status.id} {.status.parentId}') vs $KID_ID $LATE_ID"
[ "$(gattrs late/kid)" = '{"k":["v"]}' ] && pass "attributes set" || fail "attributes $(gattrs late/kid)"
SS_TOTAL=0; SS_BAD=0; SS_ABSENT=0
ss_run orphan-control sg-never-kid 40 5
ss_assert orphan-control
[ "$(kc -n $NS get $KD sg-never-kid -o jsonpath='{.status.found}')" != true ] && ! ready $KD sg-never-kid && [ -z "$(gid never)" ] && pass "control: a child whose parent never exists is not Ready, found is not true and nothing was created" || fail "orphan control: ready=$(ready $KD sg-never-kid && echo True) found=$(kc -n $NS get $KD sg-never-kid -o jsonpath='{.status.found}')"

step "h. the top-level KeycloakGroup is unaffected"
ready $KG g-tenants && pass "KeycloakGroup g-tenants still Ready" || fail "g-tenants not Ready"
[ "$(gid tenants)" = "$TEN" ] && [ "$(gid bystander)" = "$BYS" ] && pass "same ids" || fail "top-level ids changed"
[ "$(gp tenants | jq -cS 'del(.subGroupCount,.subGroups)')" = "$TL0" ] && pass "KeycloakGroup-managed group: representation byte-for-byte unchanged" || fail "tenants changed"
[ "$(gp bystander | jq -cS 'del(.subGroupCount,.subGroups)')" = "$BY0" ] && pass "control: the hand-made top-level group: unchanged too" || fail "bystander changed"
[ "$(kc get crd keycloakgroups.keycloak.ogen.krateo.io -o json | jq '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties | has("parent")')" = false ] && pass "KeycloakGroup has no new field (its schema is not touched)" || fail "KeycloakGroup schema changed"
kc -n $NS delete $KG g-tenants --timeout=300s >/dev/null && pass "KeycloakGroup deletes as before" || fail "KeycloakGroup delete hung"

[ "$(rst)" = "$R0" ] && pass "no controller restarts over the whole run" || fail "controller restarts: $R0 -> $(rst)"
echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER"
exit $FAILS
