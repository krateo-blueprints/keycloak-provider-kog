#!/usr/bin/env bash
# CI proof, across a chart upgrade, that KeycloakUserRealmRoleMapping keeps working once its observe no longer reads its own CR
# (run by ci/rehearse.sh in an upgrade arm; see UPGRADE_PROBE). UPGRADE_PROBE selects the starting point:
#   userrealmroles          the published chart has the kind and its self-read grant (0.21.0)
#   userrealmroles-absent   the published chart has NEITHER the kind nor the grant (0.20.x): before the upgrade the CRD and the grant are
#                           asserted ABSENT (controls) and a KeycloakUser without applyOn is created; after, the CRD exists, the grant still
#                           does not, a mapping with a missing role reports the reason and recovers, and the old user's password is still
#                           re-applied by an update ("absent applyOn means always" across the upgrade)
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
KM_CRD=keycloakuserrealmrolemappings.keycloak.ogen.krateo.io
ABSENT=0; [ "${UPGRADE_PROBE:-}" = userrealmroles-absent ] && ABSENT=1
ROTUSER=rr-rot
WANT="realm role(s) not found in realm $REALM: $MISSING"
FAILS=0
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
. "$ROOT/tests/lib/ready-samples.sh"
RS_K=kubectl; RS_NS=$NS; RS_KIND=$KM; RS_CRD=$KM_CRD; RS_CTRL=$RELEASE-userrealmrolemapping-controller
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
any_grant() { { kubectl get clusterrole -o name; kubectl get clusterrolebinding -o name; } 2>/dev/null | grep -- '-userrealmrolemapping-get-self'; }
grant_absent() { [ -z "$(any_grant)" ] && ! kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && ! kubectl get clusterrolebinding "$GRANT" >/dev/null 2>&1; }
grant_absent_orig() { ! kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && ! kubectl get clusterrolebinding "$GRANT" >/dev/null 2>&1; }

create_probe() {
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
}
dgrant() { curl -sS -o /dev/null -w '%{http_code}' -X POST "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$1" --data-urlencode "password=$2"; }
rot_pw() { kubectl -n $NS get secret rr-rot-pw -o jsonpath='{.data.password}' | base64 -d; }

if [ "$PHASE" = pre ] && [ "$ABSENT" = 1 ]; then
  kubectl get crd "$KM_CRD" >/dev/null 2>&1 && bad "CONTROL: the $KM_CRD CRD exists before the upgrade, so this is not an upgrade from a chart without the kind" || ok "CONTROL: the $KM_CRD CRD is ABSENT before the upgrade"
  [ -z "$(any_grant)" ] && ok "CONTROL: no *-userrealmrolemapping-get-self ClusterRole or ClusterRoleBinding exists before the upgrade" || bad "CONTROL: a get-self object exists before the upgrade: $(any_grant)"
  echo "before: crd=$(kubectl get crd "$KM_CRD" 2>&1 | tail -1 | cut -c1-100) ; get-self objects=[$(any_grant | tr '\n' ' ')]"
  openssl rand -hex 16 | tr -d '\n' | kubectl -n $NS create secret generic rr-rot-pw --from-file=password=/dev/stdin >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: $ROTUSER
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: master
  username: $ROTUSER
  enabled: true
  requiredActions: []
  credentials:
    - type: password
      temporary: false
      valueSecretRef:
        name: rr-rot-pw
        key: password
YAML
  rot_ready() { [ "$(kubectl -n $NS get $KU $ROTUSER -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
  until_cmd 72 5 rot_ready && ok "BEFORE: $ROTUSER (no applyOn, created on the old chart) is Ready" || bad "BEFORE: $ROTUSER is not Ready"
  kubectl -n $NS get $KU $ROTUSER -o jsonpath='{.spec.credentials[0]}' | jq -e 'has("applyOn") | not' >/dev/null && ok "BEFORE: $ROTUSER carries no applyOn" || bad "BEFORE: $ROTUSER has an applyOn"
  [ "$(dgrant $ROTUSER "$(rot_pw)")" = 200 ] && ok "BEFORE: the CR's password logs in (direct grant 200)" || bad "BEFORE: the CR's password does not log in"
elif [ "$PHASE" = pre ]; then
  grant_present && ok "CONTROL: the self-read ClusterRole and ClusterRoleBinding $GRANT exist before the upgrade" || bad "CONTROL: $GRANT is not there before the upgrade, so its absence afterwards proves nothing"
  kubectl get clusterrole "$GRANT" >/dev/null 2>&1 && echo "before: $(kubectl get clusterrole "$GRANT" -o jsonpath='{.kind}/{.metadata.name} rules={.rules}') ; $(kubectl get clusterrolebinding "$GRANT" -o jsonpath='{.kind}/{.metadata.name} subjects={.subjects}')"
  create_probe
  user_ready() { [ "$(kubectl -n $NS get $KU $USERNAME -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
  until_cmd 72 5 user_ready && ok "the probe user is Ready on the old chart" || bad "the probe user is not Ready on the old chart"
  named() { [ "$(reason_of)" = "$WANT" ]; }
  until_cmd 72 5 named && ok "BEFORE: status.reason is exactly: $(reason_of)" || bad "BEFORE: status.reason is '$(reason_of)', not '$WANT'"
  has_present() { [ "$(held | jq -r --arg r "$PRESENT" 'index($r) != null')" = true ]; }
  until_cmd 36 5 has_present && ok "BEFORE: the role that exists ($PRESENT) is granted: $(held)" || bad "BEFORE: $PRESENT is not granted: $(held)"
  rs_crd_schema
  rs_sample rr-probe-roles before 1 || true
  # The stamp of a Ready=False sample, kept for the after phase (STAMP-CLASS): poll until Ready is False (a True sample is the #1282 window).
  for _ in $(seq 1 18); do
    [ "$RS_LAST_STATUS" = False ] && break
    sleep 5; rs_sample rr-probe-roles before-stamp 1 >/dev/null || true
  done
  [ "$RS_LAST_STATUS" = False ] && echo "$RS_LAST_LTT" > "${OUT:-.}/realmroles-before-stamp" && echo "BEFORE: Ready=False stamp kept for the after phase: $RS_LAST_LTT" || echo "BEFORE: no Ready=False sample to keep"
  rs_summary before
  [ "$RS_FAIL" = 0 ] && ok "BEFORE: no Ready=True sample outside the known oasgen#1282 window" || bad "BEFORE: Ready=True with a non-empty status.reason and no matching update in the controller log"
else
  if [ "$ABSENT" = 1 ]; then
    until_cmd 120 5 kubectl get crd "$KM_CRD" && ok "AFTER: the $KM_CRD CRD exists" || bad "AFTER: the $KM_CRD CRD does not exist"
    until_cmd 60 5 kubectl -n $NS get deploy "$RELEASE-userrealmrolemapping-controller" && ok "AFTER: the KeycloakUserRealmRoleMapping controller exists" || bad "AFTER: no controller"
    create_probe
  fi
  rs_crd_schema
  grant_absent && ok "AFTER: the self-read ClusterRole and ClusterRoleBinding $GRANT are gone" || bad "AFTER: $GRANT still exists"
  echo "after: clusterrole $(kubectl get clusterrole "$GRANT" 2>&1 | tail -1 | cut -c1-120) ; clusterrolebinding $(kubectl get clusterrolebinding "$GRANT" 2>&1 | tail -1 | cut -c1-120)"
  named() { [ "$(reason_of)" = "$WANT" ]; }
  until_cmd 72 5 named && ok "AFTER: the same status.reason is reported on the new chart: $(reason_of)" || bad "AFTER: status.reason is '$(reason_of)', not '$WANT'"
  SAME=1
  for i in 1 2 3 4 5; do
    [ "$i" -gt 1 ] && sleep 10
    r=$(reason_of); rs_sample rr-probe-roles after-stability "$i" || true
    if [ "$RS_LAST_STATUS" = False ]; then [ -n "${FIRST_FALSE:-}" ] || FIRST_FALSE=$RS_LAST_LTT; LAST_FALSE=$RS_LAST_LTT; fi
    [ "$r" = "$WANT" ] || SAME=0
  done
  [ "$SAME" = 1 ] && ok "AFTER: status.reason was identical on 5 consecutive reads 10 s apart" || bad "AFTER: status.reason changed between reads"
  rs_summary after
  # STAMP-CLASS: a NEW Ready=False stamp means Ready was non-False in between (condition.Upsert keeps the stamp while Status is unchanged).
  # Classified against the controller logs (the old controller's, saved before the upgrade, and the current one's).
  BEFORE_STAMP=$(cat "${OUT:-.}/realmroles-before-stamp" 2>/dev/null || true); [ -n "$BEFORE_STAMP" ] || BEFORE_STAMP=${FIRST_FALSE:-}
  if [ -n "$BEFORE_STAMP" ] && [ -n "${LAST_FALSE:-}" ]; then
    kubectl -n $NS logs "deploy/$RELEASE-userrealmrolemapping-controller" --tail=-1 > "${OUT:-.}/realmroles-controller-stamp.log" 2>&1
    SC_LOGS=("${OUT:-.}/realmroles-controller-stamp.log"); [ -s "${OUT:-.}/realmroles-controller-pre.log" ] && SC_LOGS=("${OUT:-.}/realmroles-controller-pre.log" "${SC_LOGS[@]}")
    python3 "$ROOT/tests/lib/stamp_class.py" rr-probe-roles "$BEFORE_STAMP" "$LAST_FALSE" "${SC_LOGS[@]}"
    [ $? = 0 ] && ok "STAMP-CLASS: the Ready=False stamp is explained" || bad "STAMP-CLASS: the Ready=False stamp moved and nothing explains it, or the instrument saw no write lines"
  else
    bad "STAMP-CLASS: no Ready=False sample on both sides (before='${BEFORE_STAMP:-}' after='${LAST_FALSE:-}')"
  fi
  [ "$RS_FAIL" = 0 ] && ok "AFTER: no Ready=True sample outside the known oasgen#1282 window" || bad "AFTER: Ready=True with a non-empty status.reason and no matching update in the controller log"
  T0=$(date +%s)
  echo "creating realm role $MISSING: HTTP $(api POST "/roles" -d "$(jq -cn --arg n "$MISSING" '{name: $n}')" -o /dev/null -w '%{http_code}')"
  fixed() { [ -z "$(reason_of)" ] && [ "$(ready_of)" = True ]; }
  until_cmd 60 5 fixed && ok "AFTER: creating the role cleared the reason and the CR is Ready ($(( $(date +%s) - T0 )) s)" || bad "AFTER: the reason did not clear / the CR is not Ready: reason='$(reason_of)' ready=$(ready_of)"
  rs_og_control rr-probe-roles
  both() { [ "$(held | jq -r --arg a "$PRESENT" --arg b "$MISSING" 'index($a) != null and index($b) != null')" = true ]; }
  until_cmd 36 5 both && ok "AFTER: the user holds both roles: $(held)" || bad "AFTER: the user does not hold both roles: $(held)"
  kubectl -n $NS delete $KM rr-probe-roles --wait=false >/dev/null 2>&1
  gone() { [ -z "$(kubectl -n $NS get $KM rr-probe-roles -o name 2>/dev/null)" ]; }
  until_cmd 72 5 gone && ok "the mapping is deleted (its finalizer released)" || bad "the mapping was not released"
  kubectl -n $NS delete $KU $USERNAME --wait=false >/dev/null 2>&1
  if [ "$ABSENT" = 1 ]; then
    OLDPW=$(rot_pw); NEWPW=$(openssl rand -hex 16)
    rid=$(REALM=master api GET "/users?username=$ROTUSER&exact=true" | jq -r '.[0].id // empty')
    echo "AFTER: out-of-band reset of $ROTUSER: HTTP $(REALM=master api PUT "/users/$rid/reset-password" -d "$(jq -cn --arg v "$NEWPW" '{type:"password",value:$v,temporary:false}')" -o /dev/null -w '%{http_code}')"
    [ "$(dgrant $ROTUSER "$NEWPW")" = 200 ] && [ "$(dgrant $ROTUSER "$OLDPW")" != 200 ] && ok "AFTER: only the out-of-band password logs in" || bad "AFTER: the reset precondition is not met"
    kubectl -n $NS patch $KU $ROTUSER --type merge -p '{"spec":{"firstName":"after"}}' >/dev/null
    back() { [ "$(dgrant $ROTUSER "$OLDPW")" = 200 ]; }
    until_cmd 120 10 back && ok "AFTER: $ROTUSER, created on the old chart without applyOn, still has its password re-applied by an update (absent means always)" || bad "AFTER: the CR's password was not re-applied by the update within 20 min"
    kubectl -n $NS get $KU $ROTUSER -o jsonpath='{.spec.credentials[0]}' | jq -e 'has("applyOn") | not' >/dev/null && ok "AFTER: no applyOn was written into the existing user" || bad "AFTER: an applyOn appeared in the existing user"
    kubectl -n $NS delete $KU $ROTUSER --wait=false >/dev/null 2>&1; kubectl -n $NS delete secret rr-rot-pw >/dev/null 2>&1
  fi
  api DELETE "/roles/$MISSING" -o /dev/null
fi
# The mapping controller's log, so the attribution of any Ready sample can be checked from data.
if [ -n "${OUT:-}" ]; then kubectl -n $NS logs "deploy/$RELEASE-userrealmrolemapping-controller" --tail=-1 > "$OUT/realmroles-controller-$PHASE.log" 2>&1; echo "controller log saved: $OUT/realmroles-controller-$PHASE.log ($(wc -l < "$OUT/realmroles-controller-$PHASE.log") lines)"; fi
echo "UPGRADE-RR $PHASE FAILS=$FAILS"
exit $FAILS
