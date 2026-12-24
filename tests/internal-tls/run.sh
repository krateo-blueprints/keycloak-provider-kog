#!/usr/bin/env bash
# End-to-end test of "TLS for internal connections" (auth.externalSecret.caProvider and keycloak.caSecretRef) of the chart.
# Runs on ONE disposable machine with kind and Docker; nothing from outside comes in and no secret is printed.
#
#   run.sh <chart-dir>      chart-dir: the unpacked chart (the directory with Chart.yaml)
#
# WHAT IS REAL: External Secrets (the published chart), a Keycloak server with a certificate of an own CA, and the manifests of
# templates/externalsecret.yaml as `helm template` renders them from this chart (the same file, nothing rewritten by hand).
# WHAT IS NOT IN IT: snowplow and the generated controllers (no oasgen, no RestDefinition CRDs). The endpoint Secret is checked
# for what snowplow reads from it, and a client is created with the CA taken out of it, but snowplow itself does not run here.
# Results: $OUT (default /tmp/out). Exit 1 when a check failed.
set -uo pipefail
CHART=${1:?chart dir}
KIND=v0.33.0;    KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
NODE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
KUBECTL=v1.37.0; KUBECTL_SHA=6129359f4e1f3848a5572ccb0b26cf28b8ca08cef38c95a765b2f64a2c961a2f
HELM=v3.22.2;    HELM_SHA=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
ESO_CHART=2.15.0; ESO_RELEASE=eso
ESO_DEPLOY=$ESO_RELEASE-external-secrets      # the chart names its Deployment <release>-external-secrets
KC_IMAGE=quay.io/keycloak/keycloak:26.8.3     # the version the Keycloak chart ships
OUT=${OUT:-/tmp/out}; W=$(mktemp -d); mkdir -p "$OUT"; chmod 700 "$W"
export KUBECONFIG=$W/kubeconfig HELM_CONFIG_HOME=$W/h/c HELM_CACHE_HOME=$W/h/ca HELM_DATA_HOME=$W/h/d
KCNS=kc; NS=kog; REL=kog; CERTS=certs        # Keycloak namespace, release namespace, the namespace of the public CA Secret
HOST=keycloak.$KCNS.svc.cluster.local
FAILS=0
now() { date +%s; }
step() { printf '\n== %s  %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
die()  { bad "$*"; finish; }
k() { kubectl "$@"; }
D() { sudo docker "$@"; }
waitfor() { local t=$1; shift; local e=$(( $(now)+t )); while [ "$(now)" -lt "$e" ]; do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
finish() {
  { k get externalsecret,secretstore,pods -A -o wide; k get events -A --sort-by=.lastTimestamp | tail -60; } >"$OUT/cluster.txt" 2>&1
  { k -n eso get deploy; k -n eso logs deploy/$ESO_DEPLOY --tail=400; } >"$OUT/eso.log" 2>&1
  echo; echo "RESULT: $([ "$FAILS" = 0 ] && echo PASSED || echo "FAILED ($FAILS)")"; exit $([ "$FAILS" = 0 ] && echo 0 || echo 1)
}
secdata() { k -n "$1" get secret "$2" -o json 2>/dev/null | jq -r --arg k "$3" '.data[$k] // empty'; }   # base64 as the API holds it

step "tools"
export DEBIAN_FRONTEND=noninteractive
sudo apt-get -qq update >/dev/null 2>&1; sudo apt-get -qq install -y docker.io jq openssl curl >/dev/null 2>&1; sudo systemctl start docker
get() { curl -fsSL --retry 3 "$1" -o "$2" && echo "$3  $2" | sha256sum -c - >/dev/null || return 1; }
get "https://github.com/kubernetes-sigs/kind/releases/download/$KIND/kind-linux-amd64" "$W/kind" $KIND_SHA || die "kind download"
get "https://dl.k8s.io/release/$KUBECTL/bin/linux/amd64/kubectl" "$W/kubectl" $KUBECTL_SHA 2>/dev/null || {
  echo "NOTE dl.k8s.io not reachable: kubectl taken from the node image"
  D pull -q "$NODE" >/dev/null && D create --name kubectl-src "$NODE" >/dev/null && D cp kubectl-src:/usr/bin/kubectl "$W/kubectl" && D rm kubectl-src >/dev/null && sudo chown "$USER" "$W/kubectl" || die "kubectl"; }
get "https://get.helm.sh/helm-$HELM-linux-amd64.tar.gz" "$W/helm.tgz" $HELM_SHA || die "helm download"
tar xzf "$W/helm.tgz" -C "$W"; sudo install -m755 "$W/kind" "$W/kubectl" "$W/linux-amd64/helm" /usr/local/bin/
kind() { sudo -E env "PATH=$PATH" /usr/local/bin/kind "$@"; }
kind create cluster --name tls --image "$NODE" --kubeconfig "$KUBECONFIG" --wait 240s >"$W/kind.log" 2>&1 || { tail -20 "$W/kind.log"; die "kind"; }
sudo chown "$USER" "$KUBECONFIG"; ok "kind cluster up"

step "External Secrets $ESO_CHART"
helm install $ESO_RELEASE oci://ghcr.io/external-secrets/charts/external-secrets --version "$ESO_CHART" -n eso --create-namespace --set installCRDs=true --wait --timeout 5m >"$W/eso.txt" 2>&1 || { tail -20 "$W/eso.txt"; die "ESO install"; }
ok "External Secrets installed"

step "two CAs and a server certificate of the first"
mkca() { # name
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/$1.key" -out "$W/$1.crt" -days 2 -subj "/CN=test-ca-$1" >/dev/null 2>&1; }
mksrv() { # ca name
  openssl req -newkey rsa:2048 -nodes -keyout "$W/$2.key" -out "$W/$2.csr" -subj "/CN=$HOST" >/dev/null 2>&1
  printf 'subjectAltName=DNS:%s,DNS:localhost\n' "$HOST" >"$W/$2.ext"
  openssl x509 -req -in "$W/$2.csr" -CA "$W/$1.crt" -CAkey "$W/$1.key" -CAcreateserial -out "$W/$2.crt" -days 1 -extfile "$W/$2.ext" >/dev/null 2>&1; }
mkca ca1; mkca ca2; mksrv ca1 srv1; mksrv ca2 srv2; ok "CAs and certificates made"

step "Keycloak with a certificate of the first CA (https only)"
k create ns $KCNS >/dev/null; k create ns $NS >/dev/null; k create ns $CERTS >/dev/null
k -n $KCNS create secret tls kc-tls --cert="$W/srv1.crt" --key="$W/srv1.key" >/dev/null
# printf, not a redirect of the command's own output: a trailing newline in a Secret file becomes part of the value
printf '%s' "$(openssl rand -hex 16)" >"$W/adminpw"; printf '%s' "$(openssl rand -hex 16)" >"$W/clientsecret"; chmod 600 "$W"/adminpw "$W"/clientsecret
k -n $KCNS create secret generic kc-admin --from-file=pw="$W/adminpw" >/dev/null
k -n $KCNS apply -f - >/dev/null <<Y
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: kc-data}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: keycloak}
spec:
  replicas: 1
  strategy: {type: Recreate}      # two pods on one H2 file would block each other
  selector: {matchLabels: {app: keycloak}}
  template:
    metadata: {labels: {app: keycloak}}
    spec:
      securityContext: {fsGroup: 1000}
      containers:
        - name: keycloak
          image: $KC_IMAGE
          args: ["start-dev", "--https-certificate-file=/tls/tls.crt", "--https-certificate-key-file=/tls/tls.key", "--http-enabled=false", "--hostname-strict=false"]
          env:
            - {name: KC_BOOTSTRAP_ADMIN_USERNAME, value: admin}
            - name: KC_BOOTSTRAP_ADMIN_PASSWORD
              valueFrom: {secretKeyRef: {name: kc-admin, key: pw}}
          ports: [{containerPort: 8443}]
          readinessProbe: {tcpSocket: {port: 8443}, periodSeconds: 3}
          volumeMounts: [{name: tls, mountPath: /tls}, {name: data, mountPath: /opt/keycloak/data}]
      volumes: [{name: tls, secret: {secretName: kc-tls}}, {name: data, persistentVolumeClaim: {claimName: kc-data}}]
---
apiVersion: v1
kind: Service
metadata: {name: keycloak}
spec:
  selector: {app: keycloak}
  ports: [{port: 443, targetPort: 8443}]
Y
k -n $KCNS rollout status deploy/keycloak --timeout=300s >/dev/null 2>&1 && ok "Keycloak pod Ready" || die "Keycloak not Ready"
# an in-cluster curl pod that trusts only what we give it: all calls to Keycloak go through it, with the CA as a file
k -n $KCNS create secret generic probe-ca --from-file=ca.crt="$W/ca1.crt" >/dev/null
k -n $KCNS run probe --image=curlimages/curl:8.11.1 --restart=Never --overrides='{"spec":{"containers":[{"name":"probe","image":"curlimages/curl:8.11.1","command":["sleep","3600"],"volumeMounts":[{"name":"c","mountPath":"/ca"}]}],"volumes":[{"name":"c","secret":{"secretName":"probe-ca"}}]}}' >/dev/null
k -n $KCNS wait pod/probe --for=condition=Ready --timeout=120s >/dev/null 2>&1 || die "probe pod"
kc() { k -n $KCNS exec -i probe -- "$@"; }
waitfor 300 kc curl -fsS --cacert /ca/ca.crt "https://$HOST/realms/master/.well-known/openid-configuration" && ok "discovery answers over https with the first CA" || die "discovery"

step "a service-account client for the chart (made with the admin account, over https with the CA)"
kc curl -sS --cacert /ca/ca.crt -d grant_type=password -d client_id=admin-cli -d username=admin --data-urlencode "password=$(cat "$W/adminpw")" "https://$HOST/realms/master/protocol/openid-connect/token" > "$W/at.json"
AT=$(jq -r .access_token "$W/at.json" 2>/dev/null); [ -n "$AT" ] && [ "$AT" != null ] && ok "admin sign-in (token not printed)" || die "admin sign-in: $(jq -r '[.error,.error_description]|join(": ")' "$W/at.json" 2>/dev/null)"
H() { kc curl -sS --cacert /ca/ca.crt -H "Authorization: Bearer $AT" -H 'Content-Type: application/json' "$@"; }
CS=$(cat "$W/clientsecret")
H -o /dev/null -w '%{http_code}' -X POST "https://$HOST/admin/realms/master/clients" -d "{\"clientId\":\"krateo-kog\",\"serviceAccountsEnabled\":true,\"publicClient\":false,\"secret\":\"$CS\",\"clientAuthenticatorType\":\"client-secret\"}" >"$W/h.code" 2>"$W/h.err"; HRC=$?
code=$(cat "$W/h.code")
[ "$code" = 201 ] && ok "client krateo-kog created (201)" || die "client create -> '$code' (exit $HRC; $(head -c 300 "$W/h.err" | tr '\n' ' '))"
CID=$(H "https://$HOST/admin/realms/master/clients?clientId=krateo-kog" | jq -r '.[0].id')
SAU=$(H "https://$HOST/admin/realms/master/clients/$CID/service-account-user" | jq -r .id)
# Keycloak 26.8.2 or later: the Admin REST API refuses a service client's token without the built-in client scope kc-admin-api (docs/usage.md)
SCOPE=$(H "https://$HOST/admin/realms/master/client-scopes" | jq -r '.[]|select(.name=="kc-admin-api")|.id')
[ -n "$SCOPE" ] && ok "client scope kc-admin-api found" || die "client scope kc-admin-api not found on this Keycloak"
code=$(H -o /dev/null -w '%{http_code}' -X PUT "https://$HOST/admin/realms/master/clients/$CID/default-client-scopes/$SCOPE")
[ "$code" = 204 ] && ok "kc-admin-api set as a default scope of krateo-kog (204)" || die "default scope -> $code"
RM=$(H "https://$HOST/admin/realms/master/clients?clientId=master-realm" | jq -r '.[0].id')
ROLE=$(H "https://$HOST/admin/realms/master/clients/$RM/roles/manage-clients")
code=$(H -o /dev/null -w '%{http_code}' -X POST "https://$HOST/admin/realms/master/users/$SAU/role-mappings/clients/$RM" -d "[$ROLE]")
[ "$code" = 204 ] && ok "manage-clients granted to the service account (204)" || die "role mapping -> $code"
k -n $NS create secret generic keycloak-kog-client --from-file=clientSecret="$W/clientsecret" >/dev/null
# External Secrets only reads a Secret for the Webhook generator when it carries this label (the README says so)
k -n $NS label secret keycloak-kog-client external-secrets.io/type=webhook >/dev/null
# the rendered manifests carry no namespace of their own (Helm adds it): applied without -n they go to the namespace of the context; the Role and RoleBinding of the reader name their own ($CERTS) and keep it
k config set-context --current --namespace=$NS >/dev/null

render() { helm template $REL "$CHART" -n $NS -s templates/externalsecret.yaml --set keycloak.baseUrl="https://$HOST" "$@"; }
sed -i "s/CHART_VERSION/0.0.0-test/" "$CHART/Chart.yaml" 2>/dev/null
have_token() { [ -n "$(secdata $NS keycloak-admin-token token)" ]; }

step "COUNTER-CHECK: no CA set. The generator must fail with a certificate error and no token is written"
TA=$(now); AE=$(render | k apply -f - 2>&1 >/dev/null) || die "apply (no CA): $(echo "$AE" | head -1 | cut -c1-300)"
tok_failed() { [ "$(k -n $NS get externalsecret keycloak-admin-token -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = False ]; }
waitfor 180 tok_failed && ok "without the CA the token ExternalSecret is not Ready ($(k -n $NS get externalsecret keycloak-admin-token -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}'), $(( $(now)-TA )) s after the apply)" || bad "the token ExternalSecret did not go not Ready in 180 s"
# External Secrets 2.15.0 puts only "could not get secret data from provider" into the condition and the event: the cause is in its log, so the
# log lines YOUNGER than the apply that name the token ExternalSecret and a certificate error are the evidence
esolog() { k -n eso logs deploy/$ESO_DEPLOY --since=$(( $(now)-TA+5 ))s 2>/dev/null | grep -F keycloak-admin-token | grep -iE 'x509|unknown authority|failed to verify' | grep -vi authorization | cut -c1-300; }
certlog() { [ -n "$(esolog)" ]; }
waitfor 90 certlog && { ok "without the CA the External Secrets log shows a certificate error for the token ExternalSecret"; esolog | head -2 | tee "$OUT/counter-check-log-line.txt"; } || bad "no certificate error line for keycloak-admin-token in the External Secrets log since the apply"
have_token && bad "a token was written without the CA" || ok "no token written without the CA"
k -n $NS get secret keycloak-admin-endpoint >/dev/null 2>&1 && bad "endpoint Secret exists without a token" || ok "no endpoint Secret without a token"
kc curl -sS -o /dev/null "https://$HOST/realms/master" 2>"$W/nocacert.txt"; grep -qi "certificate" "$W/nocacert.txt" && ok "a direct call without the CA fails with a certificate error too" || bad "direct call without CA: $(head -c 200 "$W/nocacert.txt")"

step "the public CA Secrets (only the public certificate), then the chart with both options"
for n in $NS $CERTS; do k -n $n create secret generic pubca --from-file=ca.crt="$W/ca1.crt" >/dev/null; done
OPTS=(--set auth.externalSecret.caProvider.type=Secret --set auth.externalSecret.caProvider.name=pubca --set auth.externalSecret.caProvider.key=ca.crt
      --set keycloak.caSecretRef.namespace=$CERTS --set keycloak.caSecretRef.name=pubca --set keycloak.caSecretRef.key=ca.crt)
render "${OPTS[@]}" >"$OUT/rendered-with-ca.yaml" || die "render with CA"
AE=$(k apply -f "$OUT/rendered-with-ca.yaml" 2>&1 >/dev/null) || die "apply with CA: $(echo "$AE" | head -1 | cut -c1-300)"
T0=$(now)
waitfor 240 have_token && ok "token written $(( $(now)-T0 )) s after the CA was set" || { bad "no token with the CA"; k -n $NS get externalsecret -o yaml | grep -i message | head -5; finish; }
have_ca() { [ -n "$(secdata $NS keycloak-admin-endpoint certificate-authority-data)" ]; }
waitfor 120 have_ca && ok "endpoint Secret has certificate-authority-data" || die "endpoint Secret without CA"
V1=$(secdata $NS keycloak-admin-endpoint certificate-authority-data | base64 -d)      # the value as the API serves it, decoded once = what snowplow gets
printf '%s' "$V1" | base64 -d 2>/dev/null | diff -q - "$W/ca1.crt" >/dev/null && ok "value decoded once is base64 text, decoded again it is the PEM of the first CA" || bad "value shape wrong"
printf '%s' "$V1" | grep -q "BEGIN CERTIFICATE" && bad "value is plain PEM, not base64 of it" || ok "value is not plain PEM"
secdata $NS keycloak-admin-endpoint server-url | base64 -d | grep -q "^https://$HOST" && ok "server-url is the https URL" || bad "server-url"
# the names are the ones the chart built: read them from the cluster, by the release label, never typed here
RN=$(k -n $CERTS get role -l app.kubernetes.io/instance=$REL -o jsonpath='{.items[*].metadata.name}')
SA=$(k -n $NS get serviceaccount -l app.kubernetes.io/instance=$REL -o jsonpath='{.items[*].metadata.name}')
[ -n "$RN" ] && [ "$(echo $RN | wc -w)" = 1 ] && [ -n "$SA" ] && [ "$(echo $SA | wc -w)" = 1 ] && ok "one reader Role ($RN in $CERTS) and one ServiceAccount ($SA in $NS) made by the chart" || die "reader Role or ServiceAccount not found exactly once (Role: '$RN', ServiceAccount: '$SA')"
RB=$(k -n $CERTS get role "$RN" -o json | jq -cS '.rules')      # -S: the API serves the keys in the order of its own struct, not of the template
[ "$RB" = '[{"apiGroups":[""],"resourceNames":["pubca"],"resources":["secrets"],"verbs":["get"]}]' ] && ok "the reader Role allows get on exactly one Secret (pubca)" || bad "reader rules: $RB"
AS=system:serviceaccount:$NS:$SA
can() { k auth can-i "$@" --as="$AS" 2>/dev/null; }
[ "$(can get secret/pubca -n $CERTS)" = yes ] && ok "counter-check: the reader MAY get pubca" || bad "the reader may NOT get pubca (the positive control failed)"
[ "$(can get secret/other -n $CERTS)" = no ] && ok "the reader may not get another Secret" || bad "the reader may get another Secret"
[ "$(can list secrets -n $CERTS)" = no ] && ok "the reader may not list Secrets" || bad "the reader may list Secrets"
[ "$(can get secret/pubca -n $NS)" = no ] && ok "the reader may not get pubca in the release namespace (its Role is only in $CERTS)" || bad "the reader may get pubca in the release namespace"

step "USE: create one client with the token and the CA taken out of the endpoint Secret"
secdata $NS keycloak-admin-endpoint certificate-authority-data | base64 -d | base64 -d >"$W/fromsecret.crt"
secdata $NS keycloak-admin-token token | base64 -d >"$W/tok"; chmod 600 "$W/tok"
k -n $KCNS create secret generic probe-ca2 --from-file=ca.crt="$W/fromsecret.crt" --from-file=tok="$W/tok" >/dev/null
k -n $KCNS delete pod probe --wait=true >/dev/null
k -n $KCNS run probe --image=curlimages/curl:8.11.1 --restart=Never --overrides='{"spec":{"containers":[{"name":"probe","image":"curlimages/curl:8.11.1","command":["sleep","3600"],"volumeMounts":[{"name":"c","mountPath":"/ca"}]}],"volumes":[{"name":"c","secret":{"secretName":"probe-ca2"}}]}}' >/dev/null
k -n $KCNS wait pod/probe --for=condition=Ready --timeout=120s >/dev/null 2>&1 || die "probe pod 2"
code=$(kc sh -c "curl -sS --cacert /ca/ca.crt -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$(cat /ca/tok)\" -H 'Content-Type: application/json' -X POST https://$HOST/admin/realms/master/clients -d '{\"clientId\":\"made-with-ca\"}'")
[ "$code" = 201 ] && ok "client made-with-ca created with the token of the generator and the CA of the endpoint Secret (201)" || {
  bad "client create -> $code"
  # Keycloak's answer and the scope/aud of the token's payload (never the token itself)
  kc sh -c "curl -sS --cacert /ca/ca.crt -H \"Authorization: Bearer \$(cat /ca/tok)\" -H 'Content-Type: application/json' -X POST https://$HOST/admin/realms/master/clients -d '{\"clientId\":\"made-with-ca2\"}'" 2>&1 | head -c 300; echo
  jq -R 'split(".")[1]|@base64d|fromjson|{scope,aud,azp}' "$W/tok" 2>&1 | head -8; }
code=$(kc sh -c "curl -sS --cacert /ca/ca.crt -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer x' https://$HOST/admin/realms/master/clients")
[ "$code" = 401 ] && ok "control: a wrong token is refused (401)" || bad "control wrong token -> $code"

step "THE CA SECRET IS MISSING: what the endpoint Secret and the condition show, then put it back"
ep_ready() { [ "$(k -n $NS get externalsecret keycloak-admin-endpoint -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "$1" ]; }
ep_ready True && ok "before: the endpoint ExternalSecret is Ready"
EP0=$(secdata $NS keycloak-admin-endpoint token); CA0=$(secdata $NS keycloak-admin-endpoint certificate-authority-data)
k -n $CERTS get secret pubca -o json | jq 'del(.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,.metadata.managedFields)' >"$W/pubca-backup.json"
[ -s "$W/pubca-backup.json" ] && jq -e '.data["ca.crt"]' "$W/pubca-backup.json" >/dev/null && ok "backup of the CA Secret taken (not empty)" || die "backup of the CA Secret is empty: not deleting it"
k -n $CERTS delete secret pubca >/dev/null; TM=$(now)
waitfor 180 sh -c "[ \"\$(kubectl -n $NS get externalsecret keycloak-admin-endpoint -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = False ]" && ok "the endpoint ExternalSecret went not Ready $(( $(now)-TM )) s after the CA Secret was removed" || bad "the endpoint ExternalSecret did not go not Ready in 180 s"
echo "condition message: $(k -n $NS get externalsecret keycloak-admin-endpoint -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' | head -c 300)" | tee -a "$OUT/missing-secret.txt"
sleep 70
[ "$(secdata $NS keycloak-admin-endpoint certificate-authority-data)" = "$CA0" ] && ok "the endpoint Secret keeps its old CA while the CA Secret is missing" || bad "the endpoint Secret CA changed or vanished"
[ "$(secdata $NS keycloak-admin-endpoint token)" = "$EP0" ] && ok "MEASURED: the endpoint Secret's token is NOT renewed while the CA Secret is missing (same value after 70+ s)" || ok "MEASURED: the endpoint Secret's token WAS renewed although the CA Secret is missing"
k -n $NS get externalsecret keycloak-admin-token -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' | grep -q True && ok "the token ExternalSecret (generator, CA in the release namespace) stays Ready" || bad "the token ExternalSecret is not Ready"
k apply -f "$W/pubca-backup.json" >/dev/null; TR=$(now)
waitfor 300 ep_ready True && ok "endpoint ExternalSecret Ready again $(( $(now)-TR )) s after the CA Secret was put back" || bad "endpoint ExternalSecret not Ready 300 s after the CA Secret came back"
waitfor 120 sh -c "[ \"\$(kubectl -n $NS get secret keycloak-admin-endpoint -o json | jq -r .data.token)\" != \"$EP0\" ]" && ok "the endpoint token is renewed again" || bad "the endpoint token is not renewed after the CA Secret came back"

step "RENEWAL while running: the second CA next to the first, the server moves to it, then the first CA goes"
cat "$W/ca1.crt" "$W/ca2.crt" >"$W/both.crt"
setca() { for n in $NS $CERTS; do k -n $n create secret generic pubca --from-file=ca.crt="$1" --dry-run=client -o yaml | k apply -f - >/dev/null; done; }
bundle_has() { # count of certificates in the endpoint Secret value
  [ "$(secdata $NS keycloak-admin-endpoint certificate-authority-data | base64 -d | base64 -d | grep -c 'BEGIN CERTIFICATE')" = "$1" ]; }
T1=$(now); setca "$W/both.crt"
waitfor 300 bundle_has 2 && ok "endpoint Secret carries both CAs $(( $(now)-T1 )) s after the public Secret changed (refreshInterval 30s)" || bad "endpoint Secret did not get both CAs in 300 s"
# the server now serves a certificate of the second CA
k -n $KCNS create secret tls kc-tls --cert="$W/srv2.crt" --key="$W/srv2.key" --dry-run=client -o yaml | k apply -f - >/dev/null
k -n $KCNS rollout restart deploy/keycloak >/dev/null; T2=$(now)
k -n $KCNS rollout status deploy/keycloak --timeout=300s >/dev/null 2>&1 || bad "Keycloak did not restart"
# control that the data stayed: the database is on a volume, so the clients made before the restart exist after it (read with a fresh admin sign-in, the CAs of both authorities)
kc sh -c 'cat >/tmp/both.crt' <"$W/both.crt"
waitfor 120 kc curl -fsS --cacert /tmp/both.crt "https://$HOST/realms/master/.well-known/openid-configuration" || bad "discovery over https after the restart"
kc curl -sS --cacert /tmp/both.crt -d grant_type=password -d client_id=admin-cli -d username=admin --data-urlencode "password=$(cat "$W/adminpw")" "https://$HOST/realms/master/protocol/openid-connect/token" >"$W/at2.json"
AT2=$(jq -r .access_token "$W/at2.json" 2>/dev/null)
for c in krateo-kog made-with-ca; do
  n=$(kc curl -sS --cacert /tmp/both.crt -H "Authorization: Bearer $AT2" "https://$HOST/admin/realms/master/clients?clientId=$c" | jq 'length' 2>/dev/null)
  [ "$n" = 1 ] && ok "control: client $c still exists after the restart (the data stayed)" || bad "client $c is gone after the restart ($n): the test would prove nothing"
done
TOKB=$(secdata $NS keycloak-admin-token token)
newtoken() { [ "$(secdata $NS keycloak-admin-token token)" != "$TOKB" ] && [ -n "$(secdata $NS keycloak-admin-token token)" ]; }
waitfor 300 newtoken && ok "a new token was minted from the server with the second CA's certificate, $(( $(now)-T2 )) s after the restart began (the generator trusts the first and the second CA)" || bad "no new token after the server moved to the second CA"
k -n $NS get externalsecret keycloak-admin-token -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' | grep -q True && ok "token ExternalSecret Ready after the move" || bad "token ExternalSecret not Ready after the move"
# the first CA goes
T3=$(now); setca "$W/ca2.crt"
waitfor 300 bundle_has 1 && ok "endpoint Secret dropped the first CA $(( $(now)-T3 )) s after the public Secret changed" || bad "first CA still in the endpoint Secret after 300 s"
secdata $NS keycloak-admin-endpoint certificate-authority-data | base64 -d | base64 -d | diff -q - "$W/ca2.crt" >/dev/null && ok "endpoint Secret holds exactly the second CA" || bad "endpoint Secret is not the second CA"
TOKC=$(secdata $NS keycloak-admin-token token)
waitfor 120 sh -c "[ \"\$(kubectl -n $NS get secret keycloak-admin-token -o json | jq -r .data.token)\" != \"$TOKC\" ]" && ok "tokens keep being minted with only the second CA" || bad "no new token with only the second CA"
echo "NOT covered by this run: snowplow reading the endpoint Secret, and the generated controllers' CA (oasgen values)."
finish
