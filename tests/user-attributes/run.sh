#!/usr/bin/env bash
# CI proof that KeycloakUser.attributes is create-only and coexists with another writer, on a throwaway kind cluster with a
# real Keycloak:
#
#   OASGEN_VERSION=1.16.0 tests/user-attributes/run.sh
#
# Measured and asserted, each a PASS/FAIL line (MEASURED lines record the Keycloak behaviour the design rests on):
#   - realm user profile: with unmanagedAttributePolicy unset an attribute the profile does not declare is DROPPED on create;
#     declared in the profile (the way a realm must do it) or with the policy ENABLED it is stored;
#   - a KeycloakUser created with attributes holds them in Keycloak (read back through the admin API);
#   - MEASURED: an admin-API PUT carrying an `attributes` map REPLACES the whole map (the reason the field is not reconciled);
#     a PUT without the field leaves the attributes alone (the reason a KOG update of another field is harmless);
#   - an attribute written by another writer (the admin API, as identity-lifecycle does) and a value changed out of band both
#     survive a KOG update (positive control: the update ran, firstName was repaired);
#   - editing spec.attributes on the CR after create changes nothing in Keycloak (create-only, asserted as NOT propagated);
#   - an oidc-usermodel-attribute-mapper on a client puts the attribute in the id_token (password grant); negative control:
#     a user without the attribute gets no claim.
# The whole chain is declared through KOG CRs, as a consumer would: KeycloakUserProfile (the attribute declaration and the
# unmanagedAttributePolicy), KeycloakClient (inline oidc-usermodel-attribute-mapper) and KeycloakUser (password from a Secret generated
# here). The admin API is used only to READ BACK and to simulate the other writer (and the PUT measurement on its own user).
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside the
# cluster; nothing here prints or stores one. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-user-attributes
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
NS=krateo-system
REALM=master
PF_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KU,keycloakuserprofile,keycloakclient -o yaml > "$OUT/crs.yaml" 2>&1
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(user|userprofile|client)-controller$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  echo "kind clusters now: [$(kind get clusters 2>&1 | tr '\n' ' ')]"
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

# ---- Keycloak admin API, from the runner through a port-forward. The token is minted per call from the
# ---- blueprint's bootstrap service account (60 s lifespan); it is never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
api() { # api METHOD PATH [curl args]
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"
}
kc_user() { api GET "/users?username=$1&exact=true" | jq -c '.[0]'; }              # kc_user NAME -> representation
kc_field() { kc_user "$1" | jq -r ".$2"; }                                          # kc_field NAME FIELD
kc_set() { # kc_set NAME JQ-FILTER: read-modify-write through the admin API, as identity-lifecycle does
  local id body; id=$(kc_field "$1" id)
  body=$(api GET "/users/$id" | jq -c "$2")
  api PUT "/users/$id" -d "$body" -o /dev/null -w '%{http_code}'
}
KU=keycloakuser.keycloak.ogen.krateo.io
cr_patch() { # cr_patch NAME JSON: a rejected or lost patch is a FAIL with the apiserver's own message, never silent
  local out; out=$(kc -n $NS patch $KU "$1" --type merge -p "$2" 2>&1) || { fail "patch of $1 $2 was rejected: $out"; return 1; }
  echo "patched $1 $2 -> $out (generation $(kc -n $NS get $KU "$1" -o jsonpath='{.metadata.generation}'), firstName '$(kc -n $NS get $KU "$1" -o jsonpath='{.spec.firstName}')')"
}
ready() { [ "$(kc -n $NS get keycloakuser.keycloak.ogen.krateo.io "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
until_val() { # until_val TRIES NAME FIELD WANT: poll the admin API every 10 s
  local t=$1 n=$2 f=$3 w=$4 v
  for _ in $(seq 1 "$t"); do v=$(kc_field "$n" "$f"); [ "$v" = "$w" ] && return 0; sleep 10; done
  return 1
}

step "kind cluster (oasgen $OASGENV)"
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
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
if [ -n "${KC_BLUEPRINT_REF:-}" ]; then # the keycloak and keycloak-operator charts from a git ref of the blueprint repo instead of the published $KCCHARTV
  git clone -q --depth 1 --branch "$KC_BLUEPRINT_REF" https://github.com/krateo-blueprints/krateo-keycloak-blueprint $WK/blueprint \
    && sed -i "s/^version: CHART_VERSION/version: $KCCHARTV/" $WK/blueprint/helm/*/Chart.yaml \
    && hm package $WK/blueprint/helm/keycloak-operator $WK/blueprint/helm/keycloak --version $KCCHARTV --destination . > $WK/bp.log 2>&1 || { fail "blueprint chart $KC_BLUEPRINT_REF"; cat $WK/bp.log; exit 1; }
  echo "blueprint charts from git ref $KC_BLUEPRINT_REF $(git -C $WK/blueprint rev-parse HEAD)" | tee -a $OUT/versions.txt
fi
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
# The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
hm package $WK/kog-src -d $WK/pull > /dev/null && ls $WK/pull/keycloak-config-kog-0.0.0-ci.tgz > /dev/null && echo "keycloak-config-kog 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
# Only the user, client and userprofile RestDefinitions are needed (the declarative chain under test); every other kind is switched off, from the keys of the chart being installed.
only_user() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('user', 'client', 'userprofile')))"; }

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
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 ${KC_VERSION:+--set keycloakImage=quay.io/keycloak/keycloak:$KC_VERSION} ${KC_OPERATOR_VERSION:+--set image.tag=$KC_OPERATOR_VERSION} > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; kc -n keycloak-system describe pod -l app.kubernetes.io/name=keycloak-operator | tail -30; kc -n keycloak-system logs deploy/keycloak-operator --tail=80; kc -n keycloak-system logs deploy/keycloak-operator --previous --tail=80; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db ${KC_IMAGE:+--set keycloak.image=$KC_IMAGE} > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt
KCWANT=${KC_IMAGE:-${KC_VERSION:+quay.io/keycloak/keycloak:$KC_VERSION}}; KCDIG=${KCWANT#*@}; [ "$KCDIG" = "$KCWANT" ] && KCDIG=none; KCWANT=${KCWANT%%@*}
if [ -n "$KCWANT" ]; then kc -n keycloak-system get pods -o json | jq -e --arg v "$KCWANT" --arg d "$KCDIG" '[.items[].status.containerStatuses[]?]|any((.image|startswith($v)) or (.imageID|endswith($d)))' >/dev/null && pass "Keycloak server runs $KCWANT" || { fail "Keycloak server is not $KCWANT"; exit 1; }; fi
step "oasgen-provider $OASGENV (stock: no snowplow or authn is needed by the user kind)"
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

KOGTGZ=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOGLABEL=0.0.0-ci
step "keycloak-config-kog $KOGLABEL (user, client, userprofile kinds only)"
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_user "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 && pass "keycloak-config-kog $KOGLABEL" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready" || { fail "RD not Ready"; kc -n $NS get restdefinitions; exit 1; }

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }


step "users: configurations"
for k in User Client UserProfile; do
kc apply -f - >/dev/null <<YAML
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
YAML
done
USERCRD=keycloakusers.keycloak.ogen.krateo.io
waitfor 60 kc get crd $USERCRD && pass "KeycloakUser CRD served" || { fail "no KeycloakUser CRD"; kc get crd | grep -i keycloak; exit 1; }
kc get crd $USERCRD -o json | jq -e '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.attributes.additionalProperties.type == "array"' >/dev/null \
  && pass "the generated CRD types spec.attributes as a map of string lists" || { fail "spec.attributes is not a map of lists in the CRD: $(kc get crd $USERCRD -o json | jq -c '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.attributes')"; }

# The interval comes from the controller itself: the rest-dynamic-controller logs its flags at start-up.
interval_secs() {
  local dep line v num unit total=0
  dep=$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1)
  [ -n "$dep" ] || { echo "no keycloakuser controller deployment: $(kc -n $NS get deploy -o name | tr '\n' ' ')" >&2; return 1; }
  line=$(kc -n $NS logs "$dep" --tail=-1 2>/dev/null | grep -m1 'resyncInterval') || true
  [ -n "$line" ] || { echo "no resyncInterval line in the log of $dep" >&2; return 1; }
  echo "controller $dep: $(echo "$line" | grep -o '"\?resyncInterval"\?[=:] \?"\?[0-9a-z.]*"\?')" >&2
  v=$(echo "$line" | sed -nE 's/.*resyncInterval"?[=:] ?"?([0-9a-z.]+)"?.*/\1/p')
  [ -n "$v" ] || { echo "cannot parse resyncInterval from: $line" >&2; return 1; }
  python3 - "$v" <<'PY'
import re, sys
s = sys.argv[1]
t = 0.0
if s.isdigit():  # a logger that renders a time.Duration as integer nanoseconds
    print(int(s) // 10**9)
    sys.exit(0)
for n, u in re.findall(r'([0-9.]+)(h|ms|m|s)', s):
    t += float(n) * {'h': 3600, 'm': 60, 's': 1, 'ms': 0.001}[u]
print(int(t))
PY
}


user_cr() { # user_cr NAME FIRSTNAME [ATTRIBUTES block, 4-space indented lines under `attributes:`]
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
  firstName: $2
  lastName: Test
  email: $1@example.invalid
  emailVerified: true
  credentials:
    - type: password
      temporary: false
      valueSecretRef:
        name: attr-test-password
        key: password
YAML
  [ -n "${3:-}" ] && printf '  attributes:\n%s\n' "$3"
  return 0
}
dump_cr() { kc -n $NS get $KU "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; }
attrs() { kc_user "$1" | jq -cS '.attributes // {}'; }   # attrs NAME -> the attribute map Keycloak holds
profile() { api GET /users/profile; }

# One password for every test user, generated here and held only in a Secret (the CR carries a reference; nothing prints it).
PWV=$(openssl rand -hex 12)
printf %s "$PWV" | kc -n $NS create secret generic attr-test-password --from-file=password=/dev/stdin >/dev/null
step "A. realm user profile: an undeclared attribute is dropped"
echo "profile before: unmanagedAttributePolicy=$(profile | jq -r '.unmanagedAttributePolicy // "unset"') attributes=$(profile | jq -c '[.attributes[].name]')"
[ "$(profile | jq -r '.unmanagedAttributePolicy // "unset"')" = unset ] && pass "master starts with unmanagedAttributePolicy unset" || fail "master does not start with the policy unset"
user_cr udrop before '    department:
      - engineering' | kc apply -f - >/dev/null
waitfor 60 ready udrop && pass "udrop Ready" || { fail "udrop not Ready"; dump_cr udrop; }
echo "MEASURED udrop (department created while the profile does not declare it, policy unset): attributes=$(attrs udrop)"
[ "$(attrs udrop)" = '{}' ] && pass "an attribute the realm's profile does not declare is dropped on create (user holds {})" || fail "undeclared attribute was kept or rejected: $(attrs udrop)"

step "B. Keycloak's PUT /users/{id}: attributes map replaced, or merged (measured on a user made through the admin API)"
# The realm declares the attributes through a KeycloakUserProfile CR: Keycloak's default four built-ins, then the two attributes.
profile_cr() { # profile_cr [POLICY]
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserProfile
metadata:
  name: attr-profile
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  ${1:+unmanagedAttributePolicy: $1}
  attributes:
    - name: username
      displayName: \${username}
      validations:
        length:
          min: 3
          max: 255
        username-prohibited-characters: {}
        up-username-not-idn-homograph: {}
      permissions:
        view:
          - admin
          - user
        edit:
          - admin
          - user
    - name: email
      displayName: \${email}
      validations:
        email: {}
        length:
          max: 255
      required:
        roles:
          - user
      permissions:
        view:
          - admin
          - user
        edit:
          - admin
          - user
    - name: firstName
      displayName: \${firstName}
      validations:
        length:
          max: 255
        person-name-prohibited-characters: {}
      required:
        roles:
          - user
      permissions:
        view:
          - admin
          - user
        edit:
          - admin
          - user
    - name: lastName
      displayName: \${lastName}
      validations:
        length:
          max: 255
        person-name-prohibited-characters: {}
      required:
        roles:
          - user
      permissions:
        view:
          - admin
          - user
        edit:
          - admin
          - user
    - name: department
      permissions:
        view:
          - admin
        edit:
          - admin
    - name: other
      permissions:
        view:
          - admin
        edit:
          - admin
YAML
}
profile_cr | kc apply -f - >/dev/null
for _ in $(seq 1 60); do [ "$(profile | jq -r '[.attributes[].name] | index("department") != null')" = true ] && break; sleep 5; done
[ "$(profile | jq -r '[.attributes[].name] | index("department") != null')" = true ] && pass "the KeycloakUserProfile CR declared department and other in the realm profile" || { fail "the KeycloakUserProfile CR did not declare department"; kc -n $NS get keycloakuserprofile attr-profile -o yaml | tail -30; }
api POST /users -d '{"username":"umeasure","enabled":true,"attributes":{"department":["engineering"],"other":["stamped"]}}' -o /dev/null -w 'create umeasure: HTTP %{http_code}\n'
MID=$(kc_field umeasure id)
echo "umeasure holds: $(attrs umeasure)"
[ "$(attrs umeasure | jq -c 'keys')" = '["department","other"]' ] && pass "a declared attribute is stored on create (positive control for A)" || fail "umeasure does not hold both attributes: $(attrs umeasure)"
echo "PUT without an attributes field (firstName only): HTTP $(api PUT /users/$MID -d '{"firstName":"nomap"}' -o /dev/null -w '%{http_code}')"
echo "MEASURED after a PUT with no attributes field: $(attrs umeasure)"
[ "$(attrs umeasure | jq -c 'keys')" = '["department","other"]' ] && pass "a PUT without an attributes field leaves every attribute alone" || fail "a PUT without attributes changed them: $(attrs umeasure)"
echo "PUT carrying attributes {department:[sales]}: HTTP $(api PUT /users/$MID -d '{"firstName":"withmap","attributes":{"department":["sales"]}}' -o /dev/null -w '%{http_code}')"
echo "MEASURED after a PUT carrying an attributes map: $(attrs umeasure)"
[ "$(attrs umeasure)" = '{"department":["sales"]}' ] && pass "a PUT carrying an attributes map REPLACES the whole map (the undeclared-by-the-body attribute 'other' is gone)" || fail "the PUT did not replace the map as measured: $(attrs umeasure)"

step "C. KeycloakUser.attributes: created, read back, mapped into the id_token"
user_cr uattr before '    department:
      - engineering' | kc apply -f - >/dev/null
user_cr unoattr before | kc apply -f - >/dev/null
for u in uattr unoattr; do waitfor 60 ready $u && pass "$u Ready" || { fail "$u not Ready"; dump_cr $u; }; done
[ "$(attrs uattr)" = '{"department":["engineering"]}' ] && pass "uattr: the attributes in the CR are in Keycloak, read back through the admin API ($(attrs uattr))" || fail "uattr holds $(attrs uattr)"
[ "$(attrs unoattr)" = '{}' ] && pass "unoattr (no attributes in the CR) holds none" || fail "unoattr holds $(attrs unoattr)"
# A client whose mapper puts the attribute in the id_token, declared as a KeycloakClient CR (the mapper inline).
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClient
metadata:
  name: attr-test
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  clientId: attr-test
  enabled: true
  protocol: openid-connect
  publicClient: true
  standardFlowEnabled: false
  directAccessGrantsEnabled: true
  protocolMappers:
    - name: department
      protocol: openid-connect
      protocolMapper: oidc-usermodel-attribute-mapper
      config:
        user.attribute: department
        claim.name: department
        jsonType.label: String
        id.token.claim: "true"
        access.token.claim: "true"
        userinfo.token.claim: "true"
YAML
KC=keycloakclient.keycloak.ogen.krateo.io
ready_kind() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
waitfor 60 ready_kind $KC attr-test && pass "KeycloakClient attr-test Ready (mapper declared in the CR)" || { fail "KeycloakClient attr-test not Ready"; kc -n $NS get $KC attr-test -o yaml | tail -30; }
[ "$(api GET '/clients?clientId=attr-test' | jq -r '.[0].protocolMappers[0].protocolMapper')" = oidc-usermodel-attribute-mapper ] && pass "the client in Keycloak carries the oidc-usermodel-attribute-mapper" || fail "no mapper on the client in Keycloak"
claim() { # claim USER -> the department claim of the id_token ("" when absent)
  local tok
  tok=$(curl -sS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=password -d client_id=attr-test -d scope=openid \
    --data-urlencode "username=$1" --data-urlencode "password=$PWV" | jq -r '.id_token // empty')
  [ -n "$tok" ] || { echo "NOTOKEN"; return; }
  python3 -I -c 'import sys,json,base64; p=sys.argv[1].split(".")[1]; p+="="*(-len(p)%4); print(json.loads(base64.urlsafe_b64decode(p)).get("department",""))' "$tok"
}
c=$(claim uattr); echo "id_token department claim of uattr: '$c'"
[ "$c" = engineering ] && pass "uattr: the oidc-usermodel-attribute-mapper puts department=engineering in the id_token" || fail "uattr: id_token department claim is '$c'"
c=$(claim unoattr); echo "id_token department claim of unoattr: '$c'"
[ -z "$c" ] && pass "unoattr (negative control): a user without the attribute gets a token with no department claim (the grant itself worked)" || fail "unoattr: id_token department claim is '$c'"

step "D. another writer's attributes survive a KOG update"
iv=$(interval_secs) || iv=180
dep=$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1)
t0=$(now)
echo "other writer, through the admin API: other=[stamped], and department changed to [oob]: HTTP $(kc_set uattr '.attributes.other=["stamped"] | .attributes.department=["oob"]')"
echo "uattr holds: $(attrs uattr)"
[ "$(attrs uattr)" = '{"department":["oob"],"other":["stamped"]}' ] && pass "the out-of-band writes took (uattr holds $(attrs uattr))" || fail "the out-of-band writes did not take: $(attrs uattr)"
echo "setting firstName=drift out of band so the controller must send an update: HTTP $(kc_set uattr '.firstName="drift"')"
until_val $(( (iv * 5 / 2) / 10 + 1 )) uattr firstName before && pass "control: the controller ran an update (firstName drift repaired)" || fail "control: firstName drift was not repaired, no update ran"
puts=$(kc -n $NS logs "$dep" --since-time="$t0" 2>/dev/null | grep -F '"name":"uattr"' | grep -c '"event":"update"' || true)
echo "update calls for uattr in the controller log since $t0: $puts"
[ "$puts" -ge 1 ] && pass "control: the controller log shows the update call, so the survival below is not a no-op" || fail "control: no update call in the log"
[ "$(attrs uattr)" = '{"department":["oob"],"other":["stamped"]}' ] && pass "the update did not touch the attributes: another writer's 'other' survived and the out-of-band department stayed ($(attrs uattr))" || fail "the KOG update changed the attributes: $(attrs uattr)"
sleep $(( iv * 5 / 2 ))
[ "$(attrs uattr)" = '{"department":["oob"],"other":["stamped"]}' ] && pass "still unchanged after 2.5 more poll intervals: the attributes are not compared, so no drift is reverted" || fail "the attributes changed across polls: $(attrs uattr)"
waitfor 36 ready uattr && pass "uattr is Ready while its attributes differ from the CR" || { fail "uattr not Ready"; dump_cr uattr; }

step "E. editing spec.attributes after create changes nothing in Keycloak"
cr_patch uattr '{"spec":{"attributes":{"department":["sales"]}}}'
sleep 45
[ "$(attrs uattr)" = '{"department":["oob"],"other":["stamped"]}' ] && pass "spec.attributes edited to [sales] after create: Keycloak is unchanged (NOT propagated, by design)" || fail "the CR edit reached Keycloak: $(attrs uattr)"
if [ "$(printf '%s\n1.8.1\n' "$OASGENV" | sort -V | head -1)" = 1.8.1 ]; then
  for _ in $(seq 1 36); do
    r=$(kc -n $NS get $KU uattr -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}'); [ "$r" = SpecChangeOutsideCompareScope ] && break; sleep 5
  done
  m=$(kc -n $NS get $KU uattr -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')
  [ "$r" = SpecChangeOutsideCompareScope ] && echo "$m" | grep -q 'spec.attributes' \
    && pass "oasgen $OASGENV reports the ignored edit: Ready=False/SpecChangeOutsideCompareScope naming spec.attributes" \
    || { fail "expected Ready=False/SpecChangeOutsideCompareScope naming spec.attributes, got reason '$r'"; dump_cr uattr; }
fi

step "F. the realm can let any attribute through: unmanagedAttributePolicy ENABLED"
profile_cr ENABLED | kc apply -f - >/dev/null
for _ in $(seq 1 84); do [ "$(profile | jq -r '.unmanagedAttributePolicy')" = ENABLED ] && break; sleep 5; done
[ "$(profile | jq -r '.unmanagedAttributePolicy')" = ENABLED ] && pass "the KeycloakUserProfile CR set unmanagedAttributePolicy ENABLED" || { fail "the policy did not reach Keycloak (profile policy now: $(profile | jq -r '.unmanagedAttributePolicy'))"; kc -n $NS get keycloakuserprofile attr-profile -o jsonpath='{.spec.unmanagedAttributePolicy}{"\n"}{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'; }
user_cr uunm before '    team:
      - blue' | kc apply -f - >/dev/null
waitfor 60 ready uunm && pass "uunm Ready" || { fail "uunm not Ready"; dump_cr uunm; }
[ "$(attrs uunm)" = '{"team":["blue"]}' ] && pass "with unmanagedAttributePolicy ENABLED an attribute the profile does not declare is stored ($(attrs uunm))" || fail "uunm holds $(attrs uunm)"

step "cleanup"
out=$(kc -n $NS delete $KU udrop uattr unoattr uunm --ignore-not-found --wait=false 2>&1; kc -n $NS delete $KC attr-test --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KU -o name)\" ]" || kc -n $NS get $KU -o name
for u in udrop uattr unoattr uunm; do [ "$(kc_user $u)" = null ] && pass "$u removed from Keycloak" || fail "$u still in Keycloak"; done
echo "SUMMARY oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
