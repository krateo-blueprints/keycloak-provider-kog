# Step-up ladder for realm `krateo`, declared as KOG CRs

A level-of-assurance (LoA) ladder in Keycloak, built only from keycloak-config-kog CRs and bound to ONE
dedicated test client (`stepup-test`), never to `portal`: a browser-flow override on a client changes sign-in
for that client alone.

| Level | Meaning | `acr` in the token | How it is reached |
|---|---|---|---|
| 1 | password | `silver` | a plain login |
| 2 | password + OTP | `gold` | a login with `acr_values=gold` |

With `acr_values=gold`, authn's `POST /oidc/stepup` then grants a short-lived credential whose groups include
`krateo:loa:2`, stored as Secret `<user>-clientconfig-stepup`.

STATUS: rehearsed on kind in CI (with the keycloak-config-kog chart built from the same commit) (see the PR and `.github/workflows/stepup-ladder-rehearsal.yaml`): all checks pass.

## What it creates

| File | Kind | What |
|---|---|---|
| `01-configurations.yaml` | `Keycloak{AuthenticationFlow,AuthenticationExecution,RequiredAction,ClientFlowBinding}Configuration` | the four per-kind Configurations `krateo-keycloak-realm` does not render |
| `11-required-action.yaml` | `KeycloakRequiredAction` | `CONFIGURE_TOTP` enabled (what the OTP step sends a user without an authenticator to) |
| `12-flow.yaml` | `KeycloakAuthenticationFlow` | top-level browser flow `stepup-browser` |
| `13-executions.yaml` | 8 x `KeycloakAuthenticationExecution` | Cookie `ALTERNATIVE`; subflow `stepup-forms` `ALTERNATIVE` holding the `CONDITIONAL` subflows `stepup-loa1` (Condition - Level of Authentication, level 1, max age 36000, + Username Password Form) and `stepup-loa2` (level 2, max age 0, + OTP Form) |
| `14-user.yaml` | `KeycloakUser` | disposable user `stepup-demo`; password and OTP seed only from Secrets |
| `20-client.yaml` | `KeycloakClient` | `stepup-test`; declares no `authenticationFlowBindingOverrides` |
| `21-flow-binding.yaml` | `KeycloakClientFlowBinding` | binds the flow to `stepup-test` as its `browser` flow, by the flow's alias |
| `30-oidcconfig.yaml` | authn `OIDCConfig` | `stepup-demo` for the test client, `stepUp.acrValues: [gold]` |
| `rbac.yaml`, `kustomization.yaml`, `scripts/` | ServiceAccounts, Roles, ConfigMap | the Jobs' identities and the two scripts they mount |
| `02-seed-job.yaml`, `40-acceptance-job.yaml` | Jobs | generate the credentials; run the acceptance |

Two things are NOT in these manifests:

* **The realm attribute `acr.loa.map`** (`{"silver":1,"gold":2}`, which `acr` value stands for which level) is owned
  by the realm release, as a values map of krateo-keycloak-realm, which therefore must be >= 0.7.5:

  ```yaml
  realm:
    attributes:
      acr.loa.map: '{"silver":1,"gold":2}'
  ```

  Install or upgrade the realm with that before `run.sh apply`. Check 2 of the acceptance fails if the attribute
  is missing.
* **Binding the flow to the client by alias.** Keycloak stores the binding as the flow's generated UUID, which a CR
  cannot reference. `21-flow-binding.yaml` (`KeycloakClientFlowBinding`, keycloak-config-kog >= 0.19.0) names the flow
  by alias and the client by `clientId`; the controller resolves both at reconcile time and writes only that one
  override key. So the flow, the client and the binding can be applied together, in any order: the binding stays not
  Ready (`status.reason` says whether the client or the flow is missing) until both exist. A flow recreated with a
  new UUID is re-bound on the binding's next reconcile, within `WAIT`; deleting the binding clears only that override
  key. If the client CR also declared `authenticationFlowBindingOverrides.browser`, the binding would report it (not Ready, reason naming the client) and write nothing.

## Versions

keycloak-config-kog >= 0.19.0 (`oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog`; `KeycloakClientFlowBinding`
arrives in 0.19.0, and the CI rehearsal builds the chart from the commit under test), krateo-keycloak-realm 0.7.5 (the
first with `realm.attributes`), oasgen-provider and rest-dynamic-controller 1.11.0 (the chart's floor), snowplow 1.12.90,
authn 0.61.0. A second pass runs authn 0.63.0 (the unlisted OIDCConfig path). Earlier keycloak-config-kog releases lack
the binding kind; their two-step form (apply the flow, read its `status.id`, put it in the client's
`authenticationFlowBindingOverrides`) is in this demo's git history.

Keycloak: 26.6.3, the default image of the keycloak-operator chart 0.4.2. Demo overrides neither the image nor the
version (not in componentValues, the operator values or the Keycloak CR), and the rehearsal ran on the same
version, so its result holds for demo.

## Prerequisites

keycloak-config-kog >= 0.19.0 installed (its RestDefinitions Ready; `KeycloakAuthenticationExecution` and `KeycloakClientFlowBinding` are delegated, so
snowplow and authn must be wired into the rest-dynamic-controller, see `docs/ARCHITECTURE.md`), and
krateo-keycloak-realm >= 0.7.5 installed with `realm.attributes` as above (realm `krateo`, its Configurations). Everything lives in `krateo-system`.

## Apply

```bash
export KEYCLOAK_URL=https://keycloak.example.com   # the base of the token issuer, as in krateo-keycloak-realm's oidcConfig.keycloakUrl
# export KC_INTERNAL_URL=http://keycloak-service.keycloak-system.svc.cluster.local:8080   # if pods reach Keycloak differently
./run.sh apply
```

`KEYCLOAK_URL` is the issuer's base (an https URL on demo); `KC_INTERNAL_URL` is where pods reach Keycloak and defaults
to it. When the public URL is not reachable from pods, set `KC_INTERNAL_URL` to the Service URL: the acceptance Job
reads the issuer from the realm's discovery document and rewrites Keycloak's form URLs to the Service, and the
OIDCConfig names its token and userinfo endpoints explicitly (authn checks the ID token's `iss` against `issuer`
and exchanges the code at `tokenURL`), so nothing depends on the public host resolving.

Order inside `apply` (the OIDCConfig is not part of it: `accept` creates it and removes it again): scripts and RBAC; the three Configurations; the seed Job (creates Secrets
`stepup-demo-user` and `stepup-test-client` inside the cluster, prints only their names); required action,
flow, user; wait for the flow Ready; the eight executions; wait Ready; the client with the flow
UUID; wait for every CR Ready.

## Acceptance

```bash
./run.sh accept
```

Job `stepup-acceptance` (with the OIDCConfig, see below) mounts the client secret, the user's password and OTP seed and the admin token, all from
Secrets, and prints only verdicts and decoded claims (`acr`, `groups`, `auth_time`, `sub`). Nothing prints a
token or any Secret value; do not `kubectl get secret -o yaml` any of them either.

| Check | PASS when |
|---|---|
| 1 | every CR of the demo is `Ready=True` |
| 2 | Keycloak shows the flow bound as the browser override of `stepup-test`, the ladder's executions with requirement and LoA config, and the realm's `acr.loa.map` |
| 3 | a plain browser login (password only) gives `acr=silver` |
| 4a | a login with `acr_values=gold` asks for the OTP and gives `acr=gold` |
| 4b | authn's `/oidc/stepup` for a fresh gold login grants a credential whose groups include `krateo:loa:2` |
| 4c | Secret `stepup-demo-clientconfig-stepup` exists (its content is never read) |

The end line is `RESULT PASS` or `RESULT FAIL (<checks>)`; the Job exits non-zero on FAIL. The `groups` of the
id_token are empty on purpose: the test user is in no group. The `krateo:loa:2` group is added by authn and is
read from authn's step-up answer.

### Reusing the Job's login and claims parts

`scripts/acceptance.py` is stdlib-only Python, so any `python:3.13-alpine` Job can run it. Its reusable parts are
self-contained functions:

* `login(acr_values)` drives the browser flow with a cookie jar (login form, password, OTP form if asked) and
  returns the authorization code without following the redirect; `totp()` computes an RFC 6238 code and never
  reuses a time step (Keycloak refuses a replayed code).
* `exchange(code)` swaps the code for tokens with the client secret and returns ONLY the decoded id_token claims;
  `show(claims)` prints just `acr`, `groups`, `auth_time`, `sub`.
* Inputs are environment variables (`KC_URL` (the single Keycloak input; the issuer is read from the realm's discovery document), `REALM`, `CLIENT_ID`, `USERNAME`, `REDIRECT_URI`) and
  files mounted from Secrets (`/secrets/user/{password,otp-seed}`, `/secrets/client/secret`); no Secret is read
  through the Kubernetes API and no token is printed. `scripts/seed.py` shows how to create such Secrets from
  inside the cluster with random values.

## Kind (CI rehearsal) versus demo

`ci/rehearse.sh` (run by `.github/workflows/stepup-ladder-rehearsal.yaml`) installs the stack on a throwaway kind
cluster and runs this demo unchanged. Nothing in the product is patched: Keycloak is installed by the chart with an
https hostname (the chart's schema requires it), and the demo's own `30-oidcconfig.yaml` is applied once, with its
placeholders filled by `run.sh`; the platform's realm chart OIDCConfig (`oidcConfig.enabled`) is off in the
rehearsal and untouched on demo. What differs from demo, because nothing serves the https hostname in a kind
cluster:

* every in-cluster call goes to Keycloak's http Service (`KC_INTERNAL_URL`), not to the public URL;
* the acceptance Job rewrites the form URLs Keycloak builds from its public hostname to that Service, and its
  cookie jar returns Secure cookies over http;
* the demo OIDCConfig's `tokenURL` and `userInfoURL` come from `KC_INTERNAL_URL`, so they point at the Service. The
  `issuer` is the public URL on both, so authn checks the real issuer.

On demo `KC_INTERNAL_URL` defaults to `KEYCLOAK_URL`: none of these differences applies.

## Demo impact

What a real user sees: authn answers `GET /strategies` with EVERY OIDCConfig it serves, and the portal's login page
renders every entry as a sign-in method; an OIDCConfig has no field to hide it (only `graphics`). So for the 2 to 3
minutes `run.sh accept` takes, the portal's sign-in page shows ONE extra button, labelled "Step-up test client (not
for sign-in)". If someone clicks it, the browser goes to Keycloak's sign-in for the test client, and after signing
in is sent to this client's redirect URI, `https://stepup-demo.invalid/callback`, which does not resolve: the portal
never receives the code, so no portal session is created. The button disappears when the OIDCConfig is deleted.
`run.sh accept` applies it just before the Job and deletes it on any exit (a trap); `apply` never creates it.

What is never touched: the browser-flow override is set on the dedicated test client only
(`21-flow-binding.yaml`). No manifest of this demo declares the realm's own
`browserFlow`, so the realm's browser flow binding, and every other client's, are never changed and there is
nothing to restore at realm level.

If `accept` crashes midway: the trap removes the OIDCConfig; `./run.sh cleanup` removes the rest, the binding
and the test client, and with them the override (and deletes the OIDCConfig too, if the trap could not run).

What `apply` and `cleanup` touch: `apply` first REFUSES, creating nothing, if any object it would create already
exists without the label `app.kubernetes.io/part-of=stepup-ladder-krateo` (for example a `keycloak-admin`
Configuration owned by a chart): the demo never adopts what is not its own. Everything it creates carries that label
and `cleanup` deletes by that label, kind by kind. The only exceptions are authn's two Secrets for the test user,
which authn creates without our label: `cleanup` deletes one only if its `authn.krateo.io/claim` annotation (authn's
own record of whom the credential was issued to, a JSON array) is exactly `["oidc", "<KEYCLOAK_URL>/realms/krateo",
"<the test user's Keycloak id>"]`, parsed with `jq`. The id is the KeycloakUser's `status.id`, recorded by `apply` and
read again at the start of `cleanup`. A Secret that names someone else, or has no parsable claim, is never deleted, and
if the id is unknown (the user is gone and nothing was recorded) nothing is deleted and `cleanup` says so.
A before and after guard also records, at the start of `apply`, the uid of every KeycloakUser and
KeycloakUserConfiguration this run did not create (those without the label), and `cleanup` ends by checking each
still exists with the same uid, failing loudly with its kind and name otherwise. It prints names and "uid unchanged"
only, never a spec or an email; where there are none it reports NOT-APPLICABLE. `run.sh` needs `jq` for it.

The acceptance Job does not read `/strategies`: it builds the authorization request from its own inputs (client id,
redirect URI, `acr_values`, Keycloak's discovery document) and calls authn's `/oidc/stepup?name=stepup-demo` by name.
`run.sh accept` reads the live OIDCConfig CRD (`oidcconfigs.oidc.authn.krateo.io`) and checks that every served
version declares `spec.listed` (authn-crds >= 0.63.0, authn#186):

* declared: the OIDCConfig is created with `listed: false` already in the applied object (no later patch, so no
  visible window), and `accept` reads `.spec.listed` back; anything but `false` fails `accept` and the trap deletes
  the object. `listed: false` only hides the option from `/strategies` and the login page; it is not access
  control, the config is still served by name.
* not declared: an older CRD would silently prune the field, so `accept` does not set it and prints a `WARN:` line:
  the option WILL be visible on the login page for the duration of `accept`, as described above. Set
  `REQUIRE_UNLISTED=1` to turn this case into a refusal: `accept` exits non-zero before creating anything.

If the CRD cannot be read (no permission, apiserver error, CRD absent) or has an unexpected shape, `accept`
refuses before creating anything, whatever `REQUIRE_UNLISTED` says: failing to look is not the field being absent.

The read-back proves only that the field is stored. During a roll the installer applies authn-crds before authn, and
an authn roll can fail, so an old authn pod can still list every OIDCConfig while the CRD already has the field.
The acceptance Job therefore also does an unauthenticated `GET /strategies` against the same authn base URL as its
other calls, as its first check, and prints `CHECK strategies PASS  stepup-demo absent` (required on the unlisted
path: a listed entry fails accept and the trap deletes the object) or `... listed (expected on authn < 0.63.0)`
(recorded only, on the warn path). The response is a JSON array of entries with `kind`, `path` and `name`.

`absent` alone would prove nothing if authn failed to list at all (it still answers 200). So `run.sh accept` first
lists, by name only, the other OIDCConfigs that should be listed (`spec.listed` absent or true; normally the
platform's own) and passes them to the Job as `EXPECTED_LISTED`; every one must be in the response (entries of kind
`oidc`) or the check fails. If there is none, the Job prints `CHECK strategies NOT-EXERCISED no listed OIDCConfig to
control against` and, on the unlisted path, accept FAILS because the absence is unproven; set
`ALLOW_UNCONTROLLED_STRATEGIES=1` to accept that. `run.sh` never creates a control object (it would show a button); the
CI rehearsal creates a listed `strategies-control` OIDCConfig in its disposable cluster and removes it afterwards.

The CI rehearsal runs one arm on authn and authn-crds 0.63.0 (asserting the read-back and `absent`) and the others on 0.61.0
(asserting the WARN path and `listed`).

## Timeouts: nothing here may assume seconds

Every wait on Ready or on a deletion (in `run.sh`, default `WAIT=10m`, overridable: `WAIT=15m ./run.sh apply`) must
allow what was measured in the CI rehearsal after one edit of the test client: about 2 min 29 s not Ready on
oasgen-provider 0.98.0, about 7 s on 1.11.0 (details under "Ready under edit"). Apply your own waits the same way
around this demo (for example after editing any CR of it): ten minutes, not seconds.

## Ready under edit

```bash
./scripts/ready-flap.sh        # 180 s, every 2 s
```

Edits `spec.description` of the test client at 10 s and 100 s and logs every change of a demo CR's Ready
condition with a UTC timestamp. oasgen-provider 0.98.0 lacks the fix for stale status verdicts (#1230), so Ready
can flap under an edit; a flap is recorded, not a failure. Measured in CI after one edit: about 2 min 29 s not Ready on
0.98.0, about 7 s on 1.11.0.

## Cleanup

```bash
./run.sh cleanup
```

Deletes, in this order and waiting for each: the Jobs, the OIDCConfig, the client (Keycloak refuses to delete a
flow a client still binds), the executions, the flow, the user, the orphan-annotated required-action CR (the built-in action stays), the Configurations, the labelled Secrets (`stepup-demo-user`, `stepup-test-client`), authn's
`stepup-demo-clientconfig-stepup` and `stepup-demo-clientconfig` when their claim names the test user (see above),
and the scripts and RBAC. It ends by listing what carries the demo's label and checking both authn Secrets, and
FAILS (exit 1, with `left:` lines) if anything remains: it prints `nothing left` only when nothing does. Set
`KEYCLOAK_URL` for a cleanup run without a recorded issuer. Left in Keycloak by design: the built-in `CONFIGURE_TOTP` action. The realm attribute is owned by the realm
release's values and is not touched.
