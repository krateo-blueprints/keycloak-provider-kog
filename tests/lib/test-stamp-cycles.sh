#!/usr/bin/env bash
# Offline test of tests/lib/stamp_cycles.py with a stand-in controller log and sampled stamps. Needs python3.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
FAILS=0
t() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want '$3', got '$2')"; FAILS=$((FAILS+1)); fi; }
mk() { # mk FILE MSG TS NAME
  printf '{"timestamp":"%s","level":"INFO","msg":"%s","name":"%s"}\n' "$3" "$2" "$4" >> "$1"; }
U="Successfully requested update of external resource"; C="Post-write confirmation found the external resource not yet converged"
run() { python3 "$HERE/stamp_cycles.py" cr1 "$D/log" "$D/s"; }
: > "$D/log"; : > "$D/s"
mk "$D/log" "$U" 2026-12-14T19:39:25.700Z cr1; mk "$D/log" "$C" 2026-12-14T19:39:30.788Z cr1; mk "$D/log" "$C" 2026-12-14T19:39:31Z other
echo "2026-12-14T19:39:35.100Z 2026-12-14T19:39:30Z" > "$D/s"
t "stamp == confirm -> known-fail" "$(run | grep -c 'class=known-fail-oasgen1282')" 1
t "summary counts it" "$(run | grep '^STAMP-CYCLES total' )" "STAMP-CYCLES total=1 known_fail_oasgen1282=1 closed=0 ambiguous=0"
echo "2026-12-14T19:39:35.100Z 2026-12-14T19:38:00Z" > "$D/s"
t "stamp older than the update -> closed" "$(run | grep -c 'class=closed')" 1
t "closed with no known-fail -> XPASS line" "$(run | grep -c '^XPASS (oasgen#1282)')" 1
echo "2026-12-14T19:39:27.000Z 2026-12-14T19:39:26Z" > "$D/s"   # sampled BEFORE the confirmation: not used
t "no sample after the confirmation -> not counted" "$(run | grep '^STAMP-CYCLES' | head -1)" "STAMP-CYCLES total=0 known_fail_oasgen1282=0 closed=0 ambiguous=0"
echo "2026-12-14T19:39:35.100Z 2026-12-14T19:39:27Z" > "$D/s"
t "stamp between update and confirm -> ambiguous" "$(run | grep -c 'class=ambiguous')" 1
: > "$D/log"; mk "$D/log" "$U" 2026-12-14T19:39:25Z other
t "no update line for the CR -> 'no cycle observed', nothing counted" "$(run | grep -c 'no cycle observed')" 1
: > "$D/log"; mk "$D/log" "$U" 2026-12-14T19:39:25.1Z cr1; mk "$D/log" "$C" 2026-12-14T19:39:30.1Z cr1; mk "$D/log" "$U" 2026-12-14T19:41:00.1Z cr1; mk "$D/log" "$C" 2026-12-14T19:41:05.9Z cr1
printf '2026-12-14T19:39:35Z 2026-12-14T19:39:30Z\n2026-12-14T19:41:10Z 2026-12-14T19:41:05Z\n' > "$D/s"
t "two cycles, both known-fail" "$(run | grep '^STAMP-CYCLES total')" "STAMP-CYCLES total=2 known_fail_oasgen1282=2 closed=0 ambiguous=0"
exit $FAILS
