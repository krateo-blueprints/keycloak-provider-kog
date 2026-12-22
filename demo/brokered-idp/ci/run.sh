#!/usr/bin/env bash
# CI proof that the keycloak-config-kog chart declares, with its custom resources ONLY, an external identity provider realm brokered
# into a second realm over OIDC and over SAML 2.0, with the IdP's claims/attributes mapped to groups of the second realm:
#
#   OASGEN_VERSION=1.15.0 demo/brokered-idp/ci/run.sh
#
# Everything in Keycloak is created by KOG CRs from demo/brokered-idp/*.yaml. The admin API is used READ-ONLY, to check the
# outcome. The only other things done by hand are Secrets (generated here, never printed) and the brokered sign-ins themselves,
# which are a browser's HTTP exchange played with curl.
#
# Acceptance, each a PASS/FAIL line, every positive with a negative control:
#   cr            every CR is Ready; a mapper naming an identity provider that does not exist is NOT (control)
#   exist         the realms, identity providers and mappers exist in Keycloak; a realm never declared does not (control)
#   <proto>       for oidc and saml: before any login the downstream user does not exist; a login with a WRONG password does not
#                 reach the application and creates no downstream user (control); the right password does, the downstream user
#                 then exists with a federated identity link to the right provider and only that one, is a member of the group
#                 its upstream team maps to and NOT of the other group; the second team's user lands in the other group; a user
#                 in no upstream team lands in neither
# Exit status: number of FAIL lines.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DEMO=$(cd "$HERE/.." && pwd)
ROOT=$(cd "$DEMO/../.." && pwd)
NAME=kc-brokered-idp
KOG_KINDS="realm client user group identityprovider idpmapper"
CLEANUP_HOOK=collect
# Debug logging of the SAML broker and protocol classes, to see why a back-channel logout is accepted or dropped (CI cluster only).
KC_LOG_LEVEL="INFO,org.keycloak.broker.saml:debug,org.keycloak.protocol.saml:debug"
collect() {
  kc -n $NS get restdefinition,$(echo "$CRDS" | tr '\n' ',' | sed 's/,$//') -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
  for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-controller$'); do
    kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
  done
}
CRDS="keycloakrealms.keycloak.ogen.krateo.io
keycloakclients.keycloak.ogen.krateo.io
keycloakusers.keycloak.ogen.krateo.io
keycloakgroups.keycloak.ogen.krateo.io
keycloakidentityproviders.keycloak.ogen.krateo.io
keycloakidentityprovidermappers.keycloak.ogen.krateo.io"
# shellcheck source=../../../tests/lib/kind-stack.sh
. "$ROOT/tests/lib/kind-stack.sh"
stack_up

# The upstream realm is served under its own host name: a second Service of the same Keycloak, selected like keycloak-service.
# The fully qualified name: the short `upstream-idp.keycloak-system.svc` did not resolve from the Keycloak JVM (UnknownHostException).
UPSTREAM_URL=http://upstream-idp.keycloak-system.svc.cluster.local:8080
# A third host name, for the realm of the SAML single logout arm: that realm is served under the very URL the upstream realm calls.
DSLO_URL=http://downstream-idp.keycloak-system.svc.cluster.local:8080
R=$WK/rendered; mkdir -p $R
for f in "$DEMO"/*.yaml; do sed -e "s#__NS__#$NS#g" -e "s#__PUBLIC__#$KC_PUBLIC_URL#g" -e "s#__INTERNAL__#$KC_URL#g" -e "s#__UPSTREAM_URL__#$UPSTREAM_URL#g" -e "s#__DSLO_URL__#$DSLO_URL#g" "$f" > "$R/$(basename "$f")"; done

# apply_kinds FILE KIND...: apply only the documents of those kinds; crs_of FILE KIND...: "resource name" lines of them
select_docs() { python3 - "$@" <<'PY'
import sys, yaml
f, kinds = sys.argv[1], set(sys.argv[2:])
docs = [d for d in yaml.safe_load_all(open(f)) if d and d['kind'] in kinds]
print(yaml.safe_dump_all(docs, default_flow_style=False), end='')
PY
}
apply_kinds() { select_docs "$@" | kc apply -f - >/dev/null; }
names_of() { select_docs "$@" | python3 -c "
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d: print(d['kind'].lower() + 's.keycloak.ogen.krateo.io', d['metadata']['name'])"; }
all_ready() { # all_ready FILE KIND...: every CR of those kinds Ready within 6 minutes, else the status of the stragglers is printed
  local n=0 bad=0 r nm
  while read -r r nm; do
    n=$((n+1))
    if until_cmd 72 5 ready "$r" "$nm"; then :; else bad=$((bad+1)); echo "not Ready: $r/$nm"; kc -n $NS get "$r" "$nm" -o json | jq -c '.status.conditions'; fi
  done < <(names_of "$@")
  [ "$bad" = 0 ] && pass "cr: $n $(echo "${@:2}" | tr ' ' ',') CR(s) of $(basename "$1") Ready" || fail "cr: $bad of $n CR(s) of $(basename "$1") not Ready"
  return $bad
}

step "configurations, runtime Secrets (generated here, never printed)"
kc apply -f $R/00-configurations.yaml >/dev/null && pass "configurations applied"
secret broker-client-secret "$(gen)"
for p in oidc saml; do for t in a b none off leaver mover rev-out rev-del rev-dis; do secret pw-$p-$t "$(gen)"; done; done
for u in saml-bad oidc-idle oidc-keep saml-rev-soap saml-rev-cap saml-rev-slo saml-rev-slo0 saml-desc saml-descwrong saml-descoff; do secret pw-$u "$(gen)"; done
waitfor 60 kc get crd $(echo $CRDS) && pass "the six KOG CRDs are served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }

step "second and third host name for the same Keycloak: Services upstream-idp and downstream-idp"
for svc in upstream-idp downstream-idp; do
  kc -n keycloak-system get svc keycloak-service -o json | jq --arg n $svc '{apiVersion:"v1",kind:"Service",metadata:{name:$n},spec:{selector:.spec.selector,ports:[{port:8080,targetPort:.spec.ports[0].targetPort}]}}' | kc -n keycloak-system apply -f - >/dev/null \
    && kc -n keycloak-system get svc $svc >/dev/null \
    && pass "hostname: Service $svc created (same pods as keycloak-service)" || { fail "hostname: Service $svc"; exit 1; }
done

kc -n keycloak-system get svc,endpoints upstream-idp downstream-idp keycloak-service -o wide
kc -n keycloak-system run dnscheck --image=busybox:1.36 --restart=Never --command -- sh -c 'for h in keycloak-service upstream-idp upstream-idp.keycloak-system.svc.cluster.local; do echo "== $h"; nslookup $h 2>&1 | tail -3; wget -qO- -T 5 http://$h:8080/realms/master/.well-known/openid-configuration 2>&1 | head -c 60; echo; done' >/dev/null 2>&1
sleep 20; kc -n keycloak-system logs dnscheck 2>&1 | tail -20

step "upstream realm: realm, groups, clients, users"
apply_kinds $R/10-upstream.yaml KeycloakRealm; all_ready $R/10-upstream.yaml KeycloakRealm || exit 1
apply_kinds $R/10-upstream.yaml KeycloakGroup KeycloakClient; all_ready $R/10-upstream.yaml KeycloakGroup KeycloakClient || exit 1
kc apply -f $R/20-upstream-users.yaml >/dev/null; all_ready $R/20-upstream-users.yaml KeycloakUser || exit 1

step "downstream realm: realm, groups, client, OIDC provider and mappers"
apply_kinds $R/30-downstream-oidc.yaml KeycloakRealm; all_ready $R/30-downstream-oidc.yaml KeycloakRealm || exit 1
apply_kinds $R/30-downstream-oidc.yaml KeycloakGroup KeycloakClient; all_ready $R/30-downstream-oidc.yaml KeycloakGroup KeycloakClient || exit 1
apply_kinds $R/30-downstream-oidc.yaml KeycloakIdentityProvider; all_ready $R/30-downstream-oidc.yaml KeycloakIdentityProvider || exit 1
apply_kinds $R/30-downstream-oidc.yaml KeycloakIdentityProviderMapper; all_ready $R/30-downstream-oidc.yaml KeycloakIdentityProviderMapper || exit 1

step "downstream SAML provider: the signing certificate is read from the upstream realm's public SAML descriptor"
curl -fsS "$LOCAL/realms/upstream/protocol/saml/descriptor" -o $WK/descriptor.xml || { fail "saml: descriptor of the upstream realm not served"; exit 1; }
CERT=$(python3 - $WK/descriptor.xml <<'PY'
import re, sys
m = re.search(r'<(?:\w+:)?X509Certificate>\s*([^<\s]+)\s*</', open(sys.argv[1]).read())
print(m.group(1) if m else '')
PY
)
step "hostname: the upstream realm is served under its own host, the downstream realm keeps the default"
oidc_issuer() { curl -fsS "$LOCAL/realms/$1/.well-known/openid-configuration" | jq -r .issuer; }
saml_locations() { curl -fsS "$LOCAL/realms/$1/protocol/saml/descriptor" | grep -oE 'Location="[^"]*"' | sed -E 's/Location="([^"]*)"/\1/'; }
echo "upstream OIDC issuer: $(oidc_issuer upstream)"; echo "downstream OIDC issuer: $(oidc_issuer downstream)"
[ "$(oidc_issuer upstream)" = "$UPSTREAM_URL/realms/upstream" ] && pass "hostname: upstream .well-known issuer uses the upstream host" || fail "hostname: upstream issuer is $(oidc_issuer upstream)"
curl -fsS "$LOCAL/realms/upstream/.well-known/openid-configuration" | jq -e --arg h "$UPSTREAM_URL" '[.authorization_endpoint,.token_endpoint,.jwks_uri] | all(startswith($h))' >/dev/null \
  && pass "hostname: upstream authorization, token and jwks endpoints use the upstream host" || fail "hostname: an upstream OIDC endpoint is on another host"
n=$(saml_locations upstream | wc -l | tr -d ' '); bad=$(saml_locations upstream | grep -vc "^$UPSTREAM_URL/" || true)
echo "upstream SAML descriptor: $n endpoint Locations, $bad not on the upstream host"
[ "$n" -gt 0 ] && [ "$bad" = 0 ] && pass "hostname: all $n SAML descriptor endpoints use the upstream host" || fail "hostname: SAML descriptor endpoints: $n total, $bad off the upstream host"
[ "$(oidc_issuer downstream)" = "$KC_PUBLIC_URL/realms/downstream" ] && pass "hostname: control: the downstream issuer still shows the default host" || fail "hostname: control: downstream issuer is $(oidc_issuer downstream)"
[ "$(saml_locations downstream | grep -vc "^$KC_PUBLIC_URL/" || true)" = 0 ] && [ "$(saml_locations downstream | wc -l)" -gt 0 ] && pass "hostname: control: downstream SAML endpoints are on the default host" || fail "hostname: control: downstream SAML endpoints left the default host"
kc -n keycloak-system logs statefulset/keycloak --tail=-1 2>/dev/null | grep -iE 'hostname|frontend|strict' | sed -E 's/^[0-9T:., -]+//' | sort | uniq -c | head -20 > $OUT/hostname-log-lines.txt
echo "Keycloak log lines mentioning hostname/frontend/strict: $(wc -l < $OUT/hostname-log-lines.txt) distinct (see hostname-log-lines.txt)"; head -10 $OUT/hostname-log-lines.txt
kc -n keycloak-system get keycloak keycloak -o json | jq -c '{hostname: .spec.hostname, additionalOptions: .spec.additionalOptions}'

[ -n "$CERT" ] && pass "saml: the upstream descriptor carries a signing certificate (${#CERT} base64 chars)" || { fail "saml: no X509Certificate in the descriptor"; exit 1; }
sed -i.bak "s#__SAML_CERT__#$CERT#" $R/40-downstream-saml.yaml && rm -f $R/40-downstream-saml.yaml.bak
apply_kinds $R/40-downstream-saml.yaml KeycloakIdentityProvider; all_ready $R/40-downstream-saml.yaml KeycloakIdentityProvider || exit 1
apply_kinds $R/40-downstream-saml.yaml KeycloakIdentityProviderMapper; all_ready $R/40-downstream-saml.yaml KeycloakIdentityProviderMapper || exit 1

step "exist: the declared things are in Keycloak, and an undeclared one is not"
for r in upstream downstream; do
  [ "$(api_admin GET /$r | jq -r .realm)" = "$r" ] && pass "exist: realm $r is in Keycloak" || fail "exist: realm $r is not in Keycloak"
done
[ "$(api_admin GET /never-declared -o /dev/null -w '%{http_code}')" = 404 ] && pass "exist: control: realm never-declared is not in Keycloak (404)" || fail "exist: control: never-declared answered otherwise"
for a in upstream-oidc:oidc upstream-saml:saml; do
  got=$(api_admin GET /downstream/identity-provider/instances/${a%%:*} | jq -r .providerId)
  [ "$got" = "${a##*:}" ] && pass "exist: downstream IdP ${a%%:*} has providerId ${a##*:}" || fail "exist: downstream IdP ${a%%:*} providerId is '$got'"
done
api_admin GET /downstream/identity-provider/instances/upstream-oidc | jq -e '.config.clientSecret != null and .config.clientSecret != ""' >/dev/null \
  && pass "exist: the OIDC IdP holds a client secret (Keycloak returns it masked; value not printed)" || fail "exist: the OIDC IdP has no client secret"
api_admin GET /downstream/identity-provider/instances/upstream-saml | jq -e '.config.signingCertificate != null' >/dev/null \
  && pass "exist: the SAML IdP holds the signing certificate" || fail "exist: the SAML IdP has no signing certificate"
for a in upstream-oidc upstream-saml; do
  echo "mappers of $a: $(api_admin GET /downstream/identity-provider/instances/$a/mappers | jq -c '[.[] | {name, m: .identityProviderMapper}]')"
done
# control: a mapper whose parent provider does not exist must not become Ready
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakIdentityProviderMapper
metadata:
  name: orphan-mapper
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: downstream
  alias: no-such-provider
  name: orphan
  identityProviderAlias: no-such-provider
  identityProviderMapper: oidc-hardcoded-group-idp-mapper
  config:
    group: /downstream-a
    syncMode: INHERIT
YAML
sleep 45
ready keycloakidentityprovidermappers.keycloak.ogen.krateo.io orphan-mapper \
  && fail "cr: control: a mapper of a provider that does not exist is Ready" || pass "cr: control: a mapper of a provider that does not exist is not Ready"
kc -n $NS delete keycloakidentityprovidermappers.keycloak.ogen.krateo.io orphan-mapper --wait=false >/dev/null 2>&1

# ---- The brokered sign-in: a browser's exchange, played with curl and one cookie jar. Query strings are never traced.
CALLBACK=http://127.0.0.1:65500/callback
DSR=downstream   # the realm the sign-in helpers below act on (the SAML single logout arm switches it to its own realm)
pub2local() { local u=${1//$KC_PUBLIC_URL/$LOCAL}; u=${u//$DSLO_URL/$LOCAL}; echo "${u//$UPSTREAM_URL/$LOCAL}"; }
trace_url() { echo "$1" | sed -E 's#\?.*##'; }
drive() { # drive IDP USER PASSWORD -> RESULT=callback | loginerror | stuck ; LAST_PAGE_ERR
  local idp=$1 user=$2 pass_=$3 url method=GET logins=0 i code loc kind action jar hdr page body
  jar=$WK/jar-$user-$RANDOM; hdr=$WK/hdr; page=$WK/page.html; body=$WK/body
  : > $jar; RESULT=stuck; LAST_PAGE_ERR=; CODE=
  url="$LOCAL/realms/$DSR/protocol/openid-connect/auth?client_id=downstream-app&response_type=code&scope=openid&redirect_uri=$CALLBACK&kc_idp_hint=$idp"
  for i in $(seq 1 25); do
    if [ "$method" = POST ]; then
      code=$(curl -sS -b $jar -c $jar -o $page -D $hdr -w '%{http_code}' -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @$body "$url")
    else
      code=$(curl -sS -b $jar -c $jar -o $page -D $hdr -w '%{http_code}' "$url")
    fi
    echo "  [$user/$idp] hop $i $method $(trace_url "$url") -> $code"
    case $code in
      30?)
        loc=$(grep -i '^location:' $hdr | head -1 | tr -d '\r' | sed -E 's/^[Ll]ocation: *//')
        case "$loc" in "$CALLBACK"*) RESULT=callback; CODE=$(echo "$loc" | sed -nE 's/.*[?&]code=([^&]*).*/\1/p'); echo "  [$user/$idp] reached the application redirect"; return;; esac
        case "$loc" in http*) ;; /*) loc="$LOCAL$loc";; esac
        url=$(pub2local "$loc"); method=GET;;
      200)
        out=$(BROKER_USER=$user BROKER_PASS=$pass_ python3 "$HERE/form.py" $page $body)
        kind=$(echo "$out" | jq -r .kind); action=$(echo "$out" | jq -r .action)
        echo "  [$user/$idp] page kind=$kind"
        case $kind in
          login) logins=$((logins+1))
            if [ $logins -ge 2 ]; then RESULT=loginerror; LAST_PAGE_ERR=$(echo "$out" | jq -r .error); return; fi;;
          autosubmit) ;;
          *) RESULT=stuck; LAST_PAGE_ERR=$(echo "$out" | jq -r .error); cp $page "$OUT/stuck-$user.html"; return;;
        esac
        url=$(pub2local "$action"); method=POST;;
      *) RESULT=stuck; LAST_PAGE_ERR="HTTP $code"; cp $page "$OUT/stuck-$user.html"; return;;
    esac
  done
}
dn_id() { api_admin GET "/$DSR/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
dn_idps() { api_admin GET "/downstream/users/$1/federated-identity" | jq -c '[.[].identityProvider] | sort'; }
dn_groups() { api_admin GET "/downstream/users/$1/groups" | jq -c '[.[].path] | sort'; }
up_pw() { kc -n $NS get secret pw-$1 -o jsonpath='{.data.password}' | base64 -d; }

proto_arm() { # proto_arm PROTO IDP: the three users PROTO-a, PROTO-b, PROTO-none
  local p=$1 idp=$2 u id bad
  step "$p: brokered sign-in through $idp"
  u=$p-a
  [ -z "$(dn_id $u)" ] && pass "$p: before any login the downstream user $u does not exist" || fail "$p: $u already exists downstream"
  drive $idp $u "$(gen)"
  [ "$RESULT" = loginerror ] && pass "$p: control: a wrong upstream password does not reach the application (login form shown again: '$LAST_PAGE_ERR')" || fail "$p: control: wrong password gave RESULT=$RESULT"
  [ -z "$(dn_id $u)" ] && pass "$p: control: the wrong-password attempt created no downstream user" || fail "$p: control: a downstream user $u exists after a failed login"
  declare -A want=( [a]='["/downstream-a"]' [b]='["/downstream-b"]' [none]='[]' )
  for t in a b none; do
    u=$p-$t
    drive $idp $u "$(up_pw $u)"
    [ "$RESULT" = callback ] && pass "$p: $u signed in through $idp and was sent back to the application" || { fail "$p: $u sign-in ended RESULT=$RESULT ($LAST_PAGE_ERR)"; continue; }
    id=$(dn_id $u)
    [ -n "$id" ] && pass "$p: downstream user $u exists after the brokered login" || { fail "$p: no downstream user $u"; continue; }
    echo "$p: $u federated identities $(dn_idps $id), groups $(dn_groups $id)"
    [ "$(dn_idps $id)" = "[\"$idp\"]" ] && pass "$p: $u has a federated identity link to $idp and no other" || fail "$p: $u links $(dn_idps $id)"
    [ "$(dn_groups $id)" = "${want[$t]}" ] && pass "$p: $u groups are exactly ${want[$t]}" || fail "$p: $u groups are $(dn_groups $id), want ${want[$t]}"
    case $t in
      a) dn_groups $id | jq -e 'index("/downstream-a") != null and index("/downstream-b") == null' >/dev/null && pass "$p: $u is in downstream-a and NOT in downstream-b" || fail "$p: $u membership wrong";;
      b) dn_groups $id | jq -e 'index("/downstream-b") != null and index("/downstream-a") == null' >/dev/null && pass "$p: $u is in downstream-b and NOT in downstream-a" || fail "$p: $u membership wrong";;
      none) dn_groups $id | jq -e 'length == 0' >/dev/null && pass "$p: control: $u, in no upstream team, is in neither downstream group" || fail "$p: $u has groups";;
    esac
  done
}
proto_arm oidc upstream-oidc
proto_arm saml upstream-saml

# ---- user status: a disabled upstream user is refused; what happens to a downstream user whose upstream user is removed
UKR=keycloakusers.keycloak.ogen.krateo.io
up_id() { api_admin GET "/upstream/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
up_field() { api_admin GET "/upstream/users?username=$1&exact=true" | jq -r ".[0].$2"; }
up_groups() { api_admin GET "/upstream/users/$1/groups" | jq -c '[.[].path] | sort'; }
until_ev() { local t=$1 s=$2 e=$3; for _ in $(seq 1 "$t"); do eval "$e" >/dev/null 2>&1 && return 0; sleep "$s"; done; return 1; }
token_post() { # token_post FORM-ARGS...: HTTP status; the body goes to $WK/tok.json (never printed)
  curl -sS -o "${TOKF:-$WK/tok.json}" -w '%{http_code}' -X POST "$LOCAL/realms/$DSR/protocol/openid-connect/token" -d client_id=downstream-app "$@"
}
refresh() { # HTTP status of a refresh grant with the refresh token of $WK/tok.json; on a refusal the error name (never a token) goes to stderr
  local c; jq -j .refresh_token "${TOKF:-$WK/tok.json}" > $WK/rt.txt  # -j: no trailing newline, which curl would send as part of the token
  c=$(token_post -d grant_type=refresh_token --data-urlencode refresh_token@$WK/rt.txt)
  [ "$c" = 200 ] || echo "  refresh refused: $(jq -c '{error, error_description}' "${TOKF:-$WK/tok.json}")" >&2
  echo "$c"
}
user_doc() { # user_doc UPSTREAM-USER [GROUP]: the rendered KeycloakUser document, optionally with another group
  python3 - "$R/20-upstream-users.yaml" "$1" "${2:-}" <<'PY'
import sys, yaml
f, name, grp = sys.argv[1:4]
for d in yaml.safe_load_all(open(f)):
    if d and d['spec']['username'] == name:
        if grp: d['spec']['groups'] = [grp]
        print(yaml.safe_dump(d, default_flow_style=False), end='')
PY
}
status_arm() { # status_arm PROTO IDP
  local p=$1 idp=$2 id before
  step "$p: user status"
  # a user created disabled
  [ "$(up_field $p-off enabled)" = false ] && pass "status: $p-off is disabled upstream (created with enabled: false)" || fail "status: $p-off is not disabled upstream"
  drive $idp $p-off "$(up_pw $p-off)"
  [ "$RESULT" = loginerror ] && pass "status: $p: a disabled upstream user is refused through $idp ('$LAST_PAGE_ERR'); control: $p-a signed in through the same flow above" || fail "status: $p: disabled user ended RESULT=$RESULT"
  [ -z "$(dn_id $p-off)" ] && pass "status: $p: the refused user has no downstream user" || fail "status: $p: downstream user $p-off exists"
  # enabled is create-only: editing the CR does not enable it
  kc -n $NS patch $UKR upstream-$p-off --type merge -p '{"spec":{"enabled":true}}' >/dev/null
  sleep 90
  echo "MEASURED status: $p-off after spec.enabled false->true on the CR and 90 s: upstream enabled=$(up_field $p-off enabled)"
  [ "$(up_field $p-off enabled)" = false ] && echo "FINDING: KeycloakUser.enabled is create-only, so a user cannot be disabled or enabled through a CR edit (measured $p)" \
    || echo "MEASURED status: $p: enabled followed the CR edit"
  drive $idp $p-off "$(up_pw $p-off)"
  [ "$RESULT" = loginerror ] && pass "status: $p: the user stays refused after the CR edit (create-only measured)" || echo "MEASURED status: $p: after the CR edit the sign-in ended RESULT=$RESULT"

  # a user removed upstream after having signed in
  drive $idp $p-leaver "$(up_pw $p-leaver)"
  [ "$RESULT" = callback ] && pass "status: $p: control: $p-leaver signs in before it is removed" || { fail "status: $p: $p-leaver sign-in RESULT=$RESULT"; return; }
  id=$(dn_id $p-leaver)
  [ -n "$id" ] && pass "status: $p: downstream user $p-leaver exists" || { fail "status: $p: no downstream user $p-leaver"; return; }
  code=$(token_post -d grant_type=authorization_code --data-urlencode code="$CODE" --data-urlencode redirect_uri=$CALLBACK)
  echo "  token response keys: $(jq -c 'keys' $WK/tok.json)"
  [ "$code" = 200 ] && pass "status: $p: the application's code exchange gives the downstream user a token set" || fail "status: $p: code exchange HTTP $code"
  echo "MEASURED status: $p: downstream sessions of $p-leaver before removal: $(api_admin GET /downstream/users/$id/sessions | jq length)"
  [ "$(refresh)" = 200 ] && pass "status: $p: control: the refresh token works before the removal" || fail "status: $p: control: refresh failed before the removal"
  kc -n $NS delete $UKR upstream-$p-leaver --timeout=180s >/dev/null 2>&1
  [ -z "$(up_id $p-leaver)" ] && pass "status: $p: deleting the CR removed $p-leaver upstream" || fail "status: $p: $p-leaver is still upstream"
  drive $idp $p-leaver "$(up_pw $p-leaver)"
  [ "$RESULT" = loginerror ] && pass "status: $p: a user removed upstream is refused through $idp" || fail "status: $p: removed user RESULT=$RESULT"
  echo "MEASURED status: $p: already-federated downstream user $p-leaver after the upstream user was removed: enabled=$(api_admin GET /downstream/users/$id | jq -r .enabled), still exists=$([ -n "$(dn_id $p-leaver)" ] && echo yes || echo no)"
  echo "MEASURED status: $p: its downstream sessions: $(api_admin GET /downstream/users/$id/sessions | jq length); refresh grant with its existing refresh token: HTTP $(refresh)"
  echo "MEASURED status: $p: control: refresh grant with a garbage token: HTTP $(echo garbage > $WK/rt.txt; token_post -d grant_type=refresh_token --data-urlencode refresh_token@$WK/rt.txt)"
}
status_arm oidc upstream-oidc
status_arm saml upstream-saml

# ---- attribute change propagates: syncMode FORCE moves the user from group A to group B at the next sign-in
move_arm_saml() {
  local u=saml-mover id uid
  step "saml: the upstream team changes, the downstream group follows (identity provider and mappers are syncMode FORCE)"
  [ "$(api_admin GET /downstream/identity-provider/instances/upstream-saml | jq -r .config.syncMode)" = FORCE ] && pass "move: the SAML provider holds syncMode FORCE" || fail "move: the SAML provider syncMode is not FORCE"
  drive upstream-saml $u "$(up_pw $u)"; id=$(dn_id $u)
  [ "$RESULT" = callback ] && [ "$(dn_groups $id)" = '["/downstream-a"]' ] && pass "move: saml: before the change $u is in downstream-a (control)" || { fail "move: saml: $u before: RESULT=$RESULT groups $(dn_groups $id)"; return; }
  # groups are create-only on KeycloakUser and no chart kind manages memberships: the CR is deleted and declared again with team-b
  kc -n $NS delete $UKR upstream-$u --timeout=180s >/dev/null 2>&1
  user_doc $u /team-b | kc apply -f - >/dev/null
  until_cmd 72 5 ready $UKR upstream-$u && pass "move: saml: $u declared again with group /team-b, Ready" || fail "move: saml: recreated CR not Ready"
  uid=$(up_id $u)
  [ "$(up_groups $uid)" = '["/team-b"]' ] && pass "move: saml: upstream membership is now exactly /team-b" || fail "move: saml: upstream groups $(up_groups $uid)"
  [ "$(dn_groups $id)" = '["/downstream-a"]' ] && pass "move: saml: control: without a new sign-in the downstream membership has not moved" || fail "move: saml: downstream moved without a sign-in"
  drive upstream-saml $u "$(up_pw $u)"
  [ "$RESULT" = callback ] && pass "move: saml: $u signs in again" || { fail "move: saml: re-login RESULT=$RESULT ($LAST_PAGE_ERR)"; return; }
  [ "$(dn_id $u)" = "$id" ] && pass "move: saml: the same downstream user (id unchanged)" || fail "move: saml: a different downstream user"
  [ "$(dn_groups $id)" = '["/downstream-b"]' ] && pass "move: saml: after the sign-in $u is in downstream-b and no longer in downstream-a" || fail "move: saml: groups $(dn_groups $id)"
  [ "$(dn_groups $(dn_id saml-a))" = '["/downstream-a"]' ] && pass "move: saml: control: saml-a, whose team did not change, is still in downstream-a" || fail "move: saml: saml-a moved"
}
move_arm_oidc() {
  local u=oidc-mover id mid
  step "oidc: the mapping rule changes, the downstream group follows at the next sign-in (FORCE)"
  [ "$(api_admin GET /downstream/identity-provider/instances/upstream-oidc | jq -r .config.syncMode)" = FORCE ] && pass "move: the OIDC provider holds syncMode FORCE" || fail "move: the OIDC provider syncMode is not FORCE"
  drive upstream-oidc $u "$(up_pw $u)"; id=$(dn_id $u)
  [ "$RESULT" = callback ] && [ "$(dn_groups $id)" = '["/downstream-a"]' ] && pass "move: oidc: before the change $u is in downstream-a (control)" || { fail "move: oidc: $u before: RESULT=$RESULT groups $(dn_groups $id)"; return; }
  # the OIDC link is keyed by the upstream user id, so deleting and re-declaring the upstream user would be a different identity:
  # the rule is changed on the mapper CRs instead. A mapper only manages the group it names, so the two rules are swapped: the
  # claim team-a now selects downstream-b, and downstream-a is selected by a claim nobody carries.
  kc -n $NS patch keycloakidentityprovidermappers.keycloak.ogen.krateo.io upstream-oidc-team-a --type merge -p '{"spec":{"config":{"claims":"[{\"key\":\"groups\",\"value\":\"team-x\"}]"}}}' >/dev/null
  kc -n $NS patch keycloakidentityprovidermappers.keycloak.ogen.krateo.io upstream-oidc-team-b --type merge -p '{"spec":{"config":{"claims":"[{\"key\":\"groups\",\"value\":\"team-a\"}]"}}}' >/dev/null
  mapper_claims() { api_admin GET /downstream/identity-provider/instances/upstream-oidc/mappers | jq -r --arg n "$1" '.[] | select(.name==$n) | .config.claims'; }
  until_ev 36 5 '[ "$(mapper_claims team-a-to-group)" = "[{\"key\":\"groups\",\"value\":\"team-x\"}]" ] && [ "$(mapper_claims team-b-to-group)" = "[{\"key\":\"groups\",\"value\":\"team-a\"}]" ]' \
    && pass "move: oidc: the mapper CR updates reached Keycloak (claim team-a now selects downstream-b)" || fail "move: oidc: mapper updates not seen"
  [ "$(dn_groups $id)" = '["/downstream-a"]' ] && [ "$(dn_groups $(dn_id oidc-a))" = '["/downstream-a"]' ] && pass "move: oidc: control: without a new sign-in nobody moved" || fail "move: oidc: membership moved without a sign-in"
  drive upstream-oidc $u "$(up_pw $u)"
  [ "$RESULT" = callback ] && pass "move: oidc: $u signs in again" || { fail "move: oidc: re-login RESULT=$RESULT ($LAST_PAGE_ERR)"; return; }
  [ "$(dn_groups $id)" = '["/downstream-b"]' ] && pass "move: oidc: after the sign-in $u is in downstream-b and no longer in downstream-a" || fail "move: oidc: groups $(dn_groups $id)"
  [ "$(dn_groups $(dn_id oidc-a))" = '["/downstream-a"]' ] && pass "move: oidc: control: oidc-a, who has not signed in again, is still in downstream-a" || fail "move: oidc: oidc-a moved"
}
move_arm_saml
move_arm_oidc
# ---- measured: a SAML provider given only a metadata descriptor URL, instead of a pinned signing certificate
step "saml: metadataDescriptorUrl instead of signingCertificate (measured, no sign-in)"
kc apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakIdentityProvider
metadata:
  name: downstream-upstream-saml-meta
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: downstream
  alias: upstream-saml-meta
  providerId: saml
  enabled: true
  config:
    metadataDescriptorUrl: $UPSTREAM_URL/realms/upstream/protocol/saml/descriptor
    validateSignature: "true"
YAML
sleep 60
echo "MEASURED metadata: CR Ready=$(kc -n $NS get keycloakidentityproviders.keycloak.ogen.krateo.io downstream-upstream-saml-meta -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'), message: $(kc -n $NS get keycloakidentityproviders.keycloak.ogen.krateo.io downstream-upstream-saml-meta -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')"
echo "MEASURED metadata: config keys Keycloak holds for it: $(api_admin GET /downstream/identity-provider/instances/upstream-saml-meta | jq -c '(.config // {}) | keys')"
api_admin GET /downstream/identity-provider/instances/upstream-saml-meta | jq -e '.config.signingCertificate != null and .config.singleSignOnServiceUrl != null' >/dev/null \
  && echo "MEASURED metadata: Keycloak derived signingCertificate and singleSignOnServiceUrl from the descriptor URL" \
  || echo "MEASURED metadata: Keycloak did NOT derive signingCertificate/singleSignOnServiceUrl from metadataDescriptorUrl on create"
kc -n $NS delete keycloakidentityproviders.keycloak.ogen.krateo.io downstream-upstream-saml-meta --wait=false >/dev/null 2>&1
echo "FINDING: KeycloakUser.groups applies on create only and the chart has no group-membership kind, so an upstream user's team cannot be changed through a CR edit; the SAML arm deletes and re-declares the CR instead"


# ---- signature negative control: a SAML provider that pins a DIFFERENT valid certificate refuses the upstream realm's assertions
step "saml: negative control, a provider pinned to another certificate"
openssl req -x509 -newkey rsa:2048 -nodes -keyout $WK/other.key -out $WK/other.pem -subj /CN=other-signer -days 2 >/dev/null 2>&1
BADCERT=$(openssl x509 -in $WK/other.pem -outform der | base64 | tr -d '\n'); rm -f $WK/other.key
[ -n "$BADCERT" ] && [ "$BADCERT" != "$CERT" ] && pass "badcert: a second, different certificate was generated (the key was discarded)" || fail "badcert: no distinct certificate"
sed -i.bak "s#__BAD_CERT__#$BADCERT#" $R/50-saml-badcert.yaml && rm -f $R/50-saml-badcert.yaml.bak
apply_kinds $R/50-saml-badcert.yaml KeycloakClient; all_ready $R/50-saml-badcert.yaml KeycloakClient || exit 1
apply_kinds $R/50-saml-badcert.yaml KeycloakIdentityProvider; all_ready $R/50-saml-badcert.yaml KeycloakIdentityProvider || exit 1
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
drive upstream-saml-badcert saml-bad "$(up_pw saml-bad)"
[ "$RESULT" != callback ] && pass "badcert: the sign-in through the provider with the wrong certificate does not reach the application (RESULT=$RESULT, page: '$LAST_PAGE_ERR')" || fail "badcert: the sign-in was accepted with a wrong certificate"
[ -z "$(dn_id saml-bad)" ] && pass "badcert: no downstream user was created" || fail "badcert: downstream user saml-bad exists"
echo "badcert: Keycloak log lines since $T0 about the refusal (message text only):"
kc -n keycloak-system logs statefulset/keycloak --since-time="$T0" 2>/dev/null | grep -iE 'signature|SAML|IDENTITY_PROVIDER_LOGIN_ERROR' | sed -E 's/^[0-9: ,-]+//' | cut -c1-260 | sort | uniq -c | head -8
drive upstream-saml saml-a "$(up_pw saml-a)"
[ "$RESULT" = callback ] && pass "badcert: control: in the same run the provider with the correct certificate accepts saml-a" || fail "badcert: control: the correct provider refused saml-a (RESULT=$RESULT)"

# ---- keys from a descriptor URL: a SAML provider with NO signingCertificate, useMetadataDescriptorUrl "true" and metadataDescriptorUrl
step "saml: no pinned certificate, the signing keys come from a metadata descriptor URL"
DOWNCERT=$(curl -fsS "$LOCAL/realms/downstream/protocol/saml/descriptor" | python3 -c "
import re, sys
m = re.search(r'<(?:\\w+:)?X509Certificate>\\s*([^<\\s]+)\\s*</', sys.stdin.read())
print(m.group(1) if m else '')")
[ -n "$DOWNCERT" ] && [ "$DOWNCERT" != "$CERT" ] && pass "desc: the other realm's descriptor (the downstream realm) carries a different signing certificate than the upstream realm's" || fail "desc: control precondition: other realm's certificate missing or equal"
D=$R/70-saml-descriptor.yaml
apply_kinds $D KeycloakUser; all_ready $D KeycloakUser || exit 1
apply_kinds $D KeycloakClient; all_ready $D KeycloakClient || exit 1
apply_kinds $D KeycloakIdentityProvider; all_ready $D KeycloakIdentityProvider || exit 1
apply_kinds $D KeycloakIdentityProviderMapper; all_ready $D KeycloakIdentityProviderMapper || exit 1
for k in desc descwrong descoff; do
  echo "MEASURED desc: provider $k: config keys $(api_admin GET /downstream/identity-provider/instances/upstream-saml-$k | jq -c '.config | {signingCertificate: (.signingCertificate != null), useMetadataDescriptorUrl, metadataDescriptorUrl, validateSignature}' | sed -E "s#$UPSTREAM_URL#<upstream-host>#")"
done
api_admin GET /downstream/identity-provider/instances/upstream-saml-desc | jq -e '.config.signingCertificate == null' >/dev/null \
  && pass "desc: the provider holds no signingCertificate" || fail "desc: the provider unexpectedly holds a signingCertificate"
KCV=$(curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r '.systemInfo.version // empty')
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
drive upstream-saml-desc saml-desc "$(up_pw saml-desc)"
echo "MEASURED desc: Keycloak $KCV, keys from the upstream descriptor, no certificate: sign-in RESULT=$RESULT ${LAST_PAGE_ERR:+(page: '$LAST_PAGE_ERR')}"
[ "$RESULT" = callback ] && pass "desc: saml-desc signed in with the keys fetched from the descriptor URL and no pinned certificate" || fail "desc: saml-desc sign-in ended RESULT=$RESULT ($LAST_PAGE_ERR)"
id=$(dn_id saml-desc)
[ -n "$id" ] && pass "desc: the downstream user saml-desc exists" || fail "desc: no downstream user saml-desc"
echo "MEASURED desc: saml-desc federated identities $(dn_idps "$id"), groups $(dn_groups "$id")"
[ "$(dn_idps "$id")" = '["upstream-saml-desc"]' ] && pass "desc: saml-desc is linked to upstream-saml-desc only" || fail "desc: saml-desc links $(dn_idps "$id")"
[ "$(dn_groups "$id")" = '["/downstream-a"]' ] && pass "desc: saml-desc is in downstream-a (advanced group mapper)" || fail "desc: saml-desc groups $(dn_groups "$id")"
echo "desc: Keycloak log lines since $T0 mentioning the descriptor (message text only):"
kc -n keycloak-system logs statefulset/keycloak --since-time="$T0" 2>/dev/null | grep -iE 'metadata endpoint|validation failed|INVALID_SIGNATURE' | sed -E 's/^[0-9: ,-]+//' | cut -c1-200 | sort | uniq -c | head -5

# control 1: the same provider, but the descriptor URL is another realm's (other keys): the upstream's assertion must be refused
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
drive upstream-saml-descwrong saml-descwrong "$(up_pw saml-descwrong)"
echo "MEASURED desc: control, descriptor URL of another realm: sign-in RESULT=$RESULT ${LAST_PAGE_ERR:+(page: '$LAST_PAGE_ERR')}"
[ "$RESULT" != callback ] && pass "desc: control: with another realm's descriptor the upstream assertion is refused (RESULT=$RESULT)" || fail "desc: control: the assertion was accepted with another realm's keys"
[ -z "$(dn_id saml-descwrong)" ] && pass "desc: control: no downstream user saml-descwrong was created" || fail "desc: control: downstream user saml-descwrong exists"
echo "MEASURED desc: control, another realm's descriptor: Keycloak log lines since $T0:"
kc -n keycloak-system logs statefulset/keycloak --since-time="$T0" 2>/dev/null | grep -iE 'metadata endpoint|validation failed|INVALID_SIGNATURE' | sed -E 's/^[0-9: ,-]+//' | cut -c1-200 | sort | uniq -c | head -5

# control 2: useMetadataDescriptorUrl "false" and no certificate: the descriptor URL is ignored for signatures and there is no key
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
drive upstream-saml-descoff saml-descoff "$(up_pw saml-descoff)"
echo "MEASURED desc: control, useMetadataDescriptorUrl false and no certificate: sign-in RESULT=$RESULT ${LAST_PAGE_ERR:+(page: '$LAST_PAGE_ERR')}; downstream user exists: $([ -n "$(dn_id saml-descoff)" ] && echo yes || echo no)"
[ "$RESULT" != callback ] && [ -z "$(dn_id saml-descoff)" ] && pass "desc: control: useMetadataDescriptorUrl false without a certificate refuses the assertion, no downstream user" || fail "desc: control: useMetadataDescriptorUrl false was not refused (RESULT=$RESULT)"
echo "MEASURED desc: control, flag false: Keycloak log lines since $T0:"
kc -n keycloak-system logs statefulset/keycloak --since-time="$T0" 2>/dev/null | grep -iE 'metadata endpoint|validation failed|INVALID_SIGNATURE|Ignoring invalid' | sed -E 's/^[0-9: ,-]+//' | cut -c1-200 | sort | uniq -c | head -5

# ---- revocation: does anything upstream end a downstream session? (measured; the downstream session is the user's token set)
dn_sessions() { api_admin GET /$DSR/users/$1/sessions | jq 'if type=="array" then length else "n/a" end'; }
up_sessions() { api_admin GET /upstream/users/$1/sessions | jq 'if type=="array" then length else "n/a" end'; }
step "revocation: the back-channel logout endpoint of the downstream providers"
for pth in oidc:upstream-oidc/endpoint/logout_response oidc:upstream-oidc/endpoint/backchannel-logout oidc:upstream-oidc/endpoint/no-such-path; do
  echo "MEASURED revoke: POST ${pth#*:} with a garbage logout_token: HTTP $(curl -sS -o $WK/probe.txt -w '%{http_code}' -X POST "$LOCAL/realms/downstream/broker/${pth#*:}" -d logout_token=garbage) $(head -c 120 $WK/probe.txt | tr '\n' ' ')"
done
echo "MEASURED revoke: upstream client downstream-broker holds: $(api_admin GET '/upstream/clients?clientId=downstream-broker' | jq -c '.[0].attributes | {url: ."backchannel.logout.url", sessionRequired: ."backchannel.logout.session.required"}')"
echo "MEASURED revoke: downstream upstream-oidc holds backchannelSupported=$(api_admin GET /downstream/identity-provider/instances/upstream-oidc | jq -r .config.backchannelSupported)"
for pth in upstream-oidc/endpoint/logout_response upstream-oidc/endpoint/no-such-path upstream-oidc/endpoint; do
  echo "MEASURED revoke: GET $pth (control for the POST probes): HTTP $(curl -sS -o /dev/null -w '%{http_code}' "$LOCAL/realms/downstream/broker/$pth")"
done
echo "MEASURED revoke: POST upstream-oidc/endpoint (the provider's root) with a logout_token: HTTP $(curl -sS -o $WK/probe.txt -w '%{http_code}' -X POST "$LOCAL/realms/downstream/broker/upstream-oidc/endpoint" -d logout_token=garbage) $(head -c 120 $WK/probe.txt | tr '\n' ' ')"
echo "MEASURED revoke: Keycloak server version: $(kc -n keycloak-system get pods -o jsonpath='{.items[*].spec.containers[*].image}' | tr ' ' '\n' | grep -i keycloak | head -2 | tr '\n' ' ')"
rev_arm() { # rev_arm PROTO IDP SCENARIO(out|del|dis)
  local p=$1 idp=$2 sc=$3 u=$1-rev-$3 id uid s0 s1 r hc
  RA_VERDICT=error; RA_LOG=
  step "revocation: $p, upstream user $sc"
  drive $idp $u "$(up_pw $u)"
  [ "$RESULT" = callback ] || { fail "revoke: $p/$sc: sign-in RESULT=$RESULT"; return; }
  id=$(dn_id $u); uid=$(up_id $u); export TOKF=$WK/tok-$u.json
  hc=$(token_post -d grant_type=authorization_code --data-urlencode code="$CODE" --data-urlencode redirect_uri=$CALLBACK)
  [ "$hc" = 200 ] && [ "$(refresh)" = 200 ] && pass "revoke: $p/$sc: control: the downstream token set works before the action" || { fail "revoke: $p/$sc: tokens before: $hc"; return; }
  s0=$(dn_sessions $id); T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  echo "MEASURED revoke: $p/$sc: before the action: downstream sessions $s0, upstream sessions $(up_sessions $uid)"
  case $sc in
    out|soap|cap|slo|slo0) echo "  admin logout of the upstream user (test only): HTTP $(api_admin POST /upstream/users/$uid/logout -d '{}' -o /dev/null -w '%{http_code}')";;
    dis) echo "  admin disable of the upstream user (test only; enabled is create-only on the CR): HTTP $(api_admin PUT /upstream/users/$uid -d "$(api_admin GET /upstream/users/$uid | jq -c '.enabled=false')" -o /dev/null -w '%{http_code}')";;
    del) kc -n $NS delete $UKR upstream-$u --timeout=180s >/dev/null 2>&1; echo "  upstream user deleted through its CR";;
  esac
  [ "$sc" = del ] && echo "MEASURED revoke: $p/$sc: upstream user exists after the action: $([ -n "$(up_id $u)" ] && echo yes || echo no)" || echo "MEASURED revoke: $p/$sc: upstream sessions right after the action: $(up_sessions $uid)"
  until_ev 12 5 '[ "$(dn_sessions $id)" = 0 ]' >/dev/null 2>&1
  s1=$(dn_sessions $id); r=$(refresh)
  echo "MEASURED revoke: $p/$sc: 60 s after the action: downstream sessions $s0 -> $s1, downstream user enabled=$(api_admin GET /$DSR/users/$id | jq -r .enabled), refresh HTTP $r"
  RA_LOG=
  if [ "$p" = saml ]; then
    echo "  Keycloak log since $T0 on the SAML logout path (debug), text only:"
    RA_LOG=$(kc -n keycloak-system logs statefulset/keycloak --since-time="$T0" 2>/dev/null | grep -iE 'logout|SessionIndex|brokerSession|backchannel|SAMLEndpoint|SamlProtocol|signature|IDENTITY_PROVIDER|invalid_|destination|Invalid Content-Type|Exception|ERROR' | grep -viE 'GET /admin|token' | sed -E 's/^[0-9: ,-]+//' | cut -c1-320 | sort | uniq -c | sort -rn | head -25)
    echo "$RA_LOG"
  fi
  if [ "$s1" = 0 ] && [ "$r" = 400 ]; then RA_VERDICT=works; echo "VERDICT revoke: $p/$sc: WORKS (downstream session ended, refresh refused)"; else RA_VERDICT=fails; echo "VERDICT revoke: $p/$sc: DOES NOT WORK (downstream sessions $s1, refresh $r)"; fi
  unset TOKF
}
for sc in out del dis; do
  rev_arm oidc upstream-oidc $sc; [ "$RA_VERDICT" = fails ] && pass "revoke: oidc/$sc: measured: the downstream session survives (no OIDC back-channel receiver in Keycloak's broker)" || fail "revoke: oidc/$sc: the downstream session ended, which the measurements of this server say cannot happen"
  rev_arm saml upstream-saml $sc; [ "$RA_VERDICT" = fails ] && pass "revoke: saml/$sc: measured: the downstream session survives" || fail "revoke: saml/$sc: the downstream session ended"
  # the cause, from the downstream's own debug/event log, only for the action that makes the upstream send a logout request
  if [ $sc = out ]; then
    echo "$RA_LOG" | grep -q 'error="invalid_saml_response", reason="invalid_destination"' \
      && pass "slo: cause: the downstream provider refused the upstream's logout request with reason=invalid_destination (the request's Destination is the in-cluster URL, the downstream expects its own frontend URL)" \
      || fail "slo: cause: no invalid_destination event on the downstream side after the logout (see the log above)"
    echo "$RA_LOG" | grep -q 'No SingleLogoutService SOAP Binding registered' && pass "slo: the upstream looked for a SOAP single logout service first and fell back to the legacy POST back-channel" || fail "slo: no SOAP-binding fallback line"
  fi
done
# what does the legacy POST logout look like, and what does the downstream endpoint do with it? A capture pod stands in for the
# downstream endpoint (the client's POST logout URL is repointed through its CR), then the captured request is replayed downstream.
step "saml: capture the legacy back-channel logout request and replay it"
cat > $WK/capture.py <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(s):
        b = s.rfile.read(int(s.headers.get('Content-Length', 0)))
        open('/tmp/req.bin', 'ab').write(b + b'\n')
        open('/tmp/hdr.txt', 'a').write(s.path + ' ' + s.headers.get('Content-Type', '') + '\n')
        s.send_response(200); s.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(('', 8080), H).serve_forever()
PY
kc -n keycloak-system create configmap capture --from-file=capture.py=$WK/capture.py >/dev/null
kc -n keycloak-system apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: capture
  labels:
    app: capture
spec:
  containers:
    - name: capture
      image: python:3.12-alpine
      command:
        - python3
        - /srv/capture.py
      volumeMounts:
        - name: src
          mountPath: /srv
  volumes:
    - name: src
      configMap:
        name: capture
---
apiVersion: v1
kind: Service
metadata:
  name: capture
spec:
  selector:
    app: capture
  ports:
    - port: 8080
YAML
kc -n keycloak-system wait --for=condition=Ready pod/capture --timeout=180s >/dev/null && pass "capture: listener pod Ready" || fail "capture: listener not Ready"
kc -n $NS patch keycloakclients.keycloak.ogen.krateo.io upstream-broker-saml --type merge -p '{"spec":{"attributes":{"saml_single_logout_service_url_post":"http://capture.keycloak-system.svc.cluster.local:8080/slo"}}}' >/dev/null
until_ev 36 5 '[ "$(api_admin GET "/upstream/clients?clientId=$KC_PUBLIC_URL/realms/downstream" | jq -r ".[0].attributes.saml_single_logout_service_url_post")" = "http://capture.keycloak-system.svc.cluster.local:8080/slo" ]' && pass "capture: the POST logout URL repointed through the client CR" || fail "capture: URL not repointed"
rev_arm saml upstream-saml cap
[ "$RA_VERDICT" = fails ] && pass "capture: measured: the downstream session survives while the request goes to the capture pod" || fail "capture: unexpected verdict $RA_VERDICT"
kc -n keycloak-system exec capture -- cat /tmp/req.bin > $WK/cap.bin 2>/dev/null; kc -n keycloak-system exec capture -- cat /tmp/hdr.txt 2>/dev/null | sed 's/^/  captured request: /'
if [ -s $WK/cap.bin ]; then
  pass "capture: the upstream realm DID send a back-channel logout request on the admin logout"
  python3 - $WK/cap.bin <<'PY'
import base64, re, sys, urllib.parse
raw = open(sys.argv[1]).read().strip().splitlines()[-1]
f = urllib.parse.parse_qs(raw)
print("  form fields:", sorted(f))
x = base64.b64decode(f["SAMLRequest"][0]).decode()
root = re.search(r"<(?:\w+:)?(\w+)", x).group(1)
print("  root element:", root, "| Destination:", re.search(r'Destination="([^"]*)"', x).group(1) if 'Destination=' in x else None)
print("  Issuer:", (re.search(r"<(?:\w+:)?Issuer[^>]*>([^<]*)<", x) or [None, None])[1])
print("  has NameID:", bool(re.search(r"<(?:\w+:)?NameID", x)), "| SessionIndex elements:", len(re.findall(r"<(?:\w+:)?SessionIndex", x)),
      "| has Signature:", bool(re.search(r"<(?:\w+:)?Signature", x)))
PY
  T1=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  echo "  replay of the captured request to the downstream endpoint: HTTP $(curl -sS -o $WK/replay.txt -w '%{http_code}' -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data-binary "$(tail -1 $WK/cap.bin)" "$LOCAL/realms/downstream/broker/upstream-saml/endpoint") $(head -c 150 $WK/replay.txt | tr '\n' ' ')"
  sleep 3
  echo "  downstream log since the replay (debug), text only:"
  kc -n keycloak-system logs statefulset/keycloak --since-time="$T1" 2>/dev/null | grep -iE 'logout|SessionIndex|brokerSession|SAMLEndpoint|signature|error' | sed -E 's/^[0-9: ,-]+//' | cut -c1-300 | sort | uniq -c | sort -rn | head -15
  uid_cap=$(dn_id saml-rev-cap)
  echo "MEASURED capture: after the replay downstream sessions of saml-rev-cap: $(dn_sessions $uid_cap)"
else
  echo "MEASURED capture: the upstream realm sent NOTHING to the repointed POST logout URL"
fi
# the SOAP single logout service Keycloak looks for first (client attribute saml_single_logout_service_url_soap), declared through the CR
kc -n $NS patch keycloakclients.keycloak.ogen.krateo.io upstream-broker-saml --type merge -p "{\"spec\":{\"attributes\":{\"saml_single_logout_service_url_soap\":\"$KC_URL/realms/downstream/broker/upstream-saml/endpoint\"}}}" >/dev/null
until_ev 36 5 '[ -n "$(api_admin GET "/upstream/clients?clientId=$KC_PUBLIC_URL/realms/downstream" | jq -r ".[0].attributes.saml_single_logout_service_url_soap // empty")" ]' \
  && pass "soap: the SOAP single logout service URL declared on the SAML client CR reached Keycloak" || fail "soap: attribute not seen"
rev_arm saml upstream-saml soap
[ "$RA_VERDICT" = fails ] && pass "soap: measured: with the SOAP single logout service declared the downstream session still survives" || fail "soap: the downstream session ended with the SOAP binding"
echo "$RA_LOG" | grep -q 'Invalid Content-Type:text/html' && pass "soap: the downstream answered the SOAP POST with an HTML error page (its SAML endpoint has no SOAP binding), the upstream logged the SOAPException" || fail "soap: no SOAPException on the upstream side"

# ---- the settled SAML answer: the logout request is accepted when its Destination is the downstream realm's own URL for the endpoint.
# The arms above send Destination = an in-cluster URL while the downstream realm's own URL is another host, and are refused with
# invalid_destination. Here a third realm is served under the in-cluster URL the upstream client calls, with the same signed request.
step "saml single logout: a downstream realm served under the URL the upstream calls"
sed -i.bak "s#__SAML_CERT__#$CERT#" $R/60-saml-slo.yaml && rm -f $R/60-saml-slo.yaml.bak
apply_kinds $R/60-saml-slo.yaml KeycloakRealm; all_ready $R/60-saml-slo.yaml KeycloakRealm || exit 1
apply_kinds $R/60-saml-slo.yaml KeycloakClient; all_ready $R/60-saml-slo.yaml KeycloakClient || exit 1
apply_kinds $R/60-saml-slo.yaml KeycloakIdentityProvider; all_ready $R/60-saml-slo.yaml KeycloakIdentityProvider || exit 1
apply_kinds $R/60-saml-slo.yaml KeycloakIdentityProviderMapper; all_ready $R/60-saml-slo.yaml KeycloakIdentityProviderMapper || exit 1
[ "$(api_admin GET /upstream/clients?clientId=$DSLO_URL/realms/downstream-slo | jq -r '.[0].attributes.saml_single_logout_service_url_post')" = "$DSLO_URL/realms/downstream-slo/broker/upstream-saml/endpoint" ] \
  && pass "slo: the single logout service URL of the upstream client is the downstream realm's own URL for the endpoint" || fail "slo: single logout URL not as declared"
DSR=downstream-slo
# Without a single logout service URL on the downstream provider the request is accepted and processed. Up to Keycloak 26.7 the provider
# cannot build its LogoutResponse and the failure undoes the logout (negative control: the session survives). From 26.8.0 (keycloak/keycloak
# 715cb9c3ed "Handle missing Single Logout Service URL during SAML IdP logout", #53242, first in 26.8.0, absent in 26.7.5 and 26.6.10) the
# provider skips the LogoutResponse instead and the logout completes: the control then discriminates on the skip line, which only the
# provider without the URL logs. With the URL declared on the provider CR it works and sends the LogoutResponse on every version.
KCSRV=$(curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r '.systemInfo.version // empty')
echo "MEASURED slo: Keycloak server version (serverinfo): ${KCSRV:-unreadable}"
if [[ "$KCSRV" =~ ^([0-9]+)\.([0-9]+)(\.|$|-) ]]; then KMAJ=${BASH_REMATCH[1]} KMIN=${BASH_REMATCH[2]}; pass "slo: the server version is readable ($KCSRV)"
else fail "slo: cannot parse the Keycloak version '$KCSRV': the slo0 expectation depends on it"; exit 1; fi
if [ "$KMAJ" -gt 26 ] || { [ "$KMAJ" = 26 ] && [ "$KMIN" -ge 8 ]; }; then SLO_SKIPS=1; else SLO_SKIPS=0; fi
SKIPLINE="has no Single Logout Service URL; skipping LogoutResponse"
rev_arm saml upstream-saml slo0
if [ $SLO_SKIPS = 1 ]; then
  [ "$RA_VERDICT" = works ] && echo "$RA_LOG" | grep -q "$SKIPLINE" \
    && pass "slo: control (>= 26.8.0): with the right Destination but no singleLogoutServiceUrl the logout completes and the provider logs that it skips the LogoutResponse" \
    || fail "slo: control (>= 26.8.0): verdict $RA_VERDICT without singleLogoutServiceUrl, skip line present: $(echo "$RA_LOG" | grep -c "$SKIPLINE")"
else
  [ "$RA_VERDICT" = fails ] && pass "slo: control (< 26.8.0): with the right Destination but no singleLogoutServiceUrl on the downstream provider the downstream session survives" || fail "slo: control (< 26.8.0): verdict $RA_VERDICT without singleLogoutServiceUrl"
fi
echo "$RA_LOG" | grep -q 'invalid_destination' && fail "slo: the downstream refused the request with invalid_destination although the realm is served under the logout URL" || pass "slo: the request now passes the Destination check (no invalid_destination event)"
echo "$RA_LOG" | grep -q 'logout request' && pass "slo: the downstream provider received and processed the LogoutRequest (debug line '** logout request')" || fail "slo: no '** logout request' debug line downstream"
kc -n $NS patch keycloakidentityproviders.keycloak.ogen.krateo.io downstream-slo-upstream-saml --type merge -p "{\"spec\":{\"config\":{\"singleLogoutServiceUrl\":\"$UPSTREAM_URL/realms/upstream/protocol/saml\"}}}" >/dev/null
until_ev 36 5 '[ -n "$(api_admin GET /downstream-slo/identity-provider/instances/upstream-saml | jq -r ".config.singleLogoutServiceUrl // empty")" ]' \
  && pass "slo: singleLogoutServiceUrl declared on the downstream provider CR reached Keycloak" || fail "slo: singleLogoutServiceUrl not seen"
rev_arm saml upstream-saml slo
[ "$RA_VERDICT" = works ] && pass "slo: SAML single logout WORKS: the upstream admin logout ended the downstream session and its refresh token is refused" || fail "slo: the downstream session survived (see the measurements above)"
[ $SLO_SKIPS = 1 ] && { echo "$RA_LOG" | grep -q "$SKIPLINE" && fail "slo: with singleLogoutServiceUrl declared the provider still skipped the LogoutResponse" || pass "slo: with singleLogoutServiceUrl declared the provider does not skip the LogoutResponse (control for the skip line)"; }
DSR=downstream

# ---- group update and delete through the CR
GR=keycloakgroups.keycloak.ogen.krateo.io
step "group: update, rename and delete through the KeycloakGroup CR"
gc_id=$(kc -n $NS get $GR downstream-group-c -o jsonpath='{.status.id}'); gd_id=$(kc -n $NS get $GR downstream-group-d -o jsonpath='{.status.id}')
[ -n "$gc_id" ] && [ -n "$gd_id" ] && pass "group: both groups have an id in their status ($gc_id / $gd_id)" || { fail "group: no status.id"; gc_id=x; }
gattr() { api_admin GET /downstream/groups/$1 | jq -cS ".attributes"; }
[ "$(gattr $gc_id)" = '{"tier":["gold"]}' ] && pass "group: before the update downstream-c holds tier=gold" || fail "group: downstream-c attributes $(gattr $gc_id)"
kc -n $NS patch $GR downstream-group-c --type merge -p '{"spec":{"attributes":{"tier":["silver"],"extra":["x"]}}}' >/dev/null
until_ev 36 5 '[ "$(gattr $gc_id)" = "{\"extra\":[\"x\"],\"tier\":[\"silver\"]}" ]' \
  && pass "group: the attribute update is read back: $(gattr $gc_id)" || fail "group: attribute update not read back: $(gattr $gc_id)"
[ "$(gattr $gd_id)" = '{"tier":["bronze"]}' ] && pass "group: control: downstream-d is untouched by the update" || fail "group: control: downstream-d changed: $(gattr $gd_id)"
kc -n $NS patch $GR downstream-group-c --type merge -p '{"spec":{"attributes":{"extra":null}}}' >/dev/null
sleep 60
echo "MEASURED group: attribute 'extra' removed from the CR, 60 s later Keycloak holds: $(gattr $gc_id)"
[ "$(gattr $gc_id | jq -r 'has("extra")')" = true ] && echo "FINDING: KeycloakGroup.attributes is merged with what Keycloak holds (partialFields), so removing a key from the CR does not remove it from the group"
kc -n $NS patch $GR downstream-group-c --type merge -p '{"spec":{"name":"downstream-c2"}}' >/dev/null
sleep 60
echo "MEASURED group: after spec.name downstream-c -> downstream-c2: name of id $gc_id = $(api_admin GET /downstream/groups/$gc_id | jq -r '.name // "gone"'); groups named downstream-c*: $(api_admin GET '/downstream/groups?search=downstream-c' | jq -c '[.[].name]')"
if [ "$(api_admin GET /downstream/groups/$gc_id | jq -r .name)" = downstream-c2 ]; then pass "group: rename is applied in place (same id, new name)"; else echo "FINDING: KeycloakGroup rename (spec.name) is not applied in place; see the MEASURED line"; fi
cur_id=$(kc -n $NS get $GR downstream-group-c -o jsonpath='{.status.id}')
kc -n $NS delete $GR downstream-group-c --timeout=180s >/dev/null 2>&1
[ "$(api_admin GET /downstream/groups/$cur_id -o /dev/null -w '%{http_code}')" = 404 ] && pass "group: deleting the CR removed the group (404 for its id)" || fail "group: the group is still in Keycloak"
[ "$(gattr $gd_id)" = '{"tier":["bronze"]}' ] && [ "$(api_admin GET /downstream/groups/$gd_id | jq -r .name)" = downstream-d ] && pass "group: control: downstream-d still exists, unchanged, after the delete" || fail "group: control: downstream-d affected"


# ---- bound: the downstream realm's SSO idle timeout, set on the KeycloakRealm CR, ends an inactive downstream session
step "idle timeout: the downstream session bound"
drive upstream-oidc oidc-idle "$(up_pw oidc-idle)"; [ "$RESULT" = callback ] && TOKF=$WK/tok-idle.json token_post -d grant_type=authorization_code --data-urlencode code="$CODE" --data-urlencode redirect_uri=$CALLBACK >/dev/null
drive upstream-oidc oidc-keep "$(up_pw oidc-keep)"; [ "$RESULT" = callback ] && TOKF=$WK/tok-keep.json token_post -d grant_type=authorization_code --data-urlencode code="$CODE" --data-urlencode redirect_uri=$CALLBACK >/dev/null
[ "$(TOKF=$WK/tok-idle.json refresh)" = 200 ] && [ "$(TOKF=$WK/tok-keep.json refresh)" = 200 ] && pass "idle: control: both token sets refresh before the timeout is shortened" || fail "idle: tokens not usable before"
echo "downstream realm ssoSessionIdleTimeout before: $(api_admin GET /downstream | jq -r .ssoSessionIdleTimeout)"
kc -n $NS patch keycloakrealms.keycloak.ogen.krateo.io downstream --type merge -p '{"spec":{"ssoSessionIdleTimeout":60}}' >/dev/null
until_ev 36 5 '[ "$(api_admin GET /downstream | jq -r .ssoSessionIdleTimeout)" = 60 ]' && pass "idle: the KeycloakRealm CR update reached Keycloak (ssoSessionIdleTimeout 60)" || fail "idle: realm update not seen"
# Keycloak counts the 60 s from the session's last refresh, and that one was before the update above, which takes up to a poll or
# more to arrive: refresh at once, then well inside the limit.
echo "idle: oidc-idle goes quiet; oidc-keep refreshes at once, then every 30 s, 8 rounds"
echo "  keep round 0 refresh HTTP $(TOKF=$WK/tok-keep.json refresh)"
for i in 1 2 3 4 5 6 7 8; do sleep 30; echo "  keep round $i refresh HTTP $(TOKF=$WK/tok-keep.json refresh)"; done
ri=$(TOKF=$WK/tok-idle.json refresh); rk=$(TOKF=$WK/tok-keep.json refresh)
[ "$ri" = 400 ] && pass "idle: after ~4 minutes without activity the idle session's refresh is refused (HTTP 400)" || fail "idle: idle session refresh HTTP $ri"
[ "$rk" = 200 ] && pass "idle: control: the session that kept refreshing is still valid (HTTP 200)" || fail "idle: control: kept session refresh HTTP $rk"

echo; echo "SUMMARY fails=$FAILS"
exit $FAILS
