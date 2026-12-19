#!/usr/bin/env bash
# CI proof of hierarchical KeycloakGroup (spec.parentPath) and of the UPGRADE from a published release (0.25.0 by default, the latest), on a throwaway kind cluster with a real
# Keycloak and the FULL delegation stack (snowplow + authn wired into the rest-dynamic-controller):
#
#   OASGEN_VERSION=1.15.0 tests/group-subgroups/run.sh
#
# The groups, the user and the membership are created through the chart's own kinds; the Keycloak admin API is used to READ state, plus once to
# switch on the admin events (the instrument that counts group CREATE/UPDATE/DELETE reaching Keycloak). Each assertion has a positive and a
# negative control. Sections:
#   U0-U3  UPGRADE   the published chart ($OLDV) creates three top-level groups; helm upgrade to this checkout; same Keycloak ids, Ready, no create,
#                    no delete, no update (admin events), status.id unchanged, an attribute edit still applies, children can be added under them
#   A      COEXIST   /org-a/dev and /org-b/dev are two groups (distinct ids); a top-level dev is a third and collides with neither
#   B      UPDATE    attributes of a child; DEEP: /org-a/team/sub (three levels)
#   C      MEMBERSHIP a KeycloakUserGroupMembership into /org-a/dev does not put the user in /org-b/dev
#   D      WAIT      a child whose parent does not exist yet is not created, names the parent, and converges
#   E      IMMUTABLE parentPath and name are refused at admission, also ADDING / REMOVING parentPath
#   F, G   GUARD     the parent is deleted while a child exists: it waits (Terminating, status.reason names the child, Keycloak keeps the subtree)
#                    and completes once the child is gone; and the child-first order
#   H      DEEP GUARD a three-level tree goes bottom-up
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
OLDV=${OLD_KOG_VERSION:-0.25.0} OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-group-subgroups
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
KM=keycloakusergroupmembership.keycloak.ogen.krateo.io
KG=keycloakgroup.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KU,$KG,$KM -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(user|group|usergroupmembership)-controller$'); do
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

step "pull charts (the published keycloak-config-kog $OLDV is the upgrade's starting point)"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/oasgen-provider-crds $OASGENV; pull $P/oasgen-provider $OASGENV
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $OLDV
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

step "keycloak-config-kog $OLDV from the registry (the published chart, the user and group kinds only)"
only_kinds() { # only_kinds CHART KIND...: --set restDefinitions.<k>.enabled=false for every kind of that chart except the listed ones
  local c=$1; shift
  hm show values "$c" | KEEP="$*" python3 -c "
import os, sys, yaml
keep = os.environ['KEEP'].split()
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in keep))"; }
hm install keycloak-config-kog ./keycloak-config-kog-$OLDV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$OLDV.tgz user group) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k0.log 2>&1 \
  && pass "keycloak-config-kog $OLDV (published) installed" || { fail "KOG chart $OLDV"; tail -20 $WK/k0.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition of $OLDV Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc get crd keycloakusers.keycloak.ogen.krateo.io keycloakgroups.keycloak.ogen.krateo.io && pass "KeycloakUser and KeycloakGroup CRDs served" || { fail "CRDs missing"; exit 1; }
kc get crd keycloakgroups.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties | has("parentPath") | not' >/dev/null \
  && pass "negative control: the published $OLDV KeycloakGroup CRD has no parentPath" || fail "the published CRD already has parentPath"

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
# The group detectors every assertion uses, all READ ONLY through the admin API. A path is resolved the way Keycloak does (group-by-path), so
# a top-level "dev" and /org-a/dev are told apart by Keycloak itself, not by this test.
enc_path() { printf %s "$1" | sed 's#^/##' | jq -Rr 'split("/") | map(@uri) | join("/")'; }
gid_path() { api GET "/group-by-path/$(enc_path "$1")" | jq -r '.id // empty'; }
gattr() { api GET "/group-by-path/$(enc_path "$1")" | jq -c ".attributes.$2 // null"; }
kids_of() { local id; id=$(gid_path "$1"); [ -n "$id" ] && api GET "/groups/$id/children?max=100" | jq -c '[.[].path] | sort'; }
top_count() { api GET "/groups?max=1000&briefRepresentation=true" | jq 'length'; }
# Admin events (CREATE/UPDATE/DELETE of a group), the instrument for "no POST": it is switched on BEFORE the first group exists, and its positive
# control is that the creations of the groups below do appear.
gevents() { api GET "/admin-events?resourceTypes=GROUP&max=1000" | jq -c '[.[] | .operationType] | group_by(.) | map({(.[0]): length}) | add // {}'; }
gev() { gevents | jq -r ".$1 // 0"; }
cr_json() { kc -n $NS get $KG "$1" -o json; }
# Ready alone is not "created": after a delegated update rest-dynamic-controller sets Available BEFORE the next observe (oasgen#1282), so a child whose
# parent did not exist yet can read Ready for a moment. The observe's own status.found=true is the proof the group exists.
gready() { ready $KG "$1" && [ "$(kc -n $NS get $KG "$1" -o jsonpath='{.status.found}' 2>/dev/null)" = true ]; }
cr_gone() { [ -z "$(kc -n $NS get $KG "$1" -o name 2>/dev/null)" ]; }
sid() { cr_json "$1" | jq -r '.status.id // ""'; }
reason_of() { cr_json "$1" | jq -r '.status.reason // ""'; }
has_sid() { [ -n "$(sid "$1")" ]; }

step "admin events on (the instrument for 'no create, no delete'), and the configurations"
echo "events config -> HTTP $(api PUT /events/config -o /dev/null -w '%{http_code}' -d '{"adminEventsEnabled":true,"adminEventsDetailsEnabled":false}')"
[ "$(api GET /events/config | jq -r .adminEventsEnabled)" = true ] && pass "admin events are enabled on the realm" || fail "admin events not enabled"
[ "$(gev CREATE)" = 0 ] && pass "precondition: no group CREATE event yet" || fail "group events exist before any group: $(gevents)"
for k in KeycloakUser KeycloakGroup; do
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
user_cr() { # user_cr USERNAME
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
YAML
}
group_cr() { # group_cr CRNAME GROUPNAME [PARENTPATH [TIER]]: a KeycloakGroup, optionally nested (parentPath) and with a `tier` attribute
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
  [ -n "${3:-}" ] && printf '  parentPath: %s\n' "$3"
  [ -n "${4:-}" ] && printf '  attributes:\n    tier:\n      - %s\n' "$4"
  true
}

step "U0. the published chart $OLDV: three top-level groups that the upgrade must not disturb"
group_cr legacy-a legacy-a "" gold | kc apply -f - >/dev/null
group_cr legacy-b legacy-b "" silver | kc apply -f - >/dev/null
group_cr legacy-c legacy-c | kc apply -f - >/dev/null
group_cr legacy-d legacy-d "" bronze | kc apply -f - >/dev/null
for g in legacy-a legacy-b legacy-c legacy-d; do until_cmd 72 5 ready $KG $g && pass "[$OLDV] KeycloakGroup $g Ready" || { fail "$g not Ready on $OLDV"; kc -n $NS get $KG $g -o yaml | tail -30; exit 1; }; done
# status.id is written by the old controller's findby after the create; wait for it so the comparison below has a baseline
for g in legacy-a legacy-b legacy-c legacy-d; do until_cmd 36 5 has_sid $g || true; done
LA=$(gid_path /legacy-a); LB=$(gid_path /legacy-b); LC=$(gid_path /legacy-c)
[ -n "$LA" ] && [ -n "$LB" ] && [ -n "$LC" ] && pass "[$OLDV] the three groups exist in Keycloak (read through the admin API)" || fail "a legacy group is missing in Keycloak"
[ "$(sid legacy-a)" = "$LA" ] && [ "$(sid legacy-b)" = "$LB" ] && [ "$(sid legacy-c)" = "$LC" ] && pass "[$OLDV] status.id of each CR is its Keycloak id" || fail "[$OLDV] status.id differs from Keycloak: $(sid legacy-a) $(sid legacy-b) $(sid legacy-c)"
[ -z "$(gid_path /legacy-none)" ] && pass "negative control: a group that was never created is not found by the same read" || fail "the read finds a group that does not exist"
# A hand-set attribute on legacy-d (the admin API, test only), which the CR does not declare: the authoritative update would remove it.
LD=$(gid_path /legacy-d)
echo "plant: PUT legacy-d attributes tier+handset -> HTTP $(api PUT "/groups/$LD" -o /dev/null -w '%{http_code}' -d '{"name":"legacy-d","attributes":{"tier":["bronze"],"handset":["keep-me"]}}')"
[ "$(gattr /legacy-d handset)" = '["keep-me"]' ] && pass "planted: legacy-d holds a hand-set attribute the CR does not declare" || fail "the hand-set attribute was not planted"
step "U0b. hack/check-group-attributes.sh on the OLD chart (read only): it lists what the upgrade would remove"
KCFG_ARGS=(--kubeconfig "$KCFG")
bash "$ROOT/hack/check-group-attributes.sh" --kc-url "$LOCAL" "${KCFG_ARGS[@]}" > $OUT/check-group-attributes.txt 2>&1; CGA_RC=$?
cat $OUT/check-group-attributes.txt
[ $CGA_RC = 1 ] && pass "CHECK: exit 1, something would be removed" || fail "CHECK: exit $CGA_RC"
grep -q "^WOULD-REMOVE krateo-system/legacy-d realm=master path=/legacy-d key=handset$" $OUT/check-group-attributes.txt && pass "CHECK (positive control): the planted hand-set key is listed (group + key name)" || fail "CHECK: the planted key is not listed"
! grep -q "key=tier" $OUT/check-group-attributes.txt && pass "CHECK (negative control): a declared attribute (tier) is not listed" || fail "CHECK: a declared key is listed"
[ "$(grep -c '^WOULD-REMOVE' $OUT/check-group-attributes.txt)" = 1 ] && grep -q "^OK krateo-system/legacy-a " $OUT/check-group-attributes.txt && pass "CHECK (negative control): only legacy-d is flagged, legacy-a/b/c are OK" || fail "CHECK: unexpected listing"
! grep -q -e keep-me -e gold -e silver $OUT/check-group-attributes.txt && pass "CHECK: no attribute value is printed" || fail "CHECK: a value leaked into the output"
sleep 90   # the published controller settles (a late status write or update would show), so the baseline below is stable
T_BEFORE=$(top_count); EV_BEFORE=$(gevents)
echo "BEFORE ids: legacy-a=$LA legacy-b=$LB legacy-c=$LC top-level groups=$T_BEFORE admin events=$EV_BEFORE"
[ "$(gev CREATE)" = 4 ] && pass "positive control: the instrument works, it counted the 4 group CREATEs of $OLDV: $EV_BEFORE" || fail "admin events did not count the 4 creates: $EV_BEFORE"
LA_ATTR=$(gattr /legacy-a tier)
[ "$LA_ATTR" = '["gold"]' ] && pass "[$OLDV] legacy-a holds its attribute tier=[gold]" || fail "legacy-a tier is $LA_ATTR"

step "U1. helm upgrade $OLDV -> $KOGV (no --reuse-values): the user, group and usergroupmembership kinds"
T_UP=$(now)
hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS $(only_kinds ./keycloak-config-kog-$KOGV.tgz user group usergroupmembership) \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "helm upgrade $OLDV -> $KOGV at $T_UP" || { fail "helm upgrade"; tail -20 $WK/k1.log; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition of the target chart Ready" || { fail "RDs not Ready after the upgrade"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc get crd keycloakusergroupmemberships.keycloak.ogen.krateo.io && pass "KeycloakUserGroupMembership CRD served" || fail "membership CRD missing"
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
until_cmd 36 5 bash -c "kubectl --kubeconfig $KCFG get crd keycloakgroups.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties | has(\"parentPath\")'" \
  && pass "the regenerated KeycloakGroup CRD has parentPath" || fail "the KeycloakGroup CRD has no parentPath after the upgrade"
kc get crd keycloakgroups.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[0].schema.openAPIV3Schema.properties.spec.required | index("parentPath") | not' >/dev/null \
  && pass "parentPath is optional in the CRD (the existing objects, which declare none, stay valid)" || fail "parentPath is required in the CRD"
kc get crd keycloakgroups.keycloak.ogen.krateo.io -o json | jq -c '.spec.versions[0].schema.openAPIV3Schema.properties.spec | {required, rules: [."x-kubernetes-validations"[]?.rule], parentPath: .properties.parentPath | {pattern, rules: [."x-kubernetes-validations"[]?.rule]}, name: .properties.name | {pattern, rules: [."x-kubernetes-validations"[]?.rule]}}' | sed 's/^/MEASURED crd spec: /'
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakUserGroupMembershipConfiguration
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
# The new observe has run once the CR carries the field only the new RESTAction composes.
settled() { [ "$(cr_json "$1" | jq -r '.status.inSync // "none"')" != none ]; }
for g in legacy-a legacy-b legacy-c; do until_cmd 120 5 settled $g && pass "after the upgrade the NEW observe has reported on $g (status.inSync is set)" || { fail "$g was not observed by the new controller within 10 min"; cr_json $g | jq -c .status; }; done
kc -n $NS get deploy -o name | grep -E -- '-group-controller$' | sed 's/^/MEASURED group controller: /'

step "U2. nothing moved: same ids, Ready, no create, no delete, no update (admin events), attributes still apply"
AFTER_SETTLE=$(gevents); sleep 150   # past one resync of the controller, so a duplicate create or an update loop would show
EV_AFTER=$(gevents)
echo "AFTER ids: legacy-a=$(gid_path /legacy-a) legacy-b=$(gid_path /legacy-b) legacy-c=$(gid_path /legacy-c) top-level groups=$(top_count) admin events=$EV_AFTER"
[ "$(gid_path /legacy-a)" = "$LA" ] && [ "$(gid_path /legacy-b)" = "$LB" ] && [ "$(gid_path /legacy-c)" = "$LC" ] && pass "UPGRADE: the Keycloak id of each existing group is unchanged ($LA $LB $LC)" || fail "UPGRADE: an id changed: $(gid_path /legacy-a) $(gid_path /legacy-b) $(gid_path /legacy-c)"
[ "$(sid legacy-a)" = "$LA" ] && [ "$(sid legacy-b)" = "$LB" ] && [ "$(sid legacy-c)" = "$LC" ] && pass "UPGRADE: status.id of each CR is still its Keycloak id (the new observe found the group the old controller made)" || fail "UPGRADE: status.id moved: $(sid legacy-a) $(sid legacy-b) $(sid legacy-c)"
for g in legacy-a legacy-b legacy-c; do until_cmd 36 5 gready $g && pass "UPGRADE: $g is Ready after the upgrade" || fail "UPGRADE: $g not Ready"; done
[ "$(top_count)" = "$T_BEFORE" ] && pass "UPGRADE: the realm holds the same number of top-level groups ($T_BEFORE): no duplicate" || fail "UPGRADE: top-level group count $T_BEFORE -> $(top_count)"
[ "$(echo "$EV_AFTER" | jq -c 'del(.UPDATE)')" = "$(echo "$EV_BEFORE" | jq -c 'del(.UPDATE)')" ] && [ "$(echo "$EV_AFTER" | jq '.UPDATE // 0')" = "$(( $(echo "$EV_BEFORE" | jq '.UPDATE // 0') + 1 ))" ] && pass "UPGRADE: no group CREATE or DELETE reached Keycloak, and exactly ONE update (legacy-d, which carried a hand-set key): before $EV_BEFORE, after $EV_AFTER" || fail "UPGRADE: unexpected group writes: before $EV_BEFORE, after $EV_AFTER"
[ "$(gattr /legacy-d handset)" = null ] && [ "$(gattr /legacy-d tier)" = '["bronze"]' ] && pass "UPGRADE: the hand-set key the check listed is removed (authoritative attributes), the declared tier=[bronze] stays: the check predicted it" || fail "UPGRADE: legacy-d attributes are now $(api GET /group-by-path/legacy-d | jq -c .attributes)"
[ "$(gattr /legacy-a tier)" = '["gold"]' ] && [ "$(gattr /legacy-b tier)" = '["silver"]' ] && pass "UPGRADE (negative control): the groups the check did not flag are untouched" || fail "UPGRADE: a flagged-free group changed"
[ "$(gev DELETE)" = 0 ] && pass "UPGRADE: zero group DELETE events: nothing was deleted and recreated" || fail "UPGRADE: a group was deleted: $EV_AFTER"
[ "$(cr_json legacy-a | jq -r '.status.found')" = true ] && [ "$(cr_json legacy-c | jq -r '.status.path')" = /legacy-c ] && pass "UPGRADE: status.found=true and status.path=/legacy-c are composed for the existing groups" || fail "UPGRADE: status of legacy groups: $(cr_json legacy-a | jq -c .status)"
[ "$(cr_json legacy-a | jq -r '.spec.parentPath // "absent"')" = absent ] && pass "UPGRADE: the existing CR still declares no parentPath (top-level, today's behaviour)" || fail "legacy-a has a parentPath"
# attributes still apply
kc -n $NS patch $KG legacy-a --type merge -p '{"spec":{"attributes":{"tier":["platinum"]}}}' >/dev/null && echo "patched legacy-a tier -> platinum"
tier_pt() { [ "$(gattr /legacy-a tier)" = '["platinum"]' ]; }
until_cmd 72 5 tier_pt && pass "UPGRADE: an attribute edit of an existing group applies: tier=$(gattr /legacy-a tier)" || fail "UPGRADE: the attribute edit did not apply: $(gattr /legacy-a tier)"
[ "$(gid_path /legacy-a)" = "$LA" ] && pass "UPGRADE: the edit updated the group in place, same id $LA" || fail "UPGRADE: legacy-a id changed by the edit"
[ "$(gattr /legacy-b tier)" = '["silver"]' ] && pass "UPGRADE (negative control): legacy-b was not touched by legacy-a's edit: tier=$(gattr /legacy-b tier)" || fail "legacy-b tier is $(gattr /legacy-b tier)"
[ "$(gev UPDATE)" -ge 1 ] && pass "UPGRADE (positive control): the instrument sees updates: $(gevents)" || fail "no UPDATE event for the attribute edit"
[ "$(gev CREATE)" = 4 ] && pass "UPGRADE: still exactly the 4 CREATEs of $OLDV after the edit" || fail "extra CREATE: $(gevents)"

step "U3. children under an EXISTING group from the old chart"
group_cr legacy-a-kid kid /legacy-a gold | kc apply -f - >/dev/null
until_cmd 24 5 gready legacy-a-kid && pass "U3: the child /legacy-a/kid is Ready" || {
  fail "legacy-a-kid not Ready"; cr_json legacy-a-kid | jq -c .status
  echo "DIAG what Keycloak answers for the lookups the observe makes:"
  for pth in legacy-a legacy-a/kid nope/kid; do echo "DIAG GET group-by-path/$pth -> HTTP $(api GET "/group-by-path/$pth" -o /dev/null -w '%{http_code}')"; done
  echo "DIAG body of a missing nested path: $(api GET "/group-by-path/legacy-a/kid" | cut -c1-300)"
  echo "DIAG snowplow log tail:"; kc -n $NS logs deploy/snowplow --tail=400 2>&1 | grep -E "not sent|unable to resolve|ERROR" | cut -c1-500 | tail -12
  echo "DIAG group controller log tail:"; kc -n $NS logs deploy/keycloak-config-kog-group-controller --tail=15 2>&1 | cut -c1-600
  exit 1; }
[ -n "$(gid_path /legacy-a/kid)" ] && pass "U3: /legacy-a/kid exists in Keycloak under the old group" || fail "U3: /legacy-a/kid missing"
[ "$(kids_of /legacy-a)" = '["/legacy-a/kid"]' ] && pass "U3: the old group's children are exactly [/legacy-a/kid]" || fail "U3: children of /legacy-a: $(kids_of /legacy-a)"
[ "$(gid_path /legacy-a)" = "$LA" ] && pass "U3: adding a child did not change the parent's id" || fail "U3: parent id changed"
[ "$(gev CREATE)" = 5 ] && pass "U3: exactly one new group CREATE (the child): $(gevents)" || fail "U3: CREATE count: $(gevents)"
[ -z "$(gid_path /kid)" ] && pass "U3 (negative control): no top-level group named kid was created" || fail "U3: a top-level kid exists"
kc -n $NS delete $KG legacy-a-kid --wait=false >/dev/null
until_cmd 120 5 cr_gone legacy-a-kid && [ -z "$(gid_path /legacy-a/kid)" ] && pass "U3: the child is deleted; the parent survives with id $(gid_path /legacy-a)" || fail "U3: child delete"

step "A. the same leaf name under two parents coexists: /org-a/dev and /org-b/dev (and a top-level dev)"
group_cr org-a org-a "" gold | kc apply -f - >/dev/null
group_cr org-b org-b "" silver | kc apply -f - >/dev/null
for g in org-a org-b; do until_cmd 72 5 gready $g && pass "KeycloakGroup $g Ready" || { fail "$g not Ready"; cr_json $g | jq -c .status; }; done
group_cr org-a-dev dev /org-a gold | kc apply -f - >/dev/null
group_cr org-b-dev dev /org-b silver | kc apply -f - >/dev/null
for g in org-a-dev org-b-dev; do until_cmd 72 5 gready $g && pass "KeycloakGroup $g Ready" || { fail "$g not Ready"; cr_json $g | jq -c .status; }; done
OA=$(gid_path /org-a); OB=$(gid_path /org-b); OAD=$(gid_path /org-a/dev); OBD=$(gid_path /org-b/dev)
echo "ids: /org-a=$OA /org-b=$OB /org-a/dev=$OAD /org-b/dev=$OBD"
[ -n "$OAD" ] && [ -n "$OBD" ] && [ "$OAD" != "$OBD" ] && pass "COEXIST: /org-a/dev and /org-b/dev are two groups with distinct ids" || fail "COEXIST: ids $OAD $OBD"
[ "$(sid org-a-dev)" = "$OAD" ] && [ "$(sid org-b-dev)" = "$OBD" ] && pass "COEXIST: each CR's status.id is its own group's id (not the other's)" || fail "COEXIST: status ids $(sid org-a-dev) $(sid org-b-dev)"
[ "$(cr_json org-a-dev | jq -r .status.path)" = /org-a/dev ] && [ "$(cr_json org-b-dev | jq -r .status.path)" = /org-b/dev ] && pass "COEXIST: status.path is the full path of each" || fail "COEXIST: status.path $(cr_json org-a-dev | jq -r .status.path) $(cr_json org-b-dev | jq -r .status.path)"
[ "$(kids_of /org-a)" = '["/org-a/dev"]' ] && [ "$(kids_of /org-b)" = '["/org-b/dev"]' ] && pass "COEXIST: each parent holds exactly its own dev child" || fail "COEXIST: children $(kids_of /org-a) $(kids_of /org-b)"
[ -z "$(gid_path /dev)" ] && pass "COEXIST (negative control): no top-level dev exists yet, although two groups are named dev (Keycloak's own path lookup)" || fail "a top-level dev exists"
[ -z "$(gid_path /org-c/dev)" ] && pass "COEXIST (negative control): /org-c/dev does not exist" || fail "/org-c/dev exists"
[ "$(gattr /org-a/dev tier)" = '["gold"]' ] && [ "$(gattr /org-b/dev tier)" = '["silver"]' ] && pass "COEXIST: each dev holds its own attribute (gold / silver)" || fail "dev attributes $(gattr /org-a/dev tier) $(gattr /org-b/dev tier)"
# the collision a name-only findby would have: a top-level dev is a THIRD group and must not be bound to a child CR, nor re-bind them
group_cr dev-top dev | kc apply -f - >/dev/null
until_cmd 72 5 gready dev-top && pass "a top-level dev CR is Ready" || fail "dev-top not Ready"
DT=$(gid_path /dev)
[ -n "$DT" ] && [ "$DT" != "$OAD" ] && [ "$DT" != "$OBD" ] && pass "COLLISION: the top-level dev is a third group ($DT), distinct from /org-a/dev and /org-b/dev" || fail "COLLISION: top-level dev id $DT"
[ "$(sid dev-top)" = "$DT" ] && [ "$(sid org-a-dev)" = "$OAD" ] && [ "$(sid org-b-dev)" = "$OBD" ] && pass "COLLISION: after the top-level dev exists, no CR changed its id (dev-top=$DT, org-a-dev=$OAD, org-b-dev=$OBD)" || fail "COLLISION: ids moved"
[ "$(kids_of /org-a)" = '["/org-a/dev"]' ] && pass "COLLISION: the top-level dev did not become a child of /org-a" || fail "COLLISION: $(kids_of /org-a)"

step "B. update path for a child, and a deeper child (/org-a/team/sub)"
kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"attributes":{"tier":["gold-2"]}}}' >/dev/null
tier_a2() { [ "$(gattr /org-a/dev tier)" = '["gold-2"]' ]; }
until_cmd 72 5 tier_a2 && pass "UPDATE: the attribute edit of /org-a/dev applied: $(gattr /org-a/dev tier)" || fail "UPDATE: /org-a/dev tier is $(gattr /org-a/dev tier)"
[ "$(gattr /org-b/dev tier)" = '["silver"]' ] && pass "UPDATE (negative control): /org-b/dev was not touched: $(gattr /org-b/dev tier)" || fail "UPDATE: /org-b/dev tier $(gattr /org-b/dev tier)"
[ "$(gid_path /org-a/dev)" = "$OAD" ] && pass "UPDATE: same id after the update" || fail "UPDATE: id changed"
# attributes are AUTHORITATIVE: a key removed from the CR is removed from Keycloak (the former merge kept it)
kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"attributes":{"tier":["gold-2"],"extra":["x"]}}}' >/dev/null
has_extra() { [ "$(gattr /org-a/dev extra)" = '["x"]' ]; }
until_cmd 72 5 has_extra && pass "ATTRIBUTES: a second key is added: tier=$(gattr /org-a/dev tier) extra=$(gattr /org-a/dev extra)" || fail "ATTRIBUTES: extra not applied: $(gattr /org-a/dev extra)"
kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"attributes":{"extra":null}}}' >/dev/null
no_extra() { [ "$(gattr /org-a/dev extra)" = null ]; }
until_cmd 72 5 no_extra && pass "ATTRIBUTES: the key removed from the CR is removed from Keycloak (extra=$(gattr /org-a/dev extra))" || fail "ATTRIBUTES: extra is still $(gattr /org-a/dev extra) after it was removed from the CR"
[ "$(gattr /org-a/dev tier)" = '["gold-2"]' ] && pass "ATTRIBUTES (positive control): the key that stays is untouched: tier=$(gattr /org-a/dev tier)" || fail "ATTRIBUTES: tier is $(gattr /org-a/dev tier)"
[ "$(gattr /org-b/dev tier)" = '["silver"]' ] && [ "$(gattr /org-a tier)" = '["gold"]' ] && pass "ATTRIBUTES (negative control): the other groups are untouched: /org-b/dev tier=$(gattr /org-b/dev tier), /org-a tier=$(gattr /org-a tier)" || fail "ATTRIBUTES: another group changed"
kc -n $NS patch $KG org-a-dev --type json -p '[{"op":"remove","path":"/spec/attributes"}]' >/dev/null
no_attrs() { [ "$(api GET "/group-by-path/org-a/dev" | jq -c '.attributes // {}')" = '{}' ]; }
until_cmd 72 5 no_attrs && pass "ATTRIBUTES: removing spec.attributes altogether empties them in Keycloak" || fail "ATTRIBUTES: attributes still $(api GET "/group-by-path/org-a/dev" | jq -c '.attributes')"
[ "$(gattr /org-b/dev tier)" = '["silver"]' ] && pass "ATTRIBUTES (negative control): /org-b/dev still holds silver" || fail "ATTRIBUTES: /org-b/dev changed"
kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"attributes":{"tier":["gold"]}}}' >/dev/null
tier_gold() { [ "$(gattr /org-a/dev tier)" = '["gold"]' ]; }
until_cmd 72 5 tier_gold && pass "ATTRIBUTES: declaring tier again re-applies it" || fail "ATTRIBUTES: tier not re-applied"
group_cr org-a-team team /org-a | kc apply -f - >/dev/null
group_cr org-a-team-sub sub /org-a/team | kc apply -f - >/dev/null
for g in org-a-team org-a-team-sub; do until_cmd 72 5 gready $g && pass "KeycloakGroup $g Ready" || { fail "$g not Ready"; cr_json $g | jq -c .status; }; done
[ -n "$(gid_path /org-a/team/sub)" ] && pass "DEEP: /org-a/team/sub exists (three levels)" || fail "DEEP: /org-a/team/sub missing"
[ "$(kids_of /org-a/team)" = '["/org-a/team/sub"]' ] && pass "DEEP: its parent /org-a/team holds exactly it" || fail "DEEP: children of /org-a/team: $(kids_of /org-a/team)"
[ "$(kids_of /org-a | jq -c 'sort')" = '["/org-a/dev","/org-a/team"]' ] && pass "DEEP: /org-a holds exactly dev and team, not sub (one level only)" || fail "DEEP: children of /org-a: $(kids_of /org-a)"
[ -z "$(gid_path /org-a/sub)" ] && [ -z "$(gid_path /sub)" ] && pass "DEEP (negative control): sub exists neither at /org-a/sub nor at /sub" || fail "DEEP: sub at the wrong level"
[ "$(cr_json org-a-team-sub | jq -r .status.path)" = /org-a/team/sub ] && pass "DEEP: status.path=/org-a/team/sub" || fail "DEEP: status.path $(cr_json org-a-team-sub | jq -r .status.path)"

step "C. a membership (KeycloakUserGroupMembership) into /org-a/dev does not put the user in /org-b/dev"
user_cr ugs-user | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugs-user && pass "KeycloakUser ugs-user Ready" || fail "ugs-user not Ready"
UID_=$(api GET "/users?username=ugs-user&exact=true" | jq -r '.[0].id // empty')
held() { api GET "/users/$UID_/groups" | jq -c '[.[].path] | sort'; }
[ "$(held)" = '[]' ] && pass "precondition: the user holds no group" || fail "the user holds $(held)"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserGroupMembership
metadata:
  name: ugs-in-org-a-dev
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: ugs-user
  group: /org-a/dev
YAML
in_a() { [ "$(held)" = '["/org-a/dev"]' ]; }
until_cmd 72 5 in_a && pass "MEMBERSHIP: the user is in /org-a/dev and nowhere else: $(held)" || fail "MEMBERSHIP: the user holds $(held)"
held | jq -e 'index("/org-b/dev") == null' >/dev/null && pass "MEMBERSHIP (negative control): the user is NOT in /org-b/dev (same leaf name, other parent)" || fail "MEMBERSHIP: the user is in /org-b/dev"
held | jq -e 'index("/dev") == null' >/dev/null && pass "MEMBERSHIP (negative control): the user is NOT in the top-level /dev" || fail "MEMBERSHIP: the user is in /dev"
api GET "/groups/$OAD/members" | jq -e 'map(.username) | index("ugs-user") != null' >/dev/null && pass "MEMBERSHIP (positive control): /org-a/dev lists the user as a member (the read the other way round)" || fail "MEMBERSHIP: /org-a/dev does not list the user"
api GET "/groups/$OBD/members" | jq -e 'length == 0' >/dev/null && pass "MEMBERSHIP (negative control): /org-b/dev has no member" || fail "MEMBERSHIP: /org-b/dev has members"
kc -n $NS delete $KM ugs-in-org-a-dev --wait=false >/dev/null 2>&1
kc -n $NS delete $KU ugs-user --wait=false >/dev/null 2>&1

step "D. a parent is waited for: a child whose parent does not exist yet is not created, names the parent, and converges"
group_cr late-child kid /late-parent | kc apply -f - >/dev/null
late_named() { [ "$(reason_of late-child)" = "parent group not found in realm $REALM: /late-parent" ]; }
until_cmd 60 5 late_named && pass "WAIT: status.reason names the missing parent: $(reason_of late-child)" || { fail "WAIT: status.reason is '$(reason_of late-child)'"; cr_json late-child | jq -c .status; }
[ -z "$(gid_path /late-parent/kid)" ] && [ -z "$(gid_path /late-parent)" ] && [ -z "$(gid_path /kid)" ] && pass "WAIT: nothing was created (no /late-parent, no /late-parent/kid, no top-level kid)" || fail "WAIT: something was created"
samples=""; for i in 1 2 3 4 5 6; do samples="$samples $(kc -n $NS get $KG late-child -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"; sleep 10; done
echo "late-child Ready samples:$samples"
echo "$samples" | grep -q False && pass "WAIT: the child is not Ready in at least one of 6 samples" || fail "WAIT: late-child was never seen not Ready:$samples"
group_cr late-parent late-parent | kc apply -f - >/dev/null
late_ok() { [ -n "$(gid_path /late-parent/kid)" ] && gready late-child && [ -z "$(reason_of late-child)" ]; }
until_cmd 120 5 late_ok && pass "WAIT: once the parent exists the child is created under it and is Ready, reason cleared" || { fail "WAIT: late-child did not converge"; cr_json late-child | jq -c .status; }
[ -z "$(gid_path /kid)" ] && pass "WAIT (negative control): still no top-level kid" || fail "WAIT: a top-level kid exists"

step "E. immutable natural key (refused at admission); positive controls: attributes and a metadata change are accepted"
out=$(kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"parentPath":"/org-b"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "parentPath is immutable after create" && pass "IMMUTABLE: changing parentPath is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-240)" || fail "IMMUTABLE: parentPath change not refused (rc=$rc): $out"
out=$(kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"name":"dev2"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "name is immutable after create" && pass "IMMUTABLE: changing name is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-240)" || fail "IMMUTABLE: name change not refused (rc=$rc): $out"
out=$(kc -n $NS patch $KG legacy-c --type merge -p '{"spec":{"parentPath":"/org-a"}}' 2>&1); rc=$?
[ $rc != 0 ] && pass "IMMUTABLE: adding parentPath to an existing top-level group is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-240)" || fail "IMMUTABLE: parentPath was ADDED to the top-level group legacy-c (rc=$rc): $out"
out=$(kc -n $NS patch $KG org-a-dev --type json -p '[{"op":"remove","path":"/spec/parentPath"}]' 2>&1); rc=$?
[ $rc != 0 ] && pass "IMMUTABLE: removing parentPath from a child is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-240)" || fail "IMMUTABLE: parentPath was REMOVED from org-a-dev (rc=$rc): $out"
kc -n $NS patch $KG org-a-dev --type merge -p '{"spec":{"parentPath":"/org-a","name":"dev"}}' >/dev/null 2>&1 && pass "IMMUTABLE (positive control): patching the same values is accepted" || fail "IMMUTABLE: same values refused"
kc -n $NS label $KG org-a-dev e2e=1 --overwrite >/dev/null 2>&1 && pass "IMMUTABLE (positive control): a metadata change is accepted" || fail "a label change was refused"
# Structural validation of the path-like fields at ADMISSION (server-side dry-run against the generated CRD): the RESTActions splice parentPath into
# a GET path with segments(), which refuses the same shapes at run time, so a malformed value is refused here instead of reaching a stage.
# One accepted CONTROL first, so a refusal below is the pattern and not an unusable dry-run.
group_cr ok-pp x /org-a | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "SCHEMA (positive control): a well-formed parentPath /org-a is accepted" || fail "SCHEMA: a well-formed parentPath was refused"
group_cr ok-deep x /org-a/team/sub | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "SCHEMA (positive control): a three-segment parentPath is accepted" || fail "SCHEMA: /org-a/team/sub was refused"
for bad in "org-a/" "/a//b" "/a/../b" "a/b" "/a/" "/.."; do
  out=$(group_cr bad-pp x "$bad" | kc apply --dry-run=server -f - 2>&1); rc=$?
  [ $rc != 0 ] && echo "$out" | grep -q "parentPath" && pass "SCHEMA: parentPath '$bad' is refused at admission: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "SCHEMA: parentPath '$bad' was not refused by the schema (rc=$rc): $out"
done
# the same CR with parentPath: "" (an empty path is not "absent")
out=$(group_cr bad-pp-empty x | sed 's#^  name: x$#  name: x\n  parentPath: ""#' | kc apply --dry-run=server -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "parentPath" && pass "SCHEMA: an empty parentPath is refused at admission" || fail "SCHEMA: parentPath \"\" was not refused (rc=$rc): $out"
for bad in "a/b" "." ".."; do
  out=$(group_cr bad-name "$bad" | kc apply --dry-run=server -f - 2>&1); rc=$?
  [ $rc != 0 ] && echo "$out" | grep -q "spec.name" && pass "SCHEMA: name '$bad' is refused at admission" || fail "SCHEMA: name '$bad' was not refused (rc=$rc): $out"
done
long=$(printf 'a%.0s' $(seq 1 256))
out=$(group_cr bad-name-long "$long" | kc apply --dry-run=server -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "spec.name" && pass "SCHEMA: a 256-character name is refused (maxLength 255)" || fail "SCHEMA: a 256-character name was not refused (rc=$rc)"
long=$(printf 'a%.0s' $(seq 1 255))
group_cr ok-name-255 "$long" | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "SCHEMA (positive control): a 255-character name is accepted" || fail "SCHEMA: a 255-character name was refused"

step "F. delete guard, order 1: the PARENT is deleted first and must wait for its child"
BOUND=900
kc -n $NS delete $KG org-b --wait=false >/dev/null
sleep 45
[ -n "$(kc -n $NS get $KG org-b -o name 2>/dev/null)" ] && [ -n "$(kc -n $NS get $KG org-b -o jsonpath='{.metadata.deletionTimestamp}')" ] && pass "GUARD 1: the parent CR /org-b is Terminating (deletionTimestamp set) 45 s after the delete, not gone" || fail "GUARD 1: org-b is not Terminating"
[ -n "$(gid_path /org-b)" ] && [ "$(gid_path /org-b)" = "$OB" ] && pass "GUARD 1: /org-b still exists in Keycloak, same id $OB" || fail "GUARD 1: /org-b was deleted in Keycloak"
[ "$(gid_path /org-b/dev)" = "$OBD" ] && pass "GUARD 1: its child /org-b/dev still exists in Keycloak, same id (the subtree was NOT swept away)" || fail "GUARD 1: /org-b/dev is gone: Keycloak deleted the subtree"
org_b_named() { reason_of org-b | grep -q "/org-b/dev"; }
until_cmd 60 5 org_b_named && pass "GUARD 1: status.reason of the Terminating parent names the child: $(reason_of org-b)" || fail "GUARD 1: status.reason does not name /org-b/dev: '$(reason_of org-b)'"
echo "MEASURED parent conditions while waiting: $(kc -n $NS get $KG org-b -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason}:{.message} | {end}' | cut -c1-600)"
gready org-b-dev && pass "GUARD 1: the child CR is untouched and Ready" || fail "GUARD 1: the child CR is not Ready"
kc -n $NS delete $KG org-b-dev --wait=false >/dev/null
until_cmd 120 5 cr_gone org-b-dev && [ -z "$(gid_path /org-b/dev)" ] && pass "GUARD 1: the child CR is gone and /org-b/dev is deleted from Keycloak (a leaf deletes at once)" || fail "GUARD 1: the child delete"
T0=$(date +%s)
until_cmd $((BOUND/5)) 5 cr_gone org-b; RC=$?
[ $RC = 0 ] && pass "GUARD 1: after the child is gone the parent CR completes ($(( $(date +%s) - T0 )) s after the child's deletion, bound ${BOUND} s)" || { fail "GUARD 1: the parent is still Terminating ${BOUND} s after its child is gone"; cr_json org-b | jq -c .status; }
[ -z "$(gid_path /org-b)" ] && pass "GUARD 1: /org-b is gone from Keycloak" || fail "GUARD 1: /org-b still in Keycloak"
[ "$(gid_path /org-a)" = "$OA" ] && [ "$(gid_path /org-a/dev)" = "$OAD" ] && pass "GUARD 1 (negative control): the other tree /org-a and /org-a/dev is untouched" || fail "GUARD 1: /org-a tree changed"

step "G. delete guard, order 2: the CHILD is deleted first, then the parent: both go, promptly"
group_cr ord-parent ord-parent | kc apply -f - >/dev/null
group_cr ord-child child /ord-parent | kc apply -f - >/dev/null
until_cmd 72 5 gready ord-parent && until_cmd 72 5 gready ord-child && pass "ord-parent and ord-child Ready" || fail "ord-* not Ready"
OP=$(gid_path /ord-parent); OC=$(gid_path /ord-parent/child)
[ -n "$OP" ] && [ -n "$OC" ] && pass "both exist in Keycloak" || fail "ord groups missing"
kc -n $NS delete $KG ord-child --wait=false >/dev/null
until_cmd 120 5 cr_gone ord-child && [ -z "$(gid_path /ord-parent/child)" ] && pass "GUARD 2: the child is gone first" || fail "GUARD 2: child delete"
[ "$(gid_path /ord-parent)" = "$OP" ] && pass "GUARD 2: the parent survived its child's delete" || fail "GUARD 2: parent gone"
kc -n $NS delete $KG ord-parent --wait=false >/dev/null
T0=$(date +%s)
until_cmd 120 5 cr_gone ord-parent && [ -z "$(gid_path /ord-parent)" ] && pass "GUARD 2: the parent, now childless, is deleted ($(( $(date +%s) - T0 )) s)" || fail "GUARD 2: the childless parent was not deleted"
# a parent with no child is never blocked by the guard (negative control for the guard itself)
kc -n $NS delete $KG dev-top --wait=false >/dev/null
until_cmd 120 5 cr_gone dev-top && [ -z "$(gid_path /dev)" ] && pass "GUARD (negative control): a childless group is deleted with no wait" || fail "GUARD: dev-top"
[ "$(gid_path /org-a/dev)" = "$OAD" ] && pass "GUARD (negative control): deleting the top-level dev did not delete /org-a/dev" || fail "GUARD: /org-a/dev lost"

step "H. a deep tree is refused from the top and goes bottom-up"
kc -n $NS delete $KG org-a --wait=false >/dev/null
sleep 30
[ -n "$(kc -n $NS get $KG org-a -o jsonpath='{.metadata.deletionTimestamp}')" ] && [ "$(gid_path /org-a/team/sub)" != "" ] && pass "DEEP GUARD: /org-a is Terminating and the whole subtree (dev, team, team/sub) is intact" || fail "DEEP GUARD: subtree not intact"
kc -n $NS delete $KG org-a-team org-a-dev --wait=false >/dev/null
sleep 30
[ -n "$(kc -n $NS get $KG org-a-team -o name 2>/dev/null)" ] && [ -n "$(gid_path /org-a/team/sub)" ] && pass "DEEP GUARD: /org-a/team is also held (it still has /org-a/team/sub), while /org-a/dev is already gone: $([ -z "$(gid_path /org-a/dev)" ] && echo gone || echo present)" || fail "DEEP GUARD: /org-a/team"
kc -n $NS delete $KG org-a-team-sub --wait=false >/dev/null
all_gone() { cr_gone org-a-team-sub && cr_gone org-a-team && cr_gone org-a-dev && cr_gone org-a; }
until_cmd $((BOUND/5)) 5 all_gone && pass "DEEP GUARD: bottom-up, the whole tree is gone from the cluster" || { fail "DEEP GUARD: not all CRs are gone"; kc -n $NS get $KG; }
[ -z "$(gid_path /org-a)" ] && [ -z "$(gid_path /org-a/team/sub)" ] && pass "DEEP GUARD: and from Keycloak" || fail "DEEP GUARD: groups remain in Keycloak"

step "I. MEASURED: what Keycloak does with realmRoles on a group (kept in the CRD for compatibility, not part of the drift check)"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakGroup
metadata:
  name: roles-probe
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  name: roles-probe
  realmRoles:
    - offline_access
YAML
until_cmd 72 5 gready roles-probe && pass "a group that declares realmRoles is Ready" || fail "roles-probe not Ready"
echo "MEASURED realmRoles held by Keycloak for a group created with realmRoles [offline_access]: $(api GET "/group-by-path/roles-probe" | jq -c '.realmRoles')"
sleep 60
RP1=$(gev UPDATE); sleep 90; RP2=$(gev UPDATE)
[ "$RP1" = "$RP2" ] && pass "a group declaring realmRoles does not trigger an update loop (UPDATE events $RP1 -> $RP2 over 90 s)" || fail "update loop: UPDATE events $RP1 -> $RP2"

step "cleanup"
kc -n $NS delete $KG --all --wait=false >/dev/null 2>&1
all_crs_gone() { [ -z "$(kc -n $NS get $KG,$KM,$KU -o name 2>/dev/null)" ]; }
until_cmd 120 5 all_crs_gone && pass "every KeycloakGroup, KeycloakUser and membership CR released" || { fail "CRs left"; kc -n $NS get $KG,$KM,$KU; }
left=$(api GET "/groups?max=1000" | jq -r '[.[].path] | map(select(startswith("/legacy") or startswith("/org") or startswith("/ord") or startswith("/late") or startswith("/roles") or . == "/dev")) | join(" ")')
[ -z "$left" ] && pass "no test group is left in Keycloak" || fail "left in Keycloak: $left"
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
