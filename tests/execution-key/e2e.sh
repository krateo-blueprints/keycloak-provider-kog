#!/usr/bin/env bash
# CI proof of the KEY of KeycloakAuthenticationExecution (which entry of a flow an object is) on a throwaway kind cluster with a real Keycloak and
# the FULL delegation stack (snowplow + authn wired into the rest-dynamic-controller). The offline cases (run.py, wiring.py) prove the rule over
# fixtures; this proves what only a live Keycloak and snowplow can:
#   first row   Keycloak itself applies a changed priority sent to PUT .../flows/{alias}/executions; the run stops here if not
#   upgrade     objects of the previous release keep their entries (ids equal); the sub-flow (with the steps inside it) never goes DISABLED
#   prio        a changed spec.priority moves the entry IN PLACE (same id, no DELETE in the admin events)
#   id          every object's status.id is the entry it stands for; two objects of one provider in one flow own two entries
#   same-time   two objects of one provider created at the same moment: two entries, both Ready, no DELETE after the first creation
#   one-by-one  the same, one after the other
#   refuse      a priority another object holds: not Ready, status.reason names it, the entry keeps its priority; a free one is applied afterwards
#   same prio   the same priority at create: no entry, a reason on both, no create attempted; recovers when one priority is changed
#   no-priority one without priority next to one with: entries settle; the object that never had an entry is deleted without a DELETE and without hanging
#   delete      deleting one object removes its entry only
#   repair      an entry deleted by hand is created again; an object restored without status is adopted (same id)
#   hand-made   two unowned entries with one provider and priority: the lower index is taken, no third is created, the other is named
#   failclosed  the controller's cluster-wide `list` grant removed: nothing is changed until the first refused read is measured; then nothing is
#               written or deleted (the flow is compared byte for byte, admin events printed); granted again: it converges
#   ROWS=config-first runs tests/execution-key/config-first.rows.sh instead of the rows above (a step's config is written before the step is switched on).
#   way-back    after the second step of one kind is taken out, a helm upgrade to the previous release is applied and a helm upgrade to 0.32.0 is refused (append-only status fields); the ladder, the ids and the flow stay as they were
#
#   OASGEN_VERSION=1.18.0 AUTHN_VERSION=0.89.0 SNOWPLOW_VERSION=1.12.96 KC_CHART_VERSION=0.12.0 OLD_KOG_VERSION=0.33.0 tests/execution-key/e2e.sh
#
# Every credential is generated inside this script and never printed. Needs kind, kubectl, helm, jq, curl, python3, openssl, docker.
# Exit status: number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.89.0} SNOWV=${SNOWPLOW_VERSION:-1.12.96} KCCHARTV=${KC_CHART_VERSION:-0.12.0}
OLDV=${OLD_KOG_VERSION:-0.33.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-execution-key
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
REALM=execkey
PF_PID=
KD=keycloakauthenticationexecution.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-authenticationexecution-controller$'); do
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

step "kind cluster (oasgen $OASGENV, authn $AUTHNV, snowplow $SNOWV, KOG $OLDV then this checkout)"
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
# the previous release may still be being published: wait for it (up to 15 minutes), never fall back to something else
for _ in $(seq 1 30); do hm pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog --version $OLDV > $WK/pull.log 2>&1 && break; echo "waiting for keycloak-config-kog $OLDV to be published"; sleep 30; done
[ -f keycloak-config-kog-$OLDV.tgz ] && echo "keycloak-config-kog $OLDV $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt || { fail "the previous release $OLDV could not be pulled in 15 minutes"; cat $WK/pull.log; exit 1; }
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



# ------------------------------------------------------------------------------------------------------------------------------------
# the KOG chart: the previous release first, this checkout later
# ------------------------------------------------------------------------------------------------------------------------------------
only_kinds() { hm show values "$1" | python3 -c "
import sys, yaml
v = yaml.safe_load(sys.stdin)
print(' '.join('--set restDefinitions.%s.enabled=false' % k for k in v['restDefinitions'] if k not in ('authenticationexecution', 'clientdefaultclientscope', 'clientoptionalclientscope', 'serviceaccountrolemapping', 'userrealmrolemapping')))"; }
kog() { # kog TGZ: install or upgrade the KOG chart (the authenticationexecution kind and the four others whose create looks something up first)
  hm upgrade --install keycloak-config-kog "$1" -n $NS --reset-values $(only_kinds "$1") \
    --set keycloak.baseUrl=${KOG_BASEURL:-$KC_URL} --set auth.externalSecret.tokenEndpoint=$KC_URL/realms/master/protocol/openid-connect/token \
    --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k.log 2>&1 \
    && pass "keycloak-config-kog $2" || { fail "KOG chart $2"; tail -20 $WK/k.log; exit 1; }
  waitfor 120 kc -n $NS get secret keycloak-admin-token || { fail "no admin token Secret"; exit 1; }
  waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready ($2)" || { fail "RDs not Ready ($2)"; kc -n $NS get restdefinitions; exit 1; }
  for r in authenticationexecutions clientdefaultclientscopes clientoptionalclientscopes serviceaccountrolemappings userrealmrolemappings; do waitfor 60 kc get crd keycloak$r.keycloak.ogen.krateo.io || { fail "CRD $r missing"; exit 1; }; done
}
if [ "${ROWS:-key}" = config-first ]; then
step "a recording proxy in front of Keycloak for the admin calls of the KOG release (method, path without query, status, time; no bodies, no headers)"
kc -n keycloak-system apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: kcproxy
data:
  proxy.py: |
    import http.server, json, os, re, time, urllib.request, urllib.error
    UP = os.environ["UP"]
    FAIL = {"mode": "off"}
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"
        def log_message(self, *a):
            pass
        def reply(self, s, data, ct="application/json"):
            self.send_response(s); self.send_header("Content-Type", ct); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
        def handle_any(self):
            n = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(n) if n else b""
            if self.path == "/__ping":
                return self.reply(200, b"ok", "text/plain")
            if self.path.startswith("/__fail/"):
                FAIL["mode"] = self.path.split("/")[-1]
                return self.reply(200, json.dumps(FAIL).encode())
            t = int(time.time() * 1000)
            inj = FAIL["mode"] == "post" and self.command == "POST" and re.search(r"/authentication/executions/[^/]+/config$", self.path) is not None
            inj = inj or (FAIL["mode"] == "put" and self.command == "PUT" and re.search(r"/authentication/config/[^/]+$", self.path) is not None)
            if inj:
                status, data = 500, b'{"error":"injected"}'
            else:
                rq = urllib.request.Request(UP + self.path, data=body if n else None, method=self.command)
                for h in ("Authorization", "Content-Type", "Accept"):
                    if self.headers.get(h):
                        rq.add_header(h, self.headers[h])
                try:
                    with urllib.request.urlopen(rq, timeout=60) as r:
                        status, data = r.status, r.read()
                except urllib.error.HTTPError as e:
                    status, data = e.code, e.read()
            print(json.dumps({"t": t, "m": self.command, "p": self.path.split("?")[0], "s": status, "inj": inj}), flush=True)
            self.reply(status, data)
        do_GET = do_POST = do_PUT = do_DELETE = handle_any
    http.server.ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kcproxy
spec:
  selector:
    matchLabels:
      app: kcproxy
  template:
    metadata:
      labels:
        app: kcproxy
    spec:
      containers:
        - name: proxy
          image: python:3.12-alpine
          command:
            - python3
            - /app/proxy.py
          env:
            - name: UP
              value: http://keycloak-service.keycloak-system.svc.cluster.local:8080
          ports:
            - containerPort: 8080
          volumeMounts:
            - name: app
              mountPath: /app
      volumes:
        - name: app
          configMap:
            name: kcproxy
---
apiVersion: v1
kind: Service
metadata:
  name: kcproxy
spec:
  selector:
    app: kcproxy
  ports:
    - port: 8080
      targetPort: 8080
YAML
waitfor 60 kc -n keycloak-system wait --for=condition=Available deploy/kcproxy --timeout=5s && pass "the recording proxy is up" || { fail "proxy not up"; kc -n keycloak-system get pods; exit 1; }
KOG_BASEURL=http://kcproxy.keycloak-system.svc.cluster.local:8080
fi
step "keycloak-config-kog $OLDV (the previous release)"
kog ./keycloak-config-kog-$OLDV.tgz $OLDV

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

step "configurations (one per kind)"
for k in AuthenticationExecution ClientDefaultClientScope ClientOptionalClientScope ServiceAccountRoleMapping UserRealmRoleMapping; do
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

# ------------------------------------------------------------------------------------------------------------------------------------
# helpers
# ------------------------------------------------------------------------------------------------------------------------------------
kcurl() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"; }
poll() { until_cmd "$1" 5 "${@:2}"; }
G=keycloak.ogen.krateo.io
P=conditional-user-attribute
mkdir -p $OUT/rows
step "a realm with admin events"
kcurl POST "" -d "{\"realm\":\"$REALM\",\"enabled\":true,\"adminEventsEnabled\":true,\"adminEventsDetailsEnabled\":true}" -o /dev/null
api GET "" | jq -e '.adminEventsEnabled == true' >/dev/null && pass "admin events are on in the realm" || fail "admin events are not on"
mkflow() { api POST /authentication/flows -d "{\"alias\":\"$1\",\"providerId\":\"basic-flow\",\"topLevel\":true,\"builtIn\":false}" -o /dev/null; }
listing() { api GET "/authentication/flows/$1/executions"; }
ents() { listing "$1" | jq -c "[.[] | select(.providerId == \"$P\" and (.level // 0) == 0)]"; }
entat() { ents "$1" | jq -r --argjson p "$2" '[.[] | select(.priority == $p)][0].id // empty'; }          # entat FLOW PRIORITY -> id
nent() { ents "$1" | jq 'length'; }
# the attribute name of the config of the step at a priority, read from the listing (the entry's authenticationConfig), never from GET executions/{id}
attr_of() { local c; c=$(ents "$1" | jq -r --argjson p "$2" '[.[] | select(.priority == $p)][0].authenticationConfig // empty'); [ -z "$c" ] && { echo noconfig; return; }; api GET "/authentication/config/$c" | jq -r '.config.attribute_name // "unset"'; }
admin_events() { api GET "/admin-events?max=1000" | jq -c '[.[] | {t: .time, op: .operationType, rt: .resourceType, p: .resourcePath}]'; }
deletes() { api GET "/admin-events?operationTypes=DELETE&resourceTypes=AUTH_EXECUTION&max=1000" | jq 'length'; }
stid() { kc -n $NS get $KD "$1" -o jsonpath='{.status.id}' 2>/dev/null; }
reason() { kc -n $NS get $KD "$1" -o jsonpath='{.status.reason}' 2>/dev/null; }
msg() { kc -n $NS get $KD "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null; echo; }
rdy() { ready $KD "$1"; }
all_ready() { local n; for n in "$@"; do rdy "$n" || return 1; done; }
objstate() { # one line per execution object: name, ready, id, reason, pending annotation, being deleted, with lastTransitionTime of Ready
  kc -n $NS get $KD -o json | jq -c '.items[] | {n: .metadata.name, id: .status.id, prio: .status.priority, cfg: .status.configured, reason: .status.reason,
    pending: (.metadata.annotations["krateo.io/external-create-pending"] // null), succeeded: (.metadata.annotations["krateo.io/external-create-succeeded"] // null), failed: (.metadata.annotations["krateo.io/external-create-failed"] // null), del: .metadata.deletionTimestamp,
    ready: ([.status.conditions[]? | select(.type == "Ready") | {s: .status, r: .reason, t: .lastTransitionTime, m: ((.message // "") | .[0:160])}][0])}'
}
dump() { # dump ROW: the objects with their conditions, the admin events and Keycloak's log of the last minutes, kept for the row
  objstate > $OUT/rows/$1-objects.jsonl 2>&1
  admin_events > $OUT/rows/$1-admin-events.json 2>&1
  kc -n keycloak-system logs keycloak-0 --since=20m 2>&1 | tail -400 > $OUT/rows/$1-keycloak.log
}
obj() { # obj NAME FLOW PRIORITY ATTR: a conditional-user-attribute step with a config that says which object it is; no priority when PRIORITY is "-"
  cat <<YAML
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: $2
  provider: $P
  requirement: REQUIRED
$([ "$3" != - ] && echo "  priority: $3")
  configAlias: $1-config
  config:
    attribute_name: "$4"
    attribute_expected_value: "x"
    not: "false"
YAML
}
apply() { kc apply -f - >/dev/null; }
controller_log() { local d; for d in $(kc -n $NS get deploy -o name | grep -E -- '-controller$'); do kc -n $NS logs "$d" --tail=-1 2>&1 | sed "s|^|$(basename $d) |"; done; }

# ------------------------------------------------------------------------------------------------------------------------------------
if [ "${ROWS:-key}" = config-first ]; then
  . "$HERE/config-first.rows.sh"
  echo; echo "SUMMARY keycloak=$KCVER fails=$FAILS"; exit $FAILS
fi

# ------------------------------------------------------------------------------------------------------------------------------------
step "first row. Keycloak $KCVER applies a changed priority sent to PUT .../flows/{alias}/executions (no KOG involved); the run stops here if not"
mkflow row1
api POST "/authentication/flows/row1/executions/execution" -d "{\"provider\":\"$P\",\"priority\":10}" -o /dev/null
R1ID=$(entat row1 10)
R1BODY=$(listing row1 | jq -c --arg i "$R1ID" '[.[] | select(.id == $i)][0] | .priority = 30')
api PUT "/authentication/flows/row1/executions" -d "$R1BODY" -o /dev/null
[ -n "$R1ID" ] && [ "$(entat row1 30)" = "$R1ID" ] && pass "first row: the PUT moved the entry in place (same id, priority 30)" || { fail "first row: the PUT did not take the priority (entry now: $(ents row1 | jq -c 'map({id, priority})'))"; echo "SUMMARY keycloak=$KCVER fails=$FAILS (stopped at the first row)"; exit $FAILS; }

# ------------------------------------------------------------------------------------------------------------------------------------
step "old-1. the previous release ($OLDV): a ladder (the steps INSIDE the sub-flow that waits for them)"
mkflow up1
api POST "/authentication/flows/up1/executions/flow" -d '{"alias":"up1-blk","type":"basic-flow"}' -o /dev/null
obj u-a up1-blk 10 ua | apply
cat <<YAML | apply
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: u-b
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: up1-blk
  provider: conditional-user-role
  requirement: REQUIRED
  priority: 20
  configAlias: u-b-config
  config:
    condUserRole: "demo-role"
    negate: "false"
---
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: u-blk
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: up1
  subFlow: true
  alias: up1-blk
  requirement: CONDITIONAL
  priority: 30
  waitFor:
    executions: 2
    configured: 2
YAML
blkreq() { listing up1 | jq -r '[.[] | select(.displayName == "up1-blk")][0].requirement // "absent"'; }
poll 60 all_ready u-a u-b u-blk && pass "previous release: the ladder is Ready" || { fail "previous release: ladder not Ready"; objstate; }
[ "$(blkreq)" = CONDITIONAL ] && pass "previous release: the sub-flow is on" || fail "previous release: sub-flow is $(blkreq)"
UP_IDS_BEFORE=$(kc -n $NS get $KD u-a u-b u-blk -o json | jq -c '[.items[] | {n: .metadata.name, id: .status.id, p: .status.priority}] | sort_by(.n)')
echo "ids before the upgrade: $UP_IDS_BEFORE"

# ------------------------------------------------------------------------------------------------------------------------------------
step "upgrade-2. this checkout: ids equal, the sub-flow never goes DISABLED"
rm -f $WK/stop; : > $WK/blk.samples
( while [ ! -e $WK/stop ]; do echo "$(date -u +%H:%M:%S) $(blkreq)" >> $WK/blk.samples; sleep 2; done ) & SAMPLER=$!
kog $WK/pull/keycloak-config-kog-0.0.0-ci.tgz 0.0.0-ci
poll 120 all_ready u-a u-b u-blk && pass "upgrade: the ladder is Ready again" || { fail "upgrade: ladder not Ready"; objstate; }
UP_IDS_AFTER=$(kc -n $NS get $KD u-a u-b u-blk -o json | jq -c '[.items[] | {n: .metadata.name, id: .status.id, p: .status.priority}] | sort_by(.n)')
echo "ids after the upgrade:  $UP_IDS_AFTER"
[ "$UP_IDS_BEFORE" = "$UP_IDS_AFTER" ] && pass "upgrade: every object keeps its entry (ids equal before and after)" || fail "upgrade: ids changed"
for _ in $(seq 1 40); do [ "$(wc -l < $WK/blk.samples)" -ge 20 ] && break; sleep 3; done
touch $WK/stop; wait $SAMPLER 2>/dev/null
echo "sub-flow requirement samples: $(wc -l < $WK/blk.samples), distinct values: $(awk '{print $2}' $WK/blk.samples | sort | uniq -c | tr '\n' ' ')"
grep -q DISABLED $WK/blk.samples && fail "upgrade: the sub-flow went DISABLED during the upgrade" || pass "upgrade: the sub-flow stayed on during the whole upgrade ($(wc -l < $WK/blk.samples) samples)"
[ "$(wc -l < $WK/blk.samples)" -ge 20 ] || fail "upgrade: too few samples to say anything"
dump upgrade

# ------------------------------------------------------------------------------------------------------------------------------------
step "same-time. two objects of one provider in one flow created at the same moment"
mkflow k1; D0=$(deletes)
{ obj k1-a k1 10 a1; echo ---; obj k1-b k1 20 b1; } | apply
poll 60 all_ready k1-a k1-b && pass "same-time: both Ready" || { fail "same-time: not both Ready"; msg k1-a; msg k1-b; }
[ "$(nent k1)" = 2 ] && [ "$(attr_of k1 10)" = a1 ] && [ "$(attr_of k1 20)" = b1 ] && pass "same-time: two entries, each with its own config" || fail "same-time: entries=$(nent k1) a=$(attr_of k1 10) b=$(attr_of k1 20)"
[ "$(stid k1-a)" = "$(entat k1 10)" ] && [ "$(stid k1-b)" = "$(entat k1 20)" ] && pass "id: each object's status.id is its own entry" || fail "id: status.id of k1"
[ -z "$(reason k1-a)" ] && [ -z "$(reason k1-b)" ] && pass "same-time: status.reason is empty for both" || fail "same-time: reasons [$(reason k1-a)] [$(reason k1-b)]"
sleep 60
[ "$(deletes)" = "$D0" ] && pass "same-time: no DELETE after the first creation ($D0 before, $(deletes) after a minute)" || fail "same-time: entries were deleted ($D0 -> $(deletes))"
[ "$(nent k1)" = 2 ] && pass "same-time: still two entries" || fail "same-time: entries=$(nent k1)"
dump same-time

step "one-by-one. the same, one after the other"
mkflow k2
obj k2-a k2 10 a2 | apply; poll 60 all_ready k2-a || fail "one-by-one: a not Ready"
obj k2-b k2 20 b2 | apply; poll 60 all_ready k2-b || fail "one-by-one: b not Ready"
[ "$(nent k2)" = 2 ] && [ "$(attr_of k2 10)" = a2 ] && [ "$(attr_of k2 20)" = b2 ] && pass "one-by-one: b made its own entry and left a's alone" || fail "one-by-one: entries=$(nent k2) a=$(attr_of k2 10) b=$(attr_of k2 20)"
dump one-by-one

# ------------------------------------------------------------------------------------------------------------------------------------
step "prio. a changed priority moves the entry in place (Keycloak $KCVER)"
ID=$(entat k1 10); D1=$(deletes)
kc -n $NS patch $KD k1-a --type merge -p '{"spec":{"priority":30}}' >/dev/null
moved() { [ "$(entat k1 30)" = "$ID" ]; }
poll 40 moved && pass "prio: the entry kept its id and now has priority 30" || fail "prio: entat 30 = $(entat k1 30), wanted $ID"
poll 40 all_ready k1-a && pass "prio: Ready" || fail "prio: k1-a not Ready"
[ "$(deletes)" = "$D1" ] && pass "prio: no DELETE for the move (in place)" || fail "prio: $D1 -> $(deletes) deletes"
[ "$(stid k1-a)" = "$ID" ] && [ "$(attr_of k1 30)" = a1 ] && pass "prio: status.id and the config stayed" || fail "prio: status.id=$(stid k1-a) attr=$(attr_of k1 30)"
dump prio

step "refuse. a priority another object holds"
kc -n $NS patch $KD k1-b --type merge -p '{"spec":{"priority":30}}' >/dev/null
holds() { rdy k1-b && return 1; case "$(reason k1-b)" in *k1-a*) return 0;; *) return 1;; esac; }
poll 24 holds && pass "refuse: k1-b is not Ready and status.reason names k1-a" || fail "refuse: k1-b ready=$(rdy k1-b && echo yes || echo no) reason=[$(reason k1-b)]"
echo "MEASURED refuse reason: $(reason k1-b)"
[ "$(entat k1 20)" = "$(stid k1-b)" ] && [ -n "$(entat k1 20)" ] && pass "refuse: b keeps priority 20 (the entry did not move to 30)" || fail "refuse: k1-b moved"
[ "$(nent k1)" = 2 ] && pass "refuse: still two entries" || fail "refuse: entries=$(nent k1)"
objstate | grep k1-b | sed 's/^/MEASURED refuse /'
dump refuse
kc -n $NS patch $KD k1-b --type merge -p '{"spec":{"priority":40}}' >/dev/null
mv40() { [ -n "$(entat k1 40)" ]; }
poll 40 mv40 && poll 40 all_ready k1-b && pass "refuse: a free priority afterwards is applied (b is at 40, Ready)" || fail "refuse: b did not move to 40"
[ -z "$(reason k1-b)" ] && pass "refuse: status.reason is cleared again" || fail "refuse: reason stays [$(reason k1-b)]"

step "same priority at create. no third entry, and it recovers"
mkflow k3; D3=$(deletes)
{ obj k3-a k3 10 a3; echo ---; obj k3-b k3 10 b3; } | apply
sleep 60
echo "MEASURED same-priority reasons: a=[$(reason k3-a)] b=[$(reason k3-b)]"
objstate | grep k3- | sed 's/^/MEASURED same-priority /'
[ "$(nent k3)" = 0 ] && pass "same priority: no entry for two objects that claim one slot" || fail "same priority: $(nent k3) entries"
[ -n "$(reason k3-a)" ] && [ -n "$(reason k3-b)" ] && pass "same priority: both objects say why in status.reason" || fail "same priority: reasons empty"
kc -n $NS get $KD k3-a k3-b -o json | jq -e '[.items[] | .metadata.annotations["krateo.io/external-create-pending"]] | all(. == null)' >/dev/null && pass "same priority: no create was attempted (no external-create-pending)" || fail "same priority: an external-create-pending is set"
dump same-priority
kc -n $NS patch $KD k3-b --type merge -p '{"spec":{"priority":20}}' >/dev/null
poll 60 all_ready k3-a k3-b && [ "$(nent k3)" = 2 ] && pass "same priority: b given its own priority, both Ready, two entries" || fail "same priority: not converged ($(nent k3) entries)"
[ -z "$(reason k3-a)" ] && [ -z "$(reason k3-b)" ] && pass "same priority: reasons cleared" || fail "same priority: reasons [$(reason k3-a)] [$(reason k3-b)]"

# ------------------------------------------------------------------------------------------------------------------------------------
step "no-priority. one without a priority next to one with: the entries settle (over four samples) and the object that never had an entry can be deleted"
mkflow k6; D6=$(deletes)
{ obj k6-a k6 - a6; echo ---; obj k6-b k6 20 b6; } | apply
C1=; for i in 1 2 3 4; do sleep 45; C1="$C1 $(nent k6)"; done
echo "MEASURED no-priority: entries over four samples:$C1"
[ "$(nent k6)" = 1 ] && [ "$(echo $C1 | tr ' ' '\n' | sort -u | wc -l)" = 1 ] && pass "no-priority: the entries settled at one (no new step at every pass)" || fail "no-priority: entries keep changing:$C1"
echo "MEASURED no-priority reason: $(reason k6-a)"
[ -n "$(reason k6-a)" ] && ! rdy k6-a && pass "no-priority: k6-a is held, with status.reason" || fail "no-priority: k6-a ready=$(rdy k6-a && echo yes || echo no) reason=[$(reason k6-a)]"
kc -n $NS delete $KD k6-a --wait=false >/dev/null
gone6() { ! kc -n $NS get $KD k6-a >/dev/null 2>&1; }
T0=$(date +%s); poll 36 gone6 && pass "no-priority: the object that never had an entry was deleted in $(( $(date +%s) - T0 )) s" || { fail "no-priority: k6-a hangs in deletion"; objstate | grep k6-a; }
[ "$(deletes)" = "$D6" ] && pass "no-priority: no DELETE of a step for it" || fail "no-priority: deletes $D6 -> $(deletes)"
[ "$(nent k6)" = 1 ] && rdy k6-b && pass "no-priority: the other object's step and Ready are untouched" || fail "no-priority: k6-b disturbed"
dump no-priority

step "delete. one object takes only its own entry"
B2=$(entat k2 20)
kc -n $NS delete $KD k2-a --wait=true --timeout=180s >/dev/null 2>&1
[ -z "$(entat k2 10)" ] && [ "$(entat k2 20)" = "$B2" ] && [ "$(attr_of k2 20)" = b2 ] && pass "delete: a's entry is gone, b's entry and config stay" || fail "delete: a=$(entat k2 10) b=$(entat k2 20) attr=$(attr_of k2 20)"
rdy k2-b && pass "delete: b is still Ready" || fail "delete: b not Ready"
dump delete

step "repair. an entry deleted by hand; an object restored without status"
api DELETE "/authentication/executions/$B2" -o /dev/null
newb() { [ -n "$(entat k2 20)" ] && [ "$(entat k2 20)" != "$B2" ]; }
poll 60 newb && pass "repair: the entry is created again" || fail "repair: no entry after the delete by hand"
poll 40 all_ready k2-b && [ "$(attr_of k2 20)" = b2 ] && [ "$(stid k2-b)" = "$(entat k2 20)" ] && pass "repair: Ready, config attached, status.id is the new entry" || fail "repair: k2-b state: attr=$(attr_of k2 20) id=$(stid k2-b) entry=$(entat k2 20)"
B2=$(entat k2 20)
kc -n $NS annotate $KD k2-b krateo.io/deletion-policy=orphan --overwrite >/dev/null
kc -n $NS delete $KD k2-b --wait=true --timeout=180s >/dev/null 2>&1
[ "$(entat k2 20)" = "$B2" ] && pass "repair: the orphaned entry stays when the object is deleted" || fail "repair: entry lost"
obj k2-b k2 20 b2 | apply
poll 60 all_ready k2-b && [ "$(stid k2-b)" = "$B2" ] && [ "$(nent k2)" = 1 ] && pass "repair: the new object without status adopts the entry (id equal, no second entry)" || fail "repair: restored object id=$(stid k2-b) entries=$(nent k2)"
dump repair

step "hand-made. two unowned entries with one provider and priority"
mkflow k4
api POST "/authentication/flows/k4/executions/execution" -d "{\"provider\":\"$P\",\"priority\":10}" -o /dev/null
api POST "/authentication/flows/k4/executions/execution" -d "{\"provider\":\"$P\",\"priority\":10}" -o /dev/null
FIRST=$(ents k4 | jq -r 'sort_by(.index) | .[0].id')
[ "$(nent k4)" = 2 ] && pass "hand-made: two entries made by hand" || fail "hand-made: entries=$(nent k4)"
obj k4-a k4 10 a4 | apply
poll 60 all_ready k4-a; sleep 30
[ "$(stid k4-a)" = "$FIRST" ] && pass "hand-made: the object stands for the lower index" || fail "hand-made: status.id=$(stid k4-a) first=$FIRST"
[ "$(nent k4)" = 2 ] && pass "hand-made: no third entry was created, none was deleted" || fail "hand-made: entries=$(nent k4)"
echo "MEASURED hand-made reason: $(reason k4-a)"
dump hand-made

# ------------------------------------------------------------------------------------------------------------------------------------
step "failclosed. the controller's cluster-wide list grant removed (every change waits for the first REFUSED read)"
mkflow k5
obj k5-a k5 10 a5 | apply; obj k5-c k5 20 c5 | apply; poll 60 all_ready k5-a k5-c || fail "failclosed: k5-a and k5-c not Ready first"
A5=$(entat k5 10); C5=$(entat k5 20)
S0=$(listing k5 | jq -S -c .)
echo "MEASURED failclosed flow before: $(echo "$S0" | jq -c 'map({id: .id, p: .priority, r: .requirement})')"
EV0=$(admin_events | jq 'length')
CRB=$NS-keycloak-config-kog-authenticationexecution-list-executions
kc get clusterrolebinding $CRB >/dev/null 2>&1 && pass "failclosed: the grant exists ($CRB)" || fail "failclosed: no grant named $CRB"
T0=$(date +%s); kc delete clusterrolebinding $CRB >/dev/null
refused() { kc -n $NS get $KD k5-a -o json | jq -e '[.status.conditions[]? | select((.message // "") | test("observe failed|jq runtime"))] | length > 0' >/dev/null; }
for i in $(seq 1 60); do kc -n $NS annotate $KD k5-a poke="$i" --overwrite >/dev/null 2>&1; refused && break; sleep 5; done
refused && { echo "MEASURED failclosed: the first refused read was seen $(( $(date +%s) - T0 )) s after the grant was removed"; pass "failclosed: a refused read was measured"; } || fail "failclosed: no refused read within 5 minutes"
S1=$(listing k5 | jq -S -c .); [ "$S0" = "$S1" ] && pass "failclosed: the flow is unchanged when the first refusal is measured" || fail "failclosed: the flow changed BEFORE the refusal was measured"
# while the list is refused: a spec change of an object that has its entry (priority and requirement), a new object, and the delete of two others
kc -n $NS patch $KD k5-a --type merge -p '{"spec":{"priority":15,"requirement":"ALTERNATIVE"}}' >/dev/null
obj k5-b k5 30 b5 | apply
kc -n $NS delete $KD k5-c --wait=false >/dev/null
kc -n $NS delete $KD k5-a --wait=false >/dev/null
sleep 200   # longer than the 3-minute poll: every object is observed, updated or deleted at least once more while the list is refused
S2=$(listing k5 | jq -S -c .)
[ "$S0" = "$S2" ] && pass "failclosed: nothing was written or deleted in Keycloak while the list was refused (flow identical byte for byte)" || { fail "failclosed: the flow changed while the list was refused"; echo "MEASURED failclosed flow after: $(echo "$S2" | jq -c 'map({id: .id, p: .priority, r: .requirement})')"; }
EVR=$(admin_events | jq -c --argjson n $EV0 '.[0:(length - $n)] | map(select(.rt == "AUTH_EXECUTION" or .rt == "AUTHENTICATOR_CONFIG" or .rt == "AUTH_FLOW") | {op, rt, p})')
echo "MEASURED failclosed admin events of executions, configs and flows during the whole refusal: $EVR"
[ "$EVR" = "[]" ] && pass "failclosed: no CREATE, UPDATE or DELETE of an execution, config or flow in the admin events during the whole refusal" || fail "failclosed: admin events during the refusal: $EVR"
kc -n $NS get $KD k5-a k5-c >/dev/null 2>&1 && pass "failclosed: the deletes wait (k5-a and k5-c are still there)" || fail "failclosed: an object was removed without the list"
[ "$(nent k5)" = 2 ] && [ "$(entat k5 10)" = "$A5" ] && [ "$(entat k5 20)" = "$C5" ] && pass "failclosed: both entries untouched, no entry for k5-b" || fail "failclosed: entries=$(nent k5) entry10=$(entat k5 10) entry20=$(entat k5 20)"
echo "MEASURED failclosed message: $(msg k5-b)"
dump failclosed
kog $WK/pull/keycloak-config-kog-0.0.0-ci.tgz 0.0.0-ci
kc get clusterrolebinding $CRB >/dev/null 2>&1 && pass "failclosed: the grant is back" || fail "failclosed: grant not back"
b5() { [ -n "$(entat k5 30)" ]; }
poll 120 b5 && poll 60 all_ready k5-b && pass "failclosed: granted again, k5-b creates its entry and is Ready" || fail "failclosed: k5-b did not converge ($(msg k5-b))"
gone5() { ! kc -n $NS get $KD k5-a >/dev/null 2>&1 && ! kc -n $NS get $KD k5-c >/dev/null 2>&1; }
poll 60 gone5 && [ -z "$(entat k5 10)" ] && [ -z "$(entat k5 15)" ] && [ -z "$(entat k5 20)" ] && [ "$(nent k5)" = 1 ] && pass "failclosed: granted again, both deletes completed and took only their own entries (one entry left, k5-b's)" || fail "failclosed: deletes: entries now $(ents k5 | jq -c 'map(.priority)')"

# ------------------------------------------------------------------------------------------------------------------------------------
step "way-back. a helm upgrade to the previous release ($OLDV) is applied, to 0.32.0 it is refused; the second step of one kind is taken out first"
for n in k1-a k1-b k3-a k3-b k4-a k5-b k6-b; do kc -n $NS delete $KD $n --wait=true --timeout=180s >/dev/null 2>&1; done
echo "MEASURED way-back: left before going back: $(kc -n $NS get $KD -o name | tr '\n' ' ')"
FL0=$(listing up1-blk | jq -S -c .)
hm pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog --version 0.32.0 -d $WK/pull >/dev/null 2>&1 || fail "way-back: 0.32.0 could not be pulled"
wb() { # wb VERSION TGZ applied|refused: a helm upgrade whose exit status is measured; the ladder, the ids and the flow stay as they were
  hm upgrade --install keycloak-config-kog "$2" -n $NS --reset-values $(only_kinds "$2") \
    --set keycloak.baseUrl=${KOG_BASEURL:-$KC_URL} --set auth.externalSecret.tokenEndpoint=$KC_URL/realms/master/protocol/openid-connect/token \
    --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/wb.log 2>&1; local rc=$?
  echo "MEASURED way-back $1: helm exit $rc: $(tail -3 $WK/wb.log | tr '\n' ' ' | cut -c1-400)"
  echo "MEASURED way-back $1: release $(hm status keycloak-config-kog -n $NS -o json | jq -c '{status: .info.status, version: .version}')"
  if [ "$3" = applied ]; then
    [ $rc = 0 ] && pass "way-back $1: the helm upgrade is APPLIED" || fail "way-back $1: the helm upgrade exit $rc, expected applied"
    waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "way-back $1: every RestDefinition Ready" || fail "way-back $1: RDs not Ready"
  else
    [ $rc != 0 ] && grep -q "append-only" $WK/wb.log && pass "way-back $1: the helm upgrade is REFUSED (append-only status fields)" || fail "way-back $1: exit $rc, expected refused"
  fi
  poll 120 all_ready u-a u-b u-blk && pass "way-back $1: the ladder is Ready" || { fail "way-back $1: ladder not Ready"; objstate; }
  [ "$UP_IDS_BEFORE" = "$(kc -n $NS get $KD u-a u-b u-blk -o json | jq -c '[.items[] | {n: .metadata.name, id: .status.id, p: .status.priority}] | sort_by(.n)')" ] && pass "way-back $1: ids equal to the ones before the upgrade" || fail "way-back $1: ids changed"
  [ "$FL0" = "$(listing up1-blk | jq -S -c .)" ] && pass "way-back $1: the flow is unchanged" || fail "way-back $1: the flow changed"
}
wb $OLDV ./keycloak-config-kog-$OLDV.tgz applied
wb 0.32.0 $WK/pull/keycloak-config-kog-0.32.0.tgz refused
dump way-back

echo
echo "SUMMARY keycloak=$KCVER fails=$FAILS"
exit $FAILS
