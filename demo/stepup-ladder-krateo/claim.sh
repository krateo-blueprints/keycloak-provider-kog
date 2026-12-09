#!/usr/bin/env bash
# Sourced by run.sh and by ci/test-claim.sh. No cluster access here.
#
# authn records who a <username>-clientconfig Secret was issued to in the annotation authn.krateo.io/claim, a JSON
# array [strategy, issuer, subject id] (authn: storage.EncodeClaim, written by the store for every Secret it issues
# for a verified identity, session and step-up alike). For this demo's OIDC test user it is exactly
# ["oidc", "<KEYCLOAK_URL>/realms/<realm>", "<the user's Keycloak id>"].
#
# claim_is_users <annotation-value> <issuer> <user-id>
#   exit 0: the value parses as a JSON array and equals ["oidc", issuer, id]
#   exit 1: it parses as a JSON array of three strings but names another identity
#   exit 2: anything else (empty, not JSON, not a three-string array): refused, never treated as a match
# The value is only ever compared, never printed.
claim_is_users() {
  local ann=$1 issuer=$2 id=$3
  [ -n "$issuer" ] && [ -n "$id" ] || return 2
  jq -e -n --arg a "$ann" 'try ($a | fromjson | type == "array" and length == 3 and all(.[]; type == "string")) catch false' >/dev/null 2>&1 || return 2
  jq -e -n --arg a "$ann" --arg i "$issuer" --arg s "$id" '($a | fromjson) == ["oidc", $i, $s]' >/dev/null 2>&1
}
