#!/usr/bin/env bash
# CI proof that a KeycloakGroup that was deleted in Keycloak is created again, on a throwaway kind cluster with a real Keycloak and the
# FULL delegation stack (snowplow + authn wired into the rest-dynamic-controller):
#
#   OASGEN_VERSION=1.17.0 tests/group-recreate/run.sh
#   PUBLISHED_KOG_VERSION=0.34.0 sets the chart the run starts from (the last release before the create body of a group lost its `id`).
#
# Every credential is generated inside this script and never printed. Sections (PASS/FAIL lines; TABLE and MEASURE lines are measurements):
#   a. create     on the PUBLISHED chart: a group, a user and a membership are created
#   b. upgrade    helm upgrade to this checkout, without --reuse-values: every CRD (spec and status schema) is identical before and after
#                 except the differences named in crd-differences.json, each of which must appear (drop an entry once the published chart
#                 has it); additionalStatusFields and excludedSpecFields of every RestDefinition are identical; an existing group keeps its
#                 id and nothing is created twice
#   c. recreate   a group deleted by hand is back with a new id, status.id = the new id, Ready=True (seconds printed); its members are not back by
#                 themselves (printed) and what a KeycloakUserGroupMembership does then (printed, with the seconds)
#   d. subgroup   a subgroup deleted by hand; a parent deleted by hand together with its subgroup: both come back (seconds printed)
#   e. table      every other kind whose create body can carry an id: deleted by hand in Keycloak, back yes/no, same id yes/no, seconds
#   f. way back   helm upgrade back to the published chart: the groups stay Ready with the same ids, nothing is created twice
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
PUBLISHED=${PUBLISHED_KOG_VERSION:-0.34.0}
# KIND_NODE_IMAGE (optional): the kind node image, e.g. kindest/node:v1.36.4 for the legs that need a newer Kubernetes.
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-group-recreate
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
REALM=tbl
PF_PID=
KU=keycloakuser.keycloak.ogen.krateo.io
KM=keycloakusergroupmembership.keycloak.ogen.krateo.io
KG=keycloakgroup.keycloak.ogen.krateo.io
KS=keycloaksubgroup.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KU,$KG,$KM,$KS -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(user|group|subgroup|usergroupmembership)-controller$'); do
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
kind create cluster --name $NAME ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --kubeconfig "$KCFG" --wait 180s || exit 1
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
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $PUBLISHED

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
# When the keycloak chart pins a server image (>= 0.10.0: the Krateo image by digest), the running pod must be exactly it.
KCWANT=$(hm show values ./keycloak-$KCCHARTV.tgz | awk '/^keycloak:/{k=1;next} /^[^ #]/{k=0} k&&$1=="image:"{print $2;exit}' | tr -d '"')
if [ -n "$KCWANT" ]; then KCDIG=${KCWANT#*@}; [ "$KCDIG" = "$KCWANT" ] && KCDIG=none; KCWANT=${KCWANT%%@*}
  kc -n keycloak-system get pods -o json | jq -e --arg v "$KCWANT" --arg d "$KCDIG" '[.items[].status.containerStatuses[]?]|any((.image|startswith($v)) or (.imageID|endswith($d)))' >/dev/null \
    && pass "Keycloak server runs the chart's image $KCWANT" || { fail "Keycloak server is not the chart's image $KCWANT"; exit 1; }
fi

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
KOGTGZ=./keycloak-config-kog-$PUBLISHED.tgz
step "keycloak-config-kog $PUBLISHED (the published chart; the kinds of this test only)"
KINDS="realm client clientscope authenticationflow clientregistrationpolicy clientscopeprotocolmapper protocolmapper identityprovider idpmapper user group subgroup usergroupmembership"
only_kinds() { hm show values "$1" | KINDS="$KINDS" python3 -c "
import os, sys, yaml
v = yaml.safe_load(sys.stdin)
want = os.environ['KINDS'].split()
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in want))"; }
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_kinds "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $PUBLISHED" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakgroups.keycloak.ogen.krateo.io keycloaksubgroups.keycloak.ogen.krateo.io keycloakusergroupmemberships.keycloak.ogen.krateo.io && pass "the CRDs are served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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
# Groups of a user as sorted paths, read from the admin API (read only).
held() { api GET "/users/$(uid_of "$1")/groups" | jq -c '[.[].path] | sort'; }
gid_of() { api GET "/groups?search=$1&exact=true" | jq -r '[.[] | select(.name == "'"$1"'")][0].id // empty'; }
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
# Helpers over the Keycloak admin API (read, plus the hand deletions that are the injected drift) and over the objects.
elapsed() { echo $(( $(date +%s) - $1 )); }
# The controller looks at an object that did not change about every 180 s, so what was deleted by hand is back after up to one such round, and
# Ready with its new id after up to one more. ROUND2: the limit for one object. ROUND3: for an object that waits for another one first.
ROUND2=420 ROUND3=660
within() { [ "$(elapsed "$1")" -lt "$2" ]; } # within START SECONDS
topid() { api GET "/groups?max=1000" | jq -r --arg n "$1" '[.[] | select(.name == $n)][0].id // empty'; }
topcount() { api GET "/groups?max=1000" | jq --arg n "$1" '[.[] | select(.name == $n)] | length'; }
subid() { local p; p=$(topid "$1"); [ -n "$p" ] && api GET "/groups/$p/children?max=1000" | jq -r --arg n "$2" '[.[] | select(.name == $n)][0].id // empty'; }
in_group() { held "$1" | jq -e --arg p "$2" 'index($p) != null' >/dev/null; }
field() { kc -n $NS get "$1" "$2" -o jsonpath="{.status.$3}" 2>/dev/null; }
cond() { kc -n $NS get "$1" "$2" -o json 2>/dev/null | jq -r --arg t "$3" '[.status.conditions[]? | select(.type == $t)][0] | "\(.status // "none") \(.message // "")"'; }

step "configurations (no credentials are needed: the objects carry none)"
for k in Realm Client ClientScope AuthenticationFlow ClientRegistrationPolicy ClientScopeProtocolMapper ProtocolMapper IdentityProvider IdentityProviderMapper User Group SubGroup UserGroupMembership; do
extra=""
[ "$k" = ClientRegistrationPolicy ] && extra="  configuration:
    query:
      findby:
        type: org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy"
apply_conf() { kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: Keycloak${k}Configuration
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
${extra}
YAML
}
until_cmd 24 5 apply_conf && echo "configuration Keycloak${k}Configuration applied" || fail "configuration for $k not applied"
done
curl -sS -X POST -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms" -d "{\"realm\":\"$REALM\",\"enabled\":true}" -o /dev/null
[ -n "$(api GET '' | jq -r '.id // empty')" ] && pass "the realm $REALM exists (made through the admin API as the fixture)" || { fail "realm $REALM missing"; exit 1; }
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

fx() { # fx KIND NAME SPECLINES: an object of the chart; the realm is $REALMOF or $REALM
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: $1
metadata:
  name: $2
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: ${REALMOF:-$REALM}
$3
YAML
}
user_cr() { fx KeycloakUser "$1" "  username: $1
  enabled: true"; }
group_cr() { fx KeycloakGroup "$1" "  name: $1"; }
sub_cr() { fx KeycloakSubGroup "$1" "  parent: \"$2\"
  name: $3"; }
member_cr() { fx KeycloakUserGroupMembership "$1" "  username: $2
  group: \"$3\""; }
crd_all() { kc get crd -o json | jq -S '[.items[] | select(.spec.group == "keycloak.ogen.krateo.io") | {n: .metadata.name, v: [.spec.versions[] | {name, served, storage, schema}]}] | sort_by(.n)'; }
# crd_diff BEFORE AFTER NAMED: one line for every difference between two crd_all files that NAMED (crd-differences.json) does not name,
# and for every named difference that is not there exactly as named. No line: nothing unexpected and nothing missing.
crd_diff() {
  jq -rn --slurpfile b "$1" --slurpfile a "$2" --slurpfile named "$3" '
    def byname: map({key: .n, value: (.v | map({key: .name, value: del(.name)}) | from_entries)}) | from_entries;
    def differs($x; $y; $p):
      if $x == $y then empty
      elif ($x | type) == "object" and ($y | type) == "object" then
        ($x + $y | keys[]) as $k
        | if ($x | has($k)) and ($y | has($k)) then differs($x[$k]; $y[$k]; $p + [$k]) else $p + [$k] end
      elif ($x | type) == "array" and ($y | type) == "array" and ($x | length) == ($y | length) then
        range($x | length) as $i | differs($x[$i]; $y[$i]; $p + [$i])
      else $p end;
    def show: map(tostring) | join(".");
    ($b[0] | byname) as $B | ($a[0] | byname) as $A
    | [$named[0][] | . + {full: ([.crd, .version] + .path)}] as $N
    | ($N[] | . as $d | ($B | getpath($d.full)) as $was | ($A | getpath($d.full)) as $is
        | select($was != $d.before or $is != $d.after)
        | "named difference missing or not as named: \($d.crd) \($d.version) \($d.path | show)"
          + (if $was == $is then " (the same before and after)" else "" end)),
      (differs($B | delpaths([$N[].full]); $A | delpaths([$N[].full]); [])
        | "unexpected difference: \(.[0]) \(if length == 1 then "(the whole CRD is on one side only)" else .[1:] | show end)")'
}
rd_status_fields() { kc -n $NS get restdefinition -o json | jq -S '[.items[] | {n: .metadata.name, f: .spec.resource.additionalStatusFields, x: .spec.resource.excludedSpecFields}] | sort_by(.n)'; }

step "a. the groups, the user and the membership, made on the published chart $PUBLISHED"
group_cr gr-keep | kc apply -f - >/dev/null
group_cr gr-old | kc apply -f - >/dev/null
user_cr gr-user | kc apply -f - >/dev/null
for o in "$KG gr-keep" "$KG gr-old" "$KU gr-user"; do until_cmd 72 5 ready $o && pass "$o Ready" || { fail "$o not Ready"; kc -n $NS get $o -o yaml | tail -30; }; done
member_cr gr-m gr-user /gr-old | kc apply -f - >/dev/null
until_cmd 72 5 in_group gr-user /gr-old && pass "membership: gr-user is in /gr-old" || fail "membership did not join"
KEEP_ID0=$(topid gr-keep); OLD_ID0=$(topid gr-old)
[ -n "$KEEP_ID0" ] && [ -n "$OLD_ID0" ] && [ "$(field $KG gr-old id)" = "$OLD_ID0" ] && pass "status.id equals the id Keycloak holds ($OLD_ID0)" || fail "ids: keep=$KEEP_ID0 old=$OLD_ID0 status=$(field $KG gr-old id)"

step "b. UPGRADE $PUBLISHED -> this checkout, without --reuse-values"
crd_all > $OUT/crd-before.json; rd_status_fields > $OUT/rd-before.json
echo "CRDs before: $(jq length $OUT/crd-before.json)"
kog_install upgrade ./keycloak-config-kog-$KOGV.tgz > $WK/k2.log 2>&1 && pass "helm upgrade to $KOGV" || { fail "helm upgrade"; tail -20 $WK/k2.log; exit 1; }
UPT=$(date +%s)
waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready after the upgrade" || fail "a RestDefinition is not Ready after the upgrade"
echo "waiting 4 minutes for oasgen-provider's poll of the OpenAPI ConfigMaps (a change only in a ConfigMap is seen at its next poll)"
sleep 240
crd_all > $OUT/crd-after.json; rd_status_fields > $OUT/rd-after.json
if CRDDIFF=$(crd_diff $OUT/crd-before.json $OUT/crd-after.json "$HERE/crd-differences.json") && [ -z "$CRDDIFF" ]; then
  pass "(1) the keycloak.ogen.krateo.io CRDs (spec and status schema, $(jq length $OUT/crd-after.json) of them) differ before and after only as named in crd-differences.json ($(jq length "$HERE/crd-differences.json") differences, all there)"
else fail "(1) the CRDs before and after are not as crd-differences.json says:"; echo "$CRDDIFF"; diff $OUT/crd-before.json $OUT/crd-after.json | head -60; fi
if cmp -s $OUT/rd-before.json $OUT/rd-after.json; then pass "(2) additionalStatusFields and excludedSpecFields of every RestDefinition are unchanged"
else fail "(2) status or excluded fields differ:"; diff $OUT/rd-before.json $OUT/rd-after.json | head -40; fi
jq -e '.[] | select(.n == "keycloakgroups.keycloak.ogen.krateo.io") | .v[] | select(.served) | .schema.openAPIV3Schema.properties.status.properties.id.type == "string"' $OUT/crd-after.json >/dev/null \
  && pass "status.id is in the KeycloakGroup CRD" || fail "status.id is not in the KeycloakGroup CRD"
[ "$(topid gr-keep)" = "$KEEP_ID0" ] && [ "$(topcount gr-keep)" = 1 ] && [ "$(field $KG gr-keep id)" = "$KEEP_ID0" ] && ready $KG gr-keep \
  && pass "an existing group keeps its id after the upgrade ($KEEP_ID0), one group of that name, still Ready" || fail "gr-keep after the upgrade: id=$(topid gr-keep) count=$(topcount gr-keep) status=$(field $KG gr-keep id)"

step "c. a group deleted by hand is created again with a new id; what happens to its members"
group_cr gr-two | kc apply -f - >/dev/null
user_cr gr-user2 | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG gr-two && until_cmd 72 5 ready $KU gr-user2 && pass "gr-two and gr-user2 Ready" || fail "gr-two or gr-user2 not Ready"
member_cr gr-m2 gr-user2 /gr-two | kc apply -f - >/dev/null
until_cmd 72 5 in_group gr-user2 /gr-two && pass "gr-user2 is in /gr-two" || fail "gr-user2 did not join"
TWO0=$(topid gr-two)
api DELETE "/groups/$TWO0" -o /dev/null
[ -z "$(topid gr-two)" ] && ! in_group gr-user2 /gr-two && pass "control: /gr-two is gone and gr-user2 holds no group: $(held gr-user2)" || fail "the deletion did not take"
T0=$(date +%s); back=no
while within $T0 $ROUND2; do n=$(topid gr-two); [ -n "$n" ] && ready $KG gr-two && [ "$(field $KG gr-two id)" = "$n" ] && { back=yes; break; }; sleep 2; done
TWO1=$(topid gr-two)
echo "MEASURE group created again: back=$back after $(elapsed $T0) s; old id $TWO0 new id $TWO1; status.id=$(field $KG gr-two id); Ready: $(cond $KG gr-two Ready)"
[ "$back" = yes ] && [ "$TWO1" != "$TWO0" ] && [ "$(topcount gr-two)" = 1 ] && pass "created again with a NEW id, status.id equals it, Ready=True, one group of that name" || fail "gr-two after the deletion: back=$back old=$TWO0 new=$TWO1 count=$(topcount gr-two)"
T1=$(date +%s)
echo "MEASURE members right after the group is back: gr-user2 holds $(held gr-user2); membership gr-m2 member=$(field $KM gr-m2 member) Ready: $(cond $KM gr-m2 Ready)"
mem=no
while within $T1 $ROUND2; do in_group gr-user2 /gr-two && { mem=yes; break; }; sleep 2; done
echo "MEASURE KeycloakUserGroupMembership after the group came back: person put back in the group=$mem, $(elapsed $T1) s after the group was back; holds $(held gr-user2); status.member=$(field $KM gr-m2 member) reason=$(field $KM gr-m2 reason)"

step "d. a subgroup deleted by hand; a parent deleted by hand together with its subgroup"
group_cr gr-par | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG gr-par && pass "gr-par Ready" || fail "gr-par not Ready"
sub_cr gr-sub /gr-par gr-child | kc apply -f - >/dev/null
until_cmd 72 5 ready $KS gr-sub && pass "subgroup gr-child Ready" || { fail "gr-sub not Ready"; kc -n $NS get $KS gr-sub -o yaml | tail -30; }
SUB0=$(subid gr-par gr-child)
api DELETE "/groups/$SUB0" -o /dev/null
[ -z "$(subid gr-par gr-child)" ] && pass "control: the subgroup is gone" || fail "the subgroup was not deleted"
T0=$(date +%s); back=no
while within $T0 $ROUND2; do n=$(subid gr-par gr-child); [ -n "$n" ] && ready $KS gr-sub && [ "$(field $KS gr-sub id)" = "$n" ] && { back=yes; break; }; sleep 2; done
SUB1=$(subid gr-par gr-child)
echo "MEASURE subgroup created again: back=$back after $(elapsed $T0) s; old id $SUB0 new id $SUB1; status.id=$(field $KS gr-sub id)"
[ "$back" = yes ] && pass "a subgroup deleted by hand is back (new id $SUB1)" || fail "the subgroup did not come back (Ready: $(cond $KS gr-sub Ready))"
PAR0=$(topid gr-par); SUB0=$(subid gr-par gr-child)
api DELETE "/groups/$PAR0" -o /dev/null
[ -z "$(topid gr-par)" ] && pass "control: the parent is gone (and its subgroup with it)" || fail "the parent was not deleted"
T0=$(date +%s); pback=no; sback=no; pt=-; st=-
while within $T0 $ROUND3; do
  n=$(topid gr-par)
  [ "$pback" = no ] && [ -n "$n" ] && ready $KG gr-par && [ "$(field $KG gr-par id)" = "$n" ] && { pback=yes; pt=$(elapsed $T0); }
  m=$(subid gr-par gr-child)
  [ "$sback" = no ] && [ -n "$m" ] && ready $KS gr-sub && [ "$(field $KS gr-sub id)" = "$m" ] && { sback=yes; st=$(elapsed $T0); }
  [ "$pback" = yes ] && [ "$sback" = yes ] && break
  sleep 2
done
echo "MEASURE parent deleted with its subgroup: parent back=$pback ($pt s) old $PAR0 new $(topid gr-par); subgroup back=$sback ($st s) old $SUB0 new $(subid gr-par gr-child); status.parentId=$(field $KS gr-sub parentId)"
[ "$pback" = yes ] && [ "$sback" = yes ] && [ "$(topcount gr-par)" = 1 ] && pass "the parent and its subgroup are both back, one parent" || fail "parent back=$pback subgroup back=$sback"

step "e. TABLE: the other kinds whose create body can carry an id: deleted by hand in Keycloak, back, same id, seconds"
gid_scope() { api GET /client-scopes | jq -r '[.[] | select(.name == "tb-scope")][0].id // empty'; }
del_scope() { api DELETE "/client-scopes/$1" -o /dev/null; }
gid_client() { api GET "/clients?clientId=tb-client" | jq -r '.[0].id // empty'; }
del_client() { api DELETE "/clients/$1" -o /dev/null; }
gid_flow() { api GET /authentication/flows | jq -r '[.[] | select(.alias == "tb-flow")][0].id // empty'; }
del_flow() { api DELETE "/authentication/flows/$1" -o /dev/null; }
gid_policy() { api GET "/components?type=org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy" | jq -r '[.[] | select(.name == "tb-policy" and .subType == "anonymous")][0].id // empty'; }
del_policy() { api DELETE "/components/$1" -o /dev/null; }
gid_cspm() { api GET "/client-scopes/$SCOPE_ID/protocol-mappers/models" | jq -r '[.[] | select(.name == "tb-cspm")][0].id // empty'; }
del_cspm() { api DELETE "/client-scopes/$SCOPE_ID/protocol-mappers/models/$1" -o /dev/null; }
gid_pm() { api GET "/clients/$CLIENT_ID/protocol-mappers/models" | jq -r '[.[] | select(.name == "tb-pm")][0].id // empty'; }
del_pm() { api DELETE "/clients/$CLIENT_ID/protocol-mappers/models/$1" -o /dev/null; }
gid_idp() { api GET /identity-provider/instances/tb-idp | jq -r '.internalId // empty'; }
del_idp() { api DELETE /identity-provider/instances/tb-idp -o /dev/null; }
gid_idpm() { api GET /identity-provider/instances/tb-idp/mappers | jq -r '[.[] | select(.name == "tb-idpm")][0].id // empty'; }
del_idpm() { api DELETE "/identity-provider/instances/tb-idp/mappers/$1" -o /dev/null; }
gid_user() { uid_of tb-user; }
del_user() { api DELETE "/users/$1" -o /dev/null; }
gid_realm() { curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/tbrealm" | jq -r '.id // empty'; }
del_realm() { curl -sS -X DELETE -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/tbrealm" -o /dev/null; }
fx KeycloakClientScope tb-scope "  name: tb-scope
  protocol: openid-connect" | kc apply -f - >/dev/null
fx KeycloakClient tb-client "  clientId: tb-client
  protocol: openid-connect
  publicClient: true
  enabled: true" | kc apply -f - >/dev/null
fx KeycloakAuthenticationFlow tb-flow "  alias: tb-flow
  providerId: basic-flow
  topLevel: true
  builtIn: false" | kc apply -f - >/dev/null
fx KeycloakClientRegistrationPolicy tb-policy "  name: tb-policy
  subType: anonymous
  providerId: max-clients
  providerType: org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy
  config:
    max-clients:
      - \"25\"" | kc apply -f - >/dev/null
fx KeycloakUser tb-user "  username: tb-user
  enabled: true
  email: tb-user@example.com
  firstName: Tb
  lastName: User" | kc apply -f - >/dev/null
fx KeycloakIdentityProvider tb-idp "  alias: tb-idp
  providerId: oidc
  enabled: true
  config:
    authorizationUrl: https://idp.example.com/auth
    tokenUrl: https://idp.example.com/token
    clientId: tb-idp-client" | kc apply -f - >/dev/null
REALMOF=tbrealm fx KeycloakRealm tbrealm "  enabled: true" | kc apply -f - >/dev/null
KSC=keycloakclientscope.keycloak.ogen.krateo.io; KC=keycloakclient.keycloak.ogen.krateo.io; KF=keycloakauthenticationflow.keycloak.ogen.krateo.io
KP=keycloakclientregistrationpolicy.keycloak.ogen.krateo.io; KI=keycloakidentityprovider.keycloak.ogen.krateo.io; KR=keycloakrealm.keycloak.ogen.krateo.io
KCSPM=keycloakclientscopeprotocolmapper.keycloak.ogen.krateo.io; KPM=keycloakprotocolmapper.keycloak.ogen.krateo.io; KIM=keycloakidentityprovidermapper.keycloak.ogen.krateo.io
for o in "$KSC tb-scope" "$KC tb-client" "$KF tb-flow" "$KP tb-policy" "$KU tb-user" "$KI tb-idp"; do
  until_cmd 72 5 ready $o && pass "fixture $o Ready" || { fail "fixture $o not Ready"; kc -n $NS get $o -o json | jq -c '.status.conditions' ; }
done
SCOPE_ID=$(field $KSC tb-scope id); CLIENT_ID=$(field $KC tb-client id)
fx KeycloakClientScopeProtocolMapper tb-cspm "  clientScopeId: $SCOPE_ID
  name: tb-cspm
  protocol: openid-connect
  protocolMapper: oidc-hardcoded-claim-mapper
  config:
    claim.name: tb
    claim.value: tb
    jsonType.label: String
    id.token.claim: \"true\"
    access.token.claim: \"true\"" | kc apply -f - >/dev/null
fx KeycloakProtocolMapper tb-pm "  clientUuid: $CLIENT_ID
  name: tb-pm
  protocol: openid-connect
  protocolMapper: oidc-hardcoded-claim-mapper
  config:
    claim.name: tb
    claim.value: tb
    jsonType.label: String
    id.token.claim: \"true\"
    access.token.claim: \"true\"" | kc apply -f - >/dev/null
fx KeycloakIdentityProviderMapper tb-idpm "  alias: tb-idp
  name: tb-idpm
  identityProviderAlias: tb-idp
  identityProviderMapper: hardcoded-attribute-idp-mapper
  config:
    attribute: tb
    attribute.value: tb
    syncMode: INHERIT" | kc apply -f - >/dev/null
for o in "$KCSPM tb-cspm" "$KPM tb-pm" "$KIM tb-idpm" "$KR tbrealm"; do
  until_cmd 72 5 ready $o && pass "fixture $o Ready" || { fail "fixture $o not Ready"; kc -n $NS get $o -o json | jq -c '.status.conditions'; }
done
row() { # row KIND-CRD CR GETID DEL [STATUSFIELD]: delete by hand in Keycloak, then wait for the same object to be back
  local crd=$1 cr=$2 getid=$3 del=$4 sf=${5:-id} id0 id1="" t0 back=no sec=- same=no
  id0=$($getid)
  [ -n "$id0" ] || { fail "TABLE $crd/$cr: nothing in Keycloak to delete"; return; }
  $del "$id0"
  [ -z "$($getid)" ] || { fail "TABLE $crd/$cr: the hand deletion did not take"; return; }
  t0=$(date +%s)
  while within $t0 $ROUND2; do
    id1=$($getid)
    if [ -n "$id1" ] && ready $crd $cr && [ "$(field $crd $cr $sf)" = "$id1" ]; then back=yes; sec=$(elapsed $t0); break; fi
    sleep 2
  done
  [ "$id1" = "$id0" ] && same=yes
  echo "TABLE kind=${crd%%.*} deleted_by_hand=yes back=$back same_id=$same seconds=$sec old=$id0 new=${id1:-none} status.$sf=$(field $crd $cr $sf)"
  [ "$back" = yes ] && pass "TABLE ${crd%%.*}: back, same_id=$same, $sec s" || { echo "TABLE ${crd%%.*}: Ready: $(cond $crd $cr Ready)"; fail "TABLE ${crd%%.*}: not back within $ROUND2 s (a finding for the table, see the line above)"; }
}
rows() { # rows "ARGS OF row"...: objects that do not depend on each other, at the same time; the FAIL lines of each are counted
  local i=0 a p=()
  for a in "$@"; do i=$((i+1)); ( FAILS=0; row $a; exit "$FAILS" ) > "$WK/row-$i.txt" 2>&1 & p+=($!); done
  for i in "${!p[@]}"; do wait "${p[$i]}"; FAILS=$((FAILS+$?)); cat "$WK/row-$((i+1)).txt"; done
}
rows "$KU tb-user gid_user del_user" "$KP tb-policy gid_policy del_policy" "$KF tb-flow gid_flow del_flow" "$KCSPM tb-cspm gid_cspm del_cspm" \
  "$KPM tb-pm gid_pm del_pm" "$KIM tb-idpm gid_idpm del_idpm" "$KR tbrealm gid_realm del_realm"
# their parents, after them: a parent deleted by hand takes its mappers with it
rows "$KI tb-idp gid_idp del_idp internalId" "$KC tb-client gid_client del_client" "$KSC tb-scope gid_scope del_scope"

step "f. WAY BACK to the published chart $PUBLISHED"
kog_install upgrade ./keycloak-config-kog-$PUBLISHED.tgz > $WK/k3.log 2>&1 && pass "WAYBACK: helm upgrade back to $PUBLISHED" || { fail "WAYBACK: helm upgrade back"; tail -20 $WK/k3.log; }
waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "WAYBACK: every RestDefinition Ready on $PUBLISHED" || fail "WAYBACK: a RestDefinition is not Ready on $PUBLISHED"
sleep 240
crd_all > $OUT/crd-back.json
cmp -s $OUT/crd-before.json $OUT/crd-back.json && pass "WAYBACK: the CRDs are identical to the ones of $PUBLISHED" || { fail "WAYBACK: a CRD differs from $PUBLISHED"; diff $OUT/crd-before.json $OUT/crd-back.json | head -40; }
for g in gr-keep gr-two gr-par gr-old; do
  ready $KG $g && [ "$(topcount $g)" = 1 ] && [ "$(field $KG $g id)" = "$(topid $g)" ] && pass "WAYBACK: $g is Ready, the same id as Keycloak holds ($(topid $g)), one group of that name" || fail "WAYBACK: $g Ready=$(cond $KG $g Ready) count=$(topcount $g)"
done
[ "$(topid gr-keep)" = "$KEEP_ID0" ] && pass "WAYBACK: gr-keep still has the id it had before the upgrade" || fail "WAYBACK: gr-keep changed its id"
echo "SUMMARY oasgen=$OASGENV published=$PUBLISHED FAILS=$FAILS $(now)"
exit $FAILS
