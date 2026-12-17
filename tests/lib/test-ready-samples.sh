#!/usr/bin/env bash
# Offline test of tests/lib/ready-samples.sh with a stand-in kubectl: no cluster. The controller logs are REAL ones (tests/lib/fixtures),
# JSON lines mixed with klog text lines, from the upgrade rehearsal. Needs bash, jq and python3.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/ready-samples.sh"
FAILS=0
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
t() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want '$3', got '$2')"; FAILS=$((FAILS+1)); fi; }
CR_STATUS=True; CR_REASON=Available; CR_LTT=2026-12-14T23:47:12Z; CR_SR="realm role(s) not found in realm r: x"; LOGF="$HERE/fixtures/mapping-controller-0.20.2-post.log"
fake() {
  if [ "$3" = get ]; then
    jq -cn --arg st "$CR_STATUS" --arg rr "$CR_REASON" --arg ltt "$CR_LTT" --arg sr "$CR_SR" \
      '{metadata:{generation:1},status:{reason:$sr,conditions:[{type:"Ready",status:$st,reason:$rr,message:"",lastTransitionTime:$ltt}]}}'
  else
    cat "$LOGF"
  fi
}
RS_K=fake; RS_NS=ns; RS_KIND=kind; RS_CTRL=ctl
run() { RS_TOTAL=0; RS_TRUE=0; RS_KNOWN=0; RS_FAIL=0; rs_sample rr-probe-roles t 1 > "$D/out"; OUTTXT=$(cat "$D/out"); }
c() { echo "$RS_KNOWN/$RS_FAIL"; }
# The real 0.20.2-arm log: creation 23:46:57.483, update 23:47:12.436, post-write confirmation 23:47:17.481. The klog text lines inside it
# stop a plain jq: the first sample below is the one the live instrument got wrong.
run; t "REAL LOG: Ready=True/Available stamped 23:47:12Z -> update-matched known-fail-oasgen1282 (the nearest write, not the creation 15 s earlier)" "$(c)" "1/0"
case $OUTTXT in *"KNOWN-FAIL (oasgen#1282)"*"Successfully requested update of external resource (Ready lastTransitionTime 2026-12-14T23:47:12Z)"*) r=0 ;; *"Successfully requested update of external resource"*) r=0 ;; *) r=1 ;; esac; t "the matched update line is printed verbatim" "$r" 0
case $OUTTXT in *"2026-12-14T23:47:12.436625536Z"*) r=0 ;; *) r=1 ;; esac; t "...with its timestamp" "$r" 0
case $OUTTXT in *"Ready=True sample: observedGeneration=- generation=1"*"2026-12-14T23:47:12"*) r=0 ;; *) r=1 ;; esac; t "the log lines around the sample are printed" "$r" 0
STAMP_EXPECT=fixed run; t "STAMP_EXPECT=fixed: the update-matched sample is a FAIL, not known-fail" "$(c)" "0/1"
case $OUTTXT in *"STAMP_EXPECT=fixed but the oasgen#1282 window opened"*) r=0 ;; *) r=1 ;; esac; t "...and says why" "$r" 0
run; t "STAMP_EXPECT unset again: the same sample is known-fail" "$(c)" "1/0"
CR_LTT=2026-12-14T23:46:57Z; run; t "REAL LOG: Ready=True/Available in the creation's second -> FAIL (rdc does not write Available on create)" "$(c)" "0/1"
case $OUTTXT in *"unexplained: nearest write is a creation (rdc does not write Available on create)"*) r=0 ;; *) r=1 ;; esac; t "...printed as unexplained, with the creation line" "$r" 0
CR_LTT=2026-12-14T23:30:00Z; run; t "REAL LOG: a stamp with no write line near it -> FAIL" "$(c)" "0/1"
CR_REASON=Other; CR_LTT=2026-12-14T23:47:12Z; run; t "Ready=True with another reason -> FAIL" "$(c)" "0/1"
CR_REASON=Available; CR_STATUS=False; run; t "Ready=False -> ok" "$(c)" "0/0"
CR_STATUS=True; CR_SR=""; run; t "Ready=True with an empty status.reason -> not judged" "$RS_TRUE/$RS_FAIL" "0/0"
CR_SR="realm role(s) not found in realm r: x"
# INSTRUMENT CONTROL: no write line for the CR over the whole log -> FAIL, nothing classified (even a Ready=False sample)
LOGF="$HERE/fixtures/mapping-controller-0.20.2-post.log"; CR_STATUS=False; RS_TOTAL=0; RS_FAIL=0; OUTTXT=$(rs_sample some-other-cr t 1)
case $OUTTXT in *"instrument saw no write lines for some-other-cr; log source: kubectl logs deploy/ctl --tail=-1"*) r=0 ;; *) r=1 ;; esac; t "instrument control: no write line for the CR -> FAIL naming the log source" "$r" 0
: > "$D/empty.log"; LOGF="$D/empty.log"; CR_STATUS=True; run; t "instrument control: an empty log fails and classifies nothing" "$(c)" "0/1"
# the update fixture of the 0.21.0 arm's pre-upgrade sample (ltt 23:29:01Z)
LOGF="$HERE/fixtures/mapping-controller-0.21.0-pre.log"; CR_LTT=2026-12-14T23:29:01Z; run; t "REAL LOG (0.21.0 arm, before the upgrade): ltt 23:29:01Z -> known-fail-oasgen1282" "$(c)" "1/0"
# OBSERVEDGENERATION control: waits for an up-to-date observe AFTER the last write, then reads; "control not reached" otherwise
OGJ='{"metadata":{"generation":3},"status":{"observedGeneration":3,"conditions":[{"type":"Ready","status":"True"}]}}'
fake() { if [ "$3" = get ]; then echo "$OGJ"; else cat "$LOGF"; fi; }
mk() { printf '{"timestamp":"%s","level":"INFO","msg":"%s","name":"cr9"}\n' "$2" "$1" >> "$LOGF"; }
LOGF="$D/og.log"; : > "$LOGF"; mk "Successfully requested update of external resource" 2026-12-14T10:00:00.5Z
RS_OG_WAIT=0 rs_og_control cr9 > "$D/og.out"; t "control not reached when no up-to-date observe follows the last write" "$(grep -c 'control not reached' "$D/og.out")" 1
mk "External resource is up to date" 2026-12-14T10:00:20Z
RS_OG_WAIT=0 rs_og_control cr9 > "$D/og.out"; t "control reads after an up-to-date observe: observedGeneration == generation, matched line printed" "$(grep -c 'observedGeneration=3 metadata.generation=3' "$D/og.out")/$(grep -c 'External resource is up to date' "$D/og.out")" "1/1"
OGJ='{"metadata":{"generation":3},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
RS_OG_WAIT=0 rs_og_control cr9 > "$D/og.out"; t "unset after a clean observe is reported as a finding" "$(grep -c 'UNSET after a clean up-to-date observe' "$D/og.out")" 1
mk "Successfully requested update of external resource" 2026-12-14T10:00:30Z
RS_OG_WAIT=0 rs_og_control cr9 > "$D/og.out"; t "a newer write after the observe -> control not reached" "$(grep -c 'control not reached' "$D/og.out")" 1
# rs_summary: zero True samples prints XPASS-CANDIDATE and counts nothing; with known samples it prints the counts
RS_TOTAL=5; RS_TRUE=0; RS_KNOWN=0; RS_FAIL=0; out=$(rs_summary t)
case $out in *"READY-SAMPLES t total=5 ready_true=0 known_fail_oasgen1282=0 fail=0"*"XPASS-CANDIDATE t: no Ready=True sample in 5 reads"*) r=0 ;; *) r=1 ;; esac; t "rs_summary: no True sample -> counts and XPASS-CANDIDATE" "$r" 0
t "...and XPASS-CANDIDATE is not a failure" "$RS_FAIL" 0
RS_TOTAL=5; RS_TRUE=2; RS_KNOWN=2; RS_FAIL=0; out=$(rs_summary t)
case $out in *"READY-SAMPLES t total=5 ready_true=2 known_fail_oasgen1282=2 fail=0"*) r=0 ;; *) r=1 ;; esac; t "rs_summary: with known samples -> the counts" "$r" 0
case $out in *XPASS-CANDIDATE*) r=1 ;; *) r=0 ;; esac; t "...and no XPASS-CANDIDATE" "$r" 0
# STAMP-CLASS on the REAL log of the 0.21.0 arm (a cycle where the stamp moved 23:29:07Z -> 23:32:07Z while the arm passed silently)
SC="$HERE/stamp_class.py"; L21="$HERE/fixtures/mapping-controller-0.21.0-post.log"
stamps() { printf '%s\n' "$@" > "$D/stamps"; }
sc() { python3 "$SC" rr-probe-roles "$D/stamps" "$@"; }
stamps 2026-12-14T23:29:07Z 2026-12-14T23:29:07Z 2026-12-14T23:32:07Z 2026-12-14T23:32:07Z; out=$(sc "$L21"); rc=$?
t "STAMP-CLASS real log: stamp moved to the confirmation's second -> known-fail-oasgen1282, exit 0" "$rc" 0
case $out in *"matched=[2026-12-14T23:32:02.040599652Z Successfully requested update of external resource] + [2026-12-14T23:32:07.150369117Z Post-write confirmation"*"class=known-fail-oasgen1282"*) r=0 ;; *) r=1 ;; esac; t "...printing the matched update and confirmation lines" "$r" 0
t "...one STAMP-CLASS line for the one change" "$(echo "$out" | grep -c '^STAMP-CLASS')" 1
stamps 2026-12-14T23:29:07Z 2026-12-14T23:29:07Z; out=$(sc "$L21"); t "no change at all -> one closed line" "$(echo "$out" | grep -c 'class=closed')/$(echo "$out" | grep -c '^STAMP-CLASS')" "1/1"
stamps 2026-12-14T23:29:07Z 2026-12-14T23:30:41Z; sc "$L21" >/dev/null; t "a moved stamp no confirmation explains -> FAIL exit 1" "$?" 1
# TWO changes: the first (23:29:07Z -> 23:30:41Z) is unexplained, the second (23:30:41Z -> 23:32:07Z)... only a later change is explained: the arm must FAIL
stamps 2026-12-14T23:29:07Z 2026-12-14T23:30:41Z 2026-12-14T23:32:07Z; out=$(sc "$L21"); rc=$?
t "two changes, only the second explained -> FAIL" "$rc" 1
t "...both changes are printed, one line each" "$(echo "$out" | grep -c '^STAMP-CLASS .*before=')" 2
case $out in *"before=2026-12-14T23:29:07Z after=2026-12-14T23:30:41Z"*"class=FAIL"*"before=2026-12-14T23:30:41Z after=2026-12-14T23:32:07Z"*"class=known-fail-oasgen1282"*) r=0 ;; *) r=1 ;; esac; t "...the first FAIL, the second known-fail" "$r" 0
# two changes both explained: 23:29:01 stamp (before) -> 23:29:07 (confirm of the 23:29:01 update) -> 23:32:07
stamps 2026-12-14T23:28:00Z 2026-12-14T23:29:07Z 2026-12-14T23:32:07Z; sc "$L21" >/dev/null; t "two changes, both explained -> exit 0" "$?" 0
stamps 2026-12-14T23:29:07Z 2026-12-14T23:32:07Z; python3 "$SC" some-other-cr "$D/stamps" "$L21" > "$D/o"; rc=$?; t "instrument control, no write line for the CR -> FAIL" "$rc$(grep -c 'instrument saw no write lines for some-other-cr; log source' "$D/o")" "11"
STAMP_EXPECT=fixed sc "$L21" >/dev/null; t "STAMP_EXPECT=fixed turns a known-fail into FAIL" "$?" 1
out=$(sc "$HERE/fixtures/mapping-controller-0.21.0-pre.log" "$L21"); t "two logs are merged (oldest first)" "$(echo "$out" | grep -c 'class=known-fail-oasgen1282')" 1
# ROOT CAUSE of the live miss, reproduced: a plain jq stops at the klog text lines of the real log and never reaches the write lines.
plain=$(jq -r 'select(.msg == "Successfully requested update of external resource") | .timestamp' "$HERE/fixtures/mapping-controller-0.20.2-post.log" 2>/dev/null | wc -l | tr -d ' ')
t "root cause: a plain jq over the real log finds no update line (parse error at the klog text lines)" "$plain" 0
robust=$(jq -R -r 'fromjson? | select(.msg? == "Successfully requested update of external resource") | .timestamp' "$HERE/fixtures/mapping-controller-0.20.2-post.log" | wc -l | tr -d ' ')
t "...and the tolerant parse finds both update lines" "$robust" 2
exit $FAILS
