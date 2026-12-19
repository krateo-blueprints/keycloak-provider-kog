#!/usr/bin/env bash
# READ-ONLY check for a keycloak-config-kog version move on a live cluster.
#
# It reads with `kubectl get` and `helm list`, nothing else: it never reads a Secret, never execs into a pod and
# never calls the Keycloak admin API. See "Verify a version move on a live cluster" in the README.
#
# Each check prints PASS, FAIL, NOT-EXERCISED or REFUSED with the numbers behind it, and the run ends with
#   RESULT: <PASS|FAIL|REFUSED|NOT-EXERCISED> (exit N)
# Exit codes, precedence 2 > 1 > 3 > 0:
#   0  every arm ran and passed
#   1  an arm ran and failed
#   2  REFUSED: the instrument could not read what it needed (or a precondition such as the cluster identity failed)
#   3  NOT-EXERCISED: an arm's precondition did not hold and nothing failed
# Required: --context and --kubeconfig. The script never uses the current context.
#
# Privacy: the custom resources' .spec is never printed or stored (it can hold private email addresses). Only the
# status identifier fields the get verb addresses an object by are recorded (server UUIDs, in the snapshot FILE only;
# the output names kind and namespace/name, never a value). Configuration CRs are listed by namespace/name only.
set -uo pipefail

usage() {
  cat <<'EOF'
usage: check-version-move.sh --context CTX --kubeconfig FILE --snapshot FILE [--force]      (BEFORE the edit)
       check-version-move.sh --context CTX --kubeconfig FILE --expect-chart-version X.Y.Z [--verify FILE] ...

  --context / --kubeconfig   required; the kubectl and helm target (current-context is never used)
  --expect-chart-version     the chart version the helm release must report (required except with --snapshot)
  --snapshot FILE            record the state before the edit (RestDefinitions, every KOG custom resource with its
                             Ready and identifier state, controller images, chart version, cluster identity) and
                             exit. Refuses to overwrite FILE unless --force
  --verify FILE              after the edit, compare with a snapshot: cluster identity must match (kube-system
                             namespace UID), no snapshot custom resource may be missing, none that was Ready with
                             its identifier may be not Ready on the second read, no RestDefinition may be gone
                             unless the expected chart's render drops it. Also FAILs (IDCHANGED) when a custom
                             resource's identifier VALUE differs from the snapshot's, and (MISSING) when a
                             Configuration CR of the snapshot is gone. Without it that arm is NOT-EXERCISED
  --require ns/name[,ns/name]
                             custom resource keys that MUST be in the snapshot; one absent REFUSES (exit 2) so a typo
                             cannot pass silently. With --verify their verdicts are printed first
  --helm-release             helm release name (default keycloak-config-kog)
  --helm-namespace           helm release namespace (default krateo-system)
  --namespace                namespace of the KOG custom resources (default: all namespaces)
  --since                    RFC3339 UTC time of the edit; events older than it are ignored by check 5
  --settle-seconds           gap between the two reads of checks 3 and 4 (default 60)
  --rd-settle-timeout        how long check 3 waits for a not-Ready RestDefinition to become Ready=True on two
                             consecutive reads (default 10m; 90, 90s, 10m or 1h). Deleting the last instance of a kind
                             makes oasgen-provider retire a superseded served CRD version, by design (#1267)
  --rd-poll-seconds          gap between reads while waiting (default 10)
  --chart                    chart to render for the expected set (default: the checkout this script is in, with
                             CHART_VERSION stamped; or an oci:// reference, rendered with --version)
  --values                   values file the release was installed with (kinds disabled there are not expected)
  --oasgen-namespace/--oasgen-deployment
                             where the oasgen-provider runs (default krateo-system / oasgen-provider)
  --expect-controller-tag    expect this controller image tag instead of the oasgen-provider's
EOF
}

CTX="" KCFG="" EXPECT="" REL="keycloak-config-kog" HNS="krateo-system" NS="all" SINCE="" SETTLE=60
RD_TIMEOUT_ARG="10m" RD_POLL=10
CHART="" VALS="" OGNS="krateo-system" OGDEP="oasgen-provider" EXPECT_TAG="" SNAP="" VERIFY="" FORCE=0 REQ=""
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
    --rd-settle-timeout) RD_TIMEOUT_ARG="${2:-}"; shift 2 ;;
    --rd-poll-seconds) RD_POLL="${2:-}"; shift 2 ;;
    --chart) CHART="${2:-}"; shift 2 ;;
    --values) VALS="${2:-}"; shift 2 ;;
    --oasgen-namespace) OGNS="${2:-}"; shift 2 ;;
    --oasgen-deployment) OGDEP="${2:-}"; shift 2 ;;
    --expect-controller-tag) EXPECT_TAG="${2:-}"; shift 2 ;;
    --snapshot) SNAP="${2:-}"; shift 2 ;;
    --verify) VERIFY="${2:-}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --require) REQ="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown flag: $1" >&2; usage >&2; echo "RESULT: REFUSED (exit 2)"; exit 2 ;;
  esac
done
bad() { echo "$1" >&2; usage >&2; echo "RESULT: REFUSED (exit 2)"; exit 2; }
[ -n "$CTX" ] && [ -n "$KCFG" ] || bad "--context and --kubeconfig are required"
[ -n "$SNAP" ] || [ -n "$EXPECT" ] || bad "--expect-chart-version is required (except with --snapshot)"
[ -z "$SNAP" ] || [ -z "$VERIFY" ] || bad "--snapshot and --verify are separate runs"
[ -f "$KCFG" ] || bad "kubeconfig not found: $KCFG"
case "$SETTLE" in ''|*[!0-9]*) bad "--settle-seconds must be a number" ;; esac
case "$RD_POLL" in ''|*[!0-9]*) bad "--rd-poll-seconds must be a number" ;; esac
[[ "$RD_TIMEOUT_ARG" =~ ^[0-9]+[smh]?$ ]] || bad "--rd-settle-timeout must look like 90, 90s, 10m or 1h"
case "$RD_TIMEOUT_ARG" in
  *s) RD_TIMEOUT=${RD_TIMEOUT_ARG%s} ;;
  *m) RD_TIMEOUT=$(( ${RD_TIMEOUT_ARG%m} * 60 )) ;;
  *h) RD_TIMEOUT=$(( ${RD_TIMEOUT_ARG%h} * 3600 )) ;;
  *) RD_TIMEOUT=$RD_TIMEOUT_ARG ;;
esac
RFC='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
if [ -n "$SINCE" ] && ! [[ "$SINCE" =~ $RFC ]]; then bad "--since must look like 2026-12-08T06:00:00Z"; fi
for t in kubectl helm jq python3; do command -v "$t" >/dev/null || bad "missing tool: $t"; done
[ -z "$VERIFY" ] || [ -f "$VERIFY" ] || bad "--verify: no such file: $VERIFY"
REQKEYS=()
if [ -n "$REQ" ]; then
  [ -n "$SNAP$VERIFY" ] || bad "--require needs --snapshot or --verify"
  IFS=',' read -r -a REQKEYS <<<"$REQ"
  for k in "${REQKEYS[@]}"; do
    [[ "$k" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || bad "--require entries must look like namespace/name (got '$k')"
  done
  if [ -n "$VERIFY" ]; then
    for k in "${REQKEYS[@]}"; do
      jq -e --arg k "$k" '[.crs[]?|select(.key==$k)]|length>0' "$VERIFY" >/dev/null 2>&1 \
        || bad "--require $k is not in the snapshot $VERIFY: a typo or a stale snapshot would pass silently"
    done
  fi
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "$CHART" ] || CHART="$HERE/../helm/keycloak-config-kog"

K() { kubectl --kubeconfig "$KCFG" --context "$CTX" "$@"; }
H() { helm --kubeconfig "$KCFG" --kube-context "$CTX" "$@"; }

NFAIL=0 NREF=0 NNEX=0
pass() { echo "PASS          $1"; }
fail() { echo "FAIL          $1"; NFAIL=$((NFAIL+1)); }
nex()  { echo "NOT-EXERCISED $1"; NNEX=$((NNEX+1)); }
refuse() { echo "REFUSED       $1"; NREF=$((NREF+1)); }
note() { echo "              $1"; }
finish() {
  local code=0 word=PASS
  if [ "$NREF" -gt 0 ]; then code=2; word=REFUSED
  elif [ "$NFAIL" -gt 0 ]; then code=1; word=FAIL
  elif [ "$NNEX" -gt 0 ]; then code=3; word=NOT-EXERCISED; fi
  echo "check-version-move: end $(date -u +%Y-%m-%dT%H:%M:%SZ) (REFUSED $NREF, FAIL $NFAIL, NOT-EXERCISED $NNEX)"
  echo "RESULT: $word (exit $code)"
  exit $code
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "check-version-move: start $(date -u +%Y-%m-%dT%H:%M:%SZ)"
if ! K config get-contexts -o name 2>/dev/null | grep -qx -- "$CTX"; then
  refuse "context '$CTX' is not in the kubeconfig"; finish
fi
echo "target: context=$CTX release=$REL helm-namespace=$HNS cr-namespace=$NS expect-chart=${EXPECT:-n/a} since=${SINCE:-none} settle=${SETTLE}s"

NOTSERVED_RE="doesn't have a resource type|no matches for kind|could not find the requested resource|the server could not find"

# collect_crs DIR KINDS_TSV: one listing per kind (kind, group, findby, ids) into DIR
collect_crs() {
  mkdir -p "$1"
  while IFS=$'\t' read -r kind group _ _; do
    if [ "$NS" = "all" ]; then K get "$kind.$group" -A -o json >"$1/$kind.json" 2>"$1/$kind.err"
    else K get "$kind.$group" -n "$NS" -o json >"$1/$kind.json" 2>"$1/$kind.err"; fi
    echo $? >"$1/$kind.rc"
  done <"$2"
}
# cr_rows DIR KINDS_TSV: one JSON row per custom resource: kind, key, ready, idset, idv (the status fields the kind's get
# verb needs, and their values). Only .metadata and .status are read: never .spec.
cr_rows() {
  while IFS=$'\t' read -r kind _ _ ids; do
    [ "$(cat "$1/$kind.rc" 2>/dev/null)" = "0" ] || continue
    jq -c --arg k "$kind" --arg ids "$ids" '($ids|split(",")|map(select(length>0))) as $f
      | .items[] | {kind:$k, key:"\(.metadata.namespace)/\(.metadata.name)",
          ready:(((.status.conditions // [])|map(select(.type=="Ready" and .status=="True"))|length)>0),
          idset:(. as $o | $f|all(.[]; . as $x | (($o.status[$x] // "")|tostring|length)>0)),
          idv:(. as $o | reduce $f[] as $x ({}; .[$x] = (($o.status[$x] // "")|tostring)))}' "$1/$kind.json"
  done <"$2"
}
# collect_cfgs DIR CFGKINDS_TSV: the namespace/name of every Configuration CR, per Configuration kind, into DIR.
# jsonpath on metadata only: nothing else of a Configuration CR (it references token Secrets) is even fetched.
collect_cfgs() {
  mkdir -p "$1"
  while IFS=$'\t' read -r ck group; do
    K get "$ck.$group" -A -o 'jsonpath={range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' >"$1/$ck.txt" 2>"$1/$ck.err"
    echo $? >"$1/$ck.rc"
  done <"$2"
}
cfg_rows() {
  while IFS=$'\t' read -r ck _; do
    [ "$(cat "$1/$ck.rc" 2>/dev/null)" = "0" ] || continue
    jq -R -c --arg k "$ck" 'select(length>0)|{kind:$k, key:.}' "$1/$ck.txt"
  done <"$2"
}
cluster_uid() { K get ns kube-system -o jsonpath='{.metadata.uid}' 2>"$WORK/uid.err"; }

# ================================================================ snapshot mode
if [ -n "$SNAP" ]; then
  if [ -e "$SNAP" ] && [ "$FORCE" -ne 1 ]; then refuse "$SNAP exists; refusing to overwrite it without --force"; finish; fi
  UID_NOW=$(cluster_uid)
  [ -n "$UID_NOW" ] || { refuse "cannot read the kube-system namespace UID: $(head -c 200 "$WORK/uid.err")"; finish; }
  K get restdefinitions.ogen.krateo.io -A -o json >"$WORK/rd.json" 2>"$WORK/rd.err" || { refuse "cannot list RestDefinitions: $(head -c 200 "$WORK/rd.err")"; finish; }
  H list -n "$HNS" -o json >"$WORK/helm.json" 2>"$WORK/helm.err" || { refuse "helm list failed: $(head -c 200 "$WORK/helm.err")"; finish; }
  CHARTNOW=$(jq -r --arg r "$REL" '[.[]|select(.name==$r)][0].chart // ""' "$WORK/helm.json")
  [ -n "$CHARTNOW" ] || { refuse "helm release '$REL' not found in '$HNS'"; finish; }
  # the kinds come from the live RestDefinitions of the release (the render of the old chart may not be at hand)
  jq -r --arg p "$REL-" '.items[]|select(.metadata.name|startswith($p))|
      [.spec.resource.kind, .spec.resourceGroup,
       (if ([.spec.resource.verbsDescription[]?|select(.action=="findby")]|length)>0 then "1" else "0" end),
       ([.spec.resource.verbsDescription[]?|select(.action=="get")|(.requestFieldMapping // .fieldMapping // [])[]?|.inCustomResource|select(startswith("status."))|.[7:]]|unique|join(","))]|@tsv' "$WORK/rd.json" >"$WORK/kinds.tsv"
  [ -s "$WORK/kinds.tsv" ] || { refuse "no RestDefinition named $REL-* is installed: nothing to snapshot"; finish; }
  collect_crs "$WORK/snapcr" "$WORK/kinds.tsv"
  BADK=0
  while IFS=$'\t' read -r kind _ _ _; do
    if [ "$(cat "$WORK/snapcr/$kind.rc")" != "0" ]; then BADK=$((BADK+1)); note "listing $kind failed: $(head -c 150 "$WORK/snapcr/$kind.err")"; fi
  done <"$WORK/kinds.tsv"
  [ "$BADK" -eq 0 ] || { refuse "$BADK kind listings failed: a snapshot with holes would hide a missing object later"; finish; }
  K get deploy -A -l app.kubernetes.io/component=controller,app.kubernetes.io/managed-by=krateo -o json >"$WORK/ctl.json" 2>"$WORK/ctl.err" || { refuse "cannot list controller deployments: $(head -c 200 "$WORK/ctl.err")"; finish; }
  cr_rows "$WORK/snapcr" "$WORK/kinds.tsv" | jq -s . >"$WORK/rows.json"
  # Configuration kinds: every kind whose CRD carries spec.configurationRef is paired with a <Kind>Configuration CRD
  # in the same group (the oasgen-provider's pairing). Derived from the served CRDs, not hard-coded.
  K get crd -o json >"$WORK/crd.json" 2>"$WORK/crd.err" || { refuse "cannot list CRDs: $(head -c 200 "$WORK/crd.err")"; finish; }
  jq -r --rawfile kinds "$WORK/kinds.tsv" '
     ($kinds|split("\n")|map(select(length>0)|split("\t"))) as $ks | .items as $c
     | $ks[] | . as $k
     | ([$c[]|select(.spec.group==$k[1] and .spec.names.kind==$k[0])][0]) as $main
     | select($main != null and ([$main.spec.versions[]?.schema.openAPIV3Schema.properties.spec.properties.configurationRef|select(.!=null)]|length)>0)
     | ([$c[]|select(.spec.group==$k[1] and .spec.names.kind==($k[0]+"Configuration"))][0]) as $cfg
     | if $cfg==null then "ERR\t\($k[0])" else "\($cfg.spec.names.kind)\t\($k[1])" end' "$WORK/crd.json" >"$WORK/cfgkinds.raw" || { refuse "could not derive the Configuration kinds from the CRDs"; finish; }
  if grep -q '^ERR' "$WORK/cfgkinds.raw"; then refuse "kinds with spec.configurationRef but no <Kind>Configuration CRD: $(grep '^ERR' "$WORK/cfgkinds.raw" | cut -f2 | tr '\n' ' ')"; finish; fi
  sort -u "$WORK/cfgkinds.raw" >"$WORK/cfgkinds.tsv"
  [ -s "$WORK/cfgkinds.tsv" ] || { refuse "no Configuration CRD found for any kind: a snapshot without them could not see one disappear"; finish; }
  collect_cfgs "$WORK/snapcfg" "$WORK/cfgkinds.tsv"
  BADC=0
  while IFS=$'\t' read -r ck _; do
    if [ "$(cat "$WORK/snapcfg/$ck.rc")" != "0" ]; then BADC=$((BADC+1)); note "listing $ck failed: $(head -c 150 "$WORK/snapcfg/$ck.err")"; fi
  done <"$WORK/cfgkinds.tsv"
  [ "$BADC" -eq 0 ] || { refuse "$BADC Configuration kind listings failed: a snapshot with holes would hide a missing object later"; finish; }
  cfg_rows "$WORK/snapcfg" "$WORK/cfgkinds.tsv" | jq -s . >"$WORK/cfgrows.json"
  for k in ${REQKEYS[@]+"${REQKEYS[@]}"}; do
    jq -e --arg k "$k" '[.[]|select(.key==$k)]|length>0' "$WORK/rows.json" >/dev/null || { refuse "--require $k is not among the $(jq length "$WORK/rows.json") custom resources on the cluster: a typo would pass silently"; finish; }
  done
  jq -n --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ctx "$CTX" --arg uid "$UID_NOW" --arg chart "$CHARTNOW" \
     --slurpfile rd "$WORK/rd.json" --slurpfile ctl "$WORK/ctl.json" --slurpfile rows "$WORK/rows.json" \
     --slurpfile cfgs "$WORK/cfgrows.json" --rawfile cfgkinds "$WORK/cfgkinds.tsv" \
     --rawfile kinds "$WORK/kinds.tsv" --arg p "$REL-" '
     {format:2, takenAt:$t, context:$ctx, clusterUID:$uid, helmChart:$chart,
      rds:[$rd[0].items[]|select(.metadata.name|startswith($p))|.metadata.name],
      controllers:([$ctl[0].items[]|select(.metadata.name|startswith($p))|{key:.metadata.name, value:.spec.template.spec.containers[0].image}]|from_entries),
      kinds:[$kinds|split("\n")[]|select(length>0)|split("\t")|{kind:.[0],group:.[1],findby:.[2],ids:(.[3] // "")}],
      cfgKinds:[$cfgkinds|split("\n")[]|select(length>0)|split("\t")|{kind:.[0],group:.[1]}],
      cfgs:$cfgs[0],
      crs:$rows[0]}' >"$WORK/snap.json" || { refuse "could not assemble the snapshot"; finish; }
  cp "$WORK/snap.json" "$SNAP"
  note "snapshot $SNAP: chart $CHARTNOW, $(jq '.rds|length' "$SNAP") RestDefinitions, $(jq '.controllers|length' "$SNAP") controllers, $(jq '.crs|length' "$SNAP") custom resources ($(jq '[.crs[]|select(.ready and .idset)]|length' "$SNAP") Ready with identifier set), cluster UID $UID_NOW, context $CTX; $(jq '.cfgs|length' "$SNAP") Configuration CRs in $(jq '.cfgKinds|length' "$SNAP") kinds"
  jq -r '.crs|group_by(.kind)|.[]|"              \(.[0].kind): \(length)"' "$SNAP"
  pass "snapshot written (nothing was compared; run again with --verify after the edit)"
  finish
fi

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
if [ $? -ne 0 ]; then refuse "chart render failed: $(head -c 300 "$WORK/render.err")"; finish; fi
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
if [ $? -ne 0 ] || [ "$(jq length "$WORK/expected.json" 2>/dev/null || echo 0)" -le 0 ]; then refuse "the render has no RestDefinition: nothing to compare against"; finish; fi
NRD=$(jq length "$WORK/expected.json")
NFB=$(jq '[.[]|select(.findby)]|length' "$WORK/expected.json")
echo "chart render: $NRD RestDefinitions, $NFB of them with a findby verb ($(jq -r '[.[]|select(.findby)|.kind]|join(", ")' "$WORK/expected.json"))"
# kinds to read: every rendered RestDefinition, plus (with --verify) kinds the snapshot knew that the render lacks
jq -r '.[]|[.kind,.group,(if .findby then "1" else "0" end),(.idFields|join(","))]|@tsv' "$WORK/expected.json" >"$WORK/kinds.tsv"
if [ -n "$VERIFY" ]; then
  # A kind whose target chart delegates its verbs (observeApiRef, no get verb) has no get-verb identifier in the render, but the snapshot recorded
  # the identifier the PREVIOUS chart addressed its objects by (KeycloakGroup, 0.22.0 -> the release after 0.25.0: status.id). That value must survive the move, so the
  # snapshot's identifier fields are kept for such a kind: reading none would make a lost or changed id invisible, or (worse) read as IDCHANGED.
  jq -r '.kinds[]|select((.ids|length)>0)|[.kind,.ids]|@tsv' "$VERIFY" >"$WORK/snapids.tsv"
  awk -F'\t' 'BEGIN{OFS="\t"} NR==FNR{ids[$1]=$2; next} ($4=="" && ($1 in ids)){$4=ids[$1]} {print}' "$WORK/snapids.tsv" "$WORK/kinds.tsv" >"$WORK/kinds.merged" && mv "$WORK/kinds.merged" "$WORK/kinds.tsv"
  jq -r '.kinds[]|[.kind,.group,.findby,.ids]|@tsv' "$VERIFY" | while IFS=$'\t' read -r k rest; do
    cut -f1 "$WORK/kinds.tsv" | grep -qx -- "$k" || printf '%s\t%s\n' "$k" "$rest"; done >>"$WORK/kinds.tsv"
fi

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
  refuse "helm list failed: $(head -c 200 "$WORK/helm.err")"
fi

# ---------------------------------------------------------------- 2. controller images
echo "--- 2. generated controller deployments and images"
# The chart renders RestDefinitions, not Deployments: oasgen-provider generates one rest-dynamic-controller per
# RestDefinition, and its image tag is the oasgen-provider's own version. So the expected set is one controller per
# rendered kind (from the render), and the expected tag is the tag of the oasgen-provider deployment's image.
note "a KOG move does not change the controller image: it follows oasgen-provider, which this move leaves alone. This check proves the controllers for exactly the rendered RestDefinitions exist and are Available on oasgen's image. It does not prove that any image moved."
if K get deploy "$OGDEP" -n "$OGNS" -o json >"$WORK/og.json" 2>"$WORK/og.err"; then
  OGIMG=$(jq -r '.spec.template.spec.containers[0].image' "$WORK/og.json")
  OGTAG="${OGIMG##*:}"
  WANT="${EXPECT_TAG:-$OGTAG}"
  note "oasgen-provider image $OGIMG; expected controller tag: $WANT$([ -n "$EXPECT_TAG" ] && echo ' (--expect-controller-tag)')"
  K get deploy -A -l app.kubernetes.io/component=controller,app.kubernetes.io/managed-by=krateo -o json >"$WORK/ctl.json" 2>"$WORK/ctl.err"
  if [ ! -s "$WORK/ctl.json" ]; then
    refuse "could not list controller deployments: $(head -c 200 "$WORK/ctl.err")"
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
  refuse "oasgen-provider deployment $OGNS/$OGDEP not readable, so the expected controller tag is unknown: $(head -c 200 "$WORK/og.err")"
fi

# ---------------------------------------------------------------- 3 and 4: two separated reads
if [ -n "$VERIFY" ]; then
  UID_SNAP=$(jq -r .clusterUID "$VERIFY"); CTX_SNAP=$(jq -r .context "$VERIFY")
  UID_NOW=$(cluster_uid)
  if [ -z "$UID_NOW" ]; then refuse "cannot read the kube-system namespace UID, so the snapshot cannot be matched to this cluster: $(head -c 200 "$WORK/uid.err")"; finish; fi
  if [ "$UID_NOW" != "$UID_SNAP" ]; then
    refuse "cluster identity mismatch: the snapshot was taken on kube-system UID $UID_SNAP (context $CTX_SNAP), this cluster is $UID_NOW (context $CTX)"; finish
  fi
  [ "$CTX_SNAP" = "$CTX" ] || note "cluster UID matches the snapshot; the context name differs (snapshot '$CTX_SNAP', now '$CTX')"
fi
read_rds() { K get restdefinitions.ogen.krateo.io -A -o json 2>"$WORK/rd.err" >"$1"; }
read_rds "$WORK/rd1.json"; collect_crs "$WORK/cr1" "$WORK/kinds.tsv"
if [ "$SETTLE" -gt 0 ]; then echo "(settling ${SETTLE}s between the two reads of checks 3 and 4)"; sleep "$SETTLE"; fi
T2=$(date -u +%Y-%m-%dT%H:%M:%SZ)
read_rds "$WORK/rd2.json"; collect_crs "$WORK/cr2" "$WORK/kinds.tsv"

echo "--- 3. RestDefinitions Ready on two reads ${SETTLE}s apart"
note "RestDefinitions carry no observedGeneration, so Ready=True alone cannot show the controller saw the latest spec; two reads apart must both be Ready (a not-Ready RestDefinition is waited for, see --rd-settle-timeout)"
if [ ! -s "$WORK/rd1.json" ] || [ ! -s "$WORK/rd2.json" ]; then
  refuse "RestDefinitions could not be listed: $(head -c 200 "$WORK/rd.err")"
else
  # A RestDefinition goes Ready=False/Creating for a while after the last instance of a kind is deleted: oasgen-provider
  # then retires a superseded served CRD version (by design, oasgen-provider#1267). A not-Ready sample is therefore not
  # a failure by itself: poll until Ready=True holds on two consecutive reads, bounded by --rd-settle-timeout.
  mkdir -p "$WORK/rdw"
  rd_state() { # name file -> status US reason US message (US = 0x1f) (message flattened and cut to 200 chars)
    jq -r --arg n "$1" '[.items[]|select(.metadata.name==$n)]
      | if length==0 then "absent\u001f\u001f"
        else (.[0].status.conditions // [] | map(select(.type=="Ready"))
              | if length==0 then "no-Ready-condition\u001f\u001f"
                else .[0] | "\(.status)\u001f\(.reason // "")\u001f\((.message // "")|gsub("[\\n\\t]";" ")|.[0:200])" end) end' "$2"
  }
  # LABELS for the not-Ready windows oasgen-provider reports. Every one of them is self-resolving, so the label never
  # changes the verdict: a RestDefinition that does not settle within --rd-settle-timeout FAILs whatever its message.
  # Each row is a stable message prefix (up to the first format verb) and its label. The strings are the observeDrift
  # call sites of oasgen-provider 1.11.0, go/oasgen-provider/internal/controllers/restdefinition/restdefinition.go.
  # No oasgen-provider test pins them yet (oasgen-provider#1267 asks for that), so an upstream reword shows up here as
  # "unrecognised", not as a failure. The two RBAC rows are repaired by Update (syncAuthSecretRBAC, syncSecretRefRBAC).
  RD_LABELS=(
    "the OpenAPI document changed; regenerating the CRD|OpenAPI document changed, CRD regenerating"
    "spec.resource changed; regenerating the CRD|spec.resource changed, CRD regenerating"
    "the provider that generated this CRD has been upgraded; regenerating the CRD|oasgen-provider upgraded, CRD regenerating"
    "the Configuration's authentication secret references changed; redeploying the controller|auth secret references changed, controller redeploying"
    "the secretRef resolvers of this kind's instances reference a different|secretRef resolvers changed, RBAC reprovisioning"
    "retiring served CRD versions that are no longer declared|retiring served versions (oasgen prune, by design)"
    "the rendered resources changed; redeploying|rendered resources changed, redeploying"
    "the deployed resources drifted from the render; redeploying|deployed resources drifted, redeploying"
    "the auth-secret RBAC |auth-secret RBAC reprovisioning"
    "the secretRef RBAC |secretRef RBAC reprovisioning"
  )
  # AN EMPTY MESSAGE IS THE NORMAL CASE for a healthy drift window, so it has no row above, and it must never become a FAIL
  # (see "not Ready without a message" in the window report below). Two upstream facts produce it:
  #   - krateo-platformops/provider-runtime v1.27.0 (the version oasgen-provider's go.mod pins) writes status once per
  #     reconcile pass (writeStatus), so nothing writes status between Observe and Update on the drift path;
  #   - oasgen-provider's own restdefinition controller (go/oasgen-provider/internal/controllers/restdefinition/
  #     restdefinition.go, statusSnapshot.applyTo in the Update path) ends Update by setting Ready to a bare Creating()
  #     with no message.
  # So a RestDefinition that is mid-drift reads Ready=False/Creating with an empty message for the whole window. A
  # non-empty message (a row above, or "unrecognised: ...") means a pass that did NOT complete Update: an error before the
  # status write, or a credential-use gate deferral, which is worth a look. The verdict stays settle-based either way.
  # Re-read BOTH writeStatus and that controller's Update path if oasgen-provider's provider-runtime pin moves or that
  # controller changes (oasgen-provider#1267).
  rd_label() { # message -> known label, or nothing
    local row
    for row in "${RD_LABELS[@]}"; do
      if [[ "$1" == "${row%%|*}"* ]]; then echo "${row#*|}"; return; fi
    done
  }
  rd_class() { # status reason message
    local l
    if [ "$1" = "True" ]; then echo "Ready=True"; return; fi
    l=$(rd_label "$3")
    if [ -n "$l" ]; then echo "$l"; else echo "not Ready: ${2:-$1}${3:+: $3}"; fi
  }
  # eval_rds FILE: records transitions of every expected RD that was ever not Ready; sets NOTREADY to the count of
  # expected RDs not Ready=True in FILE
  eval_rds() {
    local f="$1" rd kind st re msg sig now cls
    NOTREADY=0; now=$(date +%s)
    while IFS=$'\t' read -r rd kind; do
      IFS=$'\x1f' read -r st re msg < <(rd_state "$rd" "$f")
      if [ "$st" != "True" ]; then NOTREADY=$((NOTREADY+1)); [ -f "$WORK/rdw/$rd.first" ] || echo "$now" >"$WORK/rdw/$rd.first"; fi
      [ -f "$WORK/rdw/$rd.first" ] || continue
      if [ "$st" != "True" ]; then
        cls=$(rd_label "$msg")
        if [ -n "$cls" ]; then echo "$cls" >"$WORK/rdw/$rd.label"
        elif [ -n "$msg" ] && { [ ! -f "$WORK/rdw/$rd.label" ] || [[ "$(cat "$WORK/rdw/$rd.label")" == unrecognised* ]]; }; then
          echo "unrecognised: $msg" >"$WORK/rdw/$rd.label"
        fi
      fi
      [ "$st" = "True" ] && [ ! -f "$WORK/rdw/$rd.end" ] && echo "$now" >"$WORK/rdw/$rd.end"
      [ "$st" != "True" ] && rm -f "$WORK/rdw/$rd.end"
      sig="$st|$re|$msg"
      if [ "$sig" != "$(cat "$WORK/rdw/$rd.sig" 2>/dev/null)" ]; then
        printf '%s' "$sig" >"$WORK/rdw/$rd.sig"
        cls=$(rd_class "$st" "$re" "$msg")
        echo "              $(date -u +%H:%M:%SZ) $rd ($kind): $cls"
        printf '%s\x1f%s\x1f%s\n' "$st" "$re" "$msg" >"$WORK/rdw/$rd.last"
      fi
    done < <(jq -r '.[]|[.rd,.kind]|@tsv' "$WORK/expected.json")
  }
  # the two reads taken above: the second one is the state at the start of the wait
  eval_rds "$WORK/rd1.json"; N1=$NOTREADY
  eval_rds "$WORK/rd2.json"; N2=$NOTREADY
  if [ "$N1" -eq 0 ] && [ "$N2" -eq 0 ]; then CONSEC=2; elif [ "$N2" -eq 0 ]; then CONSEC=1; else CONSEC=0; fi
  DEADLINE=$(( $(date +%s) + RD_TIMEOUT )); TIMEDOUT=0; UNREADABLE=0
  if [ "$CONSEC" -lt 2 ]; then
    note "not every RestDefinition was Ready=True on both reads; waiting up to ${RD_TIMEOUT}s (--rd-settle-timeout) for Ready=True on two consecutive reads (oasgen-provider regenerates, redeploys or prunes by design, oasgen-provider#1267)"
  fi
  while [ "$CONSEC" -lt 2 ]; do
    if [ "$CONSEC" -eq 1 ]; then sleep "$SETTLE"; else sleep "$RD_POLL"; fi
    read_rds "$WORK/rd3.json"
    if [ ! -s "$WORK/rd3.json" ]; then
      UNREADABLE=1; CONSEC=0
    else
      UNREADABLE=0; eval_rds "$WORK/rd3.json"; cp "$WORK/rd3.json" "$WORK/rd2.json"
      if [ "$NOTREADY" -eq 0 ]; then CONSEC=$((CONSEC+1)); else CONSEC=0; fi
    fi
    # at the deadline with one good read in hand, take the confirmation read anyway (one more --settle-seconds, bounded)
    if [ "$CONSEC" -eq 0 ] && [ "$(date +%s)" -ge "$DEADLINE" ]; then TIMEDOUT=1; break; fi
  done
  if [ "$TIMEDOUT" -eq 1 ] && [ "$UNREADABLE" -eq 1 ]; then
    refuse "RestDefinitions could not be listed while waiting for them to settle: $(head -c 200 "$WORK/rd.err")"
  elif [ "$TIMEDOUT" -eq 1 ]; then
    NTO=0
    for f in "$WORK"/rdw/*.first; do
      [ -e "$f" ] || continue
      rd=$(basename "$f" .first)
      [ -f "$WORK/rdw/$rd.end" ] && continue
      NTO=$((NTO+1))
      IFS=$'\x1f' read -r st re msg <"$WORK/rdw/$rd.last"
      fail "RestDefinition $rd did not settle within ${RD_TIMEOUT}s: last seen $(rd_class "$st" "$re" "$msg") (label: $(cat "$WORK/rdw/$rd.label" 2>/dev/null || echo "none, no message"))"
    done
    [ "$NTO" -gt 0 ] || fail "RestDefinitions were Ready=True at the deadline but not confirmed on a second read"
  else
    pass "all $NRD expected RestDefinitions Ready=True on two consecutive reads (final confirmation ${SETTLE}s after the previous read)"
  fi
  WINDOWS=""
  for f in "$WORK"/rdw/*.first; do
    [ -e "$f" ] || continue
    rd=$(basename "$f" .first)
    # no label file = every not-Ready read had an empty message: the healthy drift window explained above rd_label
    lab=$(cat "$WORK/rdw/$rd.label" 2>/dev/null || echo "not Ready without a message")
    if [ -f "$WORK/rdw/$rd.end" ]; then WINDOWS="$WINDOWS
              INFO: $rd was not Ready for $(( $(cat "$WORK/rdw/$rd.end") - $(cat "$f") ))s: $lab"
    else WINDOWS="$WINDOWS
              INFO: $rd had not settled: $lab"; fi
  done
  if [ -n "$WINDOWS" ]; then
    note "INFO: RestDefinitions that were not Ready during this check (first seen not Ready to Ready=True); the labels name oasgen-provider's own drift windows and do not change the verdict (oasgen-provider#1267):$WINDOWS"
  fi
fi

echo "--- 4. findby-kind custom resources Ready with identifier set, two reads"
TOTAL=0; BAD=0; NOTSERVED=0; NOTREAD=0; USERS=0; EMPTY=""
while IFS=$'\t' read -r kind group ids; do
  CELL=""
  for r in cr1 cr2; do
    if [ "$(cat "$WORK/$r/$kind.rc")" != "0" ]; then
      ERR=$(head -c 160 "$WORK/$r/$kind.err" | tr '\n' ' ')
      CELL="$CELL $r=LIST-FAILED($ERR)"
      if grep -Eq "$NOTSERVED_RE" "$WORK/$r/$kind.err"; then NOTSERVED=$((NOTSERVED+1)); else NOTREAD=$((NOTREAD+1)); fi
      continue
    fi
    N=$(jq '.items|length' "$WORK/$r/$kind.json")
    READY=$(jq '[.items[]|select((.status.conditions // [])|map(select(.type=="Ready" and .status=="True"))|length>0)]|length' "$WORK/$r/$kind.json")
    IDOK=$(jq --arg ids "$ids" '($ids|split(",")|map(select(length>0))) as $f
      | [.items[]|select(. as $o | $f|all(.[]; . as $k | (($o.status[$k] // "")|tostring|length)>0))]|length' "$WORK/$r/$kind.json")
    CELL="$CELL $r=n$N/ready$READY/id$IDOK"
    if [ "$READY" -ne "$N" ] || [ "$IDOK" -ne "$N" ]; then BAD=$((BAD+1)); fi
    if [ "$r" = "cr2" ]; then TOTAL=$((TOTAL+N)); [ "$kind" = "KeycloakUser" ] && USERS=$N; [ "$N" -eq 0 ] && EMPTY="$EMPTY $kind"; fi
  done
  echo "              $kind (status identifier: ${ids:-none, the get verb addresses it by spec}):$CELL"
done < <(awk -F'\t' '$3=="1"' "$WORK/kinds.tsv" | cut -f1,2,4)
if [ "$NOTREAD" -gt 0 ]; then refuse "$NOTREAD kind listings could not be read (not a missing CRD: forbidden or unreachable); zero would have been a false pass"
elif [ "$NOTSERVED" -gt 0 ]; then fail "$NOTSERVED kind listings failed because the CRD is not served: zero would have been a false pass"
elif [ "$BAD" -gt 0 ]; then fail "$BAD kind reads had a custom resource not Ready=True or without its identifier"
elif [ "$TOTAL" -eq 0 ]; then nex "every findby kind is served but no custom resource exists ($TOTAL CRs): nothing to read"
else
  pass "$TOTAL custom resources across the served findby kinds, all Ready=True with identifier set on both reads"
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
    refuse "the event listing returned ${EVTOTAL:-0} events: an empty or unreadable listing cannot show absence ($(head -c 150 "$WORK/ev.err"))"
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

# ---------------------------------------------------------------- 7. snapshot comparison
echo "--- 7. comparison with the snapshot taken before the edit"
if [ -z "$VERIFY" ]; then
  nex "no --verify FILE: nothing was compared with the state before the edit, so an object that disappeared cannot be seen"
else
  note "snapshot taken $(jq -r .takenAt "$VERIFY") at chart $(jq -r .helmChart "$VERIFY"); now ${GOT:-unknown}"
  cr_rows "$WORK/cr2" "$WORK/kinds.tsv" | jq -s . >"$WORK/rows2.json"
  UNREAD=$(for k in $(cut -f1 "$WORK/kinds.tsv"); do [ "$(cat "$WORK/cr2/$k.rc")" = "0" ] || echo "$k"; done | tr '\n' ' ')
  # idv holds the identifier VALUES (snapshot file only); only kind and key ever leave this program
  jq -n --slurpfile s "$VERIFY" --slurpfile n "$WORK/rows2.json" --arg unread "$UNREAD" '
     ($unread|split(" ")|map(select(length>0))) as $u
     | [$s[0].crs[] | . as $o | select(($u|index($o.kind))|not)
        | ($n[0]|map(select(.kind==$o.kind and .key==$o.key))[0]) as $now
        | if $now==null then {k:"missing", kind:$o.kind, key:$o.key}
          else
            (if ((($o.idv // {})|to_entries|map(select((.value|length)>0 and (($now.idv // {})[.key] // "") != .value))|length)>0)
               then {k:"idchanged", kind:$o.kind, key:$o.key} else empty end),
            (if ($o.ready and $o.idset) and (($now.ready and $now.idset)|not)
               then {k:"regressed", kind:$o.kind, key:$o.key, ready:$now.ready, idset:$now.idset} else empty end)
          end]' >"$WORK/diff.json"
  NSNAP=$(jq '.crs|length' "$VERIFY")
  NMISS=$(jq '[.[]|select(.k=="missing")]|length' "$WORK/diff.json")
  NREG=$(jq '[.[]|select(.k=="regressed")]|length' "$WORK/diff.json")
  NIDC=$(jq '[.[]|select(.k=="idchanged")]|length' "$WORK/diff.json")
  # the required keys first, by verdict
  for k in ${REQKEYS[@]+"${REQKEYS[@]}"}; do
    jq -r --arg k "$k" --slurpfile s "$VERIFY" '
       ([$s[0].crs[]|select(.key==$k)|.kind]) as $kinds
       | $kinds[] as $kind
       | ([.[]|select(.key==$k and .kind==$kind)|.k|ascii_upcase]) as $v
       | "              REQUIRED  \($kind) \($k): \(if ($v|length)==0 then "OK (present, Ready with identifier, identifier unchanged)" else ($v|join(", ")) end)"' "$WORK/diff.json"
  done
  jq -r '.[]|if .k=="missing" then "              MISSING   \(.kind) \(.key)"
         elif .k=="idchanged" then "              IDCHANGED \(.kind) \(.key)"
         else "              REGRESSED \(.kind) \(.key) (was Ready with identifier; now ready=\(.ready) identifier set=\(.idset))" end' "$WORK/diff.json"
  if [ -n "$UNREAD" ]; then refuse "kinds in the snapshot could not be listed now ($UNREAD): their custom resources cannot be compared"; fi
  # Configuration CRs: each one of the snapshot must still exist (the RestDefinition is not Ready without its Configuration)
  NCMISS=0; CFGUNREAD=0; NCFG=0
  if [ "$(jq '.cfgKinds|length' "$VERIFY")" -eq 0 ]; then
    nex "the snapshot has no Configuration kinds (taken by an older script): Configuration CRs were not compared"
  else
    jq -r '.cfgKinds[]|[.kind,.group]|@tsv' "$VERIFY" >"$WORK/cfgkinds.tsv"
    collect_cfgs "$WORK/cfg2" "$WORK/cfgkinds.tsv"
    cfg_rows "$WORK/cfg2" "$WORK/cfgkinds.tsv" | jq -s . >"$WORK/cfgrows2.json"
    NCFG=$(jq '.cfgs|length' "$VERIFY")
    while IFS=$'\t' read -r ck _; do
      if [ "$(cat "$WORK/cfg2/$ck.rc")" != "0" ]; then
        if grep -Eq "$NOTSERVED_RE" "$WORK/cfg2/$ck.err"; then : # the CRD is gone: every CR of the kind is missing, counted below
        else CFGUNREAD=$((CFGUNREAD+1)); note "listing $ck failed: $(head -c 150 "$WORK/cfg2/$ck.err" | tr '\n' ' ')"; fi
      fi
    done <"$WORK/cfgkinds.tsv"
    jq -r --slurpfile n "$WORK/cfgrows2.json" '.cfgs[] as $o | select(($n[0]|map(select(.kind==$o.kind and .key==$o.key))|length)==0)
        | "\($o.kind) \($o.key)"' "$VERIFY" >"$WORK/cfgmiss.txt"
    NCMISS=$(grep -c . "$WORK/cfgmiss.txt" || true)
    sed 's/^/              MISSING   /' "$WORK/cfgmiss.txt"
    if [ "$CFGUNREAD" -gt 0 ]; then refuse "$CFGUNREAD Configuration kind listings could not be read (not a missing CRD): their CRs cannot be compared"; fi
  fi
  # RestDefinitions: gone unless the expected chart's render drops them
  RDGONE=0
  while read -r rd; do
    if jq -e --arg n "$rd" '.items[]|select(.metadata.name==$n)' "$WORK/rd2.json" >/dev/null 2>&1; then continue; fi
    if jq -e --arg n "$rd" '.[]|select(.rd==$n)' "$WORK/expected.json" >/dev/null 2>&1; then
      fail "RestDefinition $rd existed before, is gone now, and the expected chart still renders it"; RDGONE=$((RDGONE+1))
    else
      note "RestDefinition $rd is gone and the expected chart's render (version $EXPECT) no longer contains it: dropped by the new chart"
    fi
  done < <(jq -r '.rds[]' "$VERIFY")
  if [ "$NMISS" -gt 0 ]; then fail "$NMISS of $NSNAP custom resources in the snapshot are missing now"; fi
  if [ "$NIDC" -gt 0 ]; then fail "$NIDC custom resources have a different identifier value than in the snapshot (re-adopted onto another object)"; fi
  if [ "$NCMISS" -gt 0 ]; then fail "$NCMISS of $NCFG Configuration CRs in the snapshot are missing now"; fi
  if [ "$NREG" -gt 0 ]; then fail "$NREG custom resources that were Ready with their identifier set are not Ready with it on the second read"; fi
  if [ "$NMISS" -eq 0 ] && [ "$NREG" -eq 0 ] && [ "$NIDC" -eq 0 ] && [ "$NCMISS" -eq 0 ] && [ "$CFGUNREAD" -eq 0 ] && [ "$NCFG" -gt 0 ] && [ "$RDGONE" -eq 0 ] && [ -z "$UNREAD" ]; then
    pass "all $NSNAP snapshot custom resources are present with unchanged identifiers; every one that was Ready with its identifier still is on the second read; all $NCFG Configuration CRs are present; no RestDefinition vanished unexpectedly"
  fi
fi

finish
