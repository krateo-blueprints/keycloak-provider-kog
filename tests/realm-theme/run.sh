#!/usr/bin/env bash
# CI proof, on a throwaway kind cluster with a real Keycloak, that a KeycloakRealm theme field behaves like loginTheme:
#
#   THEME_FIELD=emailTheme   THEME_A=keycloak    THEME_B=base OASGEN_VERSION=1.15.0 tests/realm-theme/run.sh
#   THEME_FIELD=accountTheme THEME_A=keycloak.v3 THEME_B=base OASGEN_VERSION=1.15.0 tests/realm-theme/run.sh
#   THEME_FIELD=editUsernameAllowed FIELD_TYPE=boolean THEME_A=true THEME_B=false THEME_U=true OASGEN_VERSION=1.15.0 tests/realm-theme/run.sh
#
#   THEME_FIELD=supportedLocales FIELD_TYPE=set THEME_A=it,fr,en THEME_B=en,it THEME_U=de,en OASGEN_VERSION=1.15.0 tests/realm-theme/run.sh
#
# Not only themes: any plain realm field. FIELD_TYPE (string, default, boolean, or set: an array of strings that Keycloak keeps as a set, written as a comma-separated list) says how the value is typed in the CRD, in the CR and
# in the admin API. THEME_U is the value set by hand in the "unset" arm (default THEME_B); for a boolean it must differ from the default Keycloak
# gives a new realm, or the arm proves nothing (editUsernameAllowed: new realms hold false, so THEME_U=true).
# For a set, THEME_A is listed in an order that is neither ascending nor descending, THEME_B is a strict subset of THEME_A (so the update is a
# removal) and THEME_U is a third, different set. Two extra arms for a set: the order Keycloak answers in must never count as drift (no update
# call while the CR is unchanged, and none after the CR lists the same members in the reverse order).
#
# THEME_A and THEME_B are two different stock themes of that type, which every Keycloak ships, so a realm accepts them.
# Acceptance, each a PASS/FAIL line, with the measured value printed ("measured: ...") before it:
#   - the generated CRD types spec.THEME_FIELD as a string;
#   - create: a realm created with THEME_FIELD: THEME_A holds it in Keycloak;
#   - update: spec.THEME_FIELD -> THEME_B reaches Keycloak by an update call the controller log shows;
#   - drift: THEME_FIELD changed out of band to THEME_A is repaired back to THEME_B, twice;
#   - unset: a realm whose CR omits THEME_FIELD keeps a value set out of band for 2.5 poll intervals, stays Ready, and
#     keeps it across an update (displayName edit) that the log shows was sent.
# Needs kind, kubectl, helm, jq, curl, python3 with pyyaml, openssl, docker. Every credential is generated or read inside
# the cluster; nothing here prints or stores one. Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION}
KCCHARTV=${KC_CHART_VERSION:-0.4.2}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
F=${THEME_FIELD:?THEME_FIELD, e.g. emailTheme or accountTheme}
A=${THEME_A:?THEME_A, a stock theme of that type}
B=${THEME_B:?THEME_B, another stock theme of that type}
[ "$A" != "$B" ] || { echo "THEME_A and THEME_B must differ, or update and drift prove nothing" >&2; exit 2; }
T=${FIELD_TYPE:-string}
U=${THEME_U:-$B}
jv() { # a value as JSON, typed like the field
  case "$T" in
    boolean) echo "$1" ;;
    set) printf '%s' "$1" | jq -cR 'split(",")' ;;
    *) printf '"%s"' "$1" ;;
  esac
}
cmpv() { if [ "$T" = set ]; then printf '%s' "$1" | tr ',' '\n' | sort | paste -sd, -; else printf '%s' "$1"; fi; }   # the form rfield prints: a set sorted, comma-joined
revv() { printf '%s' "$1" | tr ',' '\n' | sed '1!G;h;$!d' | paste -sd, -; }   # the same members in the reverse order
if [ "$T" = set ]; then
  [ "$(printf '%s' "$B" | tr ',' '\n' | grep -c .)" -ge 2 ] || { echo "for a set, THEME_B needs two members or more, or its reverse order is the same list" >&2; exit 2; }
  [ "$B" != "$(revv "$B")" ] || { echo "THEME_B reads the same reversed" >&2; exit 2; }
fi
AC=$(cmpv "$A"); BC=$(cmpv "$B"); UC=$(cmpv "$U")   # the forms Keycloak's value is compared with
if [ "$T" = set ] && { [ "$AC" = "$BC" ] || [ "$AC" = "$UC" ] || [ "$BC" = "$UC" ]; }; then echo "for a set, THEME_A, THEME_B and THEME_U must be three different sets" >&2; exit 2; fi
TT=$T; [ "$T" = set ] && TT=array
S=$(echo "$F" | tr '[:upper:]' '[:lower:]')   # emailtheme: names the kind cluster and the two realms
NAME=kc-realm-$S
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
KR=keycloakrealm.keycloak.ogen.krateo.io
REALM=master  # admin API realm for api(); set to the realm under test by the arms
PF_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KR -o yaml > "$OUT/crs.yaml" 2>&1
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-realm-controller$'); do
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
ready() { [ "$(kc -n $NS get $KR "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
rfield() { # rfield FIELD: a field of the realm under test, read from Keycloak itself; the set is printed sorted and comma-joined
  if [ "$T" = set ] && [ "$1" = "$F" ]; then api GET "" | jq -r ".$1 // [] | sort | join(\",\")"; else api GET "" | jq -r ".$1"; fi
}
rraw() { api GET "" | jq -r ".$1 // [] | join(\",\")"; }   # the set in the order Keycloak answers in
rset() { # rset JQ-FILTER: read-modify-write of the realm through the admin API, an out-of-band change
  local body; body=$(api GET "" | jq -c "$1")
  api PUT "" -d "$body" -o /dev/null -w '%{http_code}'
}
until_rval() { # until_rval TRIES FIELD WANT: poll Keycloak every 10 s
  local t=$1 f=$2 w=$3 v
  for _ in $(seq 1 "$t"); do v=$(rfield "$f"); [ "$v" = "$w" ] && return 0; sleep 10; done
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
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
# The chart of this checkout, packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$ROOT/helm/keycloak-config-kog" $WK/kog-src
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
hm package $WK/kog-src -d $WK/pull > /dev/null && ls $WK/pull/keycloak-config-kog-0.0.0-ci.tgz > /dev/null && echo "keycloak-config-kog 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
# Only the realm RestDefinition is needed; every other kind is switched off, from the keys of the chart being installed.
only_realm() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k != 'realm'))"; }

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

step "oasgen-provider $OASGENV (stock: no snowplow or authn is needed by the realm kind)"
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

KOGTGZ=$WK/pull/keycloak-config-kog-0.0.0-ci.tgz; KOGLABEL=0.0.0-ci
step "keycloak-config-kog $KOGLABEL (realm kind only)"
kog_install() { # kog_install install|upgrade TGZ
  hm "$1" keycloak-config-kog "$2" -n $NS $(only_realm "$2") \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system
}
kog_install install $KOGTGZ > $WK/k1.log 2>&1 && pass "keycloak-config-kog $KOGLABEL" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready" || { fail "RD not Ready"; kc -n $NS get restdefinitions; exit 1; }

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }

# The interval comes from the controller itself: the rest-dynamic-controller logs its flags at start-up.
interval_secs() {
  local dep line v num unit total=0
  dep=$(kc -n $NS get deploy -o name | grep -E -- '-realm-controller$' | head -1)
  [ -n "$dep" ] || { echo "no keycloakrealm controller deployment: $(kc -n $NS get deploy -o name | tr '\n' ' ')" >&2; return 1; }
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


step "realms"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakRealmConfiguration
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
yamlfield() { # the field and its value as block YAML, a set as a block sequence
  if [ "$T" = set ]; then echo "  $F:"; printf '%s' "$1" | tr ',' '\n' | sed 's/^/    - /'; else echo "  $F: $1"; fi
}
realm_cr() { # realm_cr NAME DISPLAYNAME [THEME]: the theme field is omitted entirely when not given
  cat <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealm
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $1
  enabled: true
  displayName: $2
$([ -n "${3:-}" ] && yamlfield "$3")
YAML
}
SET=$S-set; UNSET=$S-unset
waitfor 60 kc get crd keycloakrealms.keycloak.ogen.krateo.io && pass "KeycloakRealm CRD served" || { fail "no KeycloakRealm CRD"; kc get crd | grep -i keycloak; exit 1; }
kc get crd keycloakrealms.keycloak.ogen.krateo.io -o json | jq -e --arg f "$F" --arg t "$TT" '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties[$f].type == $t' >/dev/null \
  && pass "the generated CRD types spec.$F as a $TT" || fail "spec.$F is not in the generated CRD"

realm_cr $SET "set at create" "$A" | kc apply -f - >/dev/null
realm_cr $UNSET "never sets it" | kc apply -f - >/dev/null
for r in $SET $UNSET; do waitfor 60 ready $r && pass "KeycloakRealm $r Ready" || { fail "KeycloakRealm $r not Ready"; kc -n $NS get $KR $r -o yaml | tail -40; exit 1; }; done

iv=$(interval_secs) || { fail "cannot read the controller poll interval from its log"; iv=180; }
echo "controller poll interval read from its log: ${iv}s"
TRIES=$(( (iv * 5 / 2) / 10 + 1 ))
dep=$(kc -n $NS get deploy -o name | grep -E -- '-realm-controller$' | head -1)

step "create: $F set on create is applied"
REALM=$SET
echo "measured: Keycloak $F after create = '$(rfield "$F")'"
[ "$(rfield "$F")" = "$AC" ] && pass "create: $SET $F=$A is applied in Keycloak" || fail "create: Keycloak holds '$(rfield "$F")', want $A"
[ "$(kc -n $NS get $KR $SET -o json | jq -r ".spec.$F | if type == \"array\" then join(\",\") else . end")" = "$A" ] && pass "create: the CR keeps spec.$F=$A" || fail "create: the CR lost spec.$F"

if [ "$T" = set ]; then
  step "order: the order Keycloak answers in is not drift (CR unchanged)"
  t=$(now)
  echo "measured: the CR lists $A; Keycloak answers $(rraw "$F")"
  sleep $(( iv * 5 / 2 ))
  upd=$(kc -n $NS logs "$dep" --since-time="$t" 2>/dev/null | grep -F "\"name\":\"$SET\"" | grep -c '"event":"update"' || true)
  echo "measured: update calls for $SET over 2.5 polls with nothing changed: $upd"
  [ "$upd" -eq 0 ] && pass "order: no update call while the CR and the set agree, whatever order Keycloak answers in" || fail "order: $upd update call(s) with nothing changed"
  ready $SET && pass "order: $SET is Ready" || fail "order: $SET is not Ready"
fi

step "update: changing spec.$F updates Keycloak"
t0=$(now)
out=$(kc -n $NS patch $KR $SET --type merge -p "$(jq -cn --arg f "$F" --argjson v "$(jv "$B")" '{spec: {($f): $v}}')" 2>&1) && echo "patched: $out" || fail "update: patch rejected: $out"
until_rval $TRIES "$F" "$BC" && pass "update: Keycloak $F is now $B" || fail "update: Keycloak still holds '$(rfield "$F")' after 2.5 polls"
upd=$(kc -n $NS logs "$dep" --since-time="$t0" 2>/dev/null | grep -F "\"name\":\"$SET\"" | grep -c '"event":"update"' || true)
echo "measured: update calls for $SET since $t0: $upd"
[ "$upd" -ge 1 ] && pass "update: the controller log shows the update call" || fail "update: no update call in the controller log"
waitfor $(( (iv + 60) / 5 )) ready $SET && pass "update: Ready after the edit" || fail "update: not Ready after the edit"

if [ "$T" = set ]; then
  step "order: the same members listed in the reverse order is no change"
  t=$(now)
  kc -n $NS patch $KR $SET --type merge -p "$(jq -cn --arg f "$F" --argjson v "$(jv "$(revv "$B")")" '{spec: {($f): $v}}')" >/dev/null && echo "patched spec.$F to $(revv "$B")"
  # an edit of the CR may write once (the same members); what must not happen is a write at any later look
  sleep 20
  upd=$(kc -n $NS logs "$dep" --since-time="$t" 2>/dev/null | grep -F "\"name\":\"$SET\"" | grep -c '"event":"update"' || true)
  [ "$upd" -le 1 ] && pass "order: the edit itself wrote $upd time(s)" || fail "order: the edit itself wrote $upd times"
  t2=$(now)
  sleep $(( iv * 5 / 2 ))
  log=$(kc -n $NS logs "$dep" --since-time="$t2" 2>/dev/null | grep -F "\"name\":\"$SET\"" || true)
  upd=$(grep -c '"event":"update"' <<<"$log" || true); obs=$(grep -c '"event":"observe"' <<<"$log" || true)
  echo "measured: over 2.5 polls after the reorder settled: $upd update call(s), $obs look(s); Keycloak answers $(rraw "$F")"
  [ "$upd" -eq 0 ] && [ "$obs" -ge 1 ] && pass "order: a reordered list is not a difference" || fail "order: $upd update call(s), $obs look(s) after the reorder settled"
  [ "$(rfield "$F")" = "$BC" ] && ready $SET && pass "order: Keycloak still holds $B and $SET is Ready" || fail "order: after the reorder Keycloak holds '$(rfield "$F")' or the CR is not Ready"
fi

step "drift: a different value in Keycloak is repaired"
echo "setting $F=$A out of band: HTTP $(rset ".$F=$(jv "$A")") at $(now)"
[ "$(rfield "$F")" = "$AC" ] && pass "drift: Keycloak holds $A after the out-of-band change" || fail "drift: the out-of-band change did not take"
until_rval $TRIES "$F" "$BC" && pass "drift: the controller repaired Keycloak back to $B (spec.$F)" || fail "drift: Keycloak still holds '$(rfield "$F")' after 2.5 polls"
echo "setting $F=$A out of band a second time: HTTP $(rset ".$F=$(jv "$A")") at $(now)"
until_rval $TRIES "$F" "$BC" && pass "drift: repaired a second time" || fail "drift: second drift not repaired, Keycloak holds '$(rfield "$F")'"

if [ "$T" = set ]; then
  step "empty: an explicit empty list removes every member, and Keycloak omitting the empty field is not drift"
  REALM=$SET
  t=$(now)
  kc -n $NS patch $KR $SET --type merge -p "$(jq -cn --arg f "$F" '{spec: {($f): []}}')" >/dev/null && echo "patched spec.$F to []"
  until_rval $TRIES "$F" "" && pass "empty: Keycloak holds no $F" || fail "empty: Keycloak still holds '$(rfield "$F")' after 2.5 polls"
  sleep 20 # the write that emptied the list lies before the count (log times count whole seconds)
  t2=$(now)
  sleep $(( iv * 5 / 2 ))
  log=$(kc -n $NS logs "$dep" --since-time="$t2" 2>/dev/null | grep -F "\"name\":\"$SET\"" || true)
  upd=$(grep -c '"event":"update"' <<<"$log" || true); obs=$(grep -c '"event":"observe"' <<<"$log" || true)
  echo "measured: over 2.5 polls after the list was emptied: $upd update call(s), $obs look(s); Keycloak answers '$(rraw "$F")'"
  [ "$upd" -eq 0 ] && [ "$obs" -ge 1 ] && pass "empty: no update call once the list is empty (the omitted field is not a permanent difference)" || fail "empty: $upd update call(s) with the list empty: the empty list loops"
  ready $SET && pass "empty: $SET is Ready" || fail "empty: $SET is not Ready"
fi

step "unset: a CR that omits $F leaves Keycloak's value alone"
REALM=$UNSET
echo "measured: $F of a realm created without it = '$(rfield "$F")'"
echo "setting $F=$U out of band: HTTP $(rset ".$F=$(jv "$U")") at $(now)"
[ "$(rfield "$F")" = "$UC" ] && pass "unset: Keycloak holds $U after the out-of-band change" || fail "unset: the out-of-band change did not take"
sleep $(( iv * 5 / 2 ))
echo "measured: $F after 2.5 polls = '$(rfield "$F")'"
[ "$(rfield "$F")" = "$UC" ] && pass "unset: $F stayed $U across 2.5 poll intervals" || fail "unset: $F became '$(rfield "$F")'"
ready $UNSET && pass "unset: $UNSET is Ready (no drift reported on an undeclared field)" || fail "unset: $UNSET is not Ready"
# An update that DOES run (displayName edit) must not wipe it: the control that an update was sent and the field survived it.
t1=$(now)
kc -n $NS patch $KR $UNSET --type merge -p '{"spec":{"displayName":"edited"}}' >/dev/null
until_rval $TRIES displayName edited && pass "unset: control: the displayName edit reached Keycloak" || fail "unset: control: the displayName edit never reached Keycloak"
upd=$(kc -n $NS logs "$dep" --since-time="$t1" 2>/dev/null | grep -F "\"name\":\"$UNSET\"" | grep -c '"event":"update"' || true)
echo "measured: update calls for $UNSET since $t1: $upd"
[ "$upd" -ge 1 ] && pass "unset: control: the log shows the update call, so the survival below is across a real PUT" || fail "unset: control: no update call in the log"
echo "measured: $F after an update that omitted it = '$(rfield "$F")'"
[ "$(rfield "$F")" = "$UC" ] && pass "unset: $F survived an update that omitted it" || fail "unset: the update changed $F to '$(rfield "$F")'"

step "cleanup realms"
REALM=master
out=$(kc -n $NS delete $KR $SET $UNSET --ignore-not-found --wait=false 2>&1) && echo "$out" || fail "delete was rejected: $out"
waitfor 72 sh -c "[ -z \"\$(kubectl --kubeconfig $KCFG -n $NS get $KR -o name)\" ]" || kc -n $NS get $KR
for r in $SET $UNSET; do [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$r")" = 404 ] && pass "$r removed from Keycloak" || fail "$r still in Keycloak"; done
echo "SUMMARY field=$F oasgen=$OASGENV FAILS=$FAILS $(now)"
exit $FAILS
