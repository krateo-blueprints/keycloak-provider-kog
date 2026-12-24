#!/usr/bin/env bash
# Does Keycloak accept an authenticator config on an execution that is still DISABLED, and keep it DISABLED? Plain containers, no cluster.
#   KC_VERSIONS="26.6.3 26.8.3" tests/execution-key/keycloak-config-on-disabled.sh
# Credentials are generated here and never printed. Needs docker, curl, jq, openssl. Exit status: number of FAIL lines.
set -uo pipefail
VERS=${KC_VERSIONS:-"26.6.3 26.8.3"}
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
PW=$(openssl rand -hex 16)
PORT=18480
for V in $VERS; do
  N=kcver-$V; PORT=$((PORT+1))
  echo "== Keycloak $V"
  docker rm -f "$N" >/dev/null 2>&1
  docker run -d --name "$N" -p $PORT:8080 -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$PW" quay.io/keycloak/keycloak:$V start-dev >/dev/null || { fail "$V: container did not start"; continue; }
  U=http://127.0.0.1:$PORT
  for _ in $(seq 1 90); do curl -fsS "$U/realms/master" >/dev/null 2>&1 && break; sleep 3; done
  tok() { curl -fsS "$U/realms/master/protocol/openid-connect/token" -d grant_type=password -d client_id=admin-cli -d username=admin --data-urlencode "password=$PW" | jq -r .access_token; }
  a() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(tok)" -H 'Content-Type: application/json' "$U/admin/realms/master$p" "$@"; }
  [ "$(a GET "" | jq -r .realm)" = master ] && pass "$V: the admin API answers ($(curl -fsS $U/admin/serverinfo -H "Authorization: Bearer $(tok)" | jq -r .systemInfo.version))" || { fail "$V: no admin API"; docker rm -f "$N" >/dev/null; continue; }
  a POST /authentication/flows -d '{"alias":"cfd","providerId":"basic-flow","topLevel":true,"builtIn":false}' -o /dev/null
  a POST /authentication/flows/cfd/executions/execution -d '{"provider":"conditional-user-attribute"}' -o /dev/null
  ID=$(a GET /authentication/flows/cfd/executions | jq -r '.[0].id')
  R0=$(a GET /authentication/flows/cfd/executions | jq -r '.[0].requirement')
  [ "$R0" = DISABLED ] && pass "$V: a new execution is DISABLED" || fail "$V: a new execution is $R0"
  CODE=$(a POST /authentication/executions/$ID/config -d '{"alias":"cfd-config","config":{"attribute_name":"x","attribute_expected_value":"y","not":"false"}}' -o /dev/null -w '%{http_code}')
  [ "$CODE" = 201 ] && pass "$V: POST a config on the DISABLED execution: 201" || fail "$V: POST a config on the DISABLED execution: HTTP $CODE"
  E=$(a GET /authentication/flows/cfd/executions | jq -c '.[0] | {requirement, cfg: (.authenticationConfig != null)}')
  [ "$E" = '{"requirement":"DISABLED","cfg":true}' ] && pass "$V: the listing shows the config and the execution is still DISABLED" || fail "$V: listing $E"
  CID=$(a GET /authentication/flows/cfd/executions | jq -r '.[0].authenticationConfig')
  [ "$(a GET /authentication/config/$CID | jq -r '.config.attribute_name')" = x ] && pass "$V: the config can be read back" || fail "$V: config not readable"
  a DELETE /authentication/config/$CID -o /dev/null
  [ "$(a GET /authentication/flows/cfd/executions | jq -r '.[0].authenticationConfig // "none"')" = none ] && pass "$V: after DELETE of the config the listing shows none" || echo "MEASURED $V: the listing still shows a config id after DELETE of the config"
  docker rm -f "$N" >/dev/null
done
echo "SUMMARY fails=$FAILS"
exit $FAILS
