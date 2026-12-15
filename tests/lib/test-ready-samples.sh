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
run() { RS_TOTAL=0; RS_TRUE=0; RS_KNOWN=0; RS_KNOWN_CREATE=0; RS_FAIL=0; rs_sample rr-probe-roles t 1 > "$D/out"; OUTTXT=$(cat "$D/out"); }
c() { echo "$RS_KNOWN/$RS_KNOWN_CREATE/$RS_FAIL"; }
# The real 0.20.2-arm log: creation 23:46:57.483, update 23:47:12.436, post-write confirmation 23:47:17.481. The klog text lines inside it
# stop a plain jq: the first sample below is the one the live instrument got wrong.
run; t "REAL LOG: Ready=True/Available stamped 23:47:12Z -> update-matched known-fail-oasgen1282 (the nearest write, not the creation 15 s earlier)" "$(c)" "1/0/0"
case $OUTTXT in *"KNOWN-FAIL (oasgen#1282)"*"Successfully requested update of external resource (Ready lastTransitionTime 2026-12-14T23:47:12Z)"*) r=0 ;; *"Successfully requested update of external resource"*) r=0 ;; *) r=1 ;; esac; t "the matched update line is printed verbatim" "$r" 0
case $OUTTXT in *"2026-12-14T23:47:12.436625536Z"*) r=0 ;; *) r=1 ;; esac; t "...with its timestamp" "$r" 0
case $OUTTXT in *"Ready=True sample: observedGeneration=- generation=1"*"2026-12-14T23:47:12"*) r=0 ;; *) r=1 ;; esac; t "the log lines around the sample are printed" "$r" 0
CR_LTT=2026-12-14T23:46:57Z; run; t "REAL LOG: Ready=True/Available in the creation's second -> known-fail-create-available (creation line + the rdc mark-Available line)" "$(c)" "0/1/0"
case $OUTTXT in *"createApiRef is set but the resource has no get/findby verb"*"Successfully requested creation"*|*"Successfully requested creation"*"createApiRef is set but the resource has no get/findby verb"*) r=0 ;; *) r=1 ;; esac; t "...naming the mechanism and both log lines" "$r" 0
case $OUTTXT in *"oasgen#1282): "*) r=1 ;; *) r=0 ;; esac; t "...and not filed under oasgen#1282" "$r" 0
CR_LTT=2026-12-14T23:30:00Z; run; t "REAL LOG: a stamp with no write line near it -> FAIL" "$(c)" "0/0/1"
CR_REASON=Other; CR_LTT=2026-12-14T23:47:12Z; run; t "Ready=True with another reason -> FAIL" "$(c)" "0/0/1"
CR_REASON=Available; CR_STATUS=False; run; t "Ready=False -> ok" "$(c)" "0/0/0"
CR_STATUS=True; CR_SR=""; run; t "Ready=True with an empty status.reason -> not judged" "$RS_TRUE/$RS_FAIL" "0/0"
CR_SR="realm role(s) not found in realm r: x"
# a creation line WITHOUT rdc's mark-Available line is unexplained
grep -v "createApiRef is set but" "$HERE/fixtures/mapping-controller-0.20.2-post.log" > "$D/nomech.log"; LOGF="$D/nomech.log"; CR_LTT=2026-12-14T23:46:57Z; run
t "a creation line without the mark-Available line -> FAIL" "$(c)" "0/0/1"
# INSTRUMENT CONTROL: no write line for the CR over the whole log -> FAIL, nothing classified (even a Ready=False sample)
LOGF="$HERE/fixtures/mapping-controller-0.20.2-post.log"; CR_STATUS=False; RS_TOTAL=0; RS_FAIL=0; OUTTXT=$(rs_sample some-other-cr t 1)
case $OUTTXT in *"instrument saw no write lines for some-other-cr; log source: kubectl logs deploy/ctl --tail=-1"*) r=0 ;; *) r=1 ;; esac; t "instrument control: no write line for the CR -> FAIL naming the log source" "$r" 0
: > "$D/empty.log"; LOGF="$D/empty.log"; CR_STATUS=True; run; t "instrument control: an empty log fails and classifies nothing" "$(c)" "0/0/1"
# the update fixture of the 0.21.0 arm's pre-upgrade sample (ltt 23:29:01Z)
LOGF="$HERE/fixtures/mapping-controller-0.21.0-pre.log"; CR_LTT=2026-12-14T23:29:01Z; run; t "REAL LOG (0.21.0 arm, before the upgrade): ltt 23:29:01Z -> known-fail-oasgen1282" "$(c)" "1/0/0"
# ROOT CAUSE of the live miss, reproduced: a plain jq stops at the klog text lines of the real log and never reaches the write lines.
plain=$(jq -r 'select(.msg == "Successfully requested update of external resource") | .timestamp' "$HERE/fixtures/mapping-controller-0.20.2-post.log" 2>/dev/null | wc -l | tr -d ' ')
t "root cause: a plain jq over the real log finds no update line (parse error at the klog text lines)" "$plain" 0
robust=$(jq -R -r 'fromjson? | select(.msg? == "Successfully requested update of external resource") | .timestamp' "$HERE/fixtures/mapping-controller-0.20.2-post.log" | wc -l | tr -d ' ')
t "...and the tolerant parse finds both update lines" "$robust" 2
exit $FAILS
