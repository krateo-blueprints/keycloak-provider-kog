#!/usr/bin/env bash
# READ-ONLY post-move check for a keycloak-config-kog version move on a live cluster.
#
# It reads with `kubectl get` and `helm list`, nothing else: it never reads a Secret, never execs into a pod and
# never calls the Keycloak admin API. See "Verify a version move on a live cluster" in the README.
#
# Each check prints PASS, FAIL, NOT-EXERCISED or REFUSED with the numbers behind it. NOT-EXERCISED means the
# check had nothing to look at (it is not a pass and does not fail the run). Exit status is non-zero on any FAIL
# or REFUSED.
#
# Required: --context and --kubeconfig. The script never uses the current context.
set -uo pipefail

usage() {
  cat <<'EOF'
usage: check-version-move.sh --context CTX --kubeconfig FILE --expect-chart-version X.Y.Z
         [--helm-release NAME] [--helm-namespace NS] [--namespace NS | all]
         [--since YYYY-MM-DDTHH:MM:SSZ] [--settle-seconds N]
         [--chart DIR|oci://REF] [--values FILE] [--oasgen-namespace NS] [--oasgen-deployment NAME]
         [--expect-controller-tag TAG]

  --context / --kubeconfig   required; the kubectl and helm target (current-context is never used)
  --expect-chart-version     the chart version the helm release must report (required)
  --helm-release             helm release name (default keycloak-config-kog)
  --helm-namespace           helm release namespace (default krateo-system)
  --namespace                namespace of the KOG custom resources (default: all namespaces)
  --since                    RFC3339 UTC time of the edit; events older than it are ignored by check 5
  --settle-seconds           gap between the two reads of checks 3 and 4 (default 60)
  --chart                    chart to render for the expected set (default: the checkout this script is in, with
                             CHART_VERSION stamped; or an oci:// reference, rendered with --version)
  --values                   values file the release was installed with (kinds disabled there are not expected)
  --oasgen-namespace/--oasgen-deployment
                             where the oasgen-provider runs (default krateo-system / oasgen-provider). The generated
                             controllers use the oasgen-provider's own version, so their expected image tag is
                             the tag of that deployment's image
  --expect-controller-tag    expect this controller image tag instead of the oasgen-provider's
EOF
}

CTX="" KCFG="" EXPECT="" REL="keycloak-config-kog" HNS="krateo-system" NS="all" SINCE="" SETTLE=60
CHART="" VALS="" OGNS="krateo-system" OGDEP="oasgen-provider" EXPECT_TAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --context) CTX="${2:-}"; shift 2 ;;
    --kubeconfig) KCFG="${2:-}"; shift 2 ;;
    --expect-chart-version) EXPECT="${2:-}"; shift 2 ;;
    --helm-release) REL="${2:-}"; shift 2 ;;
    --helm-namespace) HNS="${2:-}"; shift 2 ;;
    --namespace) NS="${2:-}"; shift 2 ;;
    --since) SINCE="${2:-}"; shift 2 ;;
    --settle-seconds) SETTLE="${2:-}"; shift 2 ;;
    --chart) CHART="${2:-}"; shift 2 ;;
    --values) VALS="${2:-}"; shift 2 ;;
    --oasgen-namespace) OGNS="${2:-}"; shift 2 ;;
    --oasgen-deployment) OGDEP="${2:-}"; shift 2 ;;
    --expect-controller-tag) EXPECT_TAG="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown flag: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$CTX" ] && [ -n "$KCFG" ] && [ -n "$EXPECT" ] || { echo "--context, --kubeconfig and --expect-chart-version are required" >&2; usage >&2; exit 2; }
[ -f "$KCFG" ] || { echo "kubeconfig not found: $KCFG" >&2; exit 2; }
case "$SETTLE" in ''|*[!0-9]*) echo "--settle-seconds must be a number" >&2; exit 2 ;; esac
RFC='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
if [ -n "$SINCE" ] && ! [[ "$SINCE" =~ $RFC ]]; then echo "--since must look like 2026-12-08T06:00:00Z" >&2; exit 2; fi
for t in kubectl helm jq python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "$CHART" ] || CHART="$HERE/../helm/keycloak-config-kog"

K() { kubectl --kubeconfig "$KCFG" --context "$CTX" "$@"; }
H() { helm --kubeconfig "$KCFG" --kube-context "$CTX" "$@"; }

FAILS=0
pass() { echo "PASS          $1"; }
fail() { echo "FAIL          $1"; FAILS=$((FAILS+1)); }
nex()  { echo "NOT-EXERCISED $1"; }
refuse() { echo "REFUSED       $1"; FAILS=$((FAILS+1)); }
note() { echo "              $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "check-version-move: start $(date -u +%Y-%m-%dT%H:%M:%SZ)"
if ! K config get-contexts -o name 2>/dev/null | grep -qx -- "$CTX"; then
  echo "REFUSED       context '$CTX' is not in the kubeconfig"; exit 1
fi
echo "target: context=$CTX release=$REL helm-namespace=$HNS cr-namespace=$NS expect-chart=$EXPECT since=${SINCE:-none} settle=${SETTLE}s"

# ---------------------------------------------------------------- the expected set, from the chart render
RENDER="$WORK/render.yaml"
VARGS=(); [ -n "$VALS" ] && VARGS=(-f "$VALS")
if [[ "$CHART" == oci://* ]]; then
  H template "$REL" "$CHART" --version "$EXPECT" -n "$HNS" --kube-version 1.36.0 ${VARGS[@]+"${VARGS[@]}"} >"$RENDER" 2>"$WORK/render.err"
else
  cp -R "$CHART" "$WORK/chart"
  sed "s/CHART_VERSION/$EXPECT/g" "$CHART/Chart.yaml" >"$WORK/chart/Chart.yaml"
  H template "$REL" "$WORK/chart" -n "$HNS" --kube-version 1.36.0 ${VARGS[@]+"${VARGS[@]}"} >"$RENDER" 2>"$WORK/render.err"
fi
if [ $? -ne 0 ]; then echo "REFUSED       chart render failed: $(head -c 300 "$WORK/render.err")"; exit 1; fi
# One row per RestDefinition: name, kind, group, whether it has a findby verb, and the status fields the get verb
# addresses the object by (the identifier the controller needs to skip findby).
python3 -I - "$RENDER" >"$WORK/expected.json" <<'PY'
import json, sys, yaml
out = []
for d in yaml.safe_load_all(open(sys.argv[1])):
    if not d or d.get("kind") != "RestDefinition":
        continue
    res = d["spec"]["resource"]
    verbs = res.get("verbsDescription") or []
    ids = []
    for v in verbs:
        if v["action"] == "get":
            for m in v.get("requestFieldMapping") or v.get("fieldMapping") or []:
                src = m.get("inCustomResource", "")
                if src.startswith("status.") and src[7:] not in ids:
                    ids.append(src[7:])
    out.append({"rd": d["metadata"]["name"], "kind": res["kind"], "group": d["spec"]["resourceGroup"],
                "findby": any(v["action"] == "findby" for v in verbs), "idFields": ids})
json.dump(out, sys.stdout)
PY
[ $? -eq 0 ] && [ "$(jq length "$WORK/expected.json")" -gt 0 ] || { echo "REFUSED       the render has no RestDefinition: nothing to compare against"; exit 1; }
NRD=$(jq length "$WORK/expected.json")
NFB=$(jq '[.[]|select(.findby)]|length' "$WORK/expected.json")
echo "chart render: $NRD RestDefinitions, $NFB of them with a findby verb ($(jq -r '[.[]|select(.findby)|.kind]|join(", ")' "$WORK/expected.json"))"

# ---------------------------------------------------------------- 1. helm release chart version
echo "--- 1. helm release chart version"
if H list -n "$HNS" -o json >"$WORK/helm.json" 2>"$WORK/helm.err"; then
  GOT=$(jq -r --arg r "$REL" '[.[]|select(.name==$r)][0].chart // ""' "$WORK/helm.json")
  ST=$(jq -r --arg r "$REL" '[.[]|select(.name==$r)][0].status // ""' "$WORK/helm.json")
  if [ -z "$GOT" ]; then
    fail "helm release '$REL' not found in namespace '$HNS' ($(jq length "$WORK/helm.json") releases listed there)"
  else
    GOTV="${GOT#keycloak-config-kog-}"
    if [ "$GOTV" = "$EXPECT" ] && [ "$ST" = "deployed" ]; then pass "release $REL chart=$GOT status=$ST, expected version $EXPECT"
    else fail "release $REL chart=$GOT status=$ST, expected version $EXPECT in status deployed"; fi
  fi
else
  fail "helm list failed: $(head -c 200 "$WORK/helm.err")"
fi

# ---------------------------------------------------------------- 2. controller images
echo "--- 2. generated controller deployments and images"
# The chart renders RestDefinitions, not Deployments: oasgen-provider generates one rest-dynamic-controller per
# RestDefinition, and its image tag is the oasgen-provider's own version. So the expected set is one controller per
# rendered kind (from the render), and the expected tag is the tag of the oasgen-provider deployment's image.
if K get deploy "$OGDEP" -n "$OGNS" -o json >"$WORK/og.json" 2>"$WORK/og.err"; then
  OGIMG=$(jq -r '.spec.template.spec.containers[0].image' "$WORK/og.json")
  OGTAG="${OGIMG##*:}"
  WANT="${EXPECT_TAG:-$OGTAG}"
  note "oasgen-provider image $OGIMG; expected controller tag: $WANT$([ -n "$EXPECT_TAG" ] && echo ' (--expect-controller-tag)')"
  K get deploy -A -l app.kubernetes.io/component=controller,app.kubernetes.io/managed-by=krateo -o json >"$WORK/ctl.json" 2>"$WORK/ctl.err"
  if [ ! -s "$WORK/ctl.json" ]; then
    fail "could not list controller deployments: $(head -c 200 "$WORK/ctl.err")"
  else
    BAD=0; SEEN=0
    while IFS=$'\t' read -r rdname kind; do
      # oasgen-provider names the controller of a RestDefinition "<RestDefinition name>-controller"
      DEP="$rdname-controller"
      ROW=$(jq -r --arg d "$DEP" '[.items[]|select(.metadata.name==$d)]
            | if length==0 then "MISSING" else (map("\(.metadata.namespace)/\(.metadata.name) image=\(.spec.template.spec.containers[0].image) generation=\(.metadata.generation) observedGeneration=\(.status.observedGeneration // 0) ready=\(.status.readyReplicas // 0)/\(.spec.replicas // 1)")|join(" | ")) end' "$WORK/ctl.json")
      if [ "$ROW" = "MISSING" ]; then fail "$kind: no controller deployment named $DEP"; BAD=$((BAD+1)); continue; fi
      SEEN=$((SEEN+1))
      IMGTAG=$(jq -r --arg d "$DEP" '[.items[]|select(.metadata.name==$d)][0].spec.template.spec.containers[0].image|split(":")|last' "$WORK/ctl.json")
      ROLL=$(jq -r --arg d "$DEP" '[.items[]|select(.metadata.name==$d)][0]|((.status.observedGeneration // 0) >= .metadata.generation) and ((.status.readyReplicas // 0) >= (.spec.replicas // 1))' "$WORK/ctl.json")
      if [ "$IMGTAG" != "$WANT" ] || [ "$ROLL" != "true" ]; then fail "$kind: $ROW (want tag $WANT, rolled out)"; BAD=$((BAD+1)); fi
    done < <(jq -r '.[]|[.rd,.kind]|@tsv' "$WORK/expected.json")
    if [ "$BAD" -eq 0 ]; then pass "$SEEN of $NRD controller deployments exist, all on tag $WANT and fully rolled out"
    else note "$BAD of $NRD controllers wrong or missing (details above)"; fi
  fi
else
  fail "oasgen-provider deployment $OGNS/$OGDEP not readable, so the expected controller tag is unknown: $(head -c 200 "$WORK/og.err")"
fi

# ---------------------------------------------------------------- 3 and 4: two separated reads
read_rds() { K get restdefinitions.ogen.krateo.io -A -o json 2>"$WORK/rd.err" >"$1"; }
read_crs() { # $1 = output dir
  mkdir -p "$1"
  while IFS=$'\t' read -r kind group; do
    if [ "$NS" = "all" ]; then K get "$kind.$group" -A -o json >"$1/$kind.json" 2>"$1/$kind.err"
    else K get "$kind.$group" -n "$NS" -o json >"$1/$kind.json" 2>"$1/$kind.err"; fi
    echo $? >"$1/$kind.rc"
  done < <(jq -r '.[]|select(.findby)|[.kind,.group]|@tsv' "$WORK/expected.json")
}
read_rds "$WORK/rd1.json"; read_crs "$WORK/cr1"
if [ "$SETTLE" -gt 0 ]; then echo "(settling ${SETTLE}s between the two reads of checks 3 and 4)"; sleep "$SETTLE"; fi
T2=$(date -u +%Y-%m-%dT%H:%M:%SZ)
read_rds "$WORK/rd2.json"; read_crs "$WORK/cr2"

echo "--- 3. RestDefinitions Ready on two reads ${SETTLE}s apart"
note "RestDefinitions carry no observedGeneration, so Ready=True alone cannot show the controller saw the latest spec; two reads apart must both be Ready"
BAD=0
while IFS=$'\t' read -r rd kind; do
  LINE=""
  for r in rd1 rd2; do
    if [ ! -s "$WORK/$r.json" ]; then LINE="$LINE $r=unreadable"; BAD=$((BAD+1)); continue; fi
    S=$(jq -r --arg n "$rd" '[.items[]|select(.metadata.name==$n)]|if length==0 then "absent" else (.[0].status.conditions // [] | map(select(.type=="Ready"))|if length==0 then "no-Ready-condition" else .[0].status end) end' "$WORK/$r.json")
    LINE="$LINE $r=$S"; [ "$S" = "True" ] || BAD=$((BAD+1))
  done
  case "$LINE" in *=True*=True) ;; *) echo "              $rd ($kind):$LINE" ;; esac
done < <(jq -r '.[]|[.rd,.kind]|@tsv' "$WORK/expected.json")
if [ "$BAD" -eq 0 ]; then pass "all $NRD expected RestDefinitions Ready=True on both reads"
else fail "$BAD RestDefinition reads were not Ready=True (of $((NRD*2)))"; fi

echo "--- 4. findby-kind custom resources Ready with identifier set, two reads"
TOTAL=0; BAD=0; NOTSERVED=0; USERS=0; EMPTY=""
while IFS=$'\t' read -r kind group ids; do
  CELL=""
  for r in cr1 cr2; do
    if [ "$(cat "$WORK/$r/$kind.rc")" != "0" ]; then
      CELL="$CELL $r=LIST-FAILED($(head -c 120 "$WORK/$r/$kind.err" | tr '\n' ' '))"; NOTSERVED=$((NOTSERVED+1)); continue
    fi
    # identifier: every status field the kind's get verb addresses it by must be a non-empty value
    N=$(jq '.items|length' "$WORK/$r/$kind.json")
    READY=$(jq '[.items[]|select((.status.conditions // [])|map(select(.type=="Ready" and .status=="True"))|length>0)]|length' "$WORK/$r/$kind.json")
    IDOK=$(jq --arg ids "$ids" '($ids|split(",")|map(select(length>0))) as $f
      | [.items[]|select(. as $o | $f|all(.[]; . as $k | (($o.status[$k] // "")|tostring|length)>0))]|length' "$WORK/$r/$kind.json")
    CELL="$CELL $r=n$N/ready$READY/id$IDOK"
    if [ "$READY" -ne "$N" ] || [ "$IDOK" -ne "$N" ]; then BAD=$((BAD+1)); fi
    if [ "$r" = "cr2" ]; then TOTAL=$((TOTAL+N)); [ "$kind" = "KeycloakUser" ] && USERS=$N; [ "$N" -eq 0 ] && EMPTY="$EMPTY $kind"; fi
  done
  echo "              $kind (status identifier: ${ids:-none, the get verb addresses it by spec}):$CELL"
done < <(jq -r '.[]|select(.findby)|[.kind,.group,(.idFields|join(","))]|@tsv' "$WORK/expected.json")
if [ "$NOTSERVED" -gt 0 ]; then fail "$NOTSERVED kind listings failed (CRD not served or not readable): zero would have been a false pass"
elif [ "$BAD" -gt 0 ]; then fail "$BAD kind reads had a custom resource not Ready=True or without its identifier"
elif [ "$TOTAL" -eq 0 ]; then nex "every findby kind is served but no custom resource exists ($TOTAL CRs): nothing to read"
else
  pass "$TOTAL custom resources across $NFB served findby kinds, all Ready=True with identifier set on both reads"
  [ -n "$EMPTY" ] && note "kinds with 0 custom resources (nothing read for them):$EMPTY"
fi

# ---------------------------------------------------------------- 5. events
echo "--- 5. events since the edit"
if [ -z "$SINCE" ]; then
  nex "no --since given: the event window is unknown"
else
  K get events -A -o json >"$WORK/ev.json" 2>"$WORK/ev.err"
  EVTOTAL=$(jq '.items|length' "$WORK/ev.json" 2>/dev/null || echo 0)
  if [ "${EVTOTAL:-0}" -le 0 ]; then
    refuse "the event listing returned $EVTOTAL events: an empty listing cannot show absence ($(head -c 150 "$WORK/ev.err"))"
  else
    # one matcher for the real checks and the controls. since="" means no time filter; kinds=[] means any kind.
    # An event with no usable timestamp is counted as inside the window (the conservative side).
    MATCH='def ts: ((.lastTimestamp // .eventTime // .series.lastObservedTime // .firstTimestamp // .metadata.creationTimestamp // "")
                  | if length>=19 then .[0:19]+"Z" else "" end);
           def m($since; $type; $reason; $msg; $kinds):
             [.items[]
              | select(($since=="") or (ts=="") or (ts >= $since))
              | select(($type=="") or (.type==$type))
              | select(($reason=="") or (.reason==$reason))
              | select(($msg=="") or ((.message // .note // "")|test($msg)))
              | select(($kinds|length==0) or (.involvedObject.kind as $k | $kinds|index($k)))]|length;'
    CTLR=$(jq -r 'map(select(.reason!="FindByQueryNotAutoFilled"))|group_by(.reason)|map({r:.[0].reason,n:length})|sort_by(-.n)|.[0].r // ""' <(jq '[.items[]]' "$WORK/ev.json"))
    CTLN=$(jq "$MATCH m(\"\";\"\";\"$CTLR\";\"\";[])" "$WORK/ev.json")
    OLDEST=$(jq -r "$MATCH [.items[]|ts|select(length>0)]|min // \"\"" "$WORK/ev.json")
    UNTS=$(jq "$MATCH [.items[]|select(ts==\"\")]|length" "$WORK/ev.json")
    note "listing returned $EVTOTAL events (oldest timestamp ${OLDEST:-none}, $UNTS without a timestamp)"
    if [ -z "$CTLR" ] || [ "$CTLN" -lt 1 ]; then
      refuse "positive control failed: the matcher found $CTLN events with reason '$CTLR' in a listing of $EVTOTAL"
    else
      note "positive control: the matcher finds reason '$CTLR' in $CTLN events with no time filter (the control ignores --since on purpose: it proves the listing and the matcher, not recency)"
      NFB_KINDS=$(jq -c '[.[]|select(.findby)|.kind]' "$WORK/expected.json")
      A=$(jq "$MATCH m(\"$SINCE\";\"\";\"FindByQueryNotAutoFilled\";\"\";[])" "$WORK/ev.json")
      B=$(jq "$MATCH m(\"$SINCE\";\"Warning\";\"\";\"409\";$NFB_KINDS)" "$WORK/ev.json")
      # events expire (apiserver default 1h); a window that starts before the oldest kept event is only partly seen
      COVER=1; [ -n "$OLDEST" ] && [[ "$OLDEST" > "$SINCE" ]] && COVER=0
      if [ "$A" -gt 0 ]; then fail "$A events with reason FindByQueryNotAutoFilled since $SINCE"; fi
      if [ "$B" -gt 0 ]; then fail "$B Warning events mentioning 409 on findby-kind objects since $SINCE"; fi
      if [ "$A" -eq 0 ] && [ "$B" -eq 0 ]; then
        if [ "$COVER" -eq 1 ]; then pass "0 FindByQueryNotAutoFilled and 0 Warning-409 events on findby kinds since $SINCE (listing of $EVTOTAL events reaches back to $OLDEST)"
        else nex "0 matches since $SINCE, but the listing only reaches back to $OLDEST, so the start of the window was not observable (events expire)"; fi
      fi
    fi
  fi
fi

# ---------------------------------------------------------------- 6. pagination arm
echo "--- 6. findby pagination arm (user beyond the first page)"
nex "KeycloakUser count read: $USERS. A custom resource whose identifier is already in status is read by the get verb, never by findby (rest-dynamic-controller restResources.go Observe: IsResourceKnown routes to get when status.id satisfies the path), so a read after the move cannot show whether a user beyond the first findby page would be adopted; only a NEW KeycloakUser, or one with no status.id, runs findby. This script does not create anything."

echo "check-version-move: end $(date -u +%Y-%m-%dT%H:%M:%SZ) (second read at $T2), failures: $FAILS"
[ "$FAILS" -eq 0 ]
