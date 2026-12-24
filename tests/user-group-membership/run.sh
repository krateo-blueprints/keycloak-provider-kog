#!/usr/bin/env bash
# CI proof of KeycloakUserGroupMembership on a throwaway kind cluster with a real Keycloak and the FULL delegation stack
# (snowplow + authn wired into the rest-dynamic-controller, as the delegated kinds need):
#
#   OASGEN_VERSION=1.15.0 tests/user-group-membership/run.sh
#   OASGEN_VERSION=1.16.0 STAMP_EXPECT=fixed tests/user-group-membership/run.sh   # the first release with the oasgen#1282 fix
#
# The users and the groups are created through the chart's own KeycloakUser and KeycloakGroup kinds; the Keycloak admin API is used here
# to READ state (and, once, in the drift section, to remove a membership by hand as the injected drift). Acceptance, each a PASS/FAIL line,
# each assertion with a positive and a negative control:
#   a. join        a membership CR for (user, group A) puts the user in A and not in B; the user held no group before
#   b. status      status.member is true; the CR is Ready
#   c. leave       deleting the CR removes the user from A; the user, group A and group B still exist
#   d. re-join     creating the CR again joins again
#   e. drift       the membership is removed by hand (admin API, test only): whether KOG restores it and in how many seconds is MEASURED and printed
#   f. waiting     a membership for a group that does not exist is not Ready, names the group in status.reason, joins nothing; once the group exists it converges
#   g. immutable   changing spec.group or spec.username is refused at admission (positive control: changing nothing else is accepted)
#   h. admission   the namespace allowlist policy of this chart refuses the new kind in an unlisted namespace (the kind is covered with no further wiring)
#   i. referent    deleting the CR after its user, or its group, is already gone releases the finalizer
#   j. nested      a nested group path (/parent/child): join, leave (the finalizer is released), a same-leaf-name negative control under another parent
#   k. schema      a malformed spec.group (empty piece, "..", no leading slash, empty) is refused by the CRD at admission, with accepted controls
#   Strict Ready   Ready is sampled through the create, the nested join and the missing-group case. With STAMP_EXPECT=fixed (oasgen >= 1.16.0, oasgen#1282 fixed)
#                  NO sample may be Ready=True while status.member is not true; otherwise such a sample is a labelled KNOWN-FAIL (oasgen#1282), not a failure.
#   l. expectedUserId  spec.expectedUserId (optional): the right id is a member; a wrong id is no member, joins nothing and says "user id mismatch" without
#                  either id; an account deleted and its name taken by somebody else is a mismatch, deleting the object leaves the stranger's own
#                  membership alone; the field cannot be changed or added afterwards; without it nothing changes (every section above)
#   m. accountId   spec.accountId (optional, instead of username): the person is found BY THE ID. Join, a rename of the account (the membership stays,
#                  status.username follows), leave, an id nobody has (waits and says so; a server-made id cannot appear later, so only the waiting is
#                  tested), both fields and none refused at admission, expectedUserId with accountId refused, the field immutable and never added or removed.
#   n. names       memberships by username for accounts called il.dot, il_under, il@example.com and a name with capitals, with and without expectedUserId:
#                  found, joined, and left on delete
#   w. way back    MODE=upgrade only, at the end: the chart goes back to the PUBLISHED one and forward again. Memberships by name stay Ready and the people
#                  stay in their groups through both directions; an object that carries spec.accountId, which the published chart does not know, is
#                  MEASURED (status, Ready, the field, the person) and only "nobody leaves a group" is asserted; replacing such objects by username
#                  objects BEFORE going back (the documented order, with deletion-policy orphan so that nobody is out of the group) is measured, and the
#                  plain order (delete, then create) is measured with the time the person is out of the group.
#   MODE=upgrade   (default fresh) first installs the PUBLISHED chart ($PUBLISHED_KOG_VERSION), makes a membership by username with it, then upgrades to this
#                  checkout: the CRD changes (username no longer required, accountId added) and the old object stays valid, Ready and a member.
# Needs kind, kubectl, helm, jq, curl, python3, openssl, docker. Exit status: number of FAIL lines.
set -uo pipefail
MODE=${MODE:-fresh}
case "$MODE" in fresh|upgrade) ;; *) echo "MODE must be fresh or upgrade"; exit 64;; esac
PUBLISHED=${PUBLISHED_KOG_VERSION:-0.31.0}
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-user-group-membership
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
[ "$MODE" = upgrade ] && pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $PUBLISHED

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

if [ "$MODE" = upgrade ]; then KOGTGZ=./keycloak-config-kog-$PUBLISHED.tgz; KOGLABEL=$PUBLISHED; else KOGTGZ=./keycloak-config-kog-$KOGV.tgz; KOGLABEL=$KOGV; fi
step "keycloak-config-kog $KOGLABEL, MODE=$MODE (the user, group and usergroupmembership kinds only)"
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('user', 'group', 'usergroupmembership')))"; }
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_kinds "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGLABEL" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakusers.keycloak.ogen.krateo.io keycloakgroups.keycloak.ogen.krateo.io keycloakusergroupmemberships.keycloak.ogen.krateo.io && pass "KeycloakUser, KeycloakGroup and KeycloakUserGroupMembership CRDs served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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

step "configurations (no credentials are needed: the users carry none)"
for k in KeycloakUser KeycloakGroup KeycloakUserGroupMembership; do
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
group_cr() { # group_cr NAME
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
  name: $1
YAML
}
member_cr() { # member_cr CRNAME USERNAME GROUPPATH [NAMESPACE [EXPECTEDUSERID]]
  local expect=""; [ -n "${5:-}" ] && expect="  expectedUserId: \"$5\""
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserGroupMembership
metadata:
  name: $1
  namespace: ${4:-$NS}
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $2
  group: "$3"
${expect}
YAML
}
member_id_cr() { # member_id_cr CRNAME ACCOUNTID GROUPPATH: the person is named by the id of the account
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserGroupMembership
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  accountId: "$2"
  group: "$3"
YAML
}
cr_json() { kc -n $NS get $KM "$1" -o json; }
reason_of() { cr_json "$1" | jq -r '.status.reason // ""'; }
# in_group USER GROUPPATH: the detector every membership assertion uses (admin API, read only)
in_group() { held "$1" | jq -e --arg p "$2" 'index($p) != null' >/dev/null; }
cr_gone() { [ -z "$(kc -n $NS get $KM "$1" -o name 2>/dev/null)" ]; }
# Strict Ready. One read of the CR gives the Ready condition and status.member together, so a pair is never torn.
# A VIOLATION is Ready=True while status.member is not true (a membership that does not hold must not report Ready). That is the defect oasgen#1282
# opens right after a delegated write (the update/create branch sets Available before the next observe). With STAMP_EXPECT=fixed it is a FAIL;
# otherwise it is printed as KNOWN-FAIL (oasgen#1282) and does not fail the run (the relaxed assertion of the pre-1.16.0 legs).
SS_TOTAL=0; SS_BAD=0
ready_member() { cr_json "$1" 2>/dev/null | jq -r '[([.status.conditions[]? | select(.type == "Ready")][0].status // "none"), ((.status.member // "unset") | tostring)] | join(" ")'; }
ss_sample() { # ss_sample TAG CR
  local pair rd mb; pair=$(ready_member "$2"); rd=${pair% *}; mb=${pair#* }
  SS_TOTAL=$((SS_TOTAL+1))
  if [ "$rd" = True ] && [ "$mb" != true ]; then
    SS_BAD=$((SS_BAD+1))
    if [ "${STAMP_EXPECT:-}" = fixed ]; then echo "READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd member=$mb VIOLATION (STAMP_EXPECT=fixed)"
    else echo "KNOWN-FAIL (oasgen#1282): READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd member=$mb"; fi
  else echo "READY-SAMPLE $1 $2 ($(date -u +%H:%M:%SZ)): ready=$rd member=$mb"; fi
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
ss_assert() { # ss_assert TAG: the verdict of the samples taken since ss_reset
  echo "READY-SAMPLES $1 total=$SS_TOTAL violations=$SS_BAD STAMP_EXPECT=${STAMP_EXPECT:-unset}"
  [ "$SS_TOTAL" -gt 0 ] || { fail "STRICT-READY $1: no sample was taken (the instrument saw nothing)"; return; }
  if [ "${STAMP_EXPECT:-}" = fixed ]; then
    [ "$SS_BAD" = 0 ] && pass "STRICT-READY $1: none of $SS_TOTAL samples had Ready=True while status.member was not true (STAMP_EXPECT=fixed)" || fail "STRICT-READY $1: $SS_BAD of $SS_TOTAL samples had Ready=True while status.member was not true (STAMP_EXPECT=fixed, so oasgen#1282 must not open)"
  else
    pass "READY $1 (relaxed, oasgen < 1.16.0): $SS_BAD of $SS_TOTAL samples had Ready=True while status.member was not true (KNOWN-FAIL oasgen#1282 when > 0)"
  fi
}
ss_reset() { SS_TOTAL=0; SS_BAD=0; }

if [ "$MODE" = upgrade ]; then
step "BEFORE the upgrade: a membership by username made on the published chart $PUBLISHED"
user_cr ugm-pre-user | kc apply -f - >/dev/null
group_cr ugm-pre-team | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-pre-user && until_cmd 72 5 ready $KG ugm-pre-team && pass "PRE: the user and the group are Ready" || { fail "PRE: user or group not Ready"; exit 1; }
member_cr ugm-pre ugm-pre-user /ugm-pre-team | kc apply -f - >/dev/null
pre_member() { in_group ugm-pre-user /ugm-pre-team && [ "$(cr_json ugm-pre | jq -r '.status.member')" = true ]; }
until_cmd 72 5 pre_member && pass "PRE: the membership made by $PUBLISHED joined: $(held ugm-pre-user)" || { fail "PRE: the membership did not join on $PUBLISHED"; cr_json ugm-pre | jq -c .status; exit 1; }
PRE_UID=$(kc -n $NS get $KM ugm-pre -o jsonpath='{.metadata.uid}')
[ -z "$(cr_json ugm-pre | jq -r '.spec.accountId // ""')" ] && pass "PRE: the object has a username and no accountId" || fail "PRE: the object has an accountId"
step "UPGRADE $PUBLISHED -> this checkout, without --reuse-values"
kog_install upgrade ./keycloak-config-kog-$KOGV.tgz > $WK/k2.log 2>&1 && pass "helm upgrade to $KOGV" || { fail "helm upgrade"; tail -20 $WK/k2.log; exit 1; }
waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready after the upgrade" || fail "a RestDefinition is not Ready after the upgrade"
# oasgen-provider sees a change that is only in the OpenAPI ConfigMap at its next poll (up to 3 minutes), so wait for the CRD itself: the rows
# below must meet the NEW rules, not the old ones.
crd_new() { kc get crd keycloakusergroupmemberships.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[] | select(.served) | .schema.openAPIV3Schema.properties.spec | (.properties.accountId != null) and ((.required // []) | index("username") == null)' >/dev/null; }
CRD_T0=$(date +%s)
until_cmd 72 5 crd_new && pass "the CRD changed $(($(date +%s) - CRD_T0)) s after the upgrade: accountId is a field and username is no longer required" || { fail "the CRD did not change within 6 minutes"; exit 1; }
kc -n $NS rollout status $(kc -n $NS get deploy -o name | grep -E -- '-usergroupmembership-controller$' | head -1) --timeout=300s >/dev/null && pass "the membership controller rolled out" || fail "the membership controller did not roll out"
for phase in "right after the upgrade" "after a minute of reconciling"; do
  [ "$phase" != "right after the upgrade" ] && sleep 60
  waitfor 36 ready $KM ugm-pre && pass "PRE: the old object is Ready $phase" || { fail "PRE: the old object is not Ready $phase"; cr_json ugm-pre | jq -c .status; }
  [ "$(cr_json ugm-pre | jq -r '.status.member')" = true ] && in_group ugm-pre-user /ugm-pre-team && pass "PRE: still a member $phase: $(held ugm-pre-user)" || fail "PRE: no longer a member $phase"
done
[ "$(kc -n $NS get $KM ugm-pre -o jsonpath='{.metadata.uid}')" = "$PRE_UID" ] && pass "PRE: the upgrade kept the object" || fail "PRE: the object was replaced"
[ -z "$(reason_of ugm-pre)" ] && pass "PRE: no reason after the upgrade" || fail "PRE: reason after the upgrade: $(reason_of ugm-pre)"
kc -n $NS label $KM ugm-pre ugm-test=1 --overwrite >/dev/null 2>&1 && pass "PRE: the old object can still be updated (a label), the new rules do not refuse it" || fail "PRE: an update of the old object was refused"
fi

step "a. a user with no group, and two groups, all through the chart's own kinds"
user_cr ugm-user | kc apply -f - >/dev/null
group_cr ugm-team-a | kc apply -f - >/dev/null
group_cr ugm-team-b | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-user && pass "KeycloakUser ugm-user Ready" || { fail "ugm-user not Ready"; kc -n $NS get $KU ugm-user -o yaml | tail -40; exit 1; }
for g in ugm-team-a ugm-team-b; do until_cmd 72 5 ready $KG $g && pass "KeycloakGroup $g Ready" || { fail "$g not Ready"; kc -n $NS get $KG $g -o yaml | tail -40; exit 1; }; done
[ -n "$(uid_of ugm-user)" ] && pass "positive control: the user exists in Keycloak (read through the admin API)" || fail "ugm-user is not in Keycloak"
[ -z "$(uid_of ugm-no-such-user)" ] && pass "negative control: a user that was never created is not found by the same read" || fail "the user read finds a user that does not exist"
[ -n "$(gid_of ugm-team-a)" ] && [ -n "$(gid_of ugm-team-b)" ] && pass "positive control: both groups exist" || fail "a group is missing"
[ -z "$(gid_of ugm-no-such-group)" ] && pass "negative control: a group that was never created is not found by the same read" || fail "the group read finds a group that does not exist"
[ "$(held ugm-user)" = '[]' ] && pass "precondition: the user holds no group: $(held ugm-user)" || fail "the user holds groups before the membership: $(held ugm-user)"

step "b. membership CR for (ugm-user, /ugm-team-a): joins A, not B"
T0=$(date +%s)
member_cr ugm-in-a ugm-user /ugm-team-a | kc apply -f - >/dev/null
joined() { in_group ugm-user /ugm-team-a; }
ss_reset; ss_run create ugm-in-a 360 2 joined; ss_assert create
until_cmd 72 5 joined && pass "JOIN: ugm-user is in /ugm-team-a ($(( $(date +%s) - T0 )) s after the CR was applied): $(held ugm-user)" || fail "JOIN: ugm-user is not in /ugm-team-a within 6 min: $(held ugm-user)"
in_group ugm-user /ugm-team-b && fail "JOIN (negative control): ugm-user is in /ugm-team-b although only A was declared" || pass "JOIN (negative control): ugm-user is NOT in /ugm-team-b: $(held ugm-user)"
[ "$(held ugm-user)" = '["/ugm-team-a"]' ] && pass "the user holds exactly [/ugm-team-a]" || fail "the user holds $(held ugm-user)"
# The status is written by the observe, which runs after the update that joined: right after the join it still holds the pre-join member=false
# while Ready is already True (oasgen#1282, the update sets Available first). So status.member is polled, and Ready is read after it.
SM0=$(date +%s)
member_true() { [ "$(cr_json ugm-in-a | jq -r '.status.member')" = true ]; }
until_cmd 72 5 member_true && pass "status.member=true ($(( $(date +%s) - SM0 )) s after the join was seen in Keycloak), status.reason='$(reason_of ugm-in-a)'" || fail "status.member did not become true: $(cr_json ugm-in-a | jq -c .status)"
until_cmd 72 5 ready $KM ugm-in-a && pass "the membership CR is Ready" || { fail "ugm-in-a not Ready"; cr_json ugm-in-a | jq -c .status; }
[ -z "$(reason_of ugm-in-a)" ] && pass "status.reason is empty for a membership that holds" || fail "status.reason: $(reason_of ugm-in-a)"
echo "ids in status: userId=$(cr_json ugm-in-a | jq -r '.status.userId') groupId=$(cr_json ugm-in-a | jq -r '.status.groupId')"
[ "$(cr_json ugm-in-a | jq -r '.status.userId')" = "$(uid_of ugm-user)" ] && [ "$(cr_json ugm-in-a | jq -r '.status.groupId')" = "$(gid_of ugm-team-a)" ] \
  && pass "status.userId and status.groupId are the Keycloak ids of the user and of group A" || fail "status ids differ from Keycloak's"
[ "$(cr_json ugm-in-a | jq -r '.status.groupId')" != "$(gid_of ugm-team-b)" ] && pass "negative control: status.groupId is not group B's id" || fail "status.groupId is group B's"

step "c. deleting the CR leaves the group; the user and both groups survive"
kc -n $NS delete $KM ugm-in-a --wait=false >/dev/null
until_cmd 120 5 cr_gone ugm-in-a && pass "LEAVE: the membership CR is gone (the finalizer was released after the delete verified)" || { fail "ugm-in-a was not released in 10 min"; cr_json ugm-in-a | jq -c .status; }
in_group ugm-user /ugm-team-a && fail "LEAVE: ugm-user is still in /ugm-team-a" || pass "LEAVE: ugm-user is no longer in /ugm-team-a: $(held ugm-user)"
[ -n "$(uid_of ugm-user)" ] && pass "LEAVE (positive control): the user still exists" || fail "the user was deleted by the membership delete"
[ -n "$(gid_of ugm-team-a)" ] && [ -n "$(gid_of ugm-team-b)" ] && pass "LEAVE (positive control): groups A and B still exist" || fail "a group was deleted by the membership delete"
ready $KU ugm-user && pass "the KeycloakUser CR is still Ready and present" || fail "the KeycloakUser CR is not Ready"

step "d. re-creating the CR joins again"
member_cr ugm-in-a ugm-user /ugm-team-a | kc apply -f - >/dev/null
until_cmd 72 5 joined && pass "RE-JOIN: ugm-user is in /ugm-team-a again: $(held ugm-user)" || fail "RE-JOIN: not in /ugm-team-a within 6 min"
in_group ugm-user /ugm-team-b && fail "RE-JOIN (negative control): the user is in /ugm-team-b" || pass "RE-JOIN (negative control): the user is still not in /ugm-team-b"
until_cmd 72 5 ready $KM ugm-in-a && pass "the re-created CR is Ready" || fail "re-created ugm-in-a not Ready"

step "e. DRIFT: the membership is removed by hand (admin API, test only): does KOG restore it, and when"
DRIFT_BOUND=1200
in_group ugm-user /ugm-team-a && pass "drift precondition (positive control): the user is in /ugm-team-a before the injection" || fail "drift precondition: not a member"
echo "drift injection: DELETE users/<id>/groups/<A> -> HTTP $(api DELETE "/users/$(uid_of ugm-user)/groups/$(gid_of ugm-team-a)" -o /dev/null -w '%{http_code}')"
in_group ugm-user /ugm-team-a && fail "drift injection (negative control): the user is still in /ugm-team-a, the injection did nothing" || pass "drift injection (negative control): the detector reports the user NOT in /ugm-team-a: $(held ugm-user)"
DT0=$(date +%s); echo "DRIFT injected at $(now)"
until_cmd $((DRIFT_BOUND/5)) 5 joined; DRIFT_RC=$?
DRIFT_S=$(( $(date +%s) - DT0 ))
echo "DRIFT restored=$([ $DRIFT_RC = 0 ] && echo yes || echo no) seconds=$DRIFT_S bound=${DRIFT_BOUND}s"
[ $DRIFT_RC = 0 ] && pass "DRIFT: KOG re-joined the user to /ugm-team-a in $DRIFT_S s (bound ${DRIFT_BOUND} s) with no change to the CR" || fail "DRIFT: the membership was NOT restored within ${DRIFT_BOUND} s: $(held ugm-user)"
echo "status after the drift: $(cr_json ugm-in-a | jq -c '{member, reason}')  conditions: $(kc -n $NS get $KM ugm-in-a -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason} {end}')"
in_group ugm-user /ugm-team-b && fail "DRIFT (negative control): the restore also joined /ugm-team-b" || pass "DRIFT (negative control): only /ugm-team-a was restored"

step "f. a membership for a group that does not exist waits, names the group, joins nothing; then converges"
member_cr ugm-late ugm-user /ugm-team-late | kc apply -f - >/dev/null
late_named() { [ "$(reason_of ugm-late)" = "group not found in realm $REALM: /ugm-team-late" ]; }
until_cmd 60 5 late_named && pass "the missing group is named in status.reason: $(reason_of ugm-late)" || { fail "status.reason does not name the missing group: '$(reason_of ugm-late)'"; cr_json ugm-late | jq -c .status; }
# Ready is read as a sample, not once: after each delegated update rest-dynamic-controller sets Available before the next observe sets it back
# (oasgen#1282), so one read can be True for a moment while status.member is false. status.reason is the reliable signal (asserted above).
ss_reset; ss_run missing-group ugm-late 60 5; ss_assert missing-group
late_ready_samples=""; for i in 1 2 3 4 5 6; do late_ready_samples="$late_ready_samples $(kc -n $NS get $KM ugm-late -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"; sleep 10; done
echo "ugm-late Ready samples:$late_ready_samples; status.member=$(cr_json ugm-late | jq -r '.status.member')"
echo "$late_ready_samples" | grep -q False && pass "the membership for a missing group is not Ready in at least one of 6 samples" || fail "ugm-late was never seen not Ready:$late_ready_samples"
[ "$(cr_json ugm-late | jq -r '.status.member')" = false ] && pass "status.member is false for the missing group (negative control for the later convergence)" || fail "status.member is not false for the missing group"
[ "$(held ugm-user)" = '["/ugm-team-a"]' ] && pass "nothing else was joined: $(held ugm-user)" || fail "the user holds $(held ugm-user)"
[ -z "$(reason_of ugm-in-a)" ] && pass "negative control: the healthy membership's reason stays empty" || fail "ugm-in-a reason: $(reason_of ugm-in-a)"
group_cr ugm-team-late | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG ugm-team-late && pass "KeycloakGroup ugm-team-late Ready" || fail "ugm-team-late not Ready"
late_ok() { in_group ugm-user /ugm-team-late && ready $KM ugm-late; }
until_cmd 120 10 late_ok && pass "once the group exists the membership converges: the user is in /ugm-team-late and the CR is Ready: $(held ugm-user)" || fail "ugm-late did not converge: $(held ugm-user)"
[ -z "$(reason_of ugm-late)" ] && pass "status.reason cleared once the group exists" || fail "ugm-late reason: $(reason_of ugm-late)"

step "g. spec.group and spec.username are immutable (refused at admission); a no-op and a metadata change are accepted"
out=$(kc -n $NS patch $KM ugm-in-a --type merge -p '{"spec":{"group":"/ugm-team-b"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "group is immutable after create" && pass "spec.group change is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-260)" || fail "spec.group change was not refused (rc=$rc): $out"
out=$(kc -n $NS patch $KM ugm-in-a --type merge -p '{"spec":{"username":"ugm-other"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "username is immutable after create" && pass "spec.username change is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-260)" || fail "spec.username change was not refused (rc=$rc): $out"
kc -n $NS patch $KM ugm-in-a --type merge -p '{"spec":{"group":"/ugm-team-a","username":"ugm-user"}}' >/dev/null 2>&1 && pass "positive control: patching the same values is accepted" || fail "patching the same values was refused"
kc -n $NS label $KM ugm-in-a ugm-test=1 --overwrite >/dev/null 2>&1 && pass "positive control: a metadata change is accepted" || fail "a label change was refused"
[ "$(cr_json ugm-in-a | jq -r '.spec.group')" = /ugm-team-a ] && in_group ugm-user /ugm-team-a && ! in_group ugm-user /ugm-team-b && pass "the refused edits changed nothing: spec.group is still /ugm-team-a, the user is in A and not in B" || fail "state changed after the refused edits"

step "h. the namespace allowlist policy covers the new kind with no further wiring"
kc create ns ugm-unlisted >/dev/null 2>&1
out=$(member_cr ugm-elsewhere ugm-user /ugm-team-a ugm-unlisted | kc apply -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q 'not in "ugm-unlisted"' && pass "ADMISSION: a KeycloakUserGroupMembership in an unlisted namespace is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-300)" || fail "ADMISSION: not refused in an unlisted namespace (rc=$rc): $out"
[ -z "$(kc -n ugm-unlisted get $KM -o name 2>/dev/null)" ] && pass "ADMISSION: nothing was created in the unlisted namespace" || fail "a membership exists in the unlisted namespace"
member_cr ugm-allowed ugm-user /ugm-team-b | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "ADMISSION (positive control): the same kind is accepted in the release namespace (server dry run)" || fail "ADMISSION (positive control): refused in the release namespace"

step "i. delete the CR when its referent is already gone (the user first, then the group first): the finalizer must clear, not wedge"
# A leaver (the user deleted) or a group deleted elsewhere: the delete RESTAction must read the 404 / empty lookup as "already left".
DEL_BOUND=300
user_cr ugm-gone-user | kc apply -f - >/dev/null
user_cr ugm-gone-user2 | kc apply -f - >/dev/null
group_cr ugm-gone-group | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-gone-user && until_cmd 72 5 ready $KU ugm-gone-user2 && until_cmd 72 5 ready $KG ugm-gone-group && pass "referent fixtures Ready" || fail "referent fixtures not Ready"
member_cr ugm-gone-m1 ugm-gone-user /ugm-team-b | kc apply -f - >/dev/null
member_cr ugm-gone-m2 ugm-gone-user2 /ugm-gone-group | kc apply -f - >/dev/null
j1() { in_group ugm-gone-user /ugm-team-b; }; j2() { in_group ugm-gone-user2 /ugm-gone-group; }
until_cmd 72 5 j1 && until_cmd 72 5 j2 && pass "precondition (positive control): both memberships hold before their referent is deleted" || fail "memberships did not join"
# case 1: the USER is deleted first
kc -n $NS delete $KU ugm-gone-user --wait=false >/dev/null
kcr_gone() { [ -z "$(kc -n $NS get "$1" "$2" -o name 2>/dev/null)" ]; }
until_cmd 72 5 kcr_gone $KU ugm-gone-user && [ -z "$(uid_of ugm-gone-user)" ] && pass "case 1: the user is gone from the cluster and from Keycloak before the membership CR is deleted" || fail "case 1: the user is not gone"
kc -n $NS delete $KM ugm-gone-m1 --wait=false >/dev/null
T0=$(date +%s)
until_cmd $((DEL_BOUND/5)) 5 cr_gone ugm-gone-m1; RC=$?
[ $RC = 0 ] && pass "case 1 (user gone first): the membership CR was released in $(( $(date +%s) - T0 )) s (bound ${DEL_BOUND} s)" || { fail "case 1: the membership CR is still Terminating after ${DEL_BOUND} s"; kc -n $NS get $KM ugm-gone-m1 -o yaml | tail -30; }
[ -n "$(gid_of ugm-team-b)" ] && pass "case 1 (positive control): group B was not touched" || fail "case 1: group B is gone"
# case 2: the GROUP is deleted first
kc -n $NS delete $KG ugm-gone-group --wait=false >/dev/null
until_cmd 72 5 kcr_gone $KG ugm-gone-group && [ -z "$(gid_of ugm-gone-group)" ] && pass "case 2: the group is gone from the cluster and from Keycloak before the membership CR is deleted" || fail "case 2: the group is not gone"
kc -n $NS delete $KM ugm-gone-m2 --wait=false >/dev/null
T0=$(date +%s)
until_cmd $((DEL_BOUND/5)) 5 cr_gone ugm-gone-m2; RC=$?
[ $RC = 0 ] && pass "case 2 (group gone first): the membership CR was released in $(( $(date +%s) - T0 )) s (bound ${DEL_BOUND} s)" || { fail "case 2: the membership CR is still Terminating after ${DEL_BOUND} s"; kc -n $NS get $KM ugm-gone-m2 -o yaml | tail -30; }
[ -n "$(uid_of ugm-gone-user2)" ] && pass "case 2 (positive control): the user was not touched" || fail "case 2: the user is gone"
# negative control for "a non-404 failure still raises": it cannot be injected into a live Keycloak here; it is asserted on the exact shipped
# filter in tests/delegation/run.py (a 500 on the leave, the user lookup, the group lookup or the re-read raises; a still-held group raises).
kc -n $NS delete $KU ugm-gone-user2 --wait=false >/dev/null 2>&1

step "j. a NESTED group path (/parent/child). The chart's KeycloakGroup creates top-level groups only, so the subgroup fixture is made through the admin API (test fixture only)"
group_cr ugm-parent | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG ugm-parent && pass "parent group Ready" || fail "parent group not Ready"
group_cr ugm-parent2 | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG ugm-parent2 && pass "second parent group Ready" || fail "second parent group not Ready"
PID=$(gid_of ugm-parent)
echo "second subgroup with the SAME leaf name under another parent: HTTP $(api POST "/groups/$(gid_of ugm-parent2)/children" -d '{"name":"ugm-child"}' -o /dev/null -w '%{http_code}')"
echo "subgroup fixture: POST /groups/<parent>/children -> HTTP $(api POST "/groups/$PID/children" -d '{"name":"ugm-child"}' -o /dev/null -w '%{http_code}')"
echo "DIAG group-by-path with a literal slash : HTTP $(api GET "/group-by-path/ugm-parent/ugm-child" -o /dev/null -w '%{http_code}')"
echo "DIAG group-by-path with %2F             : HTTP $(api GET "/group-by-path/ugm-parent%2Fugm-child" -o /dev/null -w '%{http_code}')"
echo "DIAG group-by-path, missing nested      : HTTP $(api GET "/group-by-path/ugm-parent/ugm-nope" -o /dev/null -w '%{http_code}')"
user_cr ugm-nested-user | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-nested-user && pass "nested-path user Ready" || fail "nested-path user not Ready"
member_cr ugm-nested ugm-nested-user /ugm-parent/ugm-child | kc apply -f - >/dev/null
nested_in() { in_group ugm-nested-user /ugm-parent/ugm-child; }
ss_reset; ss_run nested-join ugm-nested 360 2 nested_in; ss_assert nested-join
until_cmd 72 5 nested_in && pass "NESTED: the user is in /ugm-parent/ugm-child: $(held ugm-nested-user)" || { fail "NESTED: not in /ugm-parent/ugm-child"; cr_json ugm-nested | jq -c .status; kc -n $NS logs deploy/keycloak-config-kog-usergroupmembership-controller --tail=6 2>&1; }
nested_ready() { ready $KM ugm-nested && [ "$(cr_json ugm-nested | jq -r '.status.member')" = true ]; }
until_cmd 72 5 nested_ready && pass "NESTED: Ready=True together with status.member=true, reason '$(reason_of ugm-nested)'" || fail "NESTED: not Ready with member=true: $(cr_json ugm-nested | jq -c .status)"
in_group ugm-nested-user /ugm-parent2/ugm-child && fail "NESTED (negative control): the user is in the same-named subgroup of ANOTHER parent" || pass "NESTED (negative control): the user is not in /ugm-parent2/ugm-child (same leaf name, other parent): $(held ugm-nested-user)"
in_group ugm-nested-user /ugm-parent && fail "NESTED (negative control): the user is also in the parent" || pass "NESTED (negative control): the user is not in the parent /ugm-parent"
kc -n $NS delete $KM ugm-nested --wait=false >/dev/null
until_cmd 60 5 cr_gone ugm-nested && pass "NESTED: deleting the nested membership released its finalizer (the CR is gone)" || { fail "NESTED: the nested membership CR is still Terminating after 5 min"; kc -n $NS get $KM ugm-nested -o yaml | tail -30; }
nested_in && fail "NESTED: still in the subgroup after delete" || pass "NESTED: left the subgroup"
kc -n $NS delete $KU ugm-nested-user --wait=false >/dev/null 2>&1; kc -n $NS delete $KG ugm-parent ugm-parent2 --wait=false >/dev/null 2>&1

step "k. spec.group is validated structurally by the CRD at admission: a malformed path is refused by kubectl, with accepted controls"
# The negative is APPLIED (kubectl apply, a real create): if admission did not refuse it, the CR would exist and be reported below.
bad_apply() { # bad_apply LABEL GROUP: expect a refusal naming spec.group
  local out rc; out=$(member_cr "ugm-bad-$1" ugm-user "$2" | kc apply -f - 2>&1); rc=$?
  [ $rc != 0 ] && echo "$out" | grep -q 'spec.group' && pass "SCHEMA: spec.group=$(printf %s "$2" | jq -R .) is refused at admission: $(echo "$out" | tr '\n' ' ' | cut -c1-300)" || fail "SCHEMA: spec.group=$(printf %s "$2" | jq -R .) was not refused (rc=$rc): $out"
}
bad_apply empty-piece "/a//b"
bad_apply dotdot "/a/../b"
bad_apply dot "/a/./b"
bad_apply noslash "a/b"
bad_apply empty ""
bad_apply trailing "/a/b/"
[ -z "$(kc -n $NS get $KM -o name 2>/dev/null | grep ugm-bad-)" ] && pass "SCHEMA: none of the malformed memberships exists in the cluster" || fail "SCHEMA: a malformed membership was created: $(kc -n $NS get $KM -o name | grep ugm-bad-)"
long=/$(head -c 1100 /dev/zero | tr '\0' a)
out=$(member_cr ugm-bad-long ugm-user "$long" | kc apply -f - 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q 'spec.group' && pass "SCHEMA: a 1101-character spec.group is refused (maxLength)" || fail "SCHEMA: an over-long spec.group was not refused (rc=$rc)"
for ok in /org/team /ugm-team-b /org/.hidden /a.b/...; do
  member_cr ugm-ok-schema ugm-user "$ok" | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "SCHEMA (positive control): spec.group=$ok is accepted (server dry run)" || fail "SCHEMA (positive control): spec.group=$ok was refused"
done

step "l. spec.expectedUserId: the right id joins, a wrong id never does, a name taken by somebody else is a mismatch"
EXPECT_ID=$(uid_of ugm-user)
# right id: a member (the user is in B after it)
member_cr ugm-exp-ok ugm-user /ugm-team-b "$NS" "$EXPECT_ID" | kc apply -f - >/dev/null
exp_ok() { in_group ugm-user /ugm-team-b && [ "$(cr_json ugm-exp-ok | jq -r '.status.member')" = true ]; }
until_cmd 72 5 exp_ok && pass "EXPECTED: the right id is a member: $(held ugm-user)" || { fail "EXPECTED: the right id did not join: $(held ugm-user)"; cr_json ugm-exp-ok | jq -c .status; }
[ -z "$(reason_of ugm-exp-ok)" ] && pass "EXPECTED (control): no reason when the id matches" || fail "EXPECTED: reason on a matching id: $(reason_of ugm-exp-ok)"
# wrong id: no membership, the reason, no id in it
user_cr ugm-user2 | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-user2 && pass "KeycloakUser ugm-user2 Ready" || fail "ugm-user2 not Ready"
member_cr ugm-exp-wrong ugm-user2 /ugm-team-b "$NS" "$EXPECT_ID" | kc apply -f - >/dev/null
exp_named() { [ "$(reason_of ugm-exp-wrong)" = "user id mismatch in realm $REALM: ugm-user2" ]; }
until_cmd 60 5 exp_named && pass "EXPECTED: a wrong id is named in status.reason: $(reason_of ugm-exp-wrong)" || { fail "EXPECTED: reason is '$(reason_of ugm-exp-wrong)'"; cr_json ugm-exp-wrong | jq -c .status; }
sleep 60
[ "$(held ugm-user2)" = '[]' ] && pass "EXPECTED: a wrong id joined nothing after a minute of reconciling: $(held ugm-user2)" || fail "EXPECTED: ugm-user2 holds $(held ugm-user2)"
[ "$(cr_json ugm-exp-wrong | jq -r '.status.member')" = false ] && pass "EXPECTED: status.member is false for a wrong id" || fail "EXPECTED: status.member for a wrong id: $(cr_json ugm-exp-wrong | jq -r '.status.member')"
cr_json ugm-exp-wrong | jq -c .status | grep -q "$EXPECT_ID" && fail "EXPECTED: an id appears in the status of the mismatch" || pass "EXPECTED: no id appears in the status of the mismatch"
# a name taken by somebody else: the account is deleted and the name is made again (a new id)
user_cr ugm-user3 | kc apply -f - >/dev/null
until_cmd 72 5 ready $KU ugm-user3 && pass "KeycloakUser ugm-user3 Ready" || fail "ugm-user3 not Ready"
OLD_ID=$(uid_of ugm-user3)
member_cr ugm-exp-gone ugm-user3 /ugm-team-a "$NS" "$OLD_ID" | kc apply -f - >/dev/null
exp_gone_in() { in_group ugm-user3 /ugm-team-a && [ "$(cr_json ugm-exp-gone | jq -r '.status.member')" = true ]; }
until_cmd 72 5 exp_gone_in && pass "EXPECTED: the original account is a member of A" || fail "EXPECTED: ugm-user3 did not join: $(held ugm-user3)"
kc -n $NS delete $KU ugm-user3 --wait=false >/dev/null 2>&1
user3_gone() { [ -z "$(uid_of ugm-user3)" ]; }
until_cmd 72 5 user3_gone && pass "EXPECTED: the original account is deleted" || fail "EXPECTED: ugm-user3 still exists"
api POST /users -d '{"username":"ugm-user3","enabled":true}' >/dev/null
NEW_ID=$(uid_of ugm-user3)
[ -n "$NEW_ID" ] && [ "$NEW_ID" != "$OLD_ID" ] && pass "EXPECTED: the name is taken again by an account with another id (test fixture, admin API)" || fail "EXPECTED: the stranger was not made (old=$OLD_ID new=$NEW_ID)"
api PUT "/users/$NEW_ID/groups/$(gid_of ugm-team-a)" >/dev/null
in_group ugm-user3 /ugm-team-a && pass "EXPECTED (setup): the stranger is in A by its own right" || fail "EXPECTED: the stranger is not in A"
exp_gone_named() { [ "$(reason_of ugm-exp-gone)" = "user id mismatch in realm $REALM: ugm-user3" ]; }
until_cmd 60 5 exp_gone_named && pass "EXPECTED: the name taken by somebody else is a mismatch: $(reason_of ugm-exp-gone)" || { fail "EXPECTED: reason is '$(reason_of ugm-exp-gone)'"; cr_json ugm-exp-gone | jq -c .status; }
[ "$(cr_json ugm-exp-gone | jq -r '.status.member')" = false ] && pass "EXPECTED: status.member is false for the stranger" || fail "EXPECTED: status.member for the stranger is not false"
kc -n $NS delete $KM ugm-exp-gone --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-exp-gone && pass "EXPECTED: the object goes" || fail "EXPECTED: ugm-exp-gone is stuck"
in_group ugm-user3 /ugm-team-a && pass "EXPECTED: deleting the object left the stranger's own membership alone: $(held ugm-user3)" || fail "EXPECTED: the stranger was removed from A"
# the field cannot be changed or added afterwards
out=$(kc -n $NS patch $KM ugm-exp-ok --type merge -p '{"spec":{"expectedUserId":"someone-else"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "expectedUserId is immutable" && pass "EXPECTED: a change of expectedUserId is refused" || fail "EXPECTED: a change was not refused (rc=$rc): $out"
out=$(kc -n $NS patch $KM ugm-in-a --type merge -p "{\"spec\":{\"expectedUserId\":\"$EXPECT_ID\"}}" 2>&1); rc=$?
[ $rc != 0 ] && pass "EXPECTED: adding expectedUserId to an existing membership is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "EXPECTED: adding the field was accepted"
# REMOVING the field from an object that has it would switch the guard off silently: refused with the rule's own message, and the object keeps it
out=$(kc -n $NS patch $KM ugm-exp-ok --type merge -p '{"spec":{"expectedUserId":null}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "can neither be added to nor removed from" && pass "EXPECTED: removing expectedUserId from an existing membership is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "EXPECTED: removing the field was not refused (rc=$rc): $out"
[ "$(cr_json ugm-exp-ok | jq -r '.spec.expectedUserId // ""')" = "$EXPECT_ID" ] && pass "EXPECTED: the object still carries its expectedUserId after the refused removal" || fail "EXPECTED: expectedUserId is gone from ugm-exp-ok: $(cr_json ugm-exp-ok | jq -c .spec)"
kc -n $NS patch $KM ugm-exp-ok --type merge -p "{\"spec\":{\"expectedUserId\":\"$EXPECT_ID\"}}" >/dev/null 2>&1 && pass "EXPECTED (control): patching the same value is accepted" || fail "EXPECTED: the same value was refused"
# cleanup of this section
kc -n $NS delete $KM ugm-exp-ok ugm-exp-wrong --wait=false >/dev/null 2>&1
kc -n $NS delete $KU ugm-user2 --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-exp-ok && until_cmd 60 5 cr_gone ugm-exp-wrong && pass "EXPECTED: the section's memberships are deleted" || fail "EXPECTED: memberships not released"
api DELETE "/users/$NEW_ID" >/dev/null

step "n. usernames with a dot, an underscore, an at sign and a capital letter: found by name, with and without expectedUserId"
# The account is made by KeycloakUser (its CR name cannot hold an at sign, so the CR name is a label and spec.username is the name). Keycloak stores
# usernames in lower case, so a membership that spells the name with a capital must find the same account.
named_user_cr() { # named_user_cr CRNAME USERNAME
  user_cr "$1" | sed "s/^  username: .*/  username: \"$2\"/"
}
NAMED="ugm-n-dot:il.dot ugm-n-under:il_under ugm-n-at:il@example.com ugm-n-cap:il.capital@example.com"
for pair in $NAMED; do
  named_user_cr "${pair%%:*}" "${pair#*:}" | kc apply -f - >/dev/null
done
for pair in $NAMED; do
  until_cmd 72 5 ready $KU "${pair%%:*}" && pass "NAMES: KeycloakUser ${pair#*:} Ready" || { fail "NAMES: ${pair#*:} not Ready"; kc -n $NS get $KU "${pair%%:*}" -o yaml | tail -20; }
  [ -n "$(uid_of "${pair#*:}")" ] && pass "NAMES (control): ${pair#*:} exists in Keycloak, read by the same escaped admin query" || fail "NAMES: ${pair#*:} is not in Keycloak"
done
# one membership per (name spelling, expectedUserId or not)
names_case() { # names_case CRNAME SPELLING [EXPECT]: the membership joins, the status names the account, the user leaves when it is deleted
  local cr=$1 spell=$2 want=${3:-} lower id
  lower=$(echo "$spell" | tr 'A-Z' 'a-z'); id=$(uid_of "$lower")
  [ -n "$id" ] || { fail "NAMES: no account $lower"; return; }
  [ -n "$want" ] && want=$id
  member_cr "$cr" "$spell" /ugm-team-b "$NS" "$want" | kc apply -f - >/dev/null
  n_in() { in_group "$lower" /ugm-team-b && [ "$(cr_json "$cr" | jq -r '.status.member')" = true ]; }
  until_cmd 72 5 n_in && pass "NAMES: $spell ${want:+(with expectedUserId) }joined: $(held "$lower")" || { fail "NAMES: $spell did not join"; cr_json "$cr" | jq -c .status; return; }
  [ "$(cr_json "$cr" | jq -r '.status.userId')" = "$id" ] && [ -z "$(reason_of "$cr")" ] && pass "NAMES: $spell status.userId is the account id, no reason" || fail "NAMES: $spell status is $(cr_json "$cr" | jq -c .status)"
  kc -n $NS delete $KM "$cr" --wait=false >/dev/null 2>&1
  until_cmd 60 5 cr_gone "$cr" && pass "NAMES: $spell membership deleted" || fail "NAMES: $cr is stuck"
  in_group "$lower" /ugm-team-b && fail "NAMES: $spell is still in the group after the delete" || pass "NAMES: $spell left the group"
}
names_case ugm-n1 il.dot
names_case ugm-n2 il.dot expect
names_case ugm-n3 il_under
names_case ugm-n4 il_under expect
names_case ugm-n5 il@example.com
names_case ugm-n6 il@example.com expect
names_case ugm-n7 Il.Capital@Example.com
names_case ugm-n8 Il.Capital@Example.com expect
for pair in $NAMED; do kc -n $NS delete $KU "${pair%%:*}" --wait=false >/dev/null 2>&1; done

step "m. spec.accountId: the person is found by the id of the account, whatever it is called"
# The account is a fixture made through the admin API (a KeycloakUser would put its own name back after a rename). Renaming a username through the
# admin API needs the realm setting editUsernameAllowed, which is set here and restored at the end of the section.
EDIT_BEFORE=$(api GET "" | jq -r '.editUsernameAllowed')
api PUT "" -d '{"editUsernameAllowed":true}' -o /dev/null -w 'realm editUsernameAllowed=true: HTTP %{http_code}\n'
api POST /users -d '{"username":"ugm-acc-old","enabled":true}' >/dev/null
ACC_ID=$(uid_of ugm-acc-old)
[ -n "$ACC_ID" ] && pass "ACCOUNT (setup): the account exists, id $ACC_ID (admin API fixture)" || { fail "ACCOUNT: the account was not made"; }
group_cr ugm-team-acc | kc apply -f - >/dev/null
until_cmd 72 5 ready $KG ugm-team-acc && pass "KeycloakGroup ugm-team-acc Ready" || fail "ugm-team-acc not Ready"
[ "$(held ugm-acc-old)" = '[]' ] && pass "ACCOUNT (precondition): the account holds no group" || fail "ACCOUNT: the account holds $(held ugm-acc-old)"
member_id_cr ugm-acc "$ACC_ID" /ugm-team-acc | kc apply -f - >/dev/null
acc_in() { in_group "$1" /ugm-team-acc; }
acc_member() { acc_in ugm-acc-old && [ "$(cr_json ugm-acc | jq -r '.status.member')" = true ]; }
until_cmd 72 5 acc_member && pass "ACCOUNT: joined by id: $(held ugm-acc-old)" || { fail "ACCOUNT: not joined by id"; cr_json ugm-acc | jq -c .status; kc -n $NS logs deploy/keycloak-config-kog-usergroupmembership-controller --tail=30 2>&1 | tail -30; }
[ "$(cr_json ugm-acc | jq -r '.status.userId')" = "$ACC_ID" ] && [ "$(cr_json ugm-acc | jq -r '.status.username')" = ugm-acc-old ] && [ -z "$(reason_of ugm-acc)" ] \
  && pass "ACCOUNT: status.userId is the id, status.username the name the account has now, no reason" || fail "ACCOUNT: status is $(cr_json ugm-acc | jq -c .status)"
until_cmd 72 5 ready $KM ugm-acc && pass "ACCOUNT: the CR is Ready" || fail "ACCOUNT: not Ready"
[ "$(cr_json ugm-acc | jq -r '.spec.username // "unset"')" = unset ] && pass "ACCOUNT: the object carries no username" || fail "ACCOUNT: the object carries a username"
# the account is renamed: the membership stays, and the status follows the new name
api PUT "/users/$ACC_ID" -d '{"username":"ugm-acc-new"}' -o /dev/null -w 'rename: HTTP %{http_code}\n'
[ "$(kc_field ugm-acc-new id)" = "$ACC_ID" ] && [ -z "$(uid_of ugm-acc-old)" ] && pass "ACCOUNT (setup): the account is now called ugm-acc-new, same id" || fail "ACCOUNT: the rename did not take effect (is editUsernameAllowed honoured?)"
acc_named() { [ "$(cr_json ugm-acc | jq -r '.status.username')" = ugm-acc-new ]; }
until_cmd 72 5 acc_named && pass "ACCOUNT: after the rename the status reports the new name: $(cr_json ugm-acc | jq -c '{userId: .status.userId, username: .status.username, member: .status.member}')" || { fail "ACCOUNT: status.username did not follow the rename"; cr_json ugm-acc | jq -c .status; }
acc_in ugm-acc-new && [ "$(cr_json ugm-acc | jq -r '.status.member')" = true ] && [ -z "$(reason_of ugm-acc)" ] && pass "ACCOUNT: renamed, and still a member: $(held ugm-acc-new)" || fail "ACCOUNT: the membership did not survive the rename"
until_cmd 36 5 ready $KM ugm-acc && pass "ACCOUNT: still Ready after the rename" || fail "ACCOUNT: not Ready after the rename"
# a membership by the OLD name does not find the account (the control: the name is a different lookup)
member_cr ugm-acc-byname ugm-acc-old /ugm-team-acc | kc apply -f - >/dev/null
byname_named() { [ "$(reason_of ugm-acc-byname)" = "user not found in realm $REALM: ugm-acc-old" ]; }
until_cmd 60 5 byname_named && pass "ACCOUNT (control): a membership by the OLD name does not find the account: $(reason_of ugm-acc-byname)" || fail "ACCOUNT: reason of the by-name control is '$(reason_of ugm-acc-byname)'"
kc -n $NS delete $KM ugm-acc-byname --wait=false >/dev/null 2>&1
# the object cannot be changed afterwards
out=$(kc -n $NS patch $KM ugm-acc --type merge -p '{"spec":{"accountId":"another-id"}}' 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "accountId is immutable" && pass "ACCOUNT: a change of accountId is refused" || fail "ACCOUNT: a change was not refused (rc=$rc): $out"
out=$(kc -n $NS patch $KM ugm-acc --type merge -p '{"spec":{"accountId":null}}' 2>&1); rc=$?
[ $rc != 0 ] && pass "ACCOUNT: removing accountId is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "ACCOUNT: removing accountId was accepted"
out=$(kc -n $NS patch $KM ugm-acc --type merge -p '{"spec":{"username":"ugm-acc-new"}}' 2>&1); rc=$?
[ $rc != 0 ] && pass "ACCOUNT: adding a username to an accountId object is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "ACCOUNT: adding a username was accepted"
out=$(kc -n $NS patch $KM ugm-in-a --type merge -p "{\"spec\":{\"accountId\":\"$ACC_ID\"}}" 2>&1); rc=$?
[ $rc != 0 ] && pass "ACCOUNT: adding accountId to a username object is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "ACCOUNT: adding accountId to a username object was accepted"
out=$(kc -n $NS patch $KM ugm-in-a --type merge -p '{"spec":{"username":null}}' 2>&1); rc=$?
[ $rc != 0 ] && pass "ACCOUNT: removing the username of a username object is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-200)" || fail "ACCOUNT: removing the username was accepted"
kc -n $NS patch $KM ugm-acc --type merge -p "{\"spec\":{\"accountId\":\"$ACC_ID\"}}" >/dev/null 2>&1 && pass "ACCOUNT (control): patching the same accountId is accepted" || fail "ACCOUNT: the same value was refused"
# admission: exactly one of the two; expectedUserId only with a username; bounds
dry() { # dry LABEL EXPECTED-TEXT YAML-FROM-STDIN: a server dry run that must be refused, naming the rule
  local label=$1 want=$2 out; out=$(kc apply --dry-run=server -f - 2>&1); local rc=$?
  [ $rc != 0 ] && echo "$out" | grep -q "$want" && pass "ACCOUNT schema: $label is refused: $(echo "$out" | tr '\n' ' ' | cut -c1-220)" || fail "ACCOUNT schema: $label was not refused with '$want' (rc=$rc): $out"
}
member_id_cr ugm-acc-both "$ACC_ID" /ugm-team-acc | sed 's/^  group:/  username: ugm-acc-new\n  group:/' | dry "both username and accountId" "exactly one of username and accountId"
member_id_cr ugm-acc-none "$ACC_ID" /ugm-team-acc | grep -v 'accountId:' | dry "neither username nor accountId" "exactly one of username and accountId"
member_id_cr ugm-acc-exp "$ACC_ID" /ugm-team-acc | sed 's/^  group:/  expectedUserId: "x"\n  group:/' | dry "accountId with expectedUserId" "only together with username"
member_id_cr ugm-acc-empty "" /ugm-team-acc | dry "an empty accountId" "accountId"
member_id_cr ugm-acc-long "$(printf 'a%.0s' $(seq 1 256))" /ugm-team-acc | dry "an accountId of 256 characters" "accountId"
member_id_cr ugm-acc-ctrl "$ACC_ID" /ugm-team-acc | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "ACCOUNT schema (control): accountId alone is accepted" || fail "ACCOUNT schema: accountId alone was refused"
member_cr ugm-acc-ctrl2 ugm-user /ugm-team-a | kc apply --dry-run=server -f - >/dev/null 2>&1 && pass "ACCOUNT schema (control): username alone is accepted" || fail "ACCOUNT schema: username alone was refused"
# an id nobody has: it waits and says so (the id is made by the server, so it cannot appear later: only the waiting is tested, not a convergence)
NOBODY=00000000-0000-4000-8000-000000000000
member_id_cr ugm-acc-nobody "$NOBODY" /ugm-team-acc | kc apply -f - >/dev/null
nobody_named() { [ "$(reason_of ugm-acc-nobody)" = "user not found in realm $REALM: account id $NOBODY" ]; }
until_cmd 60 5 nobody_named && pass "ACCOUNT: an id nobody has is named in status.reason: $(reason_of ugm-acc-nobody)" || { fail "ACCOUNT: reason is '$(reason_of ugm-acc-nobody)'"; cr_json ugm-acc-nobody | jq -c .status; }
sleep 30
[ "$(cr_json ugm-acc-nobody | jq -r '.status.member')" = false ] && pass "ACCOUNT: status.member is false for an id nobody has" || fail "ACCOUNT: status.member is $(cr_json ugm-acc-nobody | jq -r '.status.member')"
[ "$(held ugm-acc-new)" = '["/ugm-team-acc"]' ] && pass "ACCOUNT: the unknown id joined nobody else: $(held ugm-acc-new)" || fail "ACCOUNT: the account holds $(held ugm-acc-new)"
echo "NOTE the unknown id does not converge here: the server makes the ids, so the account cannot be created under a chosen id; only the waiting is proven"
kc -n $NS delete $KM ugm-acc-nobody --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-acc-nobody && pass "ACCOUNT: deleting the membership of an id nobody has releases the finalizer" || fail "ACCOUNT: ugm-acc-nobody is stuck"
# leave by id
kc -n $NS delete $KM ugm-acc --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-acc && pass "ACCOUNT: deleting the membership released its finalizer" || fail "ACCOUNT: ugm-acc is stuck"
acc_in ugm-acc-new && fail "ACCOUNT: still in the group after the delete (by id, the account having been renamed)" || pass "ACCOUNT: left the group (found by id, after a rename)"
[ -n "$(uid_of ugm-acc-new)" ] && [ -n "$(gid_of ugm-team-acc)" ] && pass "ACCOUNT: the account and the group still exist" || fail "ACCOUNT: the account or the group is gone"
api DELETE "/users/$ACC_ID" >/dev/null
kc -n $NS delete $KG ugm-team-acc --wait=false >/dev/null 2>&1
api PUT "" -d "{\"editUsernameAllowed\":${EDIT_BEFORE:-false}}" -o /dev/null -w 'realm editUsernameAllowed restored: HTTP %{http_code}\n'

if [ "$MODE" = upgrade ]; then
step "w. the way back to the published chart $PUBLISHED and forward again (MEASURED)"
wb_user() { user_cr "$1" | kc apply -f - >/dev/null; }
for u in ugm-wb-u1 ugm-wb-u2 ugm-wb-u3 ugm-wb-u4; do wb_user $u; done
group_cr ugm-wb-team | kc apply -f - >/dev/null
for u in ugm-wb-u1 ugm-wb-u2 ugm-wb-u3 ugm-wb-u4; do until_cmd 72 5 ready $KU $u && pass "WAYBACK: KeycloakUser $u Ready" || fail "WAYBACK: $u not Ready"; done
until_cmd 72 5 ready $KG ugm-wb-team && pass "WAYBACK: KeycloakGroup ugm-wb-team Ready" || fail "WAYBACK: ugm-wb-team not Ready"
WB1=$(uid_of ugm-wb-u1); WB2=$(uid_of ugm-wb-u2); WB3=$(uid_of ugm-wb-u3); WB4=$(uid_of ugm-wb-u4)
member_cr ugm-wb-name ugm-wb-u1 /ugm-wb-team | kc apply -f - >/dev/null           # by name
member_id_cr ugm-wb-id "$WB2" /ugm-wb-team | kc apply -f - >/dev/null              # by id: stays an accountId object through the way back
member_id_cr ugm-wb-repl "$WB3" /ugm-wb-team | kc apply -f - >/dev/null           # by id first, replaced by a username object BEFORE going back (orphan order)
member_id_cr ugm-wb-repl4 "$WB4" /ugm-wb-team | kc apply -f - >/dev/null          # the same, in the plain order (delete, then create): the gap is measured
wb_in() { in_group "$1" /ugm-wb-team; }
wb_ok() { wb_in "$1" && [ "$(cr_json "$2" | jq -r '.status.member')" = true ] && ready $KM "$2"; }
until_cmd 72 5 wb_ok ugm-wb-u1 ugm-wb-name && until_cmd 72 5 wb_ok ugm-wb-u2 ugm-wb-id && until_cmd 72 5 wb_ok ugm-wb-u3 ugm-wb-repl && until_cmd 72 5 wb_ok ugm-wb-u4 ugm-wb-repl4 \
  && pass "WAYBACK: before going back, the four memberships joined (by name, by id, and two by id to be replaced)" || { fail "WAYBACK: the setup did not converge"; for c in ugm-wb-name ugm-wb-id ugm-wb-repl; do cr_json $c | jq -c .status; done; }
# The documented order: an object that carries accountId is replaced by one that carries the username BEFORE going back. With
# krateo.io/deletion-policy: orphan on the old object, deleting it does not leave the group, so the person is never out of it.
kc -n $NS annotate $KM ugm-wb-repl krateo.io/deletion-policy=orphan --overwrite >/dev/null
kc -n $NS delete $KM ugm-wb-repl --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-wb-repl && pass "WAYBACK: the accountId object was deleted with deletion-policy orphan (its finalizer was released)" || fail "WAYBACK: ugm-wb-repl is stuck"
wb_in ugm-wb-u3 && pass "WAYBACK: the person is still in the group after the orphan delete (no gap)" || fail "WAYBACK: the person left the group although the delete was orphan"
member_cr ugm-wb-repl2 ugm-wb-u3 /ugm-wb-team | kc apply -f - >/dev/null
until_cmd 72 5 wb_ok ugm-wb-u3 ugm-wb-repl2 && pass "WAYBACK: the replacement by username is Ready and a member" || { fail "WAYBACK: the replacement did not converge"; cr_json ugm-wb-repl2 | jq -c .status; }
wb_in ugm-wb-u3 && pass "WAYBACK: the person is in the group after the replacement" || fail "WAYBACK: the person is not in the group after the replacement"
# The plain order (no annotation): the delete leaves the group, the replacement joins again. The time out of the group is MEASURED.
T_DEL=$(date +%s)
kc -n $NS delete $KM ugm-wb-repl4 --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-wb-repl4 && pass "WAYBACK: the plain-order accountId object was deleted" || fail "WAYBACK: ugm-wb-repl4 is stuck"
wb_in ugm-wb-u4 && echo "WAYBACK-MEASURE plain order: the person was still in the group when the delete finished" || echo "WAYBACK-MEASURE plain order: the person left the group with the delete"
member_cr ugm-wb-repl5 ugm-wb-u4 /ugm-wb-team | kc apply -f - >/dev/null
until_cmd 72 5 wb_ok ugm-wb-u4 ugm-wb-repl5 && pass "WAYBACK: the plain-order replacement joined the person again" || fail "WAYBACK: the plain-order replacement did not join"
echo "WAYBACK-MEASURE plain order: $(( $(date +%s) - T_DEL )) s from the start of the delete to the replacement being a member again (the person is out of the group in between)"
wb_snap() { # wb_snap PHASE: one MEASURED line per object, never a verdict
  local c
  for c in ugm-pre ugm-wb-name ugm-wb-repl2 ugm-wb-repl5 ugm-wb-id; do
    echo "WAYBACK-MEASURE $1 $c: $(cr_json $c 2>&1 | jq -c '{accountId: (.spec.accountId // null), username: (.spec.username // null), ready: ([.status.conditions[]? | select(.type == "Ready")][0].status // "none"), member: .status.member, userId: .status.userId, reason: .status.reason}' 2>&1)"
  done
  echo "WAYBACK-MEASURE $1 held: u1=$(held ugm-wb-u1) u2=$(held ugm-wb-u2) u3=$(held ugm-wb-u3) u4=$(held ugm-wb-u4) pre=$(held ugm-pre-user)"
}
wb_by_name_ok() { # the by-name objects: Ready, member, the person in the group
  wb_ok ugm-wb-u1 ugm-wb-name && wb_ok ugm-wb-u3 ugm-wb-repl2 && wb_ok ugm-wb-u4 ugm-wb-repl5 && in_group ugm-pre-user /ugm-pre-team && [ "$(cr_json ugm-pre | jq -r '.status.member')" = true ] && ready $KM ugm-pre
}
step "w1. BACK: helm upgrade to the published chart $PUBLISHED (without --reuse-values)"
wb_snap before-back
kog_install upgrade ./keycloak-config-kog-$PUBLISHED.tgz > $WK/k3.log 2>&1 && pass "WAYBACK: helm upgrade back to $PUBLISHED" || { fail "WAYBACK: helm upgrade back"; tail -20 $WK/k3.log; }
waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "WAYBACK: every RestDefinition Ready on $PUBLISHED" || { fail "WAYBACK: a RestDefinition is not Ready on $PUBLISHED"; kc -n $NS get restdefinitions; }
sleep 20
kc -n $NS rollout status $(kc -n $NS get deploy -o name | grep -E -- '-usergroupmembership-controller$' | head -1) --timeout=300s >/dev/null && pass "WAYBACK: the membership controller rolled out on $PUBLISHED" || fail "WAYBACK: the controller did not roll out"
for phase in "right after going back" "after a minute" "after three minutes"; do
  case "$phase" in "after a minute") sleep 60;; "after three minutes") sleep 120;; esac
  wb_snap "back/$phase"
  until_cmd 36 5 wb_by_name_ok && pass "WAYBACK: the memberships by name are Ready and members, the people in their groups, on $PUBLISHED $phase" || fail "WAYBACK: a membership by name is not healthy on $PUBLISHED $phase"
  wb_in ugm-wb-u2 && pass "WAYBACK: the person of the accountId object is still in the group $phase (nobody left by going back)" || fail "WAYBACK: the person of the accountId object LEFT the group $phase"
done
echo "WAYBACK-MEASURE the accountId object on $PUBLISHED: spec=$(cr_json ugm-wb-id | jq -c .spec) status=$(cr_json ugm-wb-id | jq -c .status)"
# Measured on the first run (published 0.31.0): right after going back the stored object still has accountId; once the older controller has written the
# object, its CRD (which does not know the field) has pruned it, and the object has neither username nor accountId. The person stays in the group.
[ -z "$(cr_json ugm-wb-id | jq -r '.spec.accountId // empty')" ] && [ -z "$(cr_json ugm-wb-id | jq -r '.spec.username // empty')" ] \
  && pass "WAYBACK: on $PUBLISHED the accountId object has lost spec.accountId (the older CRD prunes it) and has no username either" \
  || fail "WAYBACK: the accountId object kept its field on $PUBLISHED: $(cr_json ugm-wb-id | jq -c .spec)"
step "w2. FORWARD again to this checkout"
kog_install upgrade ./keycloak-config-kog-$KOGV.tgz > $WK/k4.log 2>&1 && pass "WAYBACK: helm upgrade forward to $KOGV" || { fail "WAYBACK: helm upgrade forward"; tail -20 $WK/k4.log; }
waitfor 120 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "WAYBACK: every RestDefinition Ready again" || fail "WAYBACK: a RestDefinition is not Ready after going forward"
sleep 20
kc -n $NS rollout status $(kc -n $NS get deploy -o name | grep -E -- '-usergroupmembership-controller$' | head -1) --timeout=300s >/dev/null && pass "WAYBACK: the membership controller rolled out again" || fail "WAYBACK: the controller did not roll out again"
for phase in "right after going forward" "after a minute"; do
  [ "$phase" = "after a minute" ] && sleep 60
  wb_snap "forward/$phase"
  until_cmd 36 5 wb_by_name_ok && pass "WAYBACK: the memberships by name are Ready and members again $phase" || fail "WAYBACK: a membership by name is not healthy $phase"
done
wb_in ugm-wb-u2 && pass "WAYBACK: the person of the accountId object is still in the group after going forward" || fail "WAYBACK: the person of the accountId object left the group"
# Forward again: the object has neither field. The cluster's version is printed because CRD validation ratcheting (a rule is not re-checked on a part of
# the object an update does not change) decides what an edit of it does. An edit of the metadata is only MEASURED; a change of spec that leaves both
# fields empty is refused by the exactly-one rule (a dry run, nothing is changed).
echo "WAYBACK-MEASURE cluster version: $(kc version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion')"
out=$(kc -n $NS label $KM ugm-wb-id ugm-test=1 --overwrite 2>&1); rc=$?
echo "WAYBACK-MEASURE a label edit of the object without either field: rc=$rc $(echo "$out" | tr '\n' ' ' | cut -c1-200)"
out=$(kc -n $NS patch $KM ugm-wb-id --type merge -p '{"spec":{"realm":"another-realm"}}' --dry-run=server 2>&1); rc=$?
[ $rc != 0 ] && echo "$out" | grep -q "exactly one of username and accountId" && pass "WAYBACK: a change of the spec of the object without either field is refused with the exactly-one message: it has to be replaced by a username object" || fail "WAYBACK: a change of spec without either field was not refused as expected (rc=$rc): $out"
# Its own delete: the finalizer is released although the object is invalid (the controller's update of it is not a change of spec), and what
# happens to the person is MEASURED (the status still has userId, so the delete leaves the group unless the object is orphan).
kc -n $NS delete $KM ugm-wb-id --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-wb-id && pass "WAYBACK: the object without either field is deleted and its finalizer is released (cluster $(kc version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion'))" || fail "WAYBACK: ugm-wb-id, without either field, is stuck"
wb_in ugm-wb-u2 && echo "WAYBACK-MEASURE deleting the object without either field: the person STAYED in the group" || echo "WAYBACK-MEASURE deleting the object without either field: the person LEFT the group"
kc -n $NS delete $KM ugm-wb-name ugm-wb-repl2 ugm-wb-repl5 --ignore-not-found --wait=false >/dev/null 2>&1
until_cmd 60 5 cr_gone ugm-wb-name && until_cmd 60 5 cr_gone ugm-wb-repl2 && until_cmd 60 5 cr_gone ugm-wb-repl5 && pass "WAYBACK: the objects are deleted (finalizers released)" || { fail "WAYBACK: an object is stuck"; kc -n $NS get $KM -o name; }
kc -n $NS delete $KU ugm-wb-u1 ugm-wb-u2 ugm-wb-u3 ugm-wb-u4 --ignore-not-found --wait=false >/dev/null 2>&1; kc -n $NS delete $KG ugm-wb-team --ignore-not-found --wait=false >/dev/null 2>&1
fi

step "cleanup"
kc -n $NS delete $KM ugm-in-a ugm-late ugm-pre --ignore-not-found --wait=false >/dev/null 2>&1
kc -n $NS delete $KU ugm-pre-user --ignore-not-found --wait=false >/dev/null 2>&1; kc -n $NS delete $KG ugm-pre-team --ignore-not-found --wait=false >/dev/null 2>&1
kc -n $NS delete $KG ugm-team-late --wait=false >/dev/null 2>&1
until_cmd 120 5 cr_gone ugm-in-a && until_cmd 60 5 cr_gone ugm-late && until_cmd 60 5 cr_gone ugm-pre && pass "memberships deleted" || fail "memberships not released"
kc -n $NS delete $KU ugm-user --wait=false >/dev/null 2>&1
kc -n $NS delete $KG ugm-team-a ugm-team-b --wait=false >/dev/null 2>&1
all_gone() { [ -z "$(kc -n $NS get $KU,$KG,$KM -o name 2>/dev/null)" ]; }
until_cmd 72 5 all_gone || { echo "still present:"; kc -n $NS get $KU,$KG,$KM -o name; }
[ -z "$(uid_of ugm-user)" ] && pass "ugm-user removed from Keycloak" || fail "ugm-user still in Keycloak"
[ -z "$(gid_of ugm-team-a)" ] && [ -z "$(gid_of ugm-team-b)" ] && [ -z "$(gid_of ugm-team-late)" ] && [ -z "$(gid_of ugm-team-acc)" ] && [ -z "$(gid_of ugm-pre-team)" ] && pass "the groups are removed from Keycloak" || fail "a group is still in Keycloak"
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
