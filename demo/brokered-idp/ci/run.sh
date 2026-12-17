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

R=$WK/rendered; mkdir -p $R
for f in "$DEMO"/*.yaml; do sed -e "s#__NS__#$NS#g" -e "s#__PUBLIC__#$KC_PUBLIC_URL#g" -e "s#__INTERNAL__#$KC_URL#g" "$f" > "$R/$(basename "$f")"; done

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
for u in oidc-a oidc-b oidc-none saml-a saml-b saml-none; do secret pw-$u "$(gen)"; done
waitfor 60 kc get crd $(echo $CRDS) && pass "the six KOG CRDs are served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }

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
pub2local() { echo "${1//$KC_PUBLIC_URL/$LOCAL}"; }
trace_url() { echo "$1" | sed -E 's#\?.*##'; }
drive() { # drive IDP USER PASSWORD -> RESULT=callback | loginerror | stuck ; LAST_PAGE_ERR
  local idp=$1 user=$2 pass_=$3 url method=GET logins=0 i code loc kind action jar hdr page body
  jar=$WK/jar-$user-$RANDOM; hdr=$WK/hdr; page=$WK/page.html; body=$WK/body
  : > $jar; RESULT=stuck; LAST_PAGE_ERR=
  url="$LOCAL/realms/downstream/protocol/openid-connect/auth?client_id=downstream-app&response_type=code&scope=openid&redirect_uri=$CALLBACK&kc_idp_hint=$idp"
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
        case "$loc" in "$CALLBACK"*) RESULT=callback; echo "  [$user/$idp] reached the application redirect"; return;; esac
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
dn_id() { api_admin GET "/downstream/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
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

echo; echo "SUMMARY fails=$FAILS"
exit $FAILS
