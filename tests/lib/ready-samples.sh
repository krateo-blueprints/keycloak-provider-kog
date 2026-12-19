# Shared by tests/user-realm-roles/run.sh and demo/stepup-ladder-krateo/ci/realmroles-upgrade.sh (sourced).
#
# Classifies a sample of a custom resource whose status.reason is NOT empty (upToDateExpr is false, so the CR must not be Ready).
# A Ready=True sample is, by default, a FAIL. The one exception is the known rest-dynamic-controller behaviour oasgen#1282: after a
# RESTAction-delegated update the controller sets Available BEFORE the next observe. That is told apart from anything else by evidence:
#   - Ready=True with readyReason Available, AND
#   - the controller log has a "Successfully requested update of external resource" line, or, for the first write of a CR whose kind has
#     no get/findby verb, "Successfully requested creation of external resource" (rest-dynamic-controller marks that CR Available right
#     after the one delegated invocation: the same set-Available-before-observe), for that CR whose timestamp is within RS_WINDOW seconds
#     of the Ready condition's lastTransitionTime (one reconcile).
# With STAMP_EXPECT=fixed (a controller that carries the oasgen#1282 fix) that exception does not exist: the same sample is a FAIL.
# Such a sample prints "KNOWN-FAIL (oasgen#1282): ..." with the matching log line, is counted in RS_KNOWN, and is not a failure. A match on a
# A match on a CREATION line alone is NOT explained: rest-dynamic-controller does not write Available on create (handleCreate sets Creating), so
# a Ready=True sample whose nearest write is a creation is a FAIL.
# evidence cannot separate it (no matching log line, another reason) it is a FAIL. A run with Ready=True samples zero can be sampling luck,
# so it is reported as "XPASS-CANDIDATE" and NOT counted: it only becomes proof if no sample shows the window across several runs.
#
# Caller defines: RS_K (a command name that runs kubectl against the right cluster), RS_NS, RS_KIND (resource), RS_CTRL (controller
# deployment name). Optional: RS_WINDOW (default 15). Counters: RS_TOTAL RS_TRUE RS_KNOWN RS_FAIL.
RS_TOTAL=0; RS_TRUE=0; RS_KNOWN=0; RS_FAIL=0
RS_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# The controller's whole log (--tail=-1: for a deployment kubectl would otherwise show 10 lines) in a file; JSON lines are mixed with klog text
# lines, so every parse skips what is not JSON (a plain `jq` stops at the first text line and silently drops everything after it).
rs_fetch_log() { RS_LOGFILE=$(mktemp); $RS_K -n "$RS_NS" logs "deploy/$RS_CTRL" --tail=-1 > "$RS_LOGFILE" 2>/dev/null; }
rs_sample() { # rs_sample CRNAME TAG N
  local cr=$1 tag=$2 n=$3 j line st rr msg ltt gen og sr cls ctl m writes mtype mline t_l
  j=$($RS_K -n "$RS_NS" get "$RS_KIND" "$cr" -o json) || { echo "READY-SAMPLE $tag read $n: cannot read $cr"; RS_FAIL=$((RS_FAIL+1)); return 1; }
  st=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "none"')
  rr=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].reason // "-"')
  msg=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].message // "-"')
  ltt=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].lastTransitionTime // "-"')
  gen=$(echo "$j" | jq -r '.metadata.generation // "-"'); og=$(echo "$j" | jq -r '.status.observedGeneration // "-"')
  sr=$(echo "$j" | jq -r '.status.reason // ""')
  RS_TOTAL=$((RS_TOTAL+1)); cls=ok; ctl=""; RS_LAST_STATUS=$st; RS_LAST_LTT=$ltt
  # INSTRUMENT CONTROL, before anything is classified: the log must hold at least one delegated write line for this CR over the whole run.
  # A log that cannot show one (wrong source, parse failure, truncation) must fail the run, not classify samples against nothing.
  rs_fetch_log
  m=$(python3 "$RS_LIB_DIR/write_match.py" "$cr" "$ltt" "${RS_WINDOW:-15}" "$RS_LOGFILE")
  writes=$(echo "$m" | sed -n 's/^writes=//p'); mtype=$(echo "$m" | sed -n 's/^match=//p'); mline=$(echo "$m" | sed -n 's/^line=//p')
  if [ "${writes:-0}" = 0 ]; then
    echo "READY-SAMPLE $tag read $n: FAIL instrument saw no write lines for $cr; log source: kubectl logs deploy/$RS_CTRL --tail=-1 ($(wc -l < "$RS_LOGFILE") lines read)"
    RS_FAIL=$((RS_FAIL+1)); rm -f "$RS_LOGFILE"; return 1
  fi
  if [ "$st" = True ] && [ -n "$sr" ]; then
    RS_TRUE=$((RS_TRUE+1)); cls=FAIL
    if [ "$rr" = Available ]; then
      case $mtype in
        update)
          # oasgen#1282: the delegated UPDATE branch sets Available before the next observe.
          if [ "${STAMP_EXPECT:-}" = fixed ]; then
            # STAMP_EXPECT=fixed: the controller is expected to carry the oasgen#1282 fix, so the window is a defect, not a known behaviour.
            ctl="STAMP_EXPECT=fixed but the oasgen#1282 window opened: controller log: $mline (Ready lastTransitionTime $ltt)"
          else
            cls=KNOWN; ctl="controller log: $mline (Ready lastTransitionTime $ltt)"; RS_KNOWN=$((RS_KNOWN+1))
          fi ;;
        create) ctl="unexplained: nearest write is a creation (rdc does not write Available on create): $mline" ;;
        *) ctl="no write line for $cr within ${RS_WINDOW:-15}s of $ltt ($writes write line(s) in the whole log of deploy/$RS_CTRL)" ;;
      esac
    fi
    [ "$cls" = FAIL ] && RS_FAIL=$((RS_FAIL+1))
    # every Ready=True sample: its observedGeneration (printed as is, never used to classify) and the log lines for the CR within 30 s of the stamp
    echo "    Ready=True sample: observedGeneration=$og generation=$gen; log lines for $cr within 30 s of $ltt:"
    t_l=$(echo "\"$ltt\"" | jq -r 'fromdateiso8601? // empty')
    jq -R -r --arg cr "$cr" --argjson t "${t_l:-0}" 'fromjson? | select(type == "object" and .name == $cr and .level != "DEBUG") | select(((.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - $t) as $d | ($d < 31 and $d > -31)) | "      \(.timestamp) \(.level) \(.msg[0:140])"' "$RS_LOGFILE" 2>/dev/null
  fi
  rm -f "$RS_LOGFILE"
  line="READY-SAMPLE $tag read $n ($(date -u +%H:%M:%SZ)): ready=$st readyReason=$rr lastTransitionTime=$ltt generation=$gen observedGeneration=$og message='$msg' statusReason='$sr'"
  case $cls in
    ok) echo "$line class=ok" ;;
    KNOWN) echo "KNOWN-FAIL (oasgen#1282): $line class=known-fail-oasgen1282"; echo "    $ctl" ;;
    FAIL) echo "$line class=FAIL (Ready=True with a non-empty status.reason and no explaining write in the controller log within ${RS_WINDOW:-15}s)"; [ -n "$ctl" ] && echo "    $ctl" ;;
  esac
  [ "$cls" != FAIL ]
}
# rs_crd_schema: whether the live CRD's status schema declares observedGeneration (it can be pruned for a kind), and rs_og_control CR: once the
# CR has converged, its observedGeneration and generation. If observedGeneration is unset even then, it is NOT observable for this kind and
# must not be used as evidence for or against any attribution.
rs_crd_schema() {
  echo "CRD status schema of ${RS_CRD}:"
  $RS_K get crd "$RS_CRD" -o json | jq -c '.spec.versions[] | {name, og: .schema.openAPIV3Schema.properties.status.properties.observedGeneration, xpres: .schema.openAPIV3Schema.properties.status["x-kubernetes-preserve-unknown-fields"]}'
}
rs_summary() { # rs_summary TAG
  echo "READY-SAMPLES $1 total=$RS_TOTAL ready_true=$RS_TRUE known_fail_oasgen1282=$RS_KNOWN fail=$RS_FAIL"
  [ "$RS_TRUE" = 0 ] && echo "XPASS-CANDIDATE $1: no Ready=True sample in $RS_TOTAL reads; not proof that oasgen#1282 is fixed (the window is short), not counted"
  return 0
}
rs_og_control() { # rs_og_control CR
  # The CR must be CONVERGED by an observe, not just Ready: Ready=True shortly after a delegated update comes from the update branch (oasgen#1282),
  # which never stamps observedGeneration. So wait (up to 3 min, one resync) for the controller log to show, AFTER the CR's last write line, an
  # "External resource is up to date" observe, and read the values only if no newer write line exists. Otherwise: control not reached.
  local deadline=$(( $(date +%s) + ${RS_OG_WAIT:-180} )) r r2 j og gen
  while :; do
    rs_fetch_log; r=$(python3 "$RS_LIB_DIR/up_to_date.py" "$1" "$RS_LOGFILE"); rm -f "$RS_LOGFILE"
    if [ -n "$(echo "$r" | sed -n 's/^uptodate=//p')" ]; then
      j=$($RS_K -n "$RS_NS" get "$RS_KIND" "$1" -o json) || return 1
      rs_fetch_log; r2=$(python3 "$RS_LIB_DIR/up_to_date.py" "$1" "$RS_LOGFILE"); rm -f "$RS_LOGFILE"   # nothing newer written between the match and the read
      if [ "$(echo "$r2" | sed -n 's/^lastwrite=//p')" = "$(echo "$r" | sed -n 's/^lastwrite=//p')" ]; then
        og=$(echo "$j" | jq -r '.status.observedGeneration // "unset"'); gen=$(echo "$j" | jq -r '.metadata.generation')
        echo "OBSERVEDGENERATION-CONTROL $1: after the last write ($(echo "$r" | sed -n 's/^lastwrite=//p')) the controller observed it up to date: $(echo "$r" | sed -n 's/^line=//p')"
        echo "OBSERVEDGENERATION-CONTROL $1: status.observedGeneration=$og metadata.generation=$gen Ready=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status')"
        [ "$og" = unset ] && echo "OBSERVEDGENERATION-CONTROL: observedGeneration is UNSET after a clean up-to-date observe: a finding for oasgen"
        return 0
      fi
    fi
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 10
  done
  echo "OBSERVEDGENERATION-CONTROL $1: control not reached: no 'External resource is up to date' observe after the last write line within ${RS_OG_WAIT:-180}s (no value read)"
  return 0
}
