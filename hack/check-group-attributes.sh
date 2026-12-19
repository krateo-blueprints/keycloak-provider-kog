#!/usr/bin/env bash
# READ-ONLY pre-upgrade check for keycloak-config-kog from the release after 0.25.0, where KeycloakGroup.spec.attributes becomes AUTHORITATIVE.
#
# Before that release an update merged the declared attributes over what Keycloak holds, so an attribute set by hand (or by any other writer) and
# not declared on the CR survived. From it the first reconcile makes Keycloak's attributes equal the spec, which REMOVES such keys.
# This script lists, for every KeycloakGroup CR, the attribute keys Keycloak holds that the CR does not declare: exactly what the upgrade
# would remove. Declare the keys you want to keep in spec.attributes BEFORE upgrading.
#
#   hack/check-group-attributes.sh --kc-url https://keycloak.example.com [--kubeconfig F] [--context C] [--namespace NS]
#                                  [--secret-ns keycloak-system --secret-name keycloak-bootstrap-service]
#
# Reads Keycloak through the admin API with a client_credentials token it obtains itself from a Secret holding `client-id` and `client-secret`
# (the blueprint's bootstrap service account by default). It only GETs, and prints the CR, the realm, the group path and the KEY NAMES: never an
# attribute value, a token or a secret. Exit 0: nothing would be removed. 1: at least one key would be removed. 2: the check could not run.
set -uo pipefail
KUBECONFIG_ARGS=(); NSARG=(--all-namespaces); KCURL=; SECNS=keycloak-system; SECNAME=keycloak-bootstrap-service; TOKREALM=master
while [ $# -gt 0 ]; do case "$1" in
  --kc-url) KCURL="${2%/}"; shift 2 ;;
  --kubeconfig) KUBECONFIG_ARGS+=(--kubeconfig "$2"); shift 2 ;;
  --context) KUBECONFIG_ARGS+=(--context "$2"); shift 2 ;;
  --namespace) NSARG=(-n "$2"); shift 2 ;;
  --secret-ns) SECNS="$2"; shift 2 ;;
  --secret-name) SECNAME="$2"; shift 2 ;;
  --token-realm) TOKREALM="$2"; shift 2 ;;
  *) echo "unknown argument $1" >&2; exit 2 ;; esac; done
[ -n "$KCURL" ] || { echo "--kc-url is required" >&2; exit 2; }
K() { kubectl ${KUBECONFIG_ARGS[@]+"${KUBECONFIG_ARGS[@]}"} "$@"; }
tok() {
  local id sec
  id=$(K -n "$SECNS" get secret "$SECNAME" -o jsonpath='{.data.client-id}' 2>/dev/null | base64 -d) || return 1
  sec=$(K -n "$SECNS" get secret "$SECNAME" -o jsonpath='{.data.client-secret}' 2>/dev/null | base64 -d) || return 1
  [ -n "$id" ] && [ -n "$sec" ] || return 1
  curl -fsS "$KCURL/realms/$TOKREALM/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r '.access_token // empty'
}
CRS=$(K get keycloakgroups.keycloak.ogen.krateo.io "${NSARG[@]}" -o json 2>/dev/null) || { echo "cannot list KeycloakGroup CRs (is the CRD installed?)" >&2; exit 2; }
N=$(echo "$CRS" | jq '.items | length'); echo "check-group-attributes: $N KeycloakGroup CR(s)"
[ "$N" -gt 0 ] || { echo "RESULT: nothing to check"; exit 0; }
REMOVE=0; UNREAD=0; TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
while IFS=$'\t' read -r ns name realm path declared; do
  t=$(tok) || t=""
  [ -n "$t" ] || { echo "cannot obtain an admin token from secret $SECNS/$SECNAME" >&2; exit 2; }
  enc=$(printf %s "$path" | sed 's#^/##' | jq -Rr 'split("/") | map(@uri) | join("/")')
  code=$(curl -sS -o "$TMP" -w '%{http_code}' -H "Authorization: Bearer $t" "$KCURL/admin/realms/$realm/group-by-path/$enc")
  if [ "$code" = 404 ]; then echo "NOT-IN-KEYCLOAK $ns/$name realm=$realm path=$path (nothing to remove)"; continue; fi
  if [ "$code" != 200 ]; then echo "UNREAD $ns/$name realm=$realm path=$path HTTP $code" ; UNREAD=$((UNREAD+1)); continue; fi
  keys=$(jq -r --argjson d "$declared" '(.attributes // {} | keys) - $d | .[]' "$TMP")
  if [ -z "$keys" ]; then echo "OK $ns/$name realm=$realm path=$path"; else
    while IFS= read -r k; do echo "WOULD-REMOVE $ns/$name realm=$realm path=$path key=$k"; REMOVE=$((REMOVE+1)); done <<<"$keys"; fi
done < <(echo "$CRS" | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.realm,
  ((.spec.parentPath // "") + "/" + .spec.name), ((.spec.attributes // {}) | keys | tojson)] | @tsv')
echo "RESULT: $REMOVE attribute key(s) would be removed, $UNREAD group(s) unread"
[ "$UNREAD" -eq 0 ] || exit 2
[ "$REMOVE" -eq 0 ] || exit 1
exit 0
