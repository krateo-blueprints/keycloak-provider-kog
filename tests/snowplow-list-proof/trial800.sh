#!/usr/bin/env bash
set -uo pipefail
N="${1:?1 to 5}"; : "${CTX:?}" "${BASE:?}" "${TOKEN:?}"
K="kubectl --context $CTX"; T="pebbles$N"; D="$(mktemp -d)"; BAD=""
call() { # name, extras value or nothing
  local x=(); [ -z "${2:-}" ] || x=(--data-urlencode "extras={\"try\":\"$2\"}")
  curl -sS -G -D "$D/h" -o "$D/b" -H "Authorization: Bearer $TOKEN" "$BASE/call" -d resource=restactions -d apiVersion=templates.krateo.io/v1 -d namespace=r800-a -d "name=$1" ${x[@]+"${x[@]}"}; }
head_() { tr -d '\r' < "$D/h" | awk -F': ' -v k="$1" 'tolower($1)==tolower(k){print $2}'; }
names() { jq -r '[.status.names[]?] | sort | join(",")' "$D/b" 2>/dev/null; }
debug() { curl -sS -H "Authorization: Bearer $TOKEN" "$BASE/debug/$1"; }
vars() { debug vars | jq -r --arg t "$T" '[.snowplow_refresh_cycle_wait_ms.cluster_list.count, .snowplow_refresh_cycle_wait_ms.cluster_list.sum_ms, .snowplow_refresher_normal_completed_total,
  .snowplow_refresher_viewed_completed_total, ([.snowplow_cache_diagnostic_cells // {} | to_entries[] | select((.key|startswith("call-")) and (.key|contains("Resource="+$t+"|")) and (.key|endswith("|cluster-list-dispatch"))) | .value] | add // 0)] | join(" ")'; }
shared() { debug apistage | jq -r --arg t "$T" '[.entries[] | select(.cacheEntryClass=="apistage" and .resource==$t and .namespace=="" and .name=="")] | if length==0 then "none - -" else .[0] | "\(if .incremental then "follows-events" else "plain" end) \(.ageSeconds) \(.rawJSONBytes)" end'; }
bad() { echo "  !! $1"; BAD="$BAD; $1"; }

echo "== prepare"
call "touch-$N"; echo "touch: $(names)"; sleep 35            # the type is watched and ready
call "warm-$N";  echo "warm:  $(names)"; sleep 5             # starts the background fill of the shared list
read -r KIND AGE BYTES <<<"$(shared)"; echo "shared list: $KIND, $AGE s old, $BYTES bytes"
[ "$KIND" = plain ] || bad "the shared list is '$KIND', want plain"
[ "$(debug apistage | jq --arg n "read-$N" '[.entries[] | select(.name==$n)] | length')" = 0 ] || bad "read-$N was called before"
echo "== wait for quiet"
for i in 1 2 3 4 5 6; do V0="$(vars)"; sleep 30; [ "$(vars)" = "$V0" ] && break; [ $i -lt 6 ] || bad "the refresher is never quiet for 30 s"; done
read -r W0 S0 N0 P0 R0 <<<"$(vars)"; echo "counters: list refreshes $W0, normal $N0, open pages $P0, reads of the shared list $R0"

echo "== the change"
if [ "$N" -le 3 ]; then WANT="base-a,base-b,base-c,fresh-b"
  $K create -f - <<YAML
apiVersion: recipe800.example.io/v1
kind: Pebble$N
metadata: {name: fresh-b, namespace: r800-b}
YAML
else WANT="base-a,base-c"; $K -n r800-b delete "$T.recipe800.example.io" base-b --wait=true; fi
OK=0; OLD=0; printf '%-6s %-30s %-30s %-28s %s\n' after "A (same address)" "B (new each time)" "shared list" "list refreshes, normal"
for s in 0.2:0.2 1:0.8 3:2 10:7 30:20; do sleep "${s#*:}"; L=""
  for x in A B; do
    if [ $x = A ]; then call "read-$N"; else call "read-$N" "b${s%:*}"; fi
    G="$(names)"; O="$(head_ X-Snowplow-Serve-Outcome) $(head_ X-Snowplow-Serve-Cause)"
    case "$G" in *base-a*base-c*) ;; *) bad "$x at ${s%:*} s: no usable answer ($G)";; esac
    if [ $x = B ]; then [ "$O" = "cold never_stored" ] || bad "B at ${s%:*} s was '$O'"; [ "$(head_ X-Snowplow-Stage-Outcomes)" = "[]" ] || bad "B at ${s%:*} s: a stage failed"; fi
    if [ "$G" = "$WANT" ]; then OK=$((OK+1)); L="$L$(printf '%-31s' "right, $O")"; else OLD=$((OLD+1)); L="$L$(printf '%-31s' "OLD, $O")"; fi
  done
  read -r W S C P R <<<"$(vars)"; printf '%-6s %s%-28s %s\n' "${s%:*} s" "$L" "$(shared | awk '{print $1", "$2" s, "$3" B"}')" "$((W-W0)), $((C-N0))"
done
[ $((R-R0)) -eq 6 ] || bad "the shared list was read $((R-R0)) times, want 6 (the first A and five B)"
[ "$C" = "$N0" ] && [ "$P" = "$P0" ] || bad "other refreshes ran meanwhile (normal $((C-N0)), open pages $((P-P0))): they wake the workers"

echo "== afterwards: a change in namespace a, which has other dependents, wakes a worker"
$K -n r800-a create -f - <<YAML
apiVersion: recipe800.example.io/v1
kind: Pebble$N
metadata: {name: poke, namespace: r800-a}
YAML
sleep 5; call "read-$N" after; read -r W2 S2 _ <<<"$(vars)"
echo "now: $(names); the shared list was taken $((W2-W0)) times in all and waited $((S2-S0)) ms in all"
if [ -n "$BAD" ]; then echo "RESULT trial $N: NOT VALID$BAD"
elif [ $OLD -eq 10 ] && [ "$W" = "$W0" ]; then echo "RESULT trial $N: RED, all 10 answers old for 30 s, the shared list was not refreshed"
elif [ $OK -eq 10 ] && [ "$W" -gt "$W0" ]; then echo "RESULT trial $N: GREEN, all 10 answers right, the shared list was refreshed"
else echo "RESULT trial $N: MIXED, $OLD of 10 old, $((W-W0)) refreshes: send us the output"; fi
rm -rf "$D"
