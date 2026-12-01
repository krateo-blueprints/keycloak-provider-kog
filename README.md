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

Release by pushing a SemVer git tag on a `main` commit whose lint run passed. `release.yaml`
calls the org's shared `release-oci` workflow, which stamps the version, publishes the chart to
`oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog` and to the Marketplace blueprints
index. Details in [docs/release.md](docs/release.md).
