#!/usr/bin/env bash
# Offline test of tests/lib/stamp_cycles.py with a stand-in controller log and sampled Ready conditions. Needs python3.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
FAILS=0
t() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want '$3', got '$2')"; FAILS=$((FAILS+1)); fi; }
U="Successfully requested update of external resource"; C="Post-write confirmation found the external resource not yet converged"
mk() { printf '{"timestamp":"%s","level":"INFO","msg":"%s","name":"%s"}\n' "$3" "$2" "$4" >> "$D/log"; }
run() { python3 "$HERE/stamp_cycles.py" cr1 "$D/log" "$D/s"; }
sum() { run | grep '^STAMP-CYCLES total'; }
# cycle 0 (excluded), then cycle 1 judged; sample False before update 1, and samples after confirm 1
base() { : > "$D/log"; mk 1 "$U" 2026-12-14T19:00:00.5Z cr1; mk 1 "$C" 2026-12-14T19:00:04.2Z cr1; mk 1 "$U" 2026-12-14T19:01:30.5Z cr1; mk 1 "$C" "$1" cr1; }
# 1) known-fail: confirmation at :32.998Z, post stamp :33Z
base 2026-12-14T19:01:32.998Z
printf '2026-12-14T19:01:00Z False 2026-12-14T19:00:04Z\n2026-12-14T19:01:40Z False 2026-12-14T19:01:33Z\n' > "$D/s"
t "boundary: confirm :32.998Z, ltt :33Z -> known-fail" "$(sum)" "STAMP-CYCLES total=1 known_fail_oasgen1282=1 closed=0 unexplained=0"
# 2) unexplained: ltt :34Z
printf '2026-12-14T19:01:00Z False 2026-12-14T19:00:04Z\n2026-12-14T19:01:40Z False 2026-12-14T19:01:34Z\n' > "$D/s"
t "boundary: ltt :34Z -> unexplained, FAIL" "$(sum)" "STAMP-CYCLES total=1 known_fail_oasgen1282=0 closed=0 unexplained=1"
run >/dev/null; t "unexplained exits 1" "$?" 1
t "unexplained prints all three timestamps" "$(run | grep -c 'unexplained stamp: confirm=2026-12-14T19:01:32.998Z before=2026-12-14T19:00:04Z post=2026-12-14T19:01:34Z')" 1
# 2b) the stamp is taken a moment before the log line: across a second boundary it carries the second before
base 2026-12-14T19:01:33.0004Z
printf '2026-12-14T19:01:00Z False 2026-12-14T19:00:04Z\n2026-12-14T19:01:40Z False 2026-12-14T19:01:32Z\n' > "$D/s"
t "boundary: confirm :33.0004Z, ltt :32Z -> known-fail" "$(sum)" "STAMP-CYCLES total=1 known_fail_oasgen1282=1 closed=0 unexplained=0"
base 2026-12-14T19:01:33.4Z
t "control: confirm :33.4Z, ltt :32Z -> unexplained" "$(sum)" "STAMP-CYCLES total=1 known_fail_oasgen1282=0 closed=0 unexplained=1"
base 2026-12-14T19:01:32.998Z
# 3) closed: post == before
printf '2026-12-14T19:01:00Z False 2026-12-14T19:00:04Z\n2026-12-14T19:01:40Z False 2026-12-14T19:00:04Z\n' > "$D/s"
t "post == before -> closed" "$(sum)" "STAMP-CYCLES total=1 known_fail_oasgen1282=0 closed=1 unexplained=0"
run >/dev/null; t "closed with no known-fail fails on a controller expected to have the defect" "$?" 1
STAMP_EXPECT=fixed run >/dev/null; t "closed with STAMP_EXPECT=fixed passes" "$?" 0
t "...and prints XPASS" "$(STAMP_EXPECT=fixed run | grep -c '^XPASS')" 1
# 4) no False sample before the update -> unjudged, total 0 -> FAIL
printf '2026-12-14T19:01:00Z True 2026-12-14T19:00:04Z\n2026-12-14T19:01:40Z False 2026-12-14T19:01:33Z\n' > "$D/s"
t "no False sample before the update -> unjudged" "$(run | grep -c 'unjudged: no False sample before the update')" 1
t "nothing judged -> FAIL 'no cycle observed'" "$(run | grep -c 'FAIL: no cycle observed: the instrument saw nothing')" 1
run >/dev/null; t "...exit 1" "$?" 1
# 5) the first cycle is excluded outright
: > "$D/log"; mk 1 "$U" 2026-12-14T19:00:00.5Z cr1; mk 1 "$C" 2026-12-14T19:00:04.2Z cr1
printf '2026-12-14T19:00:10Z False 2026-12-14T19:00:04Z\n' > "$D/s"
t "the first cycle after creation is excluded" "$(run | grep -c 'unjudged: first cycle after the CR')" 1
# 6) sample before the previous confirmation does not qualify
base 2026-12-14T19:01:32.998Z
printf '2026-12-14T19:00:02Z False 2026-12-14T19:00:01Z\n2026-12-14T19:01:40Z False 2026-12-14T19:01:33Z\n' > "$D/s"
t "a False sample taken before the previous confirmation does not qualify" "$(run | grep -c 'unjudged: no False sample before the update')" 1
# 7) missing log / no lines for the CR
out=$(python3 "$HERE/stamp_cycles.py" cr1 "$D/nope" "$D/s"); case $out in *"file missing: $D/nope"*) r=0 ;; *) r=1 ;; esac; t "missing log artifact -> FAIL naming the path" "$r" 0
: > "$D/log"; mk 1 "$U" 2026-12-14T19:00:00Z other
out=$(run); case $out in *"no line for cr1"*) r=0 ;; *) r=1 ;; esac; t "log without a line for the CR -> FAIL" "$r" 0
exit $FAILS
