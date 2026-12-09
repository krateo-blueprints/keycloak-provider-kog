#!/usr/bin/env bash
# Records the Ready transitions of the demo's CRs while one of them is edited (a harmless field).
#
#   ./scripts/ready-flap.sh [seconds=180] [interval=2]
#
# Polls every CR of the demo each INTERVAL seconds and prints a line per CHANGE of its Ready condition
# (status or reason), with a UTC timestamp. At 10 s it sets spec.description on the test client to a
# new value, at 100 s to another, so the log shows what an edit does to Ready. Needs kubectl and jq.
# Reads no Secret.
set -euo pipefail
NS="${NS:-krateo-system}"
DURATION="${1:-180}"
INTERVAL="${2:-2}"
KINDS=keycloakauthenticationflow.keycloak.ogen.krateo.io,keycloakauthenticationexecution.keycloak.ogen.krateo.io,keycloakrequiredaction.keycloak.ogen.krateo.io,keycloakuser.keycloak.ogen.krateo.io,keycloakclient.keycloak.ogen.krateo.io,keycloakclientflowbinding.keycloak.ogen.krateo.io
SEL=app.kubernetes.io/part-of=stepup-ladder-krateo
STATE=$(mktemp); trap 'rm -f "$STATE"' EXIT
edit() {
  echo "$(date -u +%FT%TZ) EDIT keycloakclient/stepup-test spec.description=$1"
  kubectl -n "$NS" patch keycloakclient.keycloak.ogen.krateo.io stepup-test --type merge -p "{\"spec\":{\"description\":\"$1\"}}" >/dev/null
}
START=$(date +%s); E1=0; E2=0; TRANSITIONS=0
echo "$(date -u +%FT%TZ) START duration=${DURATION}s interval=${INTERVAL}s"
while :; do
  T=$(( $(date +%s) - START ))
  [ "$E1" = 0 ] && [ "$T" -ge 10 ] && { edit flap-probe-1; E1=1; }
  [ "$E2" = 0 ] && [ "$T" -ge 100 ] && { edit flap-probe-2; E2=1; }
  NOW=$(date -u +%FT%TZ)
  kubectl -n "$NS" get "$KINDS" -l "$SEL" -o json 2>/dev/null | jq -r '.items[]
      | [(.kind + "/" + .metadata.name),
         ([.status.conditions[]? | select(.type=="Ready")][0] | ((.status // "none") + "/" + (.reason // "-")))] | @tsv' \
    | while IFS=$'\t' read -r cr st; do
        prev=$(grep -F "$cr	" "$STATE" | cut -f2 || true)
        if [ "$prev" != "$st" ]; then
          echo "$NOW $cr Ready ${prev:-(first seen)} -> $st"
          { grep -vF "$cr	" "$STATE" || true; printf '%s\t%s\n' "$cr" "$st"; } > "$STATE.new"; mv "$STATE.new" "$STATE"
        fi
      done || true
  [ "$T" -ge "$DURATION" ] && break
  sleep "$INTERVAL"
done
echo "$(date -u +%FT%TZ) END"
