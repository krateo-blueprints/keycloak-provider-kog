# Rows of e2e.sh with ROWS=config-first (sourced by it after the helpers; uses its functions). A step's config is written before the step is
# switched on. Every admin call of the KOG release goes through a recording proxy in front of Keycloak (method, path without query, status, time; no bodies,
# no headers); the token call and this script's own calls go to Keycloak directly.
#   cf-new       this checkout: three ladders (a sub-flow that waits for two steps with a config each) timed; never a step on without its config, a sub-flow on only after its steps
#   cf-refused   the proxy answers 500 to the POST of a config for a while: the step stays DISABLED with a reason, nothing is switched on; then it heals
#   cf-wrongcfg  a DISABLED step with another config and the PUT of the config refused: not switched on, then it heals
#   cf-lost      the config of a step that is on deleted by hand: the step stays on, the config comes back (time noted)
#   cf-secret    a step with a secret setting: the secret value is in no status, also while the config is refused
#   cf-failclosed the cluster-wide list grant removed: a changed config value and a config deleted by hand are NOT written (config update and create)
#   cf-way-back  helm upgrade from this checkout to the previous release and to 0.32.1 (applied) and to 0.32.0 (refused, append-only), then forward again; ladder, ids, flow stay
PROXY_NS=keycloak-system
PX() { kc -n $PROXY_NS exec deploy/kcproxy -- python3 -c "import urllib.request,sys;print(urllib.request.urlopen('http://127.0.0.1:8080/'+sys.argv[1]).read().decode())" "$1"; }
proxy_log() { kc -n $PROXY_NS logs deploy/kcproxy --tail=-1 2>/dev/null | grep '^{'; }
events_raw() { api GET "/admin-events?max=2000"; }
# analysis (config-first-analysis.py, with its own self-test): steps switched on before their config, sub-flows before their steps, counts seen
analyse() { # analyse LABEL FLOW-REGEX EXPECTED-STEPS EXPECTED-SUBFLOWS ('*' = none expected, the claim is that nothing was switched on): the counts seen must be exactly the expected ones (a changed name must not give a green zero)
  local AN="$HERE/config-first-analysis.py" j
  proxy_log > $WK/px.jsonl; events_raw > $WK/ev.json
  jq -c '.[]' $WK/ev.json > $WK/ev.jsonl
  echo "MEASURED $1 proxy:  $(python3 -I $AN "$2" proxy $WK/px.jsonl)"
  j=$(python3 -I $AN "$2" events $WK/ev.jsonl); echo "MEASURED $1 events: $j"
  CF_EV_BAD=$(echo "$j" | jq .bad); CF_EV_DUP=$(echo "$j" | jq .config_creates_per_step_max); CF_EV_DEL=$(echo "$j" | jq .config_deletes); CF_EV_EARLY=$(echo "$j" | jq .subflow_on_before_its_steps)
  { [ "$3" = "*" ] || { [ "$(echo "$j" | jq .steps_on)" = "$3" ] && [ "$(echo "$j" | jq .subflows_on)" = "$4" ]; }; } && pass "$1: the analysis saw exactly $3 steps and $4 sub-flows switched on" || { fail "$1: the analysis saw $(echo "$j" | jq -c '{steps_on, subflows_on}') instead of $3 steps and $4 sub-flows: the rows after it prove nothing"; CF_EV_BAD=999; }
  cp $WK/px.jsonl $OUT/rows/$1-proxy.jsonl; cp $WK/ev.jsonl $OUT/rows/$1-events.jsonl
}
ladder() { # ladder NAME: a flow with a sub-flow that waits for two steps with a config each; prints the seconds until all three objects are Ready
  local n=$1 t0 t
  mkflow $n; api POST "/authentication/flows/$n/executions/flow" -d "{\"alias\":\"$n-blk\",\"type\":\"basic-flow\"}" -o /dev/null
  t0=$(date +%s)
  { obj $n-a $n-blk 10 "$n-a"; echo ---; cat <<YAML
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $n-b
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: $n-blk
  provider: conditional-user-role
  requirement: REQUIRED
  priority: 20
  configAlias: $n-b-config
  config:
    condUserRole: "demo-role"
    negate: "false"
---
YAML
  cat <<YAML
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: $n-s
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: $n
  subFlow: true
  alias: $n-blk
  requirement: CONDITIONAL
  priority: 30
  waitFor:
    executions: 2
    configured: 2
YAML
  } | apply
  for _ in $(seq 1 360); do all_ready $n-a $n-b $n-s && break; sleep 1; done
  t=$(( $(date +%s) - t0 ))
  all_ready $n-a $n-b $n-s && { echo "TIME ladder $n: $t s"; echo "$n $t" >> $OUT/ladder-times.txt; } || { echo "TIME ladder $n: not Ready after $t s"; fail "ladder $n is not Ready"; objstate; }
}
blkon() { [ "$(listing $1 | jq -r --arg a "$1-blk" '[.[] | select(.displayName == $a)][0].requirement // "absent"')" = CONDITIONAL ]; }

step "cf-0. the recording proxy answers, and the KOG release goes through it"
kc -n $PROXY_NS get deploy kcproxy >/dev/null 2>&1 && pass "proxy exists" || fail "no proxy"
[ -n "$(PX __ping 2>&1 | head -1)" ] && pass "proxy answers" || fail "proxy does not answer"
kc -n $NS get secret -o name | grep -q keycloak-admin-token && pass "token Secret exists" || fail "no token Secret"
echo "MEASURED endpoint server-url of the KOG release: $(kc -n $NS get secret -o json | jq -r '[.items[] | select(.data["server-url"] != null) | (.data["server-url"] | @base64d)] | unique | join(" ")')"

step "cf-new. this checkout: three ladders, timed"
kog $WK/pull/keycloak-config-kog-0.0.0-ci.tgz 0.0.0-ci
for i in 1 2 3; do ladder nlad$i; done
for i in 1 2 3; do blkon nlad$i && pass "new: the sub-flow of nlad$i is on" || fail "new: the sub-flow of nlad$i is not on"; done
analyse cf-new '^nlad' 6 3
[ "${CF_EV_BAD:-1}" = 0 ] && pass "new: the admin events show no step switched on before its config (nlad1..3)" || fail "new: the admin events show $CF_EV_BAD"
[ "${CF_EV_EARLY:-9}" = 0 ] && pass "new: every sub-flow was switched on after the last of its steps (waitFor)" || fail "new: $CF_EV_EARLY sub-flow(s) switched on before their steps"
[ "${CF_EV_DUP:-9}" = 1 ] && [ "${CF_EV_DEL:-9}" = 0 ] && pass "new: every step got its config once and no config was deleted (the config is still on the step after it was switched on, same id)" || fail "new: config creates per step max $CF_EV_DUP, config deletes $CF_EV_DEL"
for i in 1 2 3; do [ "$(listing nlad$i-blk | jq '[.[] | select(.providerId != null and .authenticationFlow != true)] | map(.authenticationConfig != null) | all')" = true ] && pass "new: every step of nlad$i has its config after it is on" || fail "new: a step of nlad$i has no config"; done
echo "MEASURED time: ladders on this checkout: $(awk '{print $2}' $OUT/ladder-times.txt | tr '\n' ' ') s"
dump cf-new

step "cf-refused. the proxy answers 500 to every POST of a config"
PX __fail/post >/dev/null; T0=$(date +%s)
mkflow cfb; obj cfb-a cfb 10 cfb-a | apply
REQS=""; SAW_REASON=no; ONCE_ON=no
for i in $(seq 1 15); do
  sleep 10
  r=$(listing cfb | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0].requirement // "none"'); REQS="$REQS $r"
  [ "$r" = REQUIRED ] && ONCE_ON=yes
  reason cfb-a | grep -q "not on it yet" && SAW_REASON=yes
done
echo "MEASURED cf-refused: requirement of the step in 15 samples: $REQS"
[ "$ONCE_ON" = no ] && pass "cf-refused: the step was never switched on while the config was refused" || fail "cf-refused: the step was switched on without its config"
[ "$SAW_REASON" = yes ] && pass "cf-refused: status.reason says the config is not on the step yet" || fail "cf-refused: no such reason (reason=[$(reason cfb-a)])"
rdy cfb-a && fail "cf-refused: the object is Ready" || pass "cf-refused: the object is not Ready"
[ -n "$(ents cfb | jq -r '.[0].id // empty')" ] && pass "cf-refused: the step exists (created DISABLED)" || fail "cf-refused: no step"
analyse cf-refused '^cfb$' '*' '*'
[ "${CF_EV_BAD:-1}" = 0 ] && pass "cf-refused: the admin events show no switch-on" || fail "cf-refused: switch-on seen"
echo "MEASURED cf-refused: refused POSTs seen by the proxy: $(grep -c '"inj": true' $WK/px.jsonl)"
PX __fail/off >/dev/null; T1=$(date +%s)
cfb_on() { [ "$(listing cfb | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0] | "\(.requirement) \(.authenticationConfig // "none")"' | cut -d' ' -f1)" = REQUIRED ] && [ "$(attr_of cfb 10)" = cfb-a ]; }
for _ in $(seq 1 120); do cfb_on && break; sleep 5; done
cfb_on && { echo "MEASURED cf-refused: healed by itself $(( $(date +%s) - T1 )) s after the answers were 200 again"; pass "cf-refused: healed by itself (on, with its config)"; } || fail "cf-refused: not healed in 10 minutes"
poll 60 all_ready cfb-a && pass "cf-refused: Ready" || fail "cf-refused: not Ready"
[ -z "$(reason cfb-a)" ] && pass "cf-refused: status.reason is empty again" || fail "cf-refused: reason [$(reason cfb-a)]"
analyse cf-refused-after '^cfb$' 1 0
[ "${CF_EV_BAD:-1}" = 0 ] && [ "${CF_EV_DUP:-9}" = 1 ] && pass "cf-refused: after healing, no switch-on without a config and the config of the step was created once (it is still on the step, same id)" || fail "cf-refused: bad $CF_EV_BAD, config creates per step $CF_EV_DUP"
dump cf-refused

step "cf-wrongcfg. a DISABLED step with another config, the PUT of the config answers 500 (the proxy refuses only PUT .../authentication/config/{id})"
cond() { kc -n $NS get $KD "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null; } # cond NAME TYPE: the status of a condition
wc_cr() { # wc_cr REQUIREMENT VALUE
  obj cfw-a cfw 10 "$2" | sed "s/requirement: REQUIRED/requirement: $1/"
}
mkflow cfw
wc_cr DISABLED old | apply
cfw_cfg() { [ "$(attr_of cfw 10)" = old ]; }
poll 60 cfw_cfg && pass "cf-wrongcfg: the step is DISABLED and holds the config 'old'" || fail "cf-wrongcfg: the step has no config 'old' ($(attr_of cfw 10))"
poll 60 all_ready cfw-a || fail "cf-wrongcfg: cfw-a not Ready first"
PX __fail/put >/dev/null
T_PUT=$(date +%s)
wc_cr REQUIRED new | apply
ONCE=no; for i in $(seq 1 15); do sleep 10; [ "$(listing cfw | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0].requirement')" = REQUIRED ] && ONCE=yes; done
echo "MEASURED cf-wrongcfg: refused PUTs of the config seen by the proxy: $(proxy_log | grep -c '"inj": true')"
[ $ONCE = no ] && pass "cf-wrongcfg: the step was never switched on while the config could not be replaced (the error key is readable in the later stage)" || fail "cf-wrongcfg: the step was switched on with the old config"
[ "$(attr_of cfw 10)" = old ] && pass "cf-wrongcfg: the step still holds the old config" || fail "cf-wrongcfg: attribute $(attr_of cfw 10)"
# An update that is refused shows in Synced at once; Ready follows with the controller's next round (about 180 s).
echo "MEASURED cf-wrongcfg: $(( $(date +%s) - T_PUT )) s after the change: Ready=$(cond cfw-a Ready) Synced=$(cond cfw-a Synced)"
wc_unsynced() { [ "$(cond cfw-a Synced)" = False ]; }
wc_notready() { [ "$(cond cfw-a Ready)" = False ]; }
poll 12 wc_unsynced && pass "cf-wrongcfg: Synced is False while the update is refused" || fail "cf-wrongcfg: Synced=$(cond cfw-a Synced) while the update is refused"
poll 40 wc_notready && { echo "MEASURED cf-wrongcfg: not Ready $(( $(date +%s) - T_PUT )) s after the change"; pass "cf-wrongcfg: not Ready within a round of the controller"; } || fail "cf-wrongcfg: Ready with the old config for longer than a round"
PX __fail/off >/dev/null; T1=$(date +%s)
cfw_new() { [ "$(listing cfw | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0].requirement')" = REQUIRED ] && [ "$(api GET "/authentication/config/$(listing cfw | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0].authenticationConfig')" | jq -r '.config.attribute_name')" = new ]; }
for _ in $(seq 1 120); do cfw_new && break; sleep 5; done
cfw_new && { echo "MEASURED cf-wrongcfg: healed $(( $(date +%s) - T1 )) s after the answers were 200 again"; pass "cf-wrongcfg: healed by itself (on, with the new config)"; } || fail "cf-wrongcfg: not healed in 10 minutes"
wc_synced() { [ "$(cond cfw-a Synced)" = True ] && rdy cfw-a; }
poll 48 wc_synced && pass "cf-wrongcfg: Ready and Synced after healing" || fail "cf-wrongcfg: Ready=$(cond cfw-a Ready) Synced=$(cond cfw-a Synced) after healing"
dump cf-wrongcfg

step "cf-lost. the config of a step that is on, deleted by hand"
CID=$(listing cfb | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0].authenticationConfig')
api DELETE "/authentication/config/$CID" -o /dev/null -w "%{http_code}\n" | sed 's/^/MEASURED cf-lost: DELETE config -> HTTP /'
T0=$(date +%s); OFF=no; BACK=no
for i in $(seq 1 120); do
  r=$(listing cfb | jq -r '[.[] | select(.providerId == "conditional-user-attribute")][0] | "\(.requirement) \(.authenticationConfig // "none")"')
  [ "${r%% *}" != REQUIRED ] && OFF=yes
  [ "${r#* }" != none ] && { BACK=yes; break; }
  sleep 5
done
[ $BACK = yes ] && echo "MEASURED cf-lost: the config came back after $(( $(date +%s) - T0 )) s"
[ $OFF = no ] && pass "cf-lost: the step stayed on the whole time" || fail "cf-lost: the step was switched off"
[ $BACK = yes ] && pass "cf-lost: the config came back" || fail "cf-lost: the config did not come back in 10 minutes"
poll 60 all_ready cfb-a && pass "cf-lost: Ready again" || fail "cf-lost: not Ready"
[ "$(attr_of cfb 10)" = cfb-a ] && pass "cf-lost: the config has the declared value" || fail "cf-lost: attribute $(attr_of cfb 10)"
dump cf-lost

step "cf-secret. a step with a secret setting, while the config is refused and after"
SEC1=$(gen); SEC2=$(gen)
sec_cr() { cat <<YAML
apiVersion: $G/v1
kind: KeycloakAuthenticationExecution
metadata:
  name: cf-captcha
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  flowAlias: "registration form"
  provider: registration-recaptcha-action
  requirement: REQUIRED
  priority: 90
  configAlias: cf-captcha-config
  config:
    site.key: "$1"
    secret.key: "$2"
YAML
}
leak() { kc -n $NS get $KD cf-captcha -o json | jq --arg a "$SEC1" --arg b "$SEC2" '(.status | tostring | contains($a) or contains($b)) or (([.status.conditions[]?.message] | tostring) | contains($a) or contains($b))'; }
PX __fail/post >/dev/null
sec_cr site-one "$SEC1" | apply
LEAK=false; SAW=no
for i in $(seq 1 12); do sleep 10; [ "$(leak)" = true ] && LEAK=true; reason cf-captcha | grep -q "not on it yet" && SAW=yes; done
[ $LEAK = false ] && pass "cf-secret: no secret value in the status or the conditions while the config is refused" || fail "cf-secret: a secret value is in the status"
[ $SAW = yes ] && pass "cf-secret: status.reason says the config is not on the step yet" || fail "cf-secret: no reason ([$(reason cf-captcha)])"
SREQ=$(api GET "/authentication/flows/registration%20form/executions" | jq -r '[.[] | select(.providerId == "registration-recaptcha-action")][0].requirement')
[ "$SREQ" = DISABLED ] && pass "cf-secret: the step stays DISABLED while refused" || fail "cf-secret: the step is $SREQ"
PX __fail/off >/dev/null
poll 120 all_ready cf-captcha && pass "cf-secret: Ready after the answers are back" || { fail "cf-secret: not Ready"; msg cf-captcha; }
[ "$(leak)" = false ] && pass "cf-secret: no secret value in the status after it converged" || fail "cf-secret: a secret value is in the status"
[ "$(kc -n $NS get $KD cf-captcha -o json | jq -c '.status.configNotCompared')" = '["secret.key"]' ] && pass "cf-secret: configNotCompared names the secret setting" || fail "cf-secret: configNotCompared"
sec_cr site-two "$SEC2" | apply; sleep 200
[ "$(leak)" = false ] && pass "cf-secret: still no secret value in the status after a change of both settings" || fail "cf-secret: a secret value is in the status after the change"
dump cf-secret

step "cf-failclosed. the cluster-wide list grant removed: a changed config value and a config deleted by hand are not written"
mkflow cfk
obj cfk-a cfk 10 va | apply; obj cfk-b cfk 20 vb | apply
poll 90 all_ready cfk-a cfk-b || fail "cf-failclosed: cfk-a and cfk-b not Ready first"
CRB=$NS-keycloak-config-kog-authenticationexecution-list-executions
T0=$(date +%s); kc delete clusterrolebinding $CRB >/dev/null
refused() { kc -n $NS get $KD cfk-a -o json | jq -e '[.status.conditions[]? | select((.message // "") | test("observe failed|jq runtime"))] | length > 0' >/dev/null; }
for i in $(seq 1 60); do kc -n $NS annotate $KD cfk-a poke="$i" --overwrite >/dev/null 2>&1; refused && break; sleep 5; done
refused && pass "cf-failclosed: a refused read was measured ($(( $(date +%s) - T0 )) s)" || fail "cf-failclosed: no refused read"
# the config update writer: a declared value changed; the config create writer: the config of cfk-b deleted by hand
CIDB=$(listing cfk | jq -r '[.[] | select(.priority == 20)][0].authenticationConfig')
api DELETE "/authentication/config/$CIDB" -o /dev/null
CIDA=$(listing cfk | jq -r '[.[] | select(.priority == 10)][0].authenticationConfig')
CFGA0=$(api GET "/authentication/config/$CIDA" | jq -S -c .)
S0=$(listing cfk | jq -S -c .); EV0=$(admin_events | jq 'length')
kc -n $NS patch $KD cfk-a --type merge -p '{"spec":{"config":{"attribute_name":"va","attribute_expected_value":"changed","not":"false"}}}' >/dev/null
sleep 200
[ "$S0" = "$(listing cfk | jq -S -c .)" ] && pass "cf-failclosed: the flow is identical byte for byte (cfk-b has no config, as left by hand)" || fail "cf-failclosed: the flow changed"
[ "$CFGA0" = "$(api GET "/authentication/config/$CIDA" | jq -S -c .)" ] && pass "cf-failclosed: the config of cfk-a was not updated while the list is refused" || fail "cf-failclosed: the config of cfk-a changed"
EVR=$(admin_events | jq -c --argjson n $EV0 '.[0:(length - $n)] | map(select(.rt == "AUTH_EXECUTION" or .rt == "AUTHENTICATOR_CONFIG" or .rt == "AUTH_FLOW") | {op, rt, p})')
echo "MEASURED cf-failclosed admin events during the refusal: $EVR"
[ "$EVR" = "[]" ] && pass "cf-failclosed: no CREATE, UPDATE or DELETE of an execution, config or flow while refused" || fail "cf-failclosed: admin events $EVR"
dump cf-failclosed
T0=$(date +%s); kog $WK/pull/keycloak-config-kog-0.0.0-ci.tgz 0.0.0-ci
kc get clusterrolebinding $CRB >/dev/null 2>&1 && pass "cf-failclosed: the grant is back" || fail "cf-failclosed: grant not back"
cfk_ok() { [ "$(attr_of cfk 20)" = vb ] && [ "$(api GET "/authentication/config/$(listing cfk | jq -r '[.[] | select(.priority == 10)][0].authenticationConfig')" | jq -r '.config.attribute_expected_value')" = changed ]; }
for _ in $(seq 1 120); do cfk_ok && break; sleep 5; done
cfk_ok && { echo "MEASURED cf-failclosed: converged $(( $(date +%s) - T0 )) s after the grant came back"; pass "cf-failclosed: granted again, the config of cfk-b is back and the config of cfk-a has the new value"; } || fail "cf-failclosed: not converged"
[ "$(listing cfk | jq -r '[.[] | select(.priority == 20)][0].requirement')" = REQUIRED ] && pass "cf-failclosed: cfk-b stayed on" || fail "cf-failclosed: cfk-b is not on"

step "cf-way-back. helm upgrade from this checkout: to $OLDV, to 0.32.1, to 0.32.0, and forward again"
FLB=$(listing nlad1-blk | jq -S -c .)
IDB=$(kc -n $NS get $KD nlad1-a nlad1-b nlad1-s -o json | jq -c '[.items[] | {n: .metadata.name, id: .status.id}] | sort_by(.n)')
hm pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog --version 0.32.1 -d $WK/pull >/dev/null 2>&1 || fail "cf-way-back: 0.32.1 could not be pulled"
hm pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog --version 0.32.0 -d $WK/pull >/dev/null 2>&1 || fail "cf-way-back: 0.32.0 could not be pulled"
kog_try() { # kog_try TGZ: a helm upgrade whose exit status is measured, never fatal
  hm upgrade --install keycloak-config-kog "$1" -n $NS --reset-values $(only_kinds "$1") \
    --set keycloak.baseUrl=${KOG_BASEURL:-$KC_URL} --set auth.externalSecret.tokenEndpoint=$KC_URL/realms/master/protocol/openid-connect/token \
    --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/wb.log 2>&1
}
wb() { # wb VERSION TGZ EXPECT(applied|refused)
  kog_try "$2"; local rc=$?
  echo "MEASURED way-back $1: helm exit $rc: $(tail -3 $WK/wb.log | tr '\n' ' ' | cut -c1-400)"
  echo "MEASURED way-back $1: release $(hm status keycloak-config-kog -n $NS -o json | jq -c '{status: .info.status, version: .version}')"
  if [ "$3" = applied ]; then
    [ $rc = 0 ] && pass "way-back $1: the helm upgrade is APPLIED" || fail "way-back $1: the helm upgrade exit $rc, expected applied"
    waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "way-back $1: every RestDefinition Ready" || fail "way-back $1: RDs not Ready"
  else
    [ $rc != 0 ] && grep -q "append-only" $WK/wb.log && pass "way-back $1: the helm upgrade is REFUSED (append-only), measured" || fail "way-back $1: exit $rc, expected refused"
  fi
  poll 120 all_ready nlad1-a nlad1-b nlad1-s && pass "way-back $1: the ladder is Ready" || { fail "way-back $1: ladder not Ready"; objstate; }
  [ "$IDB" = "$(kc -n $NS get $KD nlad1-a nlad1-b nlad1-s -o json | jq -c '[.items[] | {n: .metadata.name, id: .status.id}] | sort_by(.n)')" ] && pass "way-back $1: ids equal" || fail "way-back $1: ids changed"
  [ "$FLB" = "$(listing nlad1-blk | jq -S -c .)" ] && pass "way-back $1: the flow is unchanged" || fail "way-back $1: the flow changed"
}
for n in cf-captcha cfk-a cfk-b cfb-a; do kc -n $NS delete $KD $n --wait=true --timeout=180s >/dev/null 2>&1; done
wb $OLDV ./keycloak-config-kog-$OLDV.tgz applied
wb 0.32.1 $WK/pull/keycloak-config-kog-0.32.1.tgz applied
wb 0.32.0 $WK/pull/keycloak-config-kog-0.32.0.tgz refused
wb this-checkout-again $WK/pull/keycloak-config-kog-0.0.0-ci.tgz applied
dump cf-way-back
