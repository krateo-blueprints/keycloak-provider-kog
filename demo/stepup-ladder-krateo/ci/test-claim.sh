#!/usr/bin/env bash
# Unit test of the ownership predicate cleanup uses for authn's Secrets (claim.sh), against literal annotation
# values. No cluster. Run by ci/rehearse.sh before the rehearsal starts, and runnable alone.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../claim.sh
. "$here/claim.sh"
ISS=https://keycloak.example.com/realms/krateo
ID=11111111-2222-4333-8444-555555555555
fails=0
expect() { # expect <want-rc> <label> <annotation>
  local want=$1 label=$2 ann=$3 rc=0
  claim_is_users "$ann" "$ISS" "$ID" || rc=$?
  if [ "$rc" = "$want" ]; then echo "PASS  claim predicate: $label (exit $rc)"; else echo "FAIL  claim predicate: $label: want exit $want, got $rc"; fails=$((fails+1)); fi
}
expect 0 "matching claim is the test user's" "[\"oidc\",\"$ISS\",\"$ID\"]"
expect 1 "another subject is not" "[\"oidc\",\"$ISS\",\"99999999-2222-4333-8444-555555555555\"]"
expect 1 "another issuer is not" "[\"oidc\",\"https://other.example.com/realms/krateo\",\"$ID\"]"
expect 1 "another strategy is not" "[\"ldap\",\"$ISS\",\"$ID\"]"
expect 2 "malformed value is refused" "oidc,$ISS,$ID"
expect 2 "empty value is refused" ""
expect 2 "wrong shape is refused" "[\"oidc\",\"$ISS\"]"
rc=0; claim_is_users "[\"oidc\",\"$ISS\",\"\"]" "$ISS" "" || rc=$?
if [ "$rc" = 2 ]; then echo "PASS  claim predicate: empty expected id is refused (exit 2)"; else echo "FAIL  claim predicate: empty expected id: got $rc"; fails=$((fails+1)); fi
exit "$fails"
