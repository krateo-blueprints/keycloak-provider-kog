# keycloak-config-kog

Krateo Operator Generator (KOG) packaging that turns **Keycloak Admin API resources
into native Kubernetes custom resources**.

## What is this

`kubectl apply` a `KeycloakClient` (or realm, group, mapper, identity provider,
authentication flow, …) and KOG's
[`oasgen-provider`](https://github.com/krateo-platformops/oasgen-provider) and
[`rest-dynamic-controller`](https://github.com/krateo-platformops/rest-dynamic-controller)
reconcile it against a running Keycloak's Admin REST API — no plugin, no operator code
for the CRUD path.

This is the **configuration** half of the Keycloak↔Krateo↔OpenStack SSO work. The
**lifecycle** half (installing Keycloak itself) is the sibling
[`krateo-keycloak-blueprint`](https://github.com/krateo-blueprints/krateo-keycloak-blueprint),
which wraps the official Keycloak Operator. They connect at one point: the bearer
`keycloak-admin-token` Secret this KOG uses to call the server the blueprint stands up.

Two design decisions define it:

1. **`securitySchemes` patched into every OAS asset.** Keycloak's published OAS omits
   a security scheme; KOG only accepts `http/bearer`. Every asset declares `bearer`, so
   oasgen-provider generates the paired `<Kind>Configuration` CRD carrying the auth
   block. The Admin API is genuinely Bearer, so no auth-bridge proxy is needed.
2. **Short-lived admin token via External Secrets Operator.** Keycloak admin tokens
   live only minutes, so `templates/externalsecret.yaml` has ESO mint a fresh one from
   Keycloak's token endpoint (`client_credentials`) into the `keycloak-admin-token`
   Secret on a sub-TTL interval.

Resources exposed (`keycloak.ogen.krateo.io/v1`; each `<Kind>Configuration` is `v1alpha1`): `KeycloakRealm`,
`KeycloakClient`, `KeycloakProtocolMapper`, `KeycloakClientScope`, `KeycloakGroup`,
`KeycloakUser`, `KeycloakIdentityProvider`, `KeycloakIdentityProviderMapper`,
`KeycloakAuthenticationFlow`, `KeycloakRequiredAction`, `KeycloakUserProfile`, and the two kinds
whose lifecycle is delegated to Snowplow `RESTAction`s: `KeycloakAuthenticationExecution` and
`KeycloakServiceAccountRoleMapping`. See [docs/overview.md](docs/overview.md) and
[docs/api.md](docs/api.md).

## Install

```bash
helm install oasgen-provider krateo/oasgen-provider -n krateo-system --create-namespace

# Pre-create the service-account client secret ESO uses to mint admin tokens
# (the Secret must carry the ESO webhook label):
kubectl -n krateo-system create secret generic keycloak-kog-client \
  --from-literal=clientSecret='<krateo-kog client secret>'
kubectl -n krateo-system label secret keycloak-kog-client external-secrets.io/type=webhook
# Keycloak 26.8.2 or later: the `krateo-kog` client must hold the built-in client scope `kc-admin-api` as a
# default scope; without it the admin REST API answers 401 (see docs/usage.md, "Default client scopes on an existing client").

helm install keycloak-config-kog ./chart -n krateo-system \
  --set keycloak.baseUrl=https://<KEYCLOAK_HOST>

kubectl apply -f samples/00-configurations.yaml
kubectl apply -f samples/10-sso-realm.yaml
kubectl -n krateo-system get keycloakclients.keycloak.ogen.krateo.io -w
```

Or install as a Krateo Composition (the `compositiondefinition.yaml` attached to the GitHub release +
`examples/composition.yaml`). Full steps and prerequisites are in
[docs/usage.md](docs/usage.md).

## Configure

Everything is `chart/values.yaml`, typed by `chart/values.schema.json`. The top-level
keys are `keycloak` (the target `baseUrl`), `auth` (the ESO-minted admin token),
`restDefinitions` (which resource CRDs to emit — each `enabled` by default),
`snowplow` (delegation for `KeycloakAuthenticationExecution` and
`KeycloakServiceAccountRoleMapping`), and `resourceGroup`.
To debug one resource, annotate it with `krateo.io/connector-verbose: "true"`. The full
surface is documented in
[docs/configuration.md](docs/configuration.md).

### Sign-in languages

`KeycloakRealm` takes `internationalizationEnabled`, `supportedLocales` (a set of locale codes, compared as a set) and
`defaultLocale`. All three are optional; left out, the realm keeps what it holds. An older chart prunes `supportedLocales` at
admission without an error, so install the chart before applying a realm that uses it. Details in
[docs/usage.md](docs/usage.md#realm-languages-supportedlocales).

### TLS for internal connections

An option, off by default; with nothing set the render is the one of the release before. The calls to the Keycloak server run over three
connections, and this chart covers one of them:

| Connection | Who makes it | Where the CA is set |
|---|---|---|
| The admin token (client_credentials) | External Secrets' Webhook generator, rendered by this chart | here: `auth.externalSecret.caProvider` (`type` ConfigMap or Secret, `name`, `key` holding the CA in PEM form; the namespace is the release's) |
| The calls of the RESTActions of the delegated kinds | snowplow, which reads the endpoint Secret `snowplow.endpointSecretName`: its `certificate-authority-data` key holds the CA, written here as base64 of the PEM, which every kind of endpoint accepts | here: `keycloak.caSecretRef` (`namespace`, `name`, `key`). The same ExternalSecret that writes the token reads the CA from that Secret through a Kubernetes SecretStore that may `get` only that one Secret |
| The calls of the generated kinds | the rest-dynamic-controller pods that oasgen-provider starts | **not in this chart**: oasgen-provider's own values, installation-wide: `rdc.volumes` and `rdc.volumeMounts` (the CA, mounted in every namespace that runs a controller; the ConfigMap or Secret must exist in each) and `rdc.env` (for example `SSL_CERT_DIR` with the system directory first and the mount second) |

For the controller pods the CA is set in oasgen-provider's values, installation-wide, **not in this chart**. Example (the ConfigMap must exist in every namespace that runs a controller):

```yaml
rdc:
  volumes:
    - name: internal-ca
      configMap:
        name: example-ca
  volumeMounts:
    - name: internal-ca
      mountPath: /etc/krateo-ca
  env:
    - name: SSL_CERT_DIR
      value: /etc/ssl/certs:/etc/krateo-ca
```

A renewed server certificate needs nothing here; when the certificate authority itself changes, keep the old and the new one side by side and restart the controllers, because they read the folder once at start.

The Secret named in `keycloak.caSecretRef` must hold **only the public certificate** (for example a Secret that trust-manager writes). Never name the Secret in which a CA issuer keeps its private key: the reader of this chart could then read the key. The generator's `caProvider` may name the same Secret (`type: Secret`) when it lives in the release namespace.

The Secret must exist **before** `keycloak.caSecretRef` is switched on: while it is missing, the endpoint ExternalSecret cannot be written, so the token in the endpoint Secret is not renewed either (the e2e test measures what the Secret and the condition show).

After a renewal the endpoint Secret follows within `auth.externalSecret.refreshInterval` (30 s by default), so the old and the new CA have to be in the key side by side for longer than that, and the old one is removed only afterwards.

`auth.externalSecret.caProvider` or `keycloak.caSecretRef` set with an http URL, with only one of `name` and `key`, with `auth.externalSecret.enabled` false, or (for `caSecretRef`) with no delegated kind enabled, stops the render with a sentence
that says which.

## Examples

- [examples/sso-realm](examples/sso-realm/README.md) — an end-to-end SSO realm
  expressed entirely as keycloak-config-kog CRs (realm, `keystone` + `krateo-authn`
  clients, inline `groups` mapper, project group).
- [examples/composition.yaml](examples/composition.yaml) — the Krateo Composition
  form of the install.

Ready-to-edit resource manifests live under `samples/`
(`00-configurations.yaml`, `10-sso-realm.yaml`, `20-authentication-mfa.yaml`); longer
walkthroughs (GitHub SSO, MFA step-up, Horizon SSO) live under `demo/`. See
[docs/examples.md](docs/examples.md).

## Docs

The full documentation bundle follows the Krateo Documentation Standard:

- [docs/index.md](docs/index.md) — the map of the bundle.
- [docs/overview.md](docs/overview.md) — KOG mechanics, resources exposed, design
  decisions, the delegated execution surface.
- [docs/usage.md](docs/usage.md) — install, wire the admin token, apply CRs.
- [docs/configuration.md](docs/configuration.md) — the whole values surface.
- [docs/api.md](docs/api.md) — the `CompositionDefinition` CRD and the generated
  Keycloak resource kinds.
- [docs/examples.md](docs/examples.md) — the runnable examples.
- [docs/release.md](docs/release.md) — how a release ships.
- [docs/log.md](docs/log.md) — curated history and validation milestones.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — the full two-deliverable SSO design.
- [docs/llms.txt](docs/llms.txt) — the LLM doc index.

## Develop & release

`helm/keycloak-config-kog/assets/*.yaml` are hand-curated OpenAPI subsets, one per kind, and are
the source of truth: edit the asset to change a kind's field surface (see
[docs/usage.md](docs/usage.md#the-oas-assets)).

CI ([`lint.yaml`](.github/workflows/lint.yaml)) runs on every PR and every push to `main`:

- **`test`** — the offline delegation-wiring tests of `KeycloakAuthenticationExecution` and
  `KeycloakServiceAccountRoleMapping` (`tests/delegation`).
- **`lint`** — render checks (chart URLs, status fields, keys added since 0.4.x absent) and the
  `values.schema.json` gate (`hack/check-schema-required.py`).
- **`lint-docs`** — the shared Krateo docs-standard linter.

### Verify a version move on a live cluster

`hack/check-version-move.sh` is a read-only check to run after a `keycloak-config-kog` upgrade or downgrade. It only
runs `kubectl get` and `helm list`: it never reads a Secret, never execs into a pod and never calls the Keycloak admin
API. `--context` and `--kubeconfig` are required, and the current context is never used.

```bash
hack/check-version-move.sh --context CTX --kubeconfig FILE \
  --expect-chart-version 0.17.2 --helm-release keycloak-config-kog --helm-namespace krateo-system \
  --since 2026-12-08T09:00:00Z --settle-seconds 60 \
  --chart oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
```

Pass `--values FILE` with the values the release was installed with, so kinds you disabled are not expected.

Check 3 reads every RestDefinition's Ready condition twice, `--settle-seconds` apart. A not-Ready sample is not a
failure by itself: after the last instance of a kind is deleted, oasgen-provider retires a superseded served CRD
version, and the RestDefinition reports `Ready=False`, reason `Creating`, message `retiring served CRD versions that
are no longer declared: [...]` for a minute or two, then returns to `True`. This is by design
([oasgen-provider#1267](https://github.com/krateo-platformops/oasgen-provider/issues/1267)); the documented consumer
contract is to wait for Ready to settle and to read the message to tell this window from a real create. The check
therefore polls (every `--rd-poll-seconds`, default 10) until every RestDefinition is `Ready=True` on two consecutive
reads, the final confirmation `--settle-seconds` after the previous read, bounded by `--rd-settle-timeout` (default
`10m`; `90`, `90s`, `10m` or `1h`). It prints each RestDefinition's transitions with a UTC time (message cut to 200 characters) and labels the window when
the message starts with one of the ten `observeDrift` messages of oasgen-provider 1.11.0 (OpenAPI document or
`spec.resource` changed, provider upgraded, authentication or secretRef references changed, rendered or deployed
resources drifted, retiring served CRD versions, auth-secret or secretRef RBAC reprovisioning). All of them resolve
on their own, so the label never changes the verdict: the check PASSes when everything settled in time, with an `INFO`
line per RestDefinition naming its label and how long it was not Ready, and FAILs for any RestDefinition that has not
settled by the timeout, whatever its message. A message that matches none of the ten is labelled `unrecognised` and
printed in full. Those messages are not pinned by a test in oasgen-provider yet
([oasgen-provider#1267](https://github.com/krateo-platformops/oasgen-provider/issues/1267) asks for that; source:
`go/oasgen-provider/internal/controllers/restdefinition/restdefinition.go` at 1.11.0), so an upstream reword shows up
here as `unrecognised`, not as a failure.

Take a snapshot BEFORE the edit and verify against it after, because "everything is Ready afterwards" cannot see an
object that disappeared:

```bash
hack/check-version-move.sh --context CTX --kubeconfig FILE --snapshot before.json     # before; --force overwrites
hack/check-version-move.sh --context CTX --kubeconfig FILE --expect-chart-version 0.17.2 --verify before.json ...
```

The snapshot records the RestDefinition names, every KOG custom resource with its Ready state, whether its
identifier is set and the identifier VALUE (the `status` fields its get verb addresses it by, typically `status.id`),
the namespace/name of every Configuration CR (each `<Kind>Configuration` CRD paired with a kind whose CRD has
`spec.configurationRef`, derived from the served CRDs; only metadata is read), the controller images, the chart version,
and the cluster identity (kube-system namespace UID and the context name). `--verify` refuses on a different cluster
UID and FAILs on:

- a missing custom resource, or one that was Ready with its identifier and no longer is on the second read;
- `IDCHANGED <kind> <ns/name>`: the identifier value differs from the snapshot's, so the object was re-adopted onto
  another Keycloak object even though it is Ready;
- `MISSING <Configuration kind> <ns/name>`: a Configuration CR of the snapshot is gone (its RestDefinition cannot be
  Ready without it);
- a vanished RestDefinition, unless the expected chart's render no longer contains it (it prints which).

Without `--verify` that arm is NOT-EXERCISED. Privacy: the output names kind and namespace/name only, never an
identifier value, and no code path prints or stores a custom resource's `.spec` (it can hold email addresses). The
snapshot FILE holds the identifier values (server UUIDs), so treat it as internal.

`--require ns/name[,ns/name...]` names custom resources that must be in the snapshot. With `--snapshot`, one that is
not on the cluster REFUSES (exit 2) and no file is written; with `--verify`, one absent from the snapshot REFUSES, so a
typo cannot pass silently. `--verify` prints each required key's verdict first (`REQUIRED <kind> <ns/name>: OK` or the
failures). `hack/test-check-version-move.sh` tests all of this against stand-in `kubectl` and `helm`, no cluster.

Each check prints PASS, FAIL, NOT-EXERCISED or REFUSED with the numbers, and the last line is
`RESULT: <PASS|FAIL|REFUSED|NOT-EXERCISED> (exit N)`. Exit codes, precedence 2 > 1 > 3 > 0:

| exit | meaning |
| --- | --- |
| 0 | every arm ran and passed |
| 1 | an arm ran and failed |
| 2 | REFUSED: the instrument could not read what it needed (or the cluster identity did not match) |
| 3 | NOT-EXERCISED: an arm's precondition did not hold and nothing failed |

Because the pagination arm (6) is never exercised by a read, a clean run ends `RESULT: NOT-EXERCISED (exit 3)`, not 0.

1. the helm release is `deployed` at the expected chart version;
2. every RestDefinition in the chart render has a generated controller Deployment that is rolled out and runs the
   oasgen-provider's own image tag. A KOG move does not change the controller image (it follows oasgen-provider), so
   this proves the controllers for exactly the rendered RestDefinitions exist on oasgen's image, not that an image moved;
3. every expected RestDefinition is `Ready=True` on two reads `--settle-seconds` apart (a RestDefinition has no
   `observedGeneration`, so one read cannot show it saw the latest spec);
4. every custom resource of a kind with a `findby` verb is `Ready=True` with the identifier its `get` verb needs in
   status, on both reads, with the count per kind (a kind that is not served is a FAIL, a listing that cannot be read
   is REFUSED, never zero);
5. no `FindByQueryNotAutoFilled` Event and no Warning Event mentioning 409 on a findby kind since `--since`. The
   listing must return events (otherwise REFUSED), a reason present in it must be found by the same matcher with no
   time filter (positive control), and a `--since` older than the oldest retained Event is reported as NOT-EXERCISED;
6. the pagination arm (a user beyond the first findby page) is always NOT-EXERCISED here: a custom resource whose
   identifier is already in status is read by the `get` verb and never runs findby again, so a read after the move
   cannot show it. Only a new `KeycloakUser` does;
7. the snapshot comparison described above.

Release by pushing a SemVer git tag on a `main` commit whose lint run passed. `release.yaml`
calls the org's shared `release-oci` workflow, which stamps the version, publishes the chart to
`oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog` and to the Marketplace blueprints
index. Details in [docs/release.md](docs/release.md).
