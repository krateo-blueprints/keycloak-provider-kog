#!/usr/bin/env bash
# CI proof, across a chart upgrade, that KeycloakUserRealmRoleMapping keeps working once its observe no longer reads its own CR
# (run by ci/rehearse.sh in an upgrade arm whose published chart still has the self-read grant; see UPGRADE_PROBE).
#
#   PHASE=pre  ./ci/realmroles-upgrade.sh   on the OLD chart, before helm upgrade
#   PHASE=post ./ci/realmroles-upgrade.sh   on the NEW chart, after helm upgrade
#
# pre   the grant exists (the control that "gone" below means something); a user and a mapping that declares a role the realm does
#       not have are created; the mapping reports the missing role in status.reason and grants the role that exists
# post  the grant is gone; the same reason is reported, unchanged, on 5 consecutive reads; creating the role clears the reason and
#       the CR becomes Ready; the user then holds both roles
# Prints "UPGRADE PASS|FAIL <text>" and exits with the number of failures. Needs KUBECONFIG, kubectl, jq, curl. No secret is printed.
set -uo pipefail
PHASE=${PHASE:?PHASE=pre|post}
NS=${NS:-krateo-system}
RELEASE=${RELEASE:-keycloak-config-kog}
REALM=${PROBE_REALM:-krateo}
USERNAME=rr-probe
MISSING=rr-probe-missing
PRESENT=offline_access
LOCAL=http://127.0.0.1:18081
GRANT=$NS-$RELEASE-userrealmrolemapping-get-self
KU=keycloakuser.keycloak.ogen.krateo.io
KM=keycloakuserrealmrolemapping.keycloak.ogen.krateo.io
WANT="realm role(s) not found in realm $REALM: $MISSING"
FAILS=0
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
. "$ROOT/tests/lib/ready-samples.sh"
RS_K=kubectl; RS_NS=$NS; RS_KIND=$KM; RS_CTRL=$RELEASE-userrealmrolemapping-controller
now() { date -u +%H:%M:%SZ; }
ok() { echo "UPGRADE PASS $*"; }
bad() { echo "UPGRADE FAIL $*"; FAILS=$((FAILS+1)); }
until_cmd() { local t=$1 s=$2; shift 2; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done; return 1; }
PF=
trap '[ -n "$PF" ] && kill "$PF" 2>/dev/null' EXIT
kubectl -n keycloak-system port-forward svc/keycloak-service 18081:8080 > /dev/null 2>&1 & PF=$!
admin_token() {
  local id sec
  id=$(kubectl -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kubectl -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
api() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"; }
until_cmd 24 5 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" || { bad "no port-forward to Keycloak"; exit 1; }
uid_of() { api GET "/users?username=$USERNAME&exact=true" | jq -r '.[0].id // empty'; }
held() { api GET "/users/$(uid_of)/role-mappings/realm" | jq -c '[.[].name] | sort'; }
reason_of() { kubectl -n $NS get $KM rr-probe-roles -o jsonpath='{.status.reason}'; }
ready_of() { kubectl -n $NS get $KM rr-probe-roles -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'; }
grant_present() { kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && kubectl get clusterrolebinding "$GRANT" >/dev/null 2>&1; }
grant_absent() { ! kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && ! kubectl get clusterrolebinding "$GRANT" >/dev/null 2>&1; }

if [ "$PHASE" = pre ]; then
  grant_present && ok "CONTROL: the self-read ClusterRole and ClusterRoleBinding $GRANT exist before the upgrade" || bad "CONTROL: $GRANT is not there before the upgrade, so its absence afterwards proves nothing"
  kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && echo "before: $(kubectl get clusterrole "$GRANT" -o jsonpath='{.kind}/{.metadata.name} rules={.rules}') ; $(kubectl get clusterrolebinding "$GRANT" -o jsonpath='{.kind}/{.metadata.name} subjects={.subjects}')"
  kubectl apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakUserRealmRoleMappingConfiguration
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
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: $USERNAME
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $USERNAME
  enabled: true
  requiredActions: []
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserRealmRoleMapping
metadata:
  name: rr-probe-roles
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $USERNAME
  roles:
    - $PRESENT
    - $MISSING
YAML
  user_ready() { [ "$(kubectl -n $NS get $KU $USERNAME -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
  until_cmd 72 5 user_ready && ok "the probe user is Ready on the old chart" || bad "the probe user is not Ready on the old chart"
  named() { [ "$(reason_of)" = "$WANT" ]; }
  until_cmd 72 5 named && ok "BEFORE: status.reason is exactly: $(reason_of)" || bad "BEFORE: status.reason is '$(reason_of)', not '$WANT'"
  has_present() { [ "$(held | jq -r --arg r "$PRESENT" 'index($r) != null')" = true ]; }
  until_cmd 36 5 has_present && ok "BEFORE: the role that exists ($PRESENT) is granted: $(held)" || bad "BEFORE: $PRESENT is not granted: $(held)"
  rs_sample rr-probe-roles before 1 || true
  rs_summary before
  [ "$RS_FAIL" = 0 ] && ok "BEFORE: no Ready=True sample outside the known oasgen#1282 window" || bad "BEFORE: Ready=True with a non-empty status.reason and no matching update in the controller log"
else
  grant_absent && ok "AFTER: the self-read ClusterRole and ClusterRoleBinding $GRANT are gone" || bad "AFTER: $GRANT still exists"
  echo "after: clusterrole $(kubectl get clusterrole "$GRANT" 2>&1 | tail -1 | cut -c1-120) ; clusterrolebinding $(kubectl get clusterrolebinding "$GRANT" 2>&1 | tail -1 | cut -c1-120)"
  named() { [ "$(reason_of)" = "$WANT" ]; }
  until_cmd 72 5 named && ok "AFTER: the same status.reason is reported on the new chart: $(reason_of)" || bad "AFTER: status.reason is '$(reason_of)', not '$WANT'"
  SAME=1
  for i in 1 2 3 4 5; do
    [ "$i" -gt 1 ] && sleep 10
    r=$(reason_of); rs_sample rr-probe-roles after-stability "$i" || true
    [ "$r" = "$WANT" ] || SAME=0
  done
  [ "$SAME" = 1 ] && ok "AFTER: status.reason was identical on 5 consecutive reads 10 s apart" || bad "AFTER: status.reason changed between reads"
  rs_summary after
  [ "$RS_FAIL" = 0 ] && ok "AFTER: no Ready=True sample outside the known oasgen#1282 window" || bad "AFTER: Ready=True with a non-empty status.reason and no matching update in the controller log"
  T0=$(date +%s)
  echo "creating realm role $MISSING: HTTP $(api POST "/roles" -d "$(jq -cn --arg n "$MISSING" '{name: $n}')" -o /dev/null -w '%{http_code}')"
  fixed() { [ -z "$(reason_of)" ] && [ "$(ready_of)" = True ]; }
  until_cmd 60 5 fixed && ok "AFTER: creating the role cleared the reason and the CR is Ready ($(( $(date +%s) - T0 )) s)" || bad "AFTER: the reason did not clear / the CR is not Ready: reason='$(reason_of)' ready=$(ready_of)"
  both() { [ "$(held | jq -r --arg a "$PRESENT" --arg b "$MISSING" 'index($a) != null and index($b) != null')" = true ]; }
  until_cmd 36 5 both && ok "AFTER: the user holds both roles: $(held)" || bad "AFTER: the user does not hold both roles: $(held)"
  kubectl -n $NS delete $KM rr-probe-roles --wait=false >/dev/null 2>&1
  gone() { [ -z "$(kubectl -n $NS get $KM rr-probe-roles -o name 2>/dev/null)" ]; }
  until_cmd 72 5 gone && ok "the mapping is deleted (its finalizer released)" || bad "the mapping was not released"
  kubectl -n $NS delete $KU $USERNAME --wait=false >/dev/null 2>&1
  api DELETE "/roles/$MISSING" -o /dev/null
fi
echo "UPGRADE-RR $PHASE FAILS=$FAILS"
exit $FAILS
