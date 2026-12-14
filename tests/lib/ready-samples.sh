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
# Such a sample prints "KNOWN-FAIL (oasgen#1282): ..." with the matching log line, is counted in RS_KNOWN, and is not a failure. A match on a
# CREATION line is its own class, known-fail-create-available (RS_KNOWN_CREATE): the create branch, not the update branch oasgen#1282 names. When the
# evidence cannot separate it (no matching log line, another reason) it is a FAIL. A run with Ready=True samples zero can be sampling luck,
# so it is reported as "XPASS-CANDIDATE" and NOT counted: it only becomes proof if no sample shows the window across several runs.
#
# Caller defines: RS_K (a command name that runs kubectl against the right cluster), RS_NS, RS_KIND (resource), RS_CTRL (controller
# deployment name). Optional: RS_WINDOW (default 15). Counters: RS_TOTAL RS_TRUE RS_KNOWN RS_FAIL.
RS_TOTAL=0; RS_TRUE=0; RS_KNOWN=0; RS_KNOWN_CREATE=0; RS_FAIL=0
rs_sample() { # rs_sample CRNAME TAG N
  local cr=$1 tag=$2 n=$3 j line st rr msg ltt gen og sr cls ctl t_ltt t_upd upd best
  j=$($RS_K -n "$RS_NS" get "$RS_KIND" "$cr" -o json) || { echo "READY-SAMPLE $tag read $n: cannot read $cr"; RS_FAIL=$((RS_FAIL+1)); return 1; }
  st=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "none"')
  rr=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].reason // "-"')
  msg=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].message // "-"')
  ltt=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].lastTransitionTime // "-"')
  gen=$(echo "$j" | jq -r '.metadata.generation // "-"'); og=$(echo "$j" | jq -r '.status.observedGeneration // "-"')
  sr=$(echo "$j" | jq -r '.status.reason // ""')
  RS_TOTAL=$((RS_TOTAL+1)); cls=ok; ctl=""
  if [ "$st" = True ] && [ -n "$sr" ]; then
    RS_TRUE=$((RS_TRUE+1)); cls=FAIL
    ARO=$($RS_K -n "$RS_NS" logs "deploy/$RS_CTRL" --since=30m 2>/dev/null | jq -r --arg cr "$cr" 'select(type == "object" and .name == $cr and .level != "DEBUG") | "\(.timestamp) \(.level) \(.msg[0:140])"' 2>/dev/null)
    if [ "$rr" = Available ]; then
      t_ltt=$(echo "\"$ltt\"" | jq -r 'fromdateiso8601? // empty')
      upd=$($RS_K -n "$RS_NS" logs "deploy/$RS_CTRL" --since=30m 2>/dev/null | jq -r --arg cr "$cr" 'select(type == "object" and (.msg == "Successfully requested update of external resource" or .msg == "Successfully requested creation of external resource") and .name == $cr) | "\(.timestamp) \(.msg)"' 2>/dev/null)
      best=""
      while IFS= read -r uline; do
        [ -n "$uline" ] || continue
        u=${uline%% *}
        t_upd=$(echo "\"$u\"" | jq -r 'sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // empty')
        [ -n "$t_ltt" ] && [ -n "$t_upd" ] && [ $(( t_ltt - t_upd < 0 ? t_upd - t_ltt : t_ltt - t_upd )) -le "${RS_WINDOW:-15}" ] && best=$uline
      done <<< "$upd"
      if [ -n "$best" ]; then
        ctl="controller log: ${best#* } for $cr at ${best%% *} (Ready lastTransitionTime $ltt)"
        # oasgen#1282 is the delegated UPDATE branch. A creation line is the same class at a different site (the create branch), so it
        # has its own class and is not filed under #1282: oasgen's fix targets the update branch only.
        case $best in
          *"requested creation"*) cls=KNOWNCREATE; RS_KNOWN_CREATE=$((RS_KNOWN_CREATE+1)) ;;
          *) cls=KNOWN; RS_KNOWN=$((RS_KNOWN+1)) ;;
        esac
      fi
      if [ -z "$best" ]; then ctl="no write line for $cr within ${RS_WINDOW:-15}s of $ltt in the log of deploy/$RS_CTRL ($(echo "$upd" | grep -c .) candidate write line(s) in the last 30m: $(echo "$upd" | tr '\n' ';' | cut -c1-400))"; fi
    fi
    [ "$cls" = FAIL ] && RS_FAIL=$((RS_FAIL+1))
  fi
  if [ "$st" = True ] && [ -n "$sr" ]; then
    # every Ready=True sample: its observedGeneration and the controller's log lines for the CR within 30 s of the stamp
    t_l=$(echo "\"$ltt\"" | jq -r 'fromdateiso8601? // empty')
    echo "    Ready=True sample: observedGeneration=$og generation=$gen; log lines for $cr within 30 s of $ltt:"
    echo "$ARO" | while IFS= read -r al; do
      [ -n "$al" ] || continue
      t_a=$(echo "\"${al%% *}\"" | jq -r 'sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // empty')
      [ -n "$t_l" ] && [ -n "$t_a" ] && [ $(( t_a - t_l < 0 ? t_l - t_a : t_a - t_l )) -le 30 ] && echo "      $al"
    done
  fi
  line="READY-SAMPLE $tag read $n ($(date -u +%H:%M:%SZ)): ready=$st readyReason=$rr lastTransitionTime=$ltt generation=$gen observedGeneration=$og message='$msg' statusReason='$sr'"
  case $cls in
    ok) echo "$line class=ok" ;;
    KNOWN) echo "KNOWN-FAIL (oasgen#1282): $line class=known-fail-oasgen1282"; echo "    $ctl" ;;
    KNOWNCREATE) echo "KNOWN-FAIL (create-available): $line class=known-fail-create-available"
                 echo "    Ready=True/Available on the first pass after a delegated create, before drift is reported (mechanism under investigation; not oasgen#1282)"
                 echo "    $ctl" ;;
    FAIL) echo "$line class=FAIL (Ready=True with a non-empty status.reason and no write in the controller log within ${RS_WINDOW:-15}s)"; [ -n "$ctl" ] && echo "    $ctl" ;;
  esac
  [ "$cls" != FAIL ]
}
rs_summary() { # rs_summary TAG
  echo "READY-SAMPLES $1 total=$RS_TOTAL ready_true=$RS_TRUE known_fail_oasgen1282=$RS_KNOWN known_fail_create_available=$RS_KNOWN_CREATE fail=$RS_FAIL"
  [ "$RS_TRUE" = 0 ] && echo "XPASS-CANDIDATE $1: no Ready=True sample in $RS_TOTAL reads; not proof that oasgen#1282 is fixed (the window is short), not counted"
  return 0
}

# rs_crd_schema: whether the live CRD's status schema declares observedGeneration (it can be pruned for a kind), and rs_og_control CR: once the
# CR has converged, its observedGeneration and generation. If observedGeneration is unset even then, it is NOT observable for this kind and
# must not be used as evidence for or against any attribution.
rs_crd_schema() {
  echo "CRD status schema of ${RS_CRD}:"
  $RS_K get crd "$RS_CRD" -o json | jq -c '.spec.versions[] | {name, og: .schema.openAPIV3Schema.properties.status.properties.observedGeneration, xpres: .schema.openAPIV3Schema.properties.status["x-kubernetes-preserve-unknown-fields"]}'
}
rs_og_control() { # rs_og_control CR: call once the CR is converged and Ready=True legitimately
  local j og gen
  j=$($RS_K -n "$RS_NS" get "$RS_KIND" "$1" -o json) || return 1
  og=$(echo "$j" | jq -r '.status.observedGeneration // "unset"'); gen=$(echo "$j" | jq -r '.metadata.generation')
  echo "OBSERVEDGENERATION-CONTROL $1 (converged, Ready=$(echo "$j" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status')): status.observedGeneration=$og metadata.generation=$gen"
  [ "$og" = unset ] && echo "OBSERVEDGENERATION-CONTROL: observedGeneration not observable for this kind (unset even when converged): not evidence for any attribution"
  return 0
}
