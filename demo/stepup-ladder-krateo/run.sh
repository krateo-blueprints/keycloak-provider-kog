#!/usr/bin/env bash
# Step-up ladder demo: apply, accept, cleanup. Every kubectl call honours KUBECONFIG / --context as usual;
# nothing here reads a Secret value, and the credentials the acceptance uses exist only inside the cluster.
#
#   KEYCLOAK_URL=https://keycloak.example.com ./run.sh apply
#   KEYCLOAK_URL=https://keycloak.example.com ./run.sh accept
#   ./run.sh cleanup
#
# KEYCLOAK_URL       Keycloak's PUBLIC base URL, exactly as it appears in the issuer of its tokens (the one
#                    krateo-keycloak-realm's oidcConfig.keycloakUrl holds). Required for apply and accept.
# KC_INTERNAL_URL    Where pods reach Keycloak (the Service URL); the acceptance Job's single Keycloak input. Default: KEYCLOAK_URL.
# AUTHN_URL          authn's main Service. Default: http://authn.krateo-system.svc.cluster.local:8082
# NS                 namespace of the Krateo control plane, authn and keycloak-config-kog. Default: krateo-system
#                    (the manifests name krateo-system; another namespace needs them edited).
set -euo pipefail
cd "$(dirname "$0")"

NS="${NS:-krateo-system}"
AUTHN_URL="${AUTHN_URL:-http://authn.${NS}.svc.cluster.local:8082}"
WAIT="${WAIT:-5m}"
K=(kubectl -n "$NS")
CRS=(keycloakauthenticationflow.keycloak.ogen.krateo.io keycloakauthenticationexecution.keycloak.ogen.krateo.io keycloakrequiredaction.keycloak.ogen.krateo.io keycloakuser.keycloak.ogen.krateo.io keycloakclient.keycloak.ogen.krateo.io)
LABEL=app.kubernetes.io/part-of=stepup-ladder-krateo

need_url() {
  : "${KEYCLOAK_URL:?set KEYCLOAK_URL to Keycloak's public base URL (the token issuer's base)}"
  KEYCLOAK_URL="${KEYCLOAK_URL%/}"
  KC_INTERNAL_URL="${KC_INTERNAL_URL:-$KEYCLOAK_URL}"; KC_INTERNAL_URL="${KC_INTERNAL_URL%/}"
}
subst() { # subst file: fill the placeholders on stdout
  sed -e "s|KEYCLOAK_URL_PLACEHOLDER|$KEYCLOAK_URL|g" -e "s|KC_INTERNAL_URL_PLACEHOLDER|$KC_INTERNAL_URL|g" \
      -e "s|AUTHN_URL_PLACEHOLDER|$AUTHN_URL|g" "$1"
}
ready() { # ready <kind> <name>...
  local kind=$1; shift
  for n in "$@"; do "${K[@]}" wait --for=condition=Ready "$kind/$n" --timeout="$WAIT"; done
}

apply() {
  need_url
  echo "== scripts and RBAC"; "${K[@]}" apply -k .
  echo "== Configurations for the flow, execution and required-action kinds"; "${K[@]}" apply -f 01-configurations.yaml
  echo "== per-run credentials, generated inside the cluster (names only are printed)"
  "${K[@]}" delete job stepup-seed --ignore-not-found --wait=true
  "${K[@]}" apply -f 02-seed-job.yaml
  "${K[@]}" wait --for=condition=complete job/stepup-seed --timeout=3m
  "${K[@]}" logs job/stepup-seed
  echo "== required action, flow, user"
  "${K[@]}" apply -f 11-required-action.yaml -f 12-flow.yaml -f 14-user.yaml
  ready keycloakauthenticationflow.keycloak.ogen.krateo.io stepup-browser
  echo "== the ladder"
  "${K[@]}" apply -f 13-executions.yaml
  ready keycloakauthenticationexecution.keycloak.ogen.krateo.io stepup-cookie stepup-forms stepup-loa1 stepup-loa1-condition \
    stepup-loa1-password stepup-loa2 stepup-loa2-condition stepup-loa2-otp
  echo "== the test client, bound to the flow (the flow's UUID is its status.id)"
  local fid; fid=$("${K[@]}" get keycloakauthenticationflow.keycloak.ogen.krateo.io stepup-browser -o jsonpath='{.status.id}')
  [ -n "$fid" ] || { echo "the flow has no status.id yet" >&2; exit 1; }
  sed "s|FLOW_ID_PLACEHOLDER|$fid|" 20-client.yaml | "${K[@]}" apply -f -
  ready keycloakclient.keycloak.ogen.krateo.io stepup-test
  ready keycloakuser.keycloak.ogen.krateo.io stepup-demo
  ready keycloakrequiredaction.keycloak.ogen.krateo.io stepup-configure-totp
  echo "== CRs"
  "${K[@]}" get "$(IFS=,; echo "${CRS[*]}")" -l "$LABEL"
}

accept() {
  need_url
  "${K[@]}" delete job stepup-acceptance --ignore-not-found --wait=true
  # authn lists EVERY OIDCConfig it serves as a sign-in method on the portal's login page, so this one exists only for
  # the duration of the acceptance and is removed on any exit.
  trap '"${K[@]}" delete oidcconfig.oidc.authn.krateo.io stepup-demo --ignore-not-found >/dev/null 2>&1' EXIT
  subst 30-oidcconfig.yaml | "${K[@]}" apply -f -
  subst 40-acceptance-job.yaml | "${K[@]}" apply -f -
  local rc=0
  for _ in $(seq 1 90); do
    local c f
    c=$("${K[@]}" get job stepup-acceptance -o jsonpath='{.status.succeeded}')
    f=$("${K[@]}" get job stepup-acceptance -o jsonpath='{.status.failed}')
    [ "${c:-0}" -ge 1 ] && break
    [ "${f:-0}" -ge 1 ] && { rc=1; break; }
    sleep 4
  done
  "${K[@]}" logs job/stepup-acceptance || true
  [ "$rc" = 0 ] && [ "${c:-0}" -ge 1 ] || { echo "acceptance did not pass" >&2; exit 1; }
}

cleanup() {
  # The client first: Keycloak refuses to delete a flow that a client still binds.
  "${K[@]}" delete job stepup-acceptance stepup-seed --ignore-not-found --wait=true
  "${K[@]}" delete oidcconfig.oidc.authn.krateo.io stepup-demo --ignore-not-found
  "${K[@]}" delete keycloakclient.keycloak.ogen.krateo.io stepup-test --ignore-not-found --wait=true --timeout="$WAIT"
  "${K[@]}" delete -f 13-executions.yaml --ignore-not-found --wait=true --timeout="$WAIT"
  "${K[@]}" delete keycloakauthenticationflow.keycloak.ogen.krateo.io stepup-browser --ignore-not-found --wait=true --timeout="$WAIT"
  "${K[@]}" delete keycloakuser.keycloak.ogen.krateo.io stepup-demo --ignore-not-found --wait=true --timeout="$WAIT"
  # orphan-annotated: the Kubernetes object goes, the built-in action stays in Keycloak.
  "${K[@]}" delete keycloakrequiredaction.keycloak.ogen.krateo.io stepup-configure-totp --ignore-not-found --wait=true --timeout="$WAIT"
  # The Configurations last: the CRs above delete their Keycloak objects through them.
  "${K[@]}" delete -f 01-configurations.yaml --ignore-not-found
  # Secrets by name only: the seed's two, and authn's two for the test user (the second exists only after a
  # platform sign-in as this user, which this demo never does).
  "${K[@]}" delete secret stepup-demo-user stepup-test-client stepup-demo-clientconfig-stepup stepup-demo-clientconfig --ignore-not-found
  "${K[@]}" delete -k . --ignore-not-found
  echo "== left in the cluster (should be empty):"
  "${K[@]}" get "$(IFS=,; echo "${CRS[*]}"),job,secret,oidcconfig.oidc.authn.krateo.io" -l "$LABEL" --ignore-not-found
}

case "${1:-}" in
  apply) apply ;;
  accept) accept ;;
  cleanup) cleanup ;;
  *) echo "usage: KEYCLOAK_URL=... $0 apply|accept|cleanup" >&2; exit 2 ;;
esac
