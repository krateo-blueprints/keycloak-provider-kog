#!/usr/bin/env bash
# Proof, on a throwaway kind cluster with a real Keycloak, that a KeycloakUser password can be given as a ready-made hash from a Secret, and
# that objects with a plain value behave exactly as with the published version before:
#
#   OASGEN_VERSION=1.18.0 KC_CHART_VERSION=0.17.0 tests/password-hash/run.sh
#
# The run starts on the published chart (KOG_PUBLISHED), moves to this checkout, goes back and comes forward again. Every request the
# controllers send passes tests/password-hash/recorder.py, so "the same request" and "no request" are read there and not guessed.
#   PASS/FAIL  what the chart promises        FACT  what Keycloak or the controller does, for the documentation
# Needs kind, kubectl, helm, jq, curl, openssl, docker, python3 with pyyaml and argon2-cffi. Every password is generated inside the run and
# none is printed. Exit status: number of FAIL lines.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=kc-password-hash KOG_KINDS="user" KOG_PUBLISHED=${KOG_PUBLISHED:-0.37.0}
BEFORE_KOG_HOOK=start_recorder CLEANUP_HOOK=collect
. "$ROOT/tests/lib/kind-stack.sh"
KEYCLOAK=keycloak-service.keycloak-system.svc.cluster.local:8080
KC_URL=http://recorder.$NS.svc.cluster.local:8080
KU=keycloakuser.keycloak.ogen.krateo.io
CRD=keycloakusers.keycloak.ogen.krateo.io
R=hash-test
fact() { echo "FACT  $*"; }
check() { local t=$1; shift; if "$@"; then pass "$t"; else fail "$t"; fi; }
is() { [ "$2" = "$3" ] && pass "$1" || fail "$1: expected '$3', got '$2'"; }

start_recorder() {
  kc -n $NS create configmap recorder --from-file="$HERE/recorder.py" >/dev/null
  kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: recorder
spec:
  selector:
    matchLabels:
      app: recorder
  template:
    metadata:
      labels:
        app: recorder
    spec:
      containers:
        - name: recorder
          image: python:3.13-alpine
          command:
            - python3
            - /app/recorder.py
          env:
            - name: UPSTREAM
              value: $KEYCLOAK
            - name: RECORD
              value: /record/log
          ports:
            - containerPort: 8080
          volumeMounts:
            - name: app
              mountPath: /app
            - name: record
              mountPath: /record
      volumes:
        - name: app
          configMap:
            name: recorder
        - name: record
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: recorder
spec:
  selector:
    app: recorder
  ports:
    - port: 8080
YAML
  kc -n $NS rollout status deploy/recorder --timeout=300s >/dev/null && pass "recorder between the controllers and Keycloak" || { fail "recorder"; exit 1; }
}
# The logs are kept per phase, because a moved chart can replace the controller pod.
logs() { # logs PHASE
  mkdir -p "$WK/logs"; local d
  for d in $(kc -n $NS get deploy -o name | grep -v recorder); do kc -n $NS logs "$d" --tail=-1 > "$WK/logs/$1-$(basename "$d").txt" 2>&1; done
  kc get events -A -o json > "$WK/logs/$1-events.json" 2>&1
  kc -n $NS get $KU -o yaml > "$WK/logs/$1-objects.yaml" 2>&1
  kc -n keycloak-system logs statefulset/keycloak --tail=-1 > "$WK/logs/$1-keycloak.txt" 2>&1
}
collect() { # the exit trap: nothing that holds a generated secret leaves the machine
  kc -n $NS get $KU -o json 2>/dev/null | jq -r '.items[]|.metadata.name as $n|.status.conditions[]?|[$n,.type,.status,.reason,.message]|@tsv' > "$OUT/conditions.tsv"
  kc -n $NS get restdefinition -o yaml > "$OUT/restdefinition.yaml" 2>&1
  rec 2>/dev/null | jq -r '[(.t | todate), .m, .s, (.b.username // .p), (if .b.credentials then "credential" else "-" end)] | @tsv' > "$OUT/requests.tsv"   # no values
}

# ---- what was sent
rec() { kc -n $NS exec deploy/recorder -- cat /record/log; }
mark() { rec | wc -l | tr -d ' '; }
sent() { rec | tail -n +$(($1 + 1)) | jq -c --arg u "$2" --arg m "$3" 'select(.m == $m and .b.username == $u)'; }   # sent MARK USER METHOD
nsent() { sent "$1" "$2" "$3" | wc -l | tr -d ' '; }
ncred() { sent "$1" "$2" PUT | jq -c 'select(.b.credentials)' | wc -l | tr -d ' '; }
wait_sent() { local _; for _ in $(seq 1 60); do [ "$(nsent "$1" "$2" "$3")" -gt 0 ] && return 0; sleep 5; done; return 1; }

# ---- people in Keycloak
uid() { api_admin GET "/$R/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
field() { api_admin GET "/$R/users?username=$1&exact=true" | jq -r ".[0].$2"; }
sql() { kc -n keycloak-system exec deploy/keycloak-postgres -- psql -U keycloak -d keycloak -Atc "$1"; }
# the stored credentials of a person: id, type, date, and a digest of the content
stored() { sql "select c.type,c.id,c.created_date,md5(coalesce(c.secret_data,'')||coalesce(c.credential_data,'')) from credential c join user_entity u on u.id=c.user_id where u.username='$1' order by 1,2"; }
nhistory() { sql "select count(*) from credential c join user_entity u on u.id=c.user_id where u.username='$1' and c.type='password-history'"; }
signin() { # signin USER PASSWORD-FILE: the HTTP code of a password sign-in
  curl -sS -o "$WK/signin" -w '%{http_code}' "$LOCAL/realms/$R/protocol/openid-connect/token" -d grant_type=password -d client_id=probe \
    --data-urlencode "username=$1" --data-urlencode "password@$2"
}
wrong() { # wrong LABEL USER PASSWORD-FILE: refused because of the password (the token endpoint answers 400 invalid_grant), not for another reason
  local code; code=$(signin "$2" "$3"); is "$1" "$code $(jq -r '.error + ": " + .error_description' "$WK/signin")" "400 invalid_grant: Invalid user credentials"
}
wait_signin() { local _; for _ in $(seq 1 "$3"); do [ "$(signin "$1" "$2")" = 200 ] && return 0; sleep 5; done; return 1; }

# ---- Secrets and objects. P/NAME is the password, P/NAME.secret and P/NAME.data the two texts of its hash.
P=$WK/p; mkdir -p "$P"; : > "$WK/needles"
pw() { gen > "$P/$1"; cat "$P/$1" >> "$WK/needles"; echo >> "$WK/needles"; }
mkhash() { # mkhash NAME ALGORITHM: a password and its hash, made outside Keycloak
  pw "$1"; python3 "$ROOT/hack/make-password-hash.py" "$2" "$P/$1.secret" "$P/$1.data" < "$P/$1" || { fail "hash $1"; exit 1; }
  jq -r '.value, .salt' "$P/$1.secret" >> "$WK/needles"
}
put_secret() { # put_secret NAME FILE: create or replace, key "password"
  kc -n $NS create secret generic "$1" --from-file=password="$2" --dry-run=client -o yaml | kc -n $NS apply -f - >/dev/null
}
c_value() { jq -nc --arg s "$1" --arg a "${2:-}" '[{type: "password", valueSecretRef: {name: $s, key: "password"}} + (if $a == "" then {} else {applyOn: $a} end)]'; }
c_hash() { jq -nc --arg s "$1" --rawfile d "$2" --arg a "${3:-}" '[{type: "password", credentialData: $d, secretDataSecretRef: {name: $s, key: "password"}} + (if $a == "" then {} else {applyOn: $a} end)]'; }
user() { # user NAME CREDENTIALS-JSON
  jq -n --arg n "$1" --arg ns $NS --arg r $R --argjson c "$2" '{apiVersion: "keycloak.ogen.krateo.io/v1", kind: "KeycloakUser", metadata: {name: $n, namespace: $ns},
    spec: ({configurationRef: {name: "keycloak-admin", namespace: $ns}, realm: $r, username: $n, enabled: true, firstName: "First", lastName: "Last",
      email: ($n + "@example.com"), emailVerified: true, requiredActions: []} + (if $c == null then {} else {credentials: $c} end))}' | kc apply -f - 2>&1
}
edit() { kc -n $NS patch $KU "$1" --type merge -p "$(jq -nc --arg f "$2" '{spec: {firstName: $f}}')" >/dev/null; }
creds() { kc -n $NS patch $KU "$1" --type merge -p "$(jq -nc --argjson c "$2" '{spec: {credentials: $c}}')" 2>&1; }
says() { kc -n $NS get $KU "$1" -o json | jq -r '.status.conditions[]?|select(.status != "True")|"\(.type)=\(.status) \(.reason): \(.message)"'; }
wait_says() { local _; for _ in $(seq 1 100); do says "$1" | grep -qE -- "$2" && return 0; sleep 5; done; return 1; }
wait_ready() { local u; for u in "$@"; do waitfor 100 ready $KU "$u" && pass "$u is Ready" || { fail "$u is not Ready"; says "$u"; }; done; }
has_rule() { kc get crd $CRD -o json | grep -q 'needs exactly one of valueSecretRef'; }
no_rule() { ! has_rule; }
move() { # move TGZ LABEL CHECK: move the chart and wait until the CRD is the one of that version
  kog_install upgrade "$1" > $WK/move.log 2>&1 && pass "helm upgrade to $2" || { fail "helm upgrade to $2"; tail -20 $WK/move.log; exit 1; }
  waitfor 120 "$3" && pass "the CRD is the one of $2" || { fail "the CRD did not move to $2"; kc -n $NS get restdefinition -o json | jq -c '.items[].status.conditions'; exit 1; }
  waitfor 60 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "RestDefinition Ready on $2" || fail "RestDefinition not Ready on $2"
  kc -n $NS rollout status deploy/"$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | sed 's|.*/||')" --timeout=300s >/dev/null || fail "controller not rolled out on $2"
}
idle() { # idle LABEL USER...: nothing is sent for anybody over two polls, and no stored credential changes
  local label=$1 m u; shift; m=$(mark); for u in "$@"; do stored "$u" > "$WK/idle-$u"; done
  sleep $((2 * IV + 40))
  for u in "$@"; do is "$label: $u: no request in two polls" "$(nsent "$m" "$u" PUT)" 0; is "$label: $u: stored credentials unchanged" "$(stored "$u")" "$(cat "$WK/idle-$u")"; done
}

stack_up
waitfor 60 kc get crd $CRD && pass "KeycloakUser CRD served" || { fail "no CRD"; exit 1; }
check "the published version has no such rule" no_rule
dep=$(kc -n $NS get deploy -o name | grep -E -- '-user-controller$' | head -1)
v=$(kc -n $NS logs "$dep" --tail=-1 | grep -m1 resyncInterval | sed -nE 's/.*resyncInterval"?[=:] ?"?([0-9a-z.]+)"?.*/\1/p')
IV=$(python3 -c "import re,sys; print(int(sum(float(n)*{'h':3600,'m':60,'s':1}[u] for n,u in re.findall(r'([0-9.]+)([hms])', sys.argv[1]))) or 180)" "$v"); echo "poll interval: '$v' = ${IV}s"
is "realm with events made" "$(api_admin POST "" -o /dev/null -w '%{http_code}' -d "{\"realm\":\"$R\",\"enabled\":true,\"sslRequired\":\"none\",\"eventsEnabled\":true,\"adminEventsEnabled\":true,\"adminEventsDetailsEnabled\":true,\"clients\":[{\"clientId\":\"probe\",\"publicClient\":true,\"directAccessGrantsEnabled\":true}]}")" 201
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakUserConfiguration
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

step "1. objects with a plain value on $KOG_PUBLISHED"
OLDIES="oldval oldonce oldotp oldnocred"
for u in oldval oldonce oldotp; do pw $u; put_secret s-$u "$P/$u"; done
printf '{"value":"%s"}' "$(gen)" > "$P/otp"; put_secret s-otp "$P/otp"
OTPCRED=$(c_value s-oldotp | jq -c '. + [{type: "otp", userLabel: "app", credentialData: "{\"subType\":\"totp\",\"digits\":6,\"period\":30,\"algorithm\":\"HmacSHA1\"}", secretDataSecretRef: {name: "s-otp", key: "password"}}]')
M0=$(mark)
user oldval "$(c_value s-oldval)"; user oldonce "$(c_value s-oldonce create)"; user oldotp "$OTPCRED"; user oldnocred null
# two objects that never worked: no ref at all, and an inline value without a ref
user oldneither '[{"type":"password"}]'; user oldinline '[{"type":"password","value":"inline-not-a-secret"}]'
wait_ready $OLDIES
wait_says oldneither 'not found on the custom resource' && pass "oldneither is refused on $KOG_PUBLISHED" || { fail "oldneither"; says oldneither; }
for u in oldval oldonce; do is "$u signs in" "$(signin $u "$P/$u")" 200; done
edits() { # edits TAG: one edit per object, and what is sent for it
  local u m; m=$(mark); for u in $OLDIES; do edit $u "$1"; done
  for u in $OLDIES; do wait_sent "$m" $u PUT || fail "$u: no update after the edit"; sent "$m" $u PUT | head -1 | jq -cS 'del(.t) | .b.firstName = "x"' > "$WK/put-$1-$u"; done
}
edits before; sleep $((IV + 20))
label_write() { # label_write TAG: how often a write of only a label sends the password again
  local m; m=$(mark); kc -n $NS label secret s-oldval touched="$1" --overwrite >/dev/null; sleep $((IV + 60)); ncred "$m" oldval
}
LBEFORE=$(label_write before); fact "$KOG_PUBLISHED: a write of only a label sends the password $LBEFORE time(s) again"
sleep $((IV + 20))
for u in $OLDIES; do stored $u > "$WK/stored-$u"; done; logs published

step "2. move to this checkout: nothing changes for them"
M=$(mark)
move "$KOG_CHECKOUT" checkout has_rule
is "all three rules are in the CRD" "$(kc get crd $CRD -o json | jq '[.spec.versions[] | select(.served) | .schema.openAPIV3Schema.properties.spec.properties.credentials.items["x-kubernetes-validations"] | length] | max')" 3
is "the generator left no rule out" "$(kc -n $NS get restdefinition -o json | jq '[.items[].status.schemaWarnings[]? | select(contains("CELRuleDropped"))] | length')" 0
sleep $((2 * IV + 40))
for u in $OLDIES; do
  is "$u: no request after the move, two polls" "$(nsent "$M" $u PUT)" 0
  is "$u: stored credentials unchanged" "$(stored $u)" "$(cat "$WK/stored-$u")"
  check "$u is Ready after the move" ready $KU $u
done
edits after
for u in $OLDIES; do cmp -s "$WK/put-before-$u" "$WK/put-after-$u" && pass "$u: the update sends the same request as before" || { fail "$u: the update request differs"; for t in before after; do jq -c 'del(.b.credentials[]?.value)' "$WK/put-$t-$u"; done; }; done
sleep $((IV + 20)); LAFTER=$(label_write after); is "a write of only a label sends the password as often as before" "$LAFTER" "$LBEFORE"
user newval "$(c_value s-oldval)"; user newonce "$(c_value s-oldonce create)"; user newotp "$OTPCRED"; user newnocred null
for u in val once otp nocred; do
  wait_sent "$M" new$u POST || fail "new$u: not created"
  for t in old new; do sent "$M0" $t$u POST | head -1 | jq -cS 'del(.t)' | sed "s/$t$u/name/g" > "$WK/post-$t-$u"; done
  cmp -s "$WK/post-old-$u" "$WK/post-new-$u" && pass "$u: the create sends the same request as before" || fail "$u: the create request differs"
done
M1=$M
wait_says oldneither 'exactly one of them is needed' && pass "oldneither is still refused, with a clear message" || { fail "oldneither: message"; says oldneither; }
is "oldneither: nothing was sent" "$(nsent "$M1" oldneither POST)" 0
fact "an object stored before with an inline value and no ref: created $(nsent "$M1" oldinline POST) time(s), person in Keycloak: $([ -n "$(uid oldinline)" ] && echo yes || echo no)"

step "3. a new person with a hash"
mkhash argon argon2; mkhash pbkdf pbkdf2-sha512; mkhash once argon2; mkhash temp argon2
pw wrong
for h in argon pbkdf once temp; do put_secret s-$h "$P/$h.secret"; done
user argon "$(c_hash s-argon "$P/argon.data")"; user pbkdf "$(c_hash s-pbkdf "$P/pbkdf.data" always)"; user once "$(c_hash s-once "$P/once.data" create)"
user temp "$(c_hash s-temp "$P/temp.data" | jq -c '.[0].temporary = true')"
wait_ready argon pbkdf once temp
for u in argon pbkdf once; do
  stored $u > "$WK/first-$u"
  is "$u signs in with the password" "$(signin $u "$P/$u")" 200; wrong "$u: a wrong password is refused" $u "$P/wrong"; sleep 3
  [ "$(stored $u)" = "$(cat "$WK/first-$u")" ] && fact "$u: the stored hash is the given one after the first sign-in" || fact "$u: Keycloak made the hash again at the first sign-in (now $(sql "select c.credential_data::json->>'algorithm' from credential c join user_entity u on u.id=c.user_id where u.username='$u'"))"
  is "$u signs in again" "$(signin $u "$P/$u")" 200
done
is "temporary: the person must choose a new password" "$(field temp 'requiredActions|join(",")')" UPDATE_PASSWORD
[ -z "$(kc -n $NS get $KU argon -o json | jq -r '.spec.credentials[0].value // .spec.credentials[0].secretData // empty')" ] && pass "the object holds only the reference" || fail "the object holds a value"

# a person who is in Keycloak already, with a password of their own, and then gets an object with a hash
pw own; mkhash adopted argon2; put_secret s-adopted "$P/adopted.secret"
is "a person made in Keycloak" "$(api_admin POST "/$R/users" -o /dev/null -w '%{http_code}' -d "$(jq -nc --rawfile p "$P/own" '{username: "adopted", enabled: true, firstName: "First", lastName: "Last", email: "adopted@example.com", emailVerified: true, credentials: [{type: "password", value: $p}]}')")" 201
M=$(mark); user adopted "$(c_hash s-adopted "$P/adopted.data")"; wait_ready adopted; sleep $((IV + 40))
fact "adopted: $(nsent "$M" adopted PUT) update(s) after the object was made; own password: $(signin adopted "$P/own"), password of the hash: $(signin adopted "$P/adopted")"
edit adopted changed; wait_signin adopted "$P/adopted" 60 && pass "adopted: after a change of the object the password of the hash signs in" || { fail "adopted: the hash never arrived"; says adopted; }

step "4. an existing person: plain value to hash, to another hash, back to the plain value"
mkhash second pbkdf2-sha512; mkhash third argon2; for h in second third; do put_secret s-$h "$P/$h.secret"; done
CID=$(stored oldval | cut -d'|' -f2)
T=$(date +%s); creds oldval "$(c_hash s-second "$P/second.data")"; wait_signin oldval "$P/second" 100 && pass "plain value to hash: the new password signs in" || { fail "plain value to hash"; says oldval; }
fact "plain value to hash took $(($(date +%s) - T)) s (a new Secret name)"
wrong "the old password is refused" oldval "$P/oldval"
is "it is the same credential, replaced" "$(stored oldval | cut -d'|' -f2)" "$CID"
T=$(date +%s); creds oldval "$(c_hash s-third "$P/third.data")"; wait_signin oldval "$P/third" 100 && pass "hash to another hash, new Secret name: signs in" || { fail "hash to hash"; says oldval; }
fact "hash to hash took $(($(date +%s) - T)) s (a new Secret name)"
wrong "the second password is refused" oldval "$P/second"
creds oldval "$(c_value s-oldval)"; wait_signin oldval "$P/oldval" 100 && pass "back to the plain value: signs in" || { fail "back to the plain value"; says oldval; }
wrong "the third password is refused" oldval "$P/third"

step "5. only the content of the Secret changes"
mkhash argon-new argon2; mkhash once-new argon2
sleep $((IV + 20)); M=$(mark); T=$(date +%s); stored once > "$WK/once"
kc -n $NS label secret s-argon touched=yes >/dev/null; sleep $((IV + 60)); fact "a write of only a label to the Secret of a hash sends it $(ncred "$M" argon) time(s) again"
M=$(mark); T=$(date +%s); put_secret s-argon "$P/argon-new.secret"; put_secret s-once "$P/once-new.secret"
if wait_signin argon "$P/argon-new" 120; then fact "a new hash in the same Secret: noticed after $(($(date +%s) - T)) s"; pass "a changed Secret is noticed by this version"; wrong "the former password is refused" argon "$P/argon"
else fail "a changed Secret is NOT noticed in 600 s"; fi
sleep $((IV + 20))
is "applyOn create: a changed Secret sends no credential" "$(ncred "$M" once)" 0; is "applyOn create: stored credential unchanged" "$(stored once)" "$(cat "$WK/once")"

# an object without a note of its Secrets: deleted with orphan, the Secret changed, the object made again
mkhash orphan argon2; mkhash orphan-new argon2; mkhash orphan-later argon2; pw orphanval; pw orphanval-new
put_secret s-orphan "$P/orphan.secret"; put_secret s-orphanval "$P/orphanval"
user orphan "$(c_hash s-orphan "$P/orphan.data")"; user orphanval "$(c_value s-orphanval)"; wait_ready orphan orphanval
for u in orphan orphanval; do
  uid $u > "$WK/uid-$u"; kc -n $NS annotate $KU $u krateo.io/deletion-policy=orphan >/dev/null; kc -n $NS delete $KU $u --timeout=300s >/dev/null
  is "$u: the object is gone, the person stays" "$(kc -n $NS get $KU $u --ignore-not-found -o name)|$(uid $u)" "|$(cat "$WK/uid-$u")"
done
put_secret s-orphan "$P/orphan-new.secret"; put_secret s-orphanval "$P/orphanval-new"
M=$(mark); user orphan "$(c_hash s-orphan "$P/orphan.data")"; user orphanval "$(c_value s-orphanval)"; wait_ready orphan orphanval; sleep $((2 * IV + 40))
for u in orphan orphanval; do
  fact "$u: object made again after the Secret changed: $(nsent "$M" $u PUT) update(s) in two polls; password from before: $(signin $u "$P/$u"), password now in the Secret: $(signin $u "$P/$u-new")"
done
put_secret s-orphan "$P/orphan-later.secret"; edit orphanval changed
wait_signin orphan "$P/orphan-later" 120 && pass "orphan: the next change of the Secret is noticed" || fail "orphan: the next change of the Secret is not noticed"
wait_signin orphanval "$P/orphanval-new" 60 && pass "orphanval: a change of the object sends the password now in the Secret" || fail "orphanval: the password never arrived"

step "6. hashes that cannot work, on people with a working password"
mkhash good argon2; put_secret s-good "$P/good.secret"
printf '{"value":"%s' "$(jq -r .value "$P/good.secret")" > "$P/broken"; put_secret s-broken "$P/broken"
jq -c 'del(.salt)' "$P/good.secret" > "$P/nosalt"; put_secret s-nosalt "$P/nosalt"
printf '$argon2id$v=19$m=7168,t=5,p=1$%s$%s' "$(jq -r '.salt|rtrimstr("==")' "$P/good.secret")" "$(jq -r '.value|rtrimstr("=")' "$P/good.secret")" > "$P/phc"; put_secret s-phc "$P/phc"
jq -c '.algorithm = "argon3"' "$P/good.data" > "$P/unknown.data"; jq -c 'del(.algorithmData.memory)' "$P/good.data" > "$P/nomem.data"; echo '{' > "$P/nojson.data"
BAD="b-broken b-phc b-nosalt b-unknown b-nomem b-nojson b-nokey b-nosecret"
for u in $BAD; do user $u "$(c_hash s-good "$P/good.data")" >/dev/null; done; wait_ready $BAD
for u in $BAD; do is "$u signs in before" "$(signin $u "$P/good")" 200; stored $u > "$WK/good-$u"; done
M=$(mark)
creds b-broken "$(c_hash s-broken "$P/good.data")"; creds b-phc "$(c_hash s-phc "$P/good.data")"; creds b-nosalt "$(c_hash s-nosalt "$P/good.data")"
creds b-unknown "$(c_hash s-good "$P/unknown.data")"; creds b-nomem "$(c_hash s-good "$P/nomem.data")"; creds b-nojson "$(c_hash s-good "$P/nojson.data")"
creds b-nokey "$(c_hash s-good "$P/good.data" | jq -c '.[0].secretDataSecretRef.key = "other"')"; creds b-nosecret "$(c_hash s-none "$P/good.data")"
refused() { wait_says "$1" "$2" && pass "$1: refused: $(says "$1" | grep -E -- "$2" | head -1 | cut -c1-330)" || { fail "$1: no such message"; says "$1"; }; }
refused b-broken 'does not hold a JSON object'; refused b-phc 'does not hold a JSON object'; refused b-nosalt 'no usable "?\\?"salt'
refused b-unknown 'algorithm must be argon2'; refused b-nomem 'algorithmData of argon2 needs'; refused b-nojson 'credentialData is not a JSON object'
refused b-nokey 'other'; refused b-nosecret 's-none'
for u in $BAD; do is "$u: nothing was sent" "$(nsent "$M" $u PUT)" 0; is "$u: the stored password is untouched" "$(stored $u)" "$(cat "$WK/good-$u")"; is "$u still signs in" "$(signin $u "$P/good")" 200; done
pw empty-before; put_secret s-before "$P/empty-before"; : > "$P/empty"; put_secret s-empty "$P/empty"
user b-empty "$(c_value s-before)"; wait_ready b-empty; is "b-empty signs in before" "$(signin b-empty "$P/empty-before")" 200; stored b-empty > "$WK/good-b-empty"; M=$(mark)
creds b-empty "$(c_value s-empty)"; refused b-empty 'valueSecretRef is empty'
is "b-empty: nothing was sent" "$(nsent "$M" b-empty PUT)" 0; is "b-empty: the stored password is untouched" "$(stored b-empty)" "$(cat "$WK/good-b-empty")"; is "b-empty still signs in" "$(signin b-empty "$P/empty-before")" 200
user b-new "$(c_hash s-broken "$P/good.data")"; refused b-new 'does not hold a JSON object'; [ -z "$(uid b-new)" ] && pass "b-new: nobody was created" || fail "b-new was created"
creds b-broken "$(c_hash s-good "$P/good.data")"; waitfor 100 ready $KU b-broken && pass "b-broken: Ready again with a good hash" || fail "b-broken does not recover"
deny() { # deny TEXT CREDENTIALS: the API server refuses it, as a change of an object and as a new one
  local o; o=$(creds b-nokey "$2"); echo "$o" | grep -q "$1" && pass "the API server refuses the change: $1" || fail "the change is not refused ($1): $o"
  o=$(user b-denied "$2"); echo "$o" | grep -q "$1" && pass "the API server refuses the new object: $1" || fail "the new object is not refused ($1): $o"
  is "no such object was made ($1)" "$(kc -n $NS get $KU b-denied --ignore-not-found -o name)" ""; kc -n $NS delete $KU b-denied --ignore-not-found >/dev/null
}
M=$(mark)
deny 'needs exactly one of' "$(c_hash s-good "$P/good.data" | jq -c '.[0].valueSecretRef = {name: "s-oldval", key: "password"}')"
deny 'needs exactly one of' '[{"type":"password"}]'
deny 'needs credentialData' "$(c_hash s-good "$P/good.data" | jq -c 'del(.[0].credentialData)')"
deny 'takes no value' "$(c_hash s-good "$P/good.data" | jq -c '.[0].value = "x"')"
is "nothing was sent for any of them" "$(nsent "$M" b-nokey PUT)$(nsent "$M" b-denied POST)" 00
creds oldotp "$OTPCRED" | grep -q 'patched' && pass "an otp credential is accepted as before" || fail "an otp credential is refused"

step "7. the same hash again and again"
idle "hash" argon pbkdf once
is "password history of 3 set" "$(api_admin PUT "/$R" -o /dev/null -w '%{http_code}' -d '{"passwordPolicy":"passwordHistory(3)"}')" 204
stored argon > "$WK/again"; stored once > "$WK/again-once"
for i in 1 2 3 4; do M=$(mark); edit argon "again$i"; edit once "again$i"; edit oldval "again$i"; wait_sent "$M" argon PUT || fail "argon: no update $i"; wait_sent "$M" once PUT || fail "once: no update $i"; sleep 5; done
fact "argon, 4 updates with the same hash and a history of 3: $(nhistory argon) history rows, date of the password $([ "$(stored argon | grep '^password|' | cut -d'|' -f3)" = "$(cut -d'|' -f3 "$WK/again")" ] && echo unchanged || echo changed), answers: $(sent 0 argon PUT | tail -4 | jq -r .s | tr '\n' ' ')"
fact "oldval, a plain value with the same history: answers: $(sent 0 oldval PUT | tail -4 | jq -r .s | tr '\n' ' ')"
is "once (applyOn create): 4 updates do not touch the credential" "$(stored once)" "$(cat "$WK/again-once")"
is "argon still signs in" "$(signin argon "$P/argon-new")" 200
fact "admin events for argon's updates: $(api_admin GET "/$R/admin-events?max=1000&resourcePath=users/$(uid argon)&operationTypes=UPDATE" | jq length)"
is "length of 60 set" "$(api_admin PUT "/$R" -o /dev/null -w '%{http_code}' -d '{"passwordPolicy":"length(60)"}')" 204
user short-hash "$(c_hash s-good "$P/good.data")" >/dev/null; user short-value "$(c_value s-oldval)" >/dev/null
waitfor 60 ready $KU short-hash && fact "a hash of a password the policy would refuse (length 60) is accepted, sign-in $(signin short-hash "$P/good")" || fact "a hash is refused under length(60): $(says short-hash)"
wait_says short-value '400' && pass "control: the plain value is refused by the policy" || { fail "control: the plain value is not refused"; says short-value; }
is "policy cleared" "$(api_admin PUT "/$R" -o /dev/null -w '%{http_code}' -d '{"passwordPolicy":""}')" 204
# oldval's last change was refused by the history and is tried again at growing intervals; the next steps need it settled. Ready doesn't tell:
# a change of the object goes straight to the update, and a refused update sets only Synced=False. So wait until the change is in Keycloak.
arrived() { [ "$(field oldval firstName)" = again4 ]; }
waitfor 100 arrived && pass "oldval: the change refused by the history arrives once the policy is gone" || { fail "oldval: the refused change never arrived"; says oldval; }
waitfor 100 kc -n $NS wait $KU/oldval --for=condition=Synced --timeout=5s && pass "oldval is Synced" || { fail "oldval is not Synced"; says oldval; }

step "8. nothing of a hash or password in status, events or logs"
logs checkout
api_admin GET "/$R/admin-events?max=5000" > "$WK/logs/admin-events.json"; api_admin GET "/$R/events?max=5000" > "$WK/logs/events.json"
echo "searched: $(wc -l < "$WK/needles") texts in $(ls "$WK/logs" | wc -l) files, $(cat "$WK"/logs/* | wc -c) bytes; $(jq length "$WK/logs/admin-events.json") admin events, $(jq '[.[]|select(.representation)]|length' "$WK/logs/admin-events.json") with details"
rec > "$WK/record"; check "control: the search finds them in the record of the requests" grep -qFf "$WK/needles" "$WK/record"
for f in "$WK"/logs/*; do grep -qFf "$WK/needles" "$f" && fail "a hash or password is in $(basename "$f")" || pass "nothing in $(basename "$f")"; done

step "9. what Keycloak itself does with such a hash (why the chart checks it)"
direct() { # direct NAME SECRET-FILE DATA-FILE
  api_admin PUT "/$R/users/$(uid "$1")" -o "$WK/direct" -w '%{http_code}' -d "$(jq -nc --rawfile s "$2" --rawfile d "$3" --arg n "$1" '{username: $n, credentials: [{type: "password", secretData: $s, credentialData: $d}]}')"
}
fact "unknown algorithm sent directly: HTTP $(direct b-unknown "$P/good.secret" "$P/unknown.data"), sign-in afterwards $(signin b-unknown "$P/good")"
fact "broken JSON sent directly: HTTP $(direct b-nosalt "$P/broken" "$P/good.data"), sign-in afterwards $(signin b-nosalt "$P/good")"
fact "an empty value sent directly: HTTP $(api_admin PUT "/$R/users/$(uid b-empty)" -o /dev/null -w '%{http_code}' -d '{"username":"b-empty","credentials":[{"type":"password","value":""}]}'), sign-in afterwards $(signin b-empty "$P/empty-before")"

step "10. back to $KOG_PUBLISHED and forward again"
for u in argon once; do stored $u > "$WK/back-$u"; done; M=$(mark)
move "$KOG_START" "$KOG_PUBLISHED" no_rule
idle "on $KOG_PUBLISHED" argon once oldval
for u in argon once; do fact "$u on $KOG_PUBLISHED, untouched: Ready=$(ready $KU $u && echo True || echo False) $(says $u | head -2 | cut -c1-250 | tr '\n' ' ')"; done
M=$(mark); edit argon back; edit once back; edit oldval back
wait_sent "$M" oldval PUT && pass "oldval: updates work on $KOG_PUBLISHED" || fail "oldval: no update on $KOG_PUBLISHED"
sleep $((IV + 30))
for u in argon once; do
  fact "$u on $KOG_PUBLISHED, edited: $(nsent "$M" $u PUT) update(s) sent, firstName in Keycloak '$(field $u firstName)': $(says $u | cut -c1-330 | tr '\n' ' ')"
  is "$u: stored password untouched on $KOG_PUBLISHED" "$(stored $u)" "$(cat "$WK/back-$u")"
done
is "argon signs in on $KOG_PUBLISHED" "$(signin argon "$P/argon-new")" 200; is "once signs in on $KOG_PUBLISHED" "$(signin once "$P/once")" 200
user back-new "$(c_hash s-good "$P/good.data")"; sleep 60; fact "a new person with a hash on $KOG_PUBLISHED: $([ -n "$(uid back-new)" ] && echo created || echo 'not created'): $(says back-new | head -2 | cut -c1-300 | tr '\n' ' ')"
creds once "$(c_value s-oldonce create)"; waitfor 100 ready $KU once && pass "once: given a plain value again it is Ready on $KOG_PUBLISHED" || { fail "once: not Ready with a plain value"; says once; }
is "once: applyOn create, so the password stays" "$(signin once "$P/once")" 200
kc -n $NS delete $KU pbkdf --timeout=300s >/dev/null && [ -z "$(uid pbkdf)" ] && pass "pbkdf: deleting works on $KOG_PUBLISHED" || fail "pbkdf: not deleted"
logs back
move "$KOG_CHECKOUT" "the checkout again" has_rule
waitfor 120 ready $KU argon && pass "argon: Ready again by itself" || { fail "argon: not Ready after the second move"; says argon; }
is "argon: the edit made in between arrived" "$(field argon firstName)" back; is "argon signs in" "$(signin argon "$P/argon-new")" 200
waitfor 120 ready $KU back-new && is "back-new: created now, signs in" "$(signin back-new "$P/good")" 200 || { fail "back-new: not created"; says back-new; }
logs end; for f in "$WK"/logs/back-* "$WK"/logs/end-*; do grep -qFf "$WK/needles" "$f" && fail "a hash or password is in $(basename "$f")" || pass "nothing in $(basename "$f")"; done

echo; echo "SUMMARY oasgen $OASGENV, Keycloak chart $KCCHARTV, from $KOG_PUBLISHED: $FAILS FAIL"
exit $FAILS
