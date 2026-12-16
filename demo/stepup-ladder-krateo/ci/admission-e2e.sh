#!/usr/bin/env bash
# CI end-to-end of the namespace allowlist admission policy (helm/keycloak-config-kog/templates/admission-policy.yaml), run by
# ci/rehearse.sh on the live stack. The release namespace is krateo-system and the install lists e2e-tenant-a, e2e-tenant-b and
# e2e-admission-allowed in admission.allowedNamespaces (rehearse.sh passes them as values); e2e-admission-denied and
# e2e-admission-legacy are NOT listed.
#
#   ADMISSION_PHASE=pre   on the chart installed BEFORE the policy exists (upgrade arms only): creates a KeycloakGroup in
#                         e2e-admission-legacy and waits for it to be Ready, so an object that predates the policy exists.
#   ADMISSION_PHASE=post  with the policy installed (after the helm upgrade, or on a fresh install). Prints one line per check,
#                         "ADMISSION PASS|FAIL <text>", and exits with the number of failures:
#     a  the policy is ACTIVE: a server-side dry-run create in a namespace that is not listed is refused within a bounded time
#        (a ValidatingAdmissionPolicyBinding is eventually consistent); on a timeout it FAILs with the policy, binding and last reply
#     b  NEGATIVE: that refusal names the namespace and the value to set, and lists the accepted namespaces
#     c  NEGATIVE: a real (not dry-run) create is refused and leaves nothing behind
#     d  NEGATIVE: the <Kind>Configuration kinds are refused too (the Configuration is what names the admin token)
#     e  POSITIVE controls, the same resource: accepted in the release namespace and in a listed namespace; created for real in the
#        listed namespace it reaches Ready, and is deleted
#     g  the SELECTOR: a resource in a namespace that is not listed but carries the selected label is accepted (and reaches Ready when
#        created for real); in a namespace with the label key but another value, or none, it is refused with a message that
#        names the selector; labelling the refused namespace makes it accepted, unlabelling refuses it again
#     f  (when the pre phase ran) an object created BEFORE the policy, in a namespace the policy refuses, can still be updated and
#        deleted: CREATE-only validation must not block the controller's finalizer and metadata writes
#
# Env: ADMISSION_PHASE (pre|post), WAIT_S (seconds that every wait may take, default 600), ACTIVE_S (bound on the wait for the policy,
# default 180), OUT (artifact dir, default ./out). Needs kubectl on the cluster under test (KUBECONFIG).
set -uo pipefail
G=keycloak.ogen.krateo.io
RELNS=krateo-system
ALLOWED_NS=e2e-admission-allowed
DENIED_NS=e2e-admission-denied
LEGACY_NS=e2e-admission-legacy
SELECTED_NS=e2e-admission-selected
WRONG_NS=e2e-admission-wrongvalue
PART_OF=stepup-admission-e2e
WAIT_S="${WAIT_S:-600}"
ACTIVE_S="${ACTIVE_S:-180}"
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
FAILS=0
res() { # res <ok 0|1> <text>
  if [ "$1" = 0 ]; then echo "ADMISSION PASS $2"; else echo "ADMISSION FAIL $2"; FAILS=$((FAILS+1)); fi
}
mkns() { # mkns <namespace> [label=value]
  { kubectl get ns "$1" >/dev/null 2>&1 || kubectl create ns "$1" >/dev/null; } && kubectl label ns "$1" "app.kubernetes.io/part-of=$PART_OF" ${2:+"$2"} --overwrite >/dev/null
}
group() { # group <namespace> <name>: a KeycloakGroup of the realm the chart installed, authenticated through the release namespace's Configuration
  cat <<YAML
apiVersion: $G/v1
kind: KeycloakGroup
metadata:
  name: $2
  namespace: $1
  labels:
    app.kubernetes.io/part-of: $PART_OF
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $RELNS
  realm: krateo
  name: $2
YAML
}
configuration() { # configuration <namespace> <name>
  cat <<YAML
apiVersion: $G/v1alpha1
kind: KeycloakGroupConfiguration
metadata:
  name: $2
  namespace: $1
  labels:
    app.kubernetes.io/part-of: $PART_OF
spec:
  authentication:
    bearer:
      tokenRef:
        name: keycloak-admin-token
        namespace: $RELNS
        key: token
YAML
}
GRP="keycloakgroup.$G"

case "${ADMISSION_PHASE:-}" in
pre)
  mkns "$LEGACY_NS" || { echo "ADMISSION FAIL cannot create namespace $LEGACY_NS"; exit 1; }
  group "$LEGACY_NS" admission-legacy | kubectl apply -f - >/dev/null || { echo "ADMISSION FAIL cannot create the legacy KeycloakGroup"; exit 1; }
  kubectl -n "$LEGACY_NS" wait --for=condition=Ready "$GRP/admission-legacy" --timeout="${WAIT_S}s" >/dev/null 2>&1
  res $? "pre-policy: a KeycloakGroup in $LEGACY_NS is Ready on the chart that has no policy (finalizers: $(kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" -o jsonpath='{.metadata.finalizers}'))"
  exit "$FAILS"
  ;;
post) ;;
*) echo "ADMISSION_PHASE must be pre or post"; exit 2 ;;
esac

POLICY=$(kubectl get validatingadmissionpolicybinding -l app.kubernetes.io/name=keycloak-config-kog -o name 2>/dev/null | head -1)
echo "== policy binding of the chart: ${POLICY:-<none>}"
mkns "$DENIED_NS" && mkns "$ALLOWED_NS" && mkns "$SELECTED_NS" e2e-admission=allowed && mkns "$WRONG_NS" e2e-admission=other || { echo "ADMISSION FAIL cannot create the test namespaces"; exit 1; }
trap 'kubectl -n "$ALLOWED_NS" delete "$GRP" -l app.kubernetes.io/part-of='"$PART_OF"' --ignore-not-found --wait=false >/dev/null 2>&1
      kubectl -n "$LEGACY_NS" delete "$GRP" -l app.kubernetes.io/part-of='"$PART_OF"' --ignore-not-found --wait=false >/dev/null 2>&1
      kubectl delete ns -l app.kubernetes.io/part-of='"$PART_OF"' --ignore-not-found --wait=false >/dev/null 2>&1' EXIT

echo "== a: wait for the policy to be active (a refused dry-run create in $DENIED_NS, at most ${ACTIVE_S}s)"
ACTIVE=1; LAST=""; T0=$(date +%s)
while [ $(( $(date +%s) - T0 )) -lt "$ACTIVE_S" ]; do
  LAST=$(group "$DENIED_NS" admission-probe | kubectl create --dry-run=server -f - 2>&1) && LRC=0 || LRC=$?
  if [ "$LRC" != 0 ] && echo "$LAST" | grep -q 'ValidatingAdmissionPolicy'; then ACTIVE=0; break; fi
  sleep 3
done
if [ "$ACTIVE" = 0 ]; then
  res 0 "the policy is active: a dry-run create in $DENIED_NS was refused after $(( $(date +%s) - T0 ))s"
else
  res 1 "the policy never became active within ${ACTIVE_S}s: the dry-run create in $DENIED_NS was not refused. Last reply (exit $LRC): $LAST"
  kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding -o yaml 2>&1 | tee "$OUT/admission-policy-evidence.yaml" | head -120
  exit "$FAILS"
fi

echo "== b: the refusal says which namespace and which value"
echo "    $LAST"
echo "$LAST" | grep -q "\"$DENIED_NS\"" && echo "$LAST" | grep -q 'admission.allowedNamespaces' \
  && echo "$LAST" | grep -q 'whose labels match .*e2e-admission' \
  && echo "$LAST" | grep -Eq "accepted only in namespaces \[[^]]*${RELNS}[^]]*\]" && ! echo "$LAST" | grep -Eq "accepted only in namespaces \[[^]]*${DENIED_NS}[^]]*\]"
res $? "NEGATIVE: the refusal names namespace $DENIED_NS, lists the accepted namespaces (without it), names the selector and says to set admission.allowedNamespaces"

echo "== c: a real create is refused and nothing is left"
group "$DENIED_NS" admission-denied | kubectl create -f - >/dev/null 2>&1; RC=$?
kubectl -n "$DENIED_NS" get "$GRP/admission-denied" >/dev/null 2>&1; EX=$?
REFUSED=1; { [ "$RC" != 0 ] && [ "$EX" != 0 ]; } && REFUSED=0
res "$REFUSED" "NEGATIVE: a KeycloakGroup created for real in $DENIED_NS is refused (create exit $RC) and does not exist (get exit $EX)"

echo "== d: the Configuration kinds are refused too"
OUTC=$(configuration "$DENIED_NS" admission-denied | kubectl create --dry-run=server -f - 2>&1); RC=$?
[ "$RC" != 0 ] && echo "$OUTC" | grep -q 'ValidatingAdmissionPolicy' && echo "$OUTC" | grep -q "\"$DENIED_NS\""
res $? "NEGATIVE: a KeycloakGroupConfiguration in $DENIED_NS is refused by the policy (exit $RC): $(echo "$OUTC" | cut -c1-200)"

echo "== e: positive controls (the same resource where it is allowed)"
OUTP=$(group "$RELNS" admission-positive | kubectl create --dry-run=server -f - 2>&1); RC=$?
res "$RC" "POSITIVE: the same KeycloakGroup is accepted in the release namespace $RELNS (dry-run exit $RC)${OUTP:+: $(echo "$OUTP" | cut -c1-160)}"
OUTP=$(group "$ALLOWED_NS" admission-positive | kubectl create --dry-run=server -f - 2>&1); RC=$?
res "$RC" "POSITIVE: the same KeycloakGroup is accepted in the listed namespace $ALLOWED_NS (dry-run exit $RC)${OUTP:+: $(echo "$OUTP" | cut -c1-160)}"
OUTP=$(configuration "$ALLOWED_NS" admission-positive | kubectl create --dry-run=server -f - 2>&1); RC=$?
res "$RC" "POSITIVE: a KeycloakGroupConfiguration is accepted in the listed namespace $ALLOWED_NS (dry-run exit $RC)${OUTP:+: $(echo "$OUTP" | cut -c1-160)}"
group "$ALLOWED_NS" admission-positive | kubectl create -f - >/dev/null 2>&1 \
  && kubectl -n "$ALLOWED_NS" wait --for=condition=Ready "$GRP/admission-positive" --timeout="${WAIT_S}s" >/dev/null 2>&1
res $? "POSITIVE: the KeycloakGroup created for real in $ALLOWED_NS reaches Ready"
kubectl -n "$ALLOWED_NS" delete "$GRP/admission-positive" --timeout="${WAIT_S}s" >/dev/null 2>&1
res $? "POSITIVE: it is deleted again (its finalizer is processed)"

echo "== g: the namespace selector (admission.namespaceSelector: e2e-admission=allowed)"
OUTP=$(group "$SELECTED_NS" admission-selected | kubectl create --dry-run=server -f - 2>&1); RC=$?
res "$RC" "SELECTOR POSITIVE: a KeycloakGroup in $SELECTED_NS, not listed but labelled e2e-admission=allowed, is accepted (dry-run exit $RC)${OUTP:+: $(echo "$OUTP" | cut -c1-160)}"
OUTP=$(configuration "$SELECTED_NS" admission-selected | kubectl create --dry-run=server -f - 2>&1); RC=$?
res "$RC" "SELECTOR POSITIVE: a KeycloakGroupConfiguration in $SELECTED_NS is accepted (dry-run exit $RC)${OUTP:+: $(echo "$OUTP" | cut -c1-160)}"
group "$SELECTED_NS" admission-selected | kubectl create -f - >/dev/null 2>&1 \
  && kubectl -n "$SELECTED_NS" wait --for=condition=Ready "$GRP/admission-selected" --timeout="${WAIT_S}s" >/dev/null 2>&1
res $? "SELECTOR POSITIVE: the KeycloakGroup created for real in $SELECTED_NS reaches Ready"
kubectl -n "$SELECTED_NS" delete "$GRP/admission-selected" --timeout="${WAIT_S}s" >/dev/null 2>&1
res $? "SELECTOR POSITIVE: it is deleted again"
OUTW=$(group "$WRONG_NS" admission-wrong | kubectl create --dry-run=server -f - 2>&1); RC=$?
[ "$RC" != 0 ] && echo "$OUTW" | grep -q 'ValidatingAdmissionPolicy' && echo "$OUTW" | grep -q "\"$WRONG_NS\"" && echo "$OUTW" | grep -q 'whose labels match'
res $? "SELECTOR NEGATIVE: $WRONG_NS carries the label key with another value (e2e-admission=other) and is refused, message naming the selector (exit $RC)"
kubectl label ns "$WRONG_NS" e2e-admission=allowed --overwrite >/dev/null 2>&1
OK=1; for _ in $(seq 1 20); do
  group "$WRONG_NS" admission-wrong | kubectl create --dry-run=server -f - >/dev/null 2>&1 && { OK=0; break; }; sleep 2
done
res "$OK" "SELECTOR DYNAMIC: labelling $WRONG_NS e2e-admission=allowed makes the same create accepted (no policy change)"
kubectl label ns "$WRONG_NS" e2e-admission=other --overwrite >/dev/null 2>&1
OK=1; for _ in $(seq 1 20); do
  group "$WRONG_NS" admission-wrong | kubectl create --dry-run=server -f - >/dev/null 2>&1 || { OK=0; break; }; sleep 2
done
res "$OK" "SELECTOR DYNAMIC: setting the label back to other refuses it again"

if kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" >/dev/null 2>&1; then
  echo "== f: an object created before the policy, in a namespace the policy refuses"
  OUTL=$(group "$LEGACY_NS" admission-legacy-probe | kubectl create --dry-run=server -f - 2>&1)
  echo "$OUTL" | grep -q 'ValidatingAdmissionPolicy'
  res $? "the legacy object's namespace $LEGACY_NS is refused for a new create (so the update and delete below are not allowed by accident)"
  GEN0=$(kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" -o jsonpath='{.metadata.generation}')
  kubectl -n "$LEGACY_NS" label "$GRP/admission-legacy" admission-e2e=updated --overwrite >/dev/null 2>&1
  res $? "UPDATE: a metadata update of the pre-policy object in $LEGACY_NS is accepted"
  kubectl -n "$LEGACY_NS" patch "$GRP/admission-legacy" --type merge -p '{"spec":{"attributes":{"admission-e2e":["updated"]}}}' >/dev/null 2>&1
  res $? "UPDATE: a spec update of the pre-policy object in $LEGACY_NS is accepted (generation was $GEN0, now $(kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" -o jsonpath='{.metadata.generation}'))"
  kubectl -n "$LEGACY_NS" wait --for=condition=Ready "$GRP/admission-legacy" --timeout="${WAIT_S}s" >/dev/null 2>&1
  res $? "the controller still reconciles the pre-policy object after the update (Ready; finalizers: $(kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" -o jsonpath='{.metadata.finalizers}'))"
  kubectl -n "$LEGACY_NS" delete "$GRP/admission-legacy" --timeout="${WAIT_S}s" >/dev/null 2>&1
  res $? "DELETE: the pre-policy object is deleted (its finalizer is processed, the delete does not hang)"
  kubectl -n "$LEGACY_NS" get "$GRP/admission-legacy" >/dev/null 2>&1
  [ $? != 0 ]; res $? "DELETE: it is gone"
else
  echo "== f: no object predates the policy in this arm (a fresh install): the update/delete checks run in the upgrade arms"
fi
exit "$FAILS"
