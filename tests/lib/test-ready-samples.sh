#!/usr/bin/env bash
# Offline test of tests/lib/ready-samples.sh with a stand-in kubectl: no cluster. Needs bash and jq.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/ready-samples.sh"
FAILS=0
t() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want $3, got $2)"; FAILS=$((FAILS+1)); fi; }
CR_STATUS=True; CR_REASON=Available; CR_LTT=2026-12-14T17:00:10Z; CR_SR="realm role(s) not found in realm r: x"; LOG_TS='2026-12-14T17:00:08.123456Z'
fake() {
  if [ "$3" = get ]; then
    jq -cn --arg st "$CR_STATUS" --arg rr "$CR_REASON" --arg ltt "$CR_LTT" --arg sr "$CR_SR" \
      '{metadata:{generation:2},status:{observedGeneration:2,reason:$sr,conditions:[{type:"Ready",status:$st,reason:$rr,message:"m",lastTransitionTime:$ltt}]}}'
  else
    [ -n "$LOG_TS" ] && jq -cn --arg ts "$LOG_TS" '{timestamp:$ts,level:"INFO",msg:"Successfully requested update of external resource",name:"cr1"}'
    jq -cn '{timestamp:"2026-12-14T17:00:09Z",level:"INFO",msg:"External resource is up to date",name:"cr1"}'
  fi
}
RS_K=fake; RS_NS=ns; RS_KIND=kind; RS_CTRL=ctl
run() { RS_TOTAL=0; RS_TRUE=0; RS_KNOWN=0; RS_FAIL=0; rs_sample cr1 t 1 >/dev/null; }
run; t "Ready=True/Available 2 s after an update -> KNOWN" "$RS_KNOWN/$RS_FAIL" "1/0"
LOG_TS='2026-12-14T16:40:00Z'; run; t "update far from the transition -> FAIL" "$RS_KNOWN/$RS_FAIL" "0/1"
LOG_TS=''; run; t "no update line at all -> FAIL (evidence cannot separate it)" "$RS_KNOWN/$RS_FAIL" "0/1"
LOG_TS='2026-12-14T17:00:08Z'; CR_REASON=Other; run; t "Ready=True with another reason -> FAIL" "$RS_KNOWN/$RS_FAIL" "0/1"
CR_REASON=Available; CR_STATUS=False; run; t "Ready=False -> ok" "$RS_TRUE/$RS_FAIL" "0/0"
CR_STATUS=True; CR_SR=""; run; t "Ready=True with an empty status.reason -> not judged" "$RS_TRUE/$RS_FAIL" "0/0"
exit $FAILS
