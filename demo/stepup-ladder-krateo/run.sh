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
# WAIT               timeout of every wait on Ready or on a deletion. Default 10m: on oasgen-provider 0.98.0 a
#                    client stayed not Ready about 2 min 29 s after one edit (about 7 s on 1.11.0), so no wait may
#                    assume seconds. Override with e.g. WAIT=15m.
# REQUIRE_UNLISTED   1: accept REFUSES (exit non-zero, nothing created) when the live OIDCConfig CRD does not declare
#                    spec.listed (authn-crds < 0.63.0), instead of showing the option on the login page. Default: warn and go on.
# ALLOW_UNCONTROLLED_STRATEGIES  1: accept the /strategies check passing without a positive control, when no other listed
#                    OIDCConfig exists (the platform's own normally is one). Default 0: that case FAILS accept on the unlisted path.
# NS                 namespace of the Krateo control plane, authn and keycloak-config-kog. Default: krateo-system
#                    (the manifests name krateo-system; another namespace needs them edited).
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=claim.sh
. ./claim.sh

NS="${NS:-krateo-system}"
AUTHN_URL="${AUTHN_URL:-http://authn.${NS}.svc.cluster.local:8082}"
WAIT="${WAIT:-10m}"
K=(kubectl -n "$NS")
CRS=(keycloakauthenticationflow.keycloak.ogen.krateo.io keycloakauthenticationexecution.keycloak.ogen.krateo.io keycloakrequiredaction.keycloak.ogen.krateo.io keycloakuser.keycloak.ogen.krateo.io keycloakclient.keycloak.ogen.krateo.io keycloakclientflowbinding.keycloak.ogen.krateo.io)
LABEL=app.kubernetes.io/part-of=stepup-ladder-krateo

need_url() {
  : "${KEYCLOAK_URL:?set KEYCLOAK_URL to Keycloak's public base URL (the token issuer's base)}"
  KEYCLOAK_URL="${KEYCLOAK_URL%/}"
  KC_INTERNAL_URL="${KC_INTERNAL_URL:-$KEYCLOAK_URL}"; KC_INTERNAL_URL="${KC_INTERNAL_URL%/}"
}
subst() { # subst file: fill the placeholders on stdout
  sed -e "s|KEYCLOAK_URL_PLACEHOLDER|$KEYCLOAK_URL|g" -e "s|KC_INTERNAL_URL_PLACEHOLDER|$KC_INTERNAL_URL|g" \
      -e "s|AUTHN_URL_PLACEHOLDER|$AUTHN_URL|g" -e "s|^  # LISTED_FIELD\$|$LISTED_LINE|" -e "s|EXPECT_UNLISTED_PLACEHOLDER|$EXPECT_UNLISTED|" -e "s|EXPECTED_LISTED_PLACEHOLDER|${EXPECTED_LISTED:-}|" -e "s|ALLOW_UNCONTROLLED_PLACEHOLDER|${ALLOW_UNCONTROLLED_STRATEGIES:-0}|" "$1"
}
LISTED_LINE="  # spec.listed not rendered"
EXPECT_UNLISTED=0
OIDC_CRD=oidcconfigs.oidc.authn.krateo.io
# Three-way: prints "yes" (every served version declares spec.listed), "no" (the CRD was read and a served version
# lacks it: the apiserver would silently prune the field), and refuses (exit 1) if the CRD cannot be read or does not
# have the expected shape: not being able to look is not the same as the field being absent.
crd_declares_listed() {
  local crd err ef; ef=$(mktemp)
  if ! crd=$(kubectl get crd "$OIDC_CRD" -o json 2>"$ef"); then
    echo "REFUSING: could not read CRD $OIDC_CRD: $(cat "$ef"); nothing was created" >&2; rm -f "$ef"; exit 1
  fi
  rm -f "$ef"
  err=$(printf '%s' "$crd" | jq -r 'if ([.spec.versions[]? | select(.served)] | length > 0) and all(.spec.versions[] | select(.served); (.schema.openAPIV3Schema.properties.spec.properties | type) == "object")
    then (if all(.spec.versions[] | select(.served); .schema.openAPIV3Schema.properties.spec.properties | has("listed")) then "yes" else "no" end)
    else "bad" end' 2>&1) || err=bad
  case "$err" in
    yes|no) echo "$err" ;;
    *) echo "REFUSING: CRD $OIDC_CRD has no served version with spec.properties in its schema (unexpected shape); nothing was created" >&2; exit 1 ;;
  esac
}
G=keycloak.ogen.krateo.io
# The guard: every KeycloakUser and KeycloakUserConfiguration this run did not create (no label of ours) is recorded at
# apply and must still exist, with the same uid, at the end of cleanup.
GUARD_FILE="${GUARD_FILE:-${TMPDIR:-/tmp}/stepup-ladder-guard.uids}"
# authn writes these for the test user; they carry no label of ours (and no username annotation for an OIDC login), so
# cleanup identifies them by authn's own claim annotation, authn.krateo.io/claim: ["oidc", <issuer>, <Keycloak user id>].
AUTHN_SECRETS=(stepup-demo-clientconfig-stepup stepup-demo-clientconfig)
REALM=krateo   # the realm of 14-user.yaml and 30-oidcconfig.yaml
# The test user's Keycloak id (the KeycloakUser's status.id) and the issuer, persisted like the guard file: the CR is
# deleted by cleanup, and a cleanup run after a crashed accept must still know them. Two lines: issuer, id. Not secret.
IDENT_FILE="${IDENT_FILE:-${TMPDIR:-/tmp}/stepup-ladder-user.ident}"

# Everything this run creates, as manifests (the CRs are rendered with placeholders: only kind and name matter here).
manifests() { kubectl kustomize . ; for f in 01-configurations 02-seed-job 11-required-action 12-flow 13-executions 14-user 20-client 21-flow-binding 30-oidcconfig; do echo "---"; cat "$f.yaml"; done; }

# REFUSE, creating nothing, if an object this run would create already exists without our label: it belongs to
# someone else (a chart, a hand apply) and must never be adopted, labelled or deleted by this demo.
preflight() {
  local bad=0 line
  while IFS=$'\t' read -r kind name has; do
    [ "$has" = "true" ] || { echo "REFUSING: $kind/$name exists without the label $LABEL" >&2; bad=1; }
  done < <(manifests | "${K[@]}" get -f - --ignore-not-found -o json 2>/dev/null \
    | jq -r '(if .kind=="List" then .items[] else . end) | [.kind, .metadata.name, ((.metadata.labels["app.kubernetes.io/part-of"] // "") == "stepup-ladder-krateo" | tostring)] | @tsv')
  for n in "${AUTHN_SECRETS[@]}" stepup-demo-user stepup-test-client; do
    if "${K[@]}" get secret "$n" -o name >/dev/null 2>&1; then
      lbl=$("${K[@]}" get secret "$n" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}')
      [ "$lbl" = stepup-ladder-krateo ] || { echo "REFUSING: secret/$n exists and is not this demo's" >&2; bad=1; }
    fi
  done
  [ "$bad" = 0 ] || { echo "nothing was created" >&2; exit 1; }
}

# Records "<kind> <name> <uid>" of every KeycloakUser and KeycloakUserConfiguration without our label. Names and uids
# only: never a spec, never an email.
guard_record() {
  "${K[@]}" get "keycloakuser.$G,keycloakuserconfiguration.$G" -o json --ignore-not-found 2>/dev/null \
    | jq -r '.items[] | select((.metadata.labels["app.kubernetes.io/part-of"] // "") != "stepup-ladder-krateo")
             | [((.kind | ascii_downcase) + ".keycloak.ogen.krateo.io"), .metadata.name, .metadata.uid] | join(" ")' > "$GUARD_FILE" || true
  if [ -s "$GUARD_FILE" ]; then echo "guard: recorded $(wc -l < "$GUARD_FILE" | tr -d ' ') protected object(s)"
  else echo "guard: NOT-APPLICABLE (no KeycloakUser or KeycloakUserConfiguration exists that this run did not create)"; rm -f "$GUARD_FILE"; fi
}
guard_check() {
  [ -s "$GUARD_FILE" ] || { echo "guard: NOT-APPLICABLE (nothing was recorded by apply)"; return 0; }
  local k n uid now bad=0
  while read -r k n uid; do
    now=$("${K[@]}" get "$k" "$n" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    if [ "$now" = "$uid" ]; then echo "guard: ${k%%.*}/$n uid unchanged"; else echo "guard: FAIL ${k%%.*}/$n is missing or has a different uid" >&2; bad=1; fi
  done < "$GUARD_FILE"
  [ "$bad" = 0 ] || exit 1
  rm -f "$GUARD_FILE"
}
# Writes issuer and the user's id to IDENT_FILE. The id comes from the CR; with no CR (or no status.id yet) the file is left as it is.
# $1 is the issuer to record ("" keeps the recorded one).
ident_record() {
  local id issuer=${1:-} old_iss=""
  id=$("${K[@]}" get "keycloakuser.$G" stepup-demo -o jsonpath='{.status.id}' 2>/dev/null || true)
  [ -n "$id" ] || return 0
  if [ -s "$IDENT_FILE" ]; then read -r old_iss < "$IDENT_FILE" || true; fi
  [ -n "$issuer" ] || issuer=$old_iss
  printf '%s\n%s\n' "$issuer" "$id" > "$IDENT_FILE"
}
ready() { # ready <kind> <name>...
  local kind=$1; shift
  for n in "$@"; do "${K[@]}" wait --for=condition=Ready "$kind/$n" --timeout="$WAIT"; done
}

apply() {
  need_url
  preflight
  guard_record
  echo "== scripts and RBAC"; "${K[@]}" apply -k .
  echo "== Configurations for the flow, execution, required-action and flow-binding kinds"; "${K[@]}" apply -f 01-configurations.yaml
  echo "== per-run credentials, generated inside the cluster (names only are printed)"
  "${K[@]}" delete job -l "$LABEL" --ignore-not-found --wait=true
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
  echo "== the test client, and its binding to the flow BY ALIAS (one apply, no read of the flow's id)"
  "${K[@]}" apply -f 20-client.yaml -f 21-flow-binding.yaml
  ready keycloakclient.keycloak.ogen.krateo.io stepup-test
  ready keycloakclientflowbinding.keycloak.ogen.krateo.io stepup-test-browser
  ready keycloakuser.keycloak.ogen.krateo.io stepup-demo
  ident_record "$KEYCLOAK_URL/realms/$REALM"
  [ -s "$IDENT_FILE" ] || { echo "the KeycloakUser has no status.id after Ready" >&2; exit 1; }
  echo "recorded the test user's Keycloak id (to recognise authn's Secrets at cleanup)"
  ready keycloakrequiredaction.keycloak.ogen.krateo.io stepup-configure-totp
  echo "== CRs"
  "${K[@]}" get "$(IFS=,; echo "${CRS[*]}")" -l "$LABEL"
}

accept() {
  need_url
  "${K[@]}" delete job -l "$LABEL,app.kubernetes.io/component=acceptance" --ignore-not-found --wait=true
  # authn lists every OIDCConfig it serves on the portal's login page unless spec.listed is false (authn >= 0.63.0).
  # Without the field this one exists only for the duration of the acceptance and is removed on any exit.
  local unlisted=0
  local declared; declared=$(crd_declares_listed) || exit 1
  if [ "$declared" = yes ]; then
    unlisted=1; EXPECT_UNLISTED=1; LISTED_LINE="  listed: false"
  elif [ "${REQUIRE_UNLISTED:-0}" = 1 ]; then
    echo "REFUSING: REQUIRE_UNLISTED=1 and the CRD $OIDC_CRD does not declare spec.listed (needs authn-crds >= 0.63.0); nothing was created" >&2
    exit 1
  else
    echo "WARN: the CRD $OIDC_CRD does not declare spec.listed (needs authn-crds >= 0.63.0): the sign-in option WILL be visible on the portal login page for the duration of accept" >&2
  fi
  trap '"${K[@]}" delete oidcconfig.oidc.authn.krateo.io -l "$LABEL" --ignore-not-found >/dev/null 2>&1' EXIT
  subst 30-oidcconfig.yaml | "${K[@]}" apply -f -
  if [ "$unlisted" = 1 ]; then
    local got; got=$("${K[@]}" get oidcconfig.oidc.authn.krateo.io stepup-demo -o jsonpath='{.spec.listed}')
    [ "$got" = false ] || { echo "spec.listed read back as '${got}', not false: the option is visible" >&2; exit 1; }
    echo "unlisted: spec.listed=false read back"
  fi
  # The positive control for the /strategies check: the names of the OIDCConfigs, other than ours, that authn must list
  # (spec.listed absent or true). Names only. A control object is never created here: it would show a button.
  EXPECTED_LISTED=$("${K[@]}" get oidcconfig.oidc.authn.krateo.io -o json | jq -r '[.items[] | select(.metadata.name != "stepup-demo") | select(.spec.listed != false) | .metadata.name] | join(",")') \
    || { echo "REFUSING: could not list OIDCConfigs" >&2; exit 1; }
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
  local left=0 t
  # The test user's id and the issuer, BEFORE the KeycloakUser goes: from the CR if it still exists, else from apply.
  local issuer=${KEYCLOAK_URL:+${KEYCLOAK_URL%/}/realms/$REALM} uid="" rec_iss="" rec_id=""
  ident_record "$issuer"
  if [ -s "$IDENT_FILE" ]; then { read -r rec_iss; read -r rec_id; } < "$IDENT_FILE" || true; fi
  uid=$rec_id; [ -n "$issuer" ] || issuer=$rec_iss
  # Only what carries our label, kind by kind, in dependency order; never by name, never `delete -k`.
  # The binding first, then the client: Keycloak refuses to delete a flow that a client still binds, and deleting the
  # binding is what clears that override.
  for t in job oidcconfig.oidc.authn.krateo.io "keycloakclientflowbinding.$G" "keycloakclient.$G" "keycloakauthenticationexecution.$G" \
           "keycloakauthenticationflow.$G" "keycloakuser.$G" "keycloakrequiredaction.$G"; do
    "${K[@]}" delete "$t" -l "$LABEL" --ignore-not-found --wait=true --timeout="$WAIT"
  done
  # The Configurations last: the CRs above delete their Keycloak objects through them.
  "${K[@]}" delete "keycloakauthenticationflowconfiguration.$G,keycloakauthenticationexecutionconfiguration.$G,keycloakrequiredactionconfiguration.$G,keycloakclientflowbindingconfiguration.$G" \
    -l "$LABEL" --ignore-not-found
  # authn's Secrets for the test user: deleted only when authn's own claim annotation names this user's identity
  # (strategy oidc, the realm's issuer, the user's Keycloak id). Annotations are read, never data.
  local ann rc
  for t in "${AUTHN_SECRETS[@]}"; do
    "${K[@]}" get secret "$t" -o name >/dev/null 2>&1 || continue
    if [ -z "$uid" ] || [ -z "$issuer" ]; then
      echo "left: secret/$t (the test user's Keycloak id or the issuer is unknown: the KeycloakUser is gone and apply recorded nothing; set KEYCLOAK_URL and delete it by hand once you have checked its authn.krateo.io/claim annotation)"
      left=1; continue
    fi
    ann=$("${K[@]}" get secret "$t" -o jsonpath='{.metadata.annotations.authn\.krateo\.io/claim}' 2>/dev/null || true)
    rc=0; claim_is_users "$ann" "$issuer" "$uid" || rc=$?
    case "$rc" in
      0) "${K[@]}" delete secret "$t" --ignore-not-found && echo "deleted: secret/$t (its authn.krateo.io/claim names the test user)" ;;
      1) echo "left: secret/$t (its authn.krateo.io/claim names another identity: kept)"; left=1 ;;
      *) echo "left: secret/$t (its authn.krateo.io/claim is absent or malformed: kept)"; left=1 ;;
    esac
  done
  "${K[@]}" delete secret,configmap,rolebinding,role,serviceaccount -l "$LABEL" --ignore-not-found
  echo "== left in the cluster (should be empty):"
  local rest
  if ! rest=$("${K[@]}" get "$(IFS=,; echo "${CRS[*]}"),job,secret,configmap,serviceaccount,role,rolebinding,oidcconfig.oidc.authn.krateo.io" -l "$LABEL" --ignore-not-found -o name 2>&1); then
    echo "left: could not list what carries the label: $rest" >&2; left=1
  elif [ -n "$rest" ]; then
    echo "left: ${rest//$'\n'/$'\n'left: }"; left=1
  fi
  for t in "${AUTHN_SECRETS[@]}"; do
    if "${K[@]}" get secret "$t" -o name >/dev/null 2>&1; then
      echo "left: secret/$t still exists"; left=1
    fi
  done
  guard_check
  if [ "$left" != 0 ]; then echo "cleanup FAILED: objects were left (see the left: lines)" >&2; exit 1; fi
  rm -f "$IDENT_FILE"
  echo "nothing left: no labelled object and neither authn Secret remains"
}

case "${1:-}" in
  apply) apply ;;
  accept) accept ;;
  cleanup) cleanup ;;
  *) echo "usage: KEYCLOAK_URL=... $0 apply|accept|cleanup" >&2; exit 2 ;;
esac
