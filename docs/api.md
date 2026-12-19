---
type: API
title: keycloak-config-kog — API
description: The CompositionDefinition CRD this blueprint registers, the KeycloakConfigKog Composition kind it derives, and the generated Keycloak resource kinds (realm/client/mapper/group/IdP/flow/execution) the RestDefinitions produce.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
tags: [keycloak, compositiondefinition, crd, restdefinition, api]
timestamp: 2026-08-11T00:00:00Z
---

# API

This blueprint exposes two API layers: the Krateo `CompositionDefinition` that
registers the chart, and the Keycloak resource CRDs the chart's `RestDefinition`s
generate.

## The CompositionDefinition CRD

`helm/keycloak-config-kog/compositiondefinition.yaml` is this blueprint's own registration. It sits beside
`Chart.yaml` because the shared release workflow ships the file from there inside the chart archive, and
attaches the same file, stamped, to each GitHub release. It is a
`CompositionDefinition` (`core.krateo.io/v1alpha1`) — the Krateo core-provider CRD that
tells Krateo to fetch a chart, generate a typed CRD from its `values.schema.json`, and
reconcile Composition instances against it.

```yaml
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: keycloak-config-kog
  namespace: krateo-system
spec:
  chart:
    url: oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
    version: "0.1.0"
```

| field | type | meaning |
|---|---|---|
| `spec.chart.url` | string | OCI reference of the published chart. `release.yaml` (the shared `release-oci`) pushes to `oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog` and stamps this to the tag. |
| `spec.chart.version` | string | the published chart version this definition installs. Bump it to the released chart version on `main` after publishing. |

Applying this `CompositionDefinition` makes core-provider derive, from the chart's
`Chart.yaml` and `values.schema.json`, a **Composition CRD**:

- **Kind** from the chart `name` (`keycloak-config-kog`), dashes dropped and
  CamelCased → `KeycloakConfigKog`.
- **apiVersion** from the chart `version` → `composition.krateo.io/v<major>-<minor>-<patch>`
  (e.g. version `0.1.0` → `composition.krateo.io/v0-1-0`).

A Composition instance is then a CR of that Kind whose `spec` mirrors the chart
`values` (typed by `values.schema.json`). The runnable instance is
`examples/composition.yaml` ([examples](./examples.md)); the full value surface is in
[configuration](./configuration.md).

## The generated Keycloak resource kinds

Installing the chart registers one `RestDefinition` (`ogen.krateo.io/v1alpha1`) per
enabled resource; oasgen-provider turns each into a pair of CRDs in the
`keycloak.ogen.krateo.io` group (the `resourceGroup`). The resource kinds are served as `keycloak.ogen.krateo.io/v1` (the version is each OAS asset's `info.version`), their `<Kind>Configuration` companions as `keycloak.ogen.krateo.io/v1alpha1`:

- a **resource CRD** (e.g. `KeycloakClient`) — the Keycloak resource itself, and
- a **`<Kind>Configuration` CRD** (e.g. `KeycloakClientConfiguration`) — carrying the
  `spec.authentication.bearer.tokenRef` that points every CR at the ESO-managed
  `keycloak-admin-token` Secret (`samples/00-configurations.yaml`).

Each resource CR references its Configuration via `spec.configurationRef`.

| CR Kind | Keycloak verbs (from `verbsDescription`) | Addressing |
|---|---|---|
| `KeycloakRealm` | create `POST /admin/realms`; get/update/delete `…/realms/{realm}`; findby `GET /admin/realms` | natural key `realm`; `id` read-only in `status`; password policy and brute-force protection are declarable (see configuration.md), omitted fields are not sent |
| `KeycloakClient` | findby `…/clients`; create `POST …/clients`; get/update/delete `…/clients/{id}` | `clientId` → `id` via findby; inline `protocolMappers` matched by mapper `name` (see below); confidential secret from a Secret (`clientSecretRef`) |
| `KeycloakProtocolMapper` | findby + CRUD on `…/client-scopes` or client mappers | `name` → UUID via findby; parent `clientUuid` |
| `KeycloakClientScope` | findby + CRUD on `…/client-scopes/{id}` | `name` → UUID via findby |
| `KeycloakGroup` | delegated — see below (unreleased; plain findby + CRUD before) | the path, `parentPath` + `/` + `name` |
| `KeycloakUser` | findby + CRUD on `…/users/{id}`; credentials from a Secret | `username` → UUID via findby |
| `KeycloakIdentityProvider` | CRUD on `…/identity-provider/instances/{alias}`; client secret from a Secret (`clientSecretRef`) | natural key `alias` |
| `KeycloakIdentityProviderMapper` | findby + CRUD on IdP mappers | `name` → UUID via findby; needs both `alias` (path) **and** `identityProviderAlias` (body) |
| `KeycloakAuthenticationFlow` | findby + CRUD on `…/authentication/flows` | `alias` → UUID via findby |
| `KeycloakRequiredAction` | CRUD on `…/authentication/required-actions/{alias}` | natural key `alias`; base actions ship built-in (reconcile observes+updates) |
| `KeycloakUserProfile` | GET + PUT on `…/users/profile` (0.7.0) | one per realm, no identifiers: adopts the realm's profile and replaces it whole; no create, no delete |
| `KeycloakClientProfiles` | GET + PUT on `…/client-policies/profiles` (0.12.0) | one per realm, no identifiers: adopts the realm's (non-global) profiles and replaces them whole; no create, no delete |
| `KeycloakClientPolicies` | GET + PUT on `…/client-policies/policies` (0.12.0) | one per realm, no identifiers: adopts the realm's (non-global) policies and replaces them whole; no create, no delete |
| `KeycloakClientRegistrationPolicy` | CRUD on `…/components` (0.13.0) | natural key `name` + `subType` (findby `identifiersMatchPolicy: AND`; the type is a Configuration-CR constant): naming a realm default adopts it, a new name creates one |
| `KeycloakDefaultClientRegistrationPolicy` | findby, GET, PUT on `…/components` (0.16.0) | natural key `name` + `subType`; adopt-only: never created, never deleted |
| `KeycloakClientScopeProtocolMapper` | CRUD on `…/client-scopes/{clientScopeId}/protocol-mappers/models` (0.14.0) | natural key `name`; parent `realm` + `clientScopeId` (give the scope a fixed id with `KeycloakClientScope` `spec.id`) |
| `KeycloakClientOptionalClientScope` | assign/unassign on `…/clients/{uuid}/optional-client-scopes/{scopeId}`, delegated to RESTActions (0.15.0) | natural key `realm` + `clientId` + `clientScope` (the human names; the UUIDs are resolved) |
| `KeycloakClientEnablement` | findby, GET, PUT on `…/clients` (0.17.0) | natural key `clientId` under `realm`; adopt-only: never created, never deleted; the update writes `enabled` only |
| `KeycloakClientFlowBinding` | bind/clear on `…/clients/{uuid}` (the one key of `authenticationFlowBindingOverrides`), delegated to RESTActions (0.19.0) | natural key `realm` + `clientId` + `type`; the flow is named by `flowAlias`, the UUIDs are resolved |
| `KeycloakAuthenticationExecution` | delegated — see below | `(realm, flowAlias, provider \| alias)` |
| `KeycloakServiceAccountRoleMapping` | delegated — see below (0.8.0) | `(realm, clientId, roleClientId)` |
| `KeycloakUserRealmRoleMapping` | delegated — see below | `(realm, username)` |
| `KeycloakUserGroupMembership` | delegated — see below (0.23.0) | `(realm, username, group)` |

`KeycloakClientFlowBinding` has a **second-writer guard**: if a `KeycloakClient` in any namespace declares
`authenticationFlowBindingOverrides.<type>` for the same realm and `clientId`, the binding is not bound, writes nothing and its
`status.reason` names that KeycloakClient (the guard lists KeycloakClients cluster-wide: a rival in another namespace writes the same
Keycloak client). The guard **fails closed**: when the list fails for any reason, `status.reason` is `cannot check for a second
writer: listing KeycloakClients (cluster-wide) failed: <why>`, the binding stays `bound: false` and nothing is written. Deleting the
binding does not use the guard.

**Known limitation (snowplow#1815).** snowplow serves the cluster-wide list from one cell. Measured: on a fresh install a rival is named
whether it exists before the binding or is created or updated after it, in any namespace, and also after a snowplow restart. After an
upgrade from 0.20.1, snowplow keeps serving the stale list, so a rival can go undetected and the binding may overwrite the rival's
override, until snowplow is restarted: **restart snowplow once after upgrading from 0.20.1**. Do not declare
`authenticationFlowBindingOverrides` on a `KeycloakClient` whose client has a `KeycloakClientFlowBinding`.

**Status fields are what Keycloak returns.** Each kind's `additionalStatusFields` are copied from the
observe response, and rest-dynamic-controller skips an absent field silently, so CI
(`hack/audit-status-fields-live.py`, job `status-fields`) checks every declared field against a real
Keycloak 26.6.3. All are server-assigned ids and always present, with one conditional field:
`KeycloakUserProfile` `status.unmanagedAttributePolicy` is returned only once a policy is set, so an
empty value means unset (unmanaged attributes disabled), not "not observed yet".

**Client secrets (`KeycloakClient`, `KeycloakIdentityProvider`).** Put a confidential client's secret, or an
IdP's client secret (e.g. a GitHub OAuth app's), in a Secret in the CR's own namespace and reference it
with `spec.clientSecretRef: {name, key}`. The controller writes its value into the client's `secret` /
the IdP's `config.clientSecret` on create and update, so the secret never sits
in the custom resource (verified live: the request carries it, the CR and the controller log never
do). Never set `secret` / `config.clientSecret` directly; a client's plaintext `spec.secret` is
deprecated, and when both are set the Secret's value wins. Changing only the Secret's content is not detected as
drift: make any spec change, or recreate the CR, to push a rotated secret.

For UUID-addressed kinds the RD declares `excludedSpecFields: [id]` and sources `{id}`
from `status.id` (populated by findby) via `requestFieldMapping`; `{realm}` stays a
normal required spec field.

## KeycloakAuthenticationExecution — the delegated contract

`KeycloakAuthenticationExecution` is not a plain `RestDefinition`. Keycloak's
`authentication/executions` API is create-then-mutate (`priority` honored at create,
immutable afterwards; `requirement` via a flow-scoped PUT), so the four lifecycle verbs
are **delegated to Snowplow `RESTAction`s** through `observeApiRef` / `createApiRef` /
`updateApiRef` / `deleteApiRef` (`chart/templates/rd-authenticationexecution.yaml` +
`restactions-authenticationexecution.yaml`).

- **Identifiers:** `realm`, `flowAlias`, `provider`, `alias`, `subFlow`.
- **Status fields:** `id`, `requirement`, `index`, `level`, `priority`, `found`,
  `configured`.
- **observe** — lists the parent flow's executions, selects this one (level 0 +
  provider / subflow alias), composes
  `{found, id, requirement, index, level, priority, configured}`.
  `notFoundExpr` (`(.status.found // false) | not`) gates the non-idempotent create;
  `upToDateExpr` detects requirement / priority / config drift.
- **create** — `POST …/executions/execution`, fired only while the execution is
  missing.
- **update** — requirement mismatch, priority mismatch (immutable weight ⇒ recreate),
  or a declared-but-missing authenticator config.
- **delete** — plus a finalizer-verified `GET …/executions/{executionId}` that must
  404 before the finalizer is released.

Ordering is declarative: `spec.priority` is Keycloak's native ascending weight (use
spaced values, 10/20/30). The full delegation model is in
[ARCHITECTURE.md](./ARCHITECTURE.md#authentication-flows--executions-mfa--acr), and the
offline tests that assert the extracted jq are in `tests/delegation/`.

## KeycloakServiceAccountRoleMapping — the delegated contract

The exact set of one client's roles (`roleClientId`, e.g. `realm-management`) that another client's
**service-account user** (`clientId`) holds as direct mappings. Keycloak has no call that replaces a
role set (`POST …/role-mappings/clients/{id}` adds the roles in its body, `DELETE` with a body removes
them) and addresses the service-account user and the role-owning client only by UUID, so the verbs
are delegated to Snowplow `RESTAction`s (`rd-serviceaccountrolemapping.yaml` +
`restactions-serviceaccountrolemapping.yaml`) that resolve both by `clientId`.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakServiceAccountRoleMapping
metadata:
  name: identity-lifecycle-realm-admin
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  clientId: identity-lifecycle      # needs serviceAccountsEnabled: true
  roleClientId: realm-management
  roles:
    - manage-users
    - view-users
    - query-groups
```

- **Identifiers:** `realm`, `clientId`, `roleClientId` (create-only: changing one re-targets the
  reconcile and leaves the old mappings in place).
- **Status fields:** `found`, `userId`, `roleClientUuid`, `roles` (held, sorted).
- **observe** — resolves the client, its service-account user and the role-owning client, reads the
  direct mappings and composes `{found, userId, roleClientUuid, roles}`. Not found (the client is not
  created yet, has no service account, or `roleClientId` does not exist) ⇒ create, a no-op until the
  client exists. `upToDateExpr` compares the held and declared roles **as sets**.
- **create / update** — one RESTAction: `POST` the declared roles that are missing (with the ids
  Keycloak requires), then `DELETE` the held roles that are not declared, from one snapshot. A role
  name that does not exist on `roleClientId` cannot be granted and keeps the CR unready.
- **delete** — removes **every** direct mapping of `roleClientId`'s roles from the service account
  (the CR owns that set), then a finalizer-verified `GET` of the mappings must answer an empty list
  (`notFoundBody`) or 404 (the client, and with it its service account, is gone).

Same deployment requirements as `KeycloakAuthenticationExecution`: Snowplow + authn wired into the
rest-dynamic-controller deployment and the Endpoint Secret (`snowplow.endpointSecretName`). The chart
renders the controller's authn allowlist CR and least-privilege RBAC (`executionIdentity`).

## KeycloakUserRealmRoleMapping — the delegated contract

The exact set of **realm** roles one user (`username`, in `realm`) holds as direct mappings, for example a named administrator of the
`master` realm. Keycloak has no call that replaces a role set and addresses the user only by UUID, so the verbs
are delegated to Snowplow `RESTAction`s (`rd-userrealmrolemapping.yaml` + `restactions-userrealmrolemapping.yaml`) that resolve the user
by username. The shape is that of `KeycloakClientOptionalClientScope`: no `get` verb, and a delete that verifies its own outcome.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserRealmRoleMapping
metadata:
  name: admin-e2e-roles
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: master
  username: admin-e2e
  roles:
    - admin
```

- **Identifiers:** `realm`, `username` (create-only: changing one re-targets the reconcile and leaves the old mappings in place).
  The username is matched exactly and case-insensitively (Keycloak stores it in lower case).
- **Status fields:** `found`, `userId`, `defaultRole`, `heldRoles` (the held names, sorted, as one JSON string: `statusSchema` admits scalars only), `reason` (see below).
- **Exactly these roles.** A role mapped by hand is removed at the next reconcile; a declared role that is missing is added. Only the
  declared names are mapped: composite roles are never expanded.
- **The realm's default role is outside the managed set.** Keycloak maps `default-roles-<realm>` directly onto every user, and
  removing it takes away the user's account access, so it is neither compared nor removed unless the CR declares it. The delete
  never removes it either, declared or not.
- **A user that does not exist yet is waited for**, not an error: the CR is not Ready, the create is a no-op, and it converges once the user exists
  (a `KeycloakUser` applied in the same `kubectl apply` is enough).
- **A role that does not exist in the realm** keeps the CR not Ready and `status.reason` names it
  (`realm role(s) not found in realm <realm>: <names>`); the roles that do exist are still granted. The reason is composed by the
  **observe** alone, from the `spec.roles` in the observe's request extras and one `GET /roles/<name>` per declared role (200 present, 404 missing; no listing of the realm's
  roles and no page cap; any other status makes the reason say the lookup failed and name the status, never "not found"), so it is the same on every reconcile and is `""` once nothing
  is missing. It is not a raised error: snowplow withholds the value of a jq error, so a raised message never reaches the CR.
- **`status.reason` is the reliable signal.** While a declared role is missing, `Ready` can read `True` for a moment after each update, because
  rest-dynamic-controller sets `Available` after a delegated update before the next observe (oasgen#1282); the next observe sets it back to `False`.
- **A failed write surfaces.** The apply's role-mapping `POST` and `DELETE` do not tolerate failure: a 403 or 500 fails the update and the CR
  shows `Synced=False` with the status. They are still sent when another declared role is missing, so the roles that exist are granted.
- **Delete** removes every managed direct mapping (honouring `krateo.io/deletion-policy`: `orphan` leaves them), then re-reads the
  user's mappings and holds the finalizer until none is left. The user itself is never touched.

Same deployment requirements as `KeycloakServiceAccountRoleMapping` (Snowplow + authn wired into the rest-dynamic-controller
deployment, the Endpoint Secret, and the controller identity the chart renders).

## KeycloakUserGroupMembership — the delegated contract

The membership of **one** user (`username`, in `realm`) in **one** group (`group`, its path). `KeycloakUser.spec.groups` applies only when the user
is created (Keycloak's user update ignores it), so this kind adds and removes a membership after the user exists. Keycloak addresses both only by
UUID, so the verbs are delegated to Snowplow `RESTAction`s (`rd-usergroupmembership.yaml` + `restactions-usergroupmembership.yaml`) that
resolve the user by username and the group by path. The shape is that of `KeycloakClientOptionalClientScope`: no `get` verb, and a delete that
verifies its own outcome.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserGroupMembership
metadata:
  name: jane-platform
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: master
  username: jane
  group: /platform
```

- **Identifiers:** `realm`, `username`, `group`. The username is matched exactly and case-insensitively (Keycloak stores it in lower case).
- **`group` is a path, not a name.** A group name is unique only among the groups of one parent, so a realm may hold several groups with the same
  name; the path (`/platform`, `/platform/admins`) is unique. It must be a full path: a leading slash, non-empty segments separated by single slashes, no trailing slash, no `.` or `..` segment, at most 1024 characters (enforced at admission by the CRD schema: `^(/([^/.][^/]*|\.[^/.][^/]*|\.\.[^/]+))+$`). The RESTActions resolve it with one `GET /group-by-path/<path>`, spliced with snowplow's `segments()` (each `/`-separated piece escaped as one segment; snowplow refuses a plain value holding a slash, literal or `%2F`, as `InvalidPath`). `segments()` appears only on that GET; the `PUT` and `DELETE` of the membership use the resolved ids. Needs snowplow 1.12.66 or later.
- **Create joins, delete leaves.** `PUT` and `DELETE /users/{id}/groups/{groupId}` are both idempotent. Deleting the CR removes only this membership
  (honouring `krateo.io/deletion-policy`: `orphan` leaves it), then re-reads the user's groups and holds the finalizer until the group is gone from
  them. The user and the group are never touched, and the user's other memberships are never read for convergence nor changed.
- **Drift is re-joined.** The observe reports `status.member=false` when the user is not in the group, which `upToDateExpr` reads as drift and answers with the update (the same idempotent `PUT` as the
  create). A membership removed by hand is therefore restored by the next reconcile with no change to the CR: measured in CI (`user-group-membership`, oasgen-provider 1.11.0 and 1.15.0, several runs of the scenario), the user was back in the group 53 to 85 seconds after the removal (75 s in the last two runs, one per version), within the controller's own resync interval and with no edit to the CR.
- **`username` and `group` are immutable** (CEL `self == oldSelf` in the CRD, so a change is refused at admission, `realm` is create-only like the other delegated kinds).
  A change could not be a move: the resource has no get verb to find the old membership with, so an edit would join the new target and leave the old
  membership in place with nothing to remove it. To move a user, delete the CR and create another.
- **A user or a group that does not exist yet is waited for**, not an error: the CR is not Ready, the join is a no-op, `status.reason` names what is missing
  (`user not found in realm <realm>: <username>` or `group not found in realm <realm>: <path>`), and it converges once it exists.
- **Status fields:** `member`, `userId`, `groupId`, `reason`.
- **Bounds.** The membership test reads all the groups of the user in one call (`GET /users/{id}/groups`), without paging.
- **Namespace allowlist.** The `admission` ValidatingAdmissionPolicy matches the whole `resourceGroup`, so this kind is covered with no further wiring.

Same deployment requirements as `KeycloakServiceAccountRoleMapping` (Snowplow + authn wired into the rest-dynamic-controller
deployment, the Endpoint Secret, and the controller identity the chart renders).

## KeycloakGroup — the delegated contract (hierarchical groups, unreleased)

> **UPGRADE WARNING (the release after 0.25.0): an upgrade REMOVES undeclared, hand-set group attributes.** `KeycloakGroup.spec.attributes` is now authoritative: the first
> reconcile after the upgrade makes a group's attributes in Keycloak equal the CR's `spec.attributes`, so any key set by hand (or by another writer) and not
> declared on the CR is deleted. **Before upgrading, declare the attributes you want to keep in `spec.attributes`.** To see exactly what would be removed, run
> the read-only `hack/check-group-attributes.sh --kc-url <keycloak url>` first: it prints, per KeycloakGroup, only the group and the key NAMES (never values or
> secrets) that Keycloak holds and the CR does not declare; exit 1 means something would be removed. Group ids and memberships are unaffected.

A realm group, top-level or nested. Keycloak creates a child through `POST /groups/{parentId}/children` (not through `POST /groups`), addresses every
group only by UUID, and deletes the **whole subtree** with a single `DELETE /groups/{id}`. A plain `RestDefinition` can express neither the conditional
create path nor a guarded delete, so the verbs are delegated to Snowplow `RESTAction`s (`rd-group.yaml` + `restactions-group.yaml`), the shape of
`KeycloakUserRealmRoleMapping`. From the release after 0.25.0 the kind therefore needs the same deployment as the other delegated kinds (Snowplow + authn wired into the
rest-dynamic-controller deployment, the Endpoint Secret, the controller identity the chart renders); it did not before. A nested path is spliced with snowplow's `segments()`, so snowplow must be >= 1.12.66 (see docs/log.md, 0.24.0).

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakGroup
metadata:
  name: org-a-dev
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: master
  name: dev
  parentPath: /org-a        # absent = a top-level group; /org-a/team creates /org-a/team/dev
  attributes:
    tier:
      - gold
```

- **The natural key is the PATH**, `parentPath` + `/` + `name` (`/org-a/dev`), resolved with one `GET /group-by-path/<path>` call, never by listing the realm.
  A name is unique only among the groups of one parent, so `/org-a/dev`, `/org-b/dev` and a top-level `/dev` are three groups, three CRs, updated
  and deleted independently. The old key, the name alone, matched the realm's **top-level** groups only: a child could never be found (a create on
  every reconcile) and a child named like a top-level group would have been bound to it.
- **`parentPath` is optional and immutable**, with a leading slash and no trailing one, every segment non-empty and not `.` or `..`, at most 1024 characters (`/a//b`, `/a/../b`, `a/b`, `/a/` and `""` are refused at admission; `name` is one such segment, at most 255 characters). Deeper nesting works (`parentPath: /org-a/team`).
  It cannot be added to or removed from an existing group either (an object-level CEL rule, `has(self.parentPath) == has(oldSelf.parentPath)`), so a group's path
  never moves. **`name` is immutable too**, and holds no slash. A rename used to work through the old `PUT` by `status.id`; the observe now finds the
  group by path, so a renamed CR would create a second group and orphan the first. To rename, delete the CR and create another; moving a group is not supported.
- **The parent must exist.** A child whose parent does not exist yet is waited for, not an error: nothing is created, the CR is not Ready,
  `status.reason` says `parent group not found in realm <realm>: <parentPath>`, and it converges once the parent exists (a parent and its children
  in one `kubectl apply` is enough).
- **Delete never orphans.** The delete reads the group's children (`GET /groups/{id}/children`) and **refuses while there are any**: the finalizer is held and the
  delete is retried, so the parent CR stays Terminating and Keycloak keeps the whole subtree. It completes once the children are gone, in either order of deletion
  (parent first: it waits; child first: both go). A non-404 failure of any read also holds the finalizer. After the delete the group is re-read and the finalizer
  is held until it is gone.
- **`status.reason`** names the group's children (up to ten, then an ellipsis) while it has any: `has child group(s), deleting this group is refused until they are
  gone: /org-a/dev, /org-a/team`. The observe cannot tell a group that is being deleted from a live one (rest-dynamic-controller passes it no deletion signal), so for a live
  group the text is informational and does **not** make the CR not Ready; for a Terminating one it is the explanation of the wait. A raised delete error is not the channel
  (snowplow withholds a raised jq message). For a child it reads the missing parent instead (above).
- **Update.** The observe never reports a group "absent" (`notFoundExpr: 'false'`, as for `KeycloakUserGroupMembership`, so `status.reason` reaches the CR); a group that
  does not exist is drift, and the apply (create **and** update) creates it, or `PUT`s its `name` and `attributes`. **`spec.attributes` is authoritative** (0.24.0): after the update
  Keycloak's attributes equal the spec exactly, so a key removed from the CR is removed from Keycloak, and a CR with no `attributes` clears them. The drift test is "Keycloak's attributes equal the declared ones".
  Before this change the update merged (`partialFields`) and a removed key stayed. **Upgrade note:** an attribute that exists on a group in Keycloak but is not declared on its CR (set by hand or
  by another writer; none is known in the realm chart, identity-lifecycle or selfservice) is removed by the first reconcile after the upgrade.
  `realmRoles` and `clientRoles` stay in the schema
  for the existing resources and are sent as before, but Keycloak's group endpoints ignore them and they take no part in the drift test.
- **Identifiers: `name`, unchanged.** `identifiers` is immutable on a `RestDefinition`, so an upgrade cannot change it; it no longer decides anything (the observe is delegated and
  reads the whole spec).
- **Status fields:** `id` (as before), `found`, `path`, `inSync`, `reason`.
- **Upgrade from 0.22.0 up to 0.25.0.** The existing resources are top-level groups with no `parentPath`: they resolve to the same path, so the observe finds the group Keycloak
  already holds and reports its id; while the declared attributes still hold they are up to date, so there is no create, no delete and no new id, and an attribute edit still updates in
  place. CI installs the published 0.25.0 (and 0.22.0) with groups, upgrades, and compares the Keycloak ids and the admin events before and after (`tests/group-subgroups`). The first
  reconcile after the upgrade rewrites `status` (the new fields). **Requirement that is new for this kind:** Snowplow and authn must be wired into the rdc deployment and
  `snowplow.endpointSecretName` must exist; without them an upgraded `KeycloakGroup` can no longer be observed (it is reported as an error, never as absent, so nothing is created or
  deleted), and `restDefinitions.group.enabled=false` is the way to opt out.
- **Namespace allowlist.** The `admission` policy matches the whole `resourceGroup`, so the kind was already covered.

## `KeycloakUser` `credentials[].applyOn`

`spec.credentials[].applyOn` (`always` | `create`; absent means `always`, there is no schema default) chooses when a credential is sent to Keycloak.

- `always` (what an absent field means, and the behaviour of every release before this field): the credential is sent on create **and on every
  update**, so the password in `valueSecretRef` is re-applied whenever the user is updated (rotation).
- `create`: the credential is sent **only when the user is created**. The update request drops it, so a password the user later
  changed (for example after a forced `UPDATE_PASSWORD`) is never reset by a later update of the `KeycloakUser`, whatever the Secret
  holds afterwards. Use it for a human's initial password. Changing `applyOn` on an existing user changes nothing in Keycloak by itself.

`temporary: true` is sent on create like any credential field, so Keycloak adds `UPDATE_PASSWORD`; `requiredActions` is create-only
as before. A new initial password for a user that already exists is a deliberate act outside this resource (reset it in Keycloak).

## `KeycloakRealm.emailTheme`

`spec.emailTheme` (string, optional) names the theme Keycloak uses for the emails it sends from the realm (set-password,
verify-email, forgot-password), the counterpart of `loginTheme`. It is handled exactly like `loginTheme`: sent on create
and on update, and compared at every poll, so a different value set in Keycloak is repaired. A CR that omits it declares
nothing about the field, so Keycloak's value is left alone. The theme must exist on the server (`keycloak` and `base` are
stock). Proof on kind with a real Keycloak: `tests/realm-email-theme/run.sh` (workflow `realm-email-theme`).

## Authentication & ACR fields

- `KeycloakRealm` carries OTP (`otpPolicy*`) and WebAuthn (`webAuthnPolicy*`) policy
  fields and top-level flow bindings (`browserFlow`, `directGrantFlow`).
- `KeycloakRequiredAction` toggles the built-in MFA actions (`CONFIGURE_TOTP`,
  `webauthn-register`).
- **ACR → LoA** is the standard `acr.loa.map` client attribute on
  `KeycloakClient.attributes` (set `default.acr.values` for the default level), so
  issued tokens carry the `acr` claim per level. See `samples/20-authentication-mfa.yaml`.

## `KeycloakUser.attributes` is create-only

`spec.attributes` (a map of attribute name to a list of strings, for example `department: [engineering]`) is sent when the user is
created and never again. It exists so a realm that stands in for an external identity provider can give its test users attributes that
a client mapper (`oidc-usermodel-attribute-mapper`) puts into a token claim or SAML attribute.

Why create-only and not reconciled: another owner writes user attributes (identity-lifecycle stamps one on the users it creates), and
Keycloak's `PUT /users/{id}` **replaces the whole attribute map** when the body carries an `attributes` field, while a PUT without the
field leaves every attribute alone (both measured in `tests/user-attributes`). A reconciled map would therefore erase the other
writer's attributes at every poll, and the update request cannot send only the declared keys. Rather than a merge that the update
cannot express, the field is simply not part of the update (the same mechanism as `enabled`, below). Consequences:

- an attribute set or changed outside this resource (the admin API) is never compared and never reverted, and survives every update of
  the `KeycloakUser` (asserted in CI);
- editing `spec.attributes` after create changes nothing in Keycloak; oasgen-provider 1.8.1 and later says so with `Ready=False`,
  reason `SpecChangeOutsideCompareScope`, until the edit is reverted. Change attributes of an existing user outside this resource.

**The realm must let the attribute exist.** Keycloak 26 keeps only the attributes its declarative user profile knows. Measured on a
realm with `unmanagedAttributePolicy` unset (the default, including `master`): an attribute that the profile does not declare is
silently dropped on create (the user is created, `attributes` stays empty, no error). Either declare the attribute in the realm's
profile (a `KeycloakUserProfile` entry in `attributes`, with `permissions` for the roles that may edit it, e.g. `edit: [admin]`), or
set `unmanagedAttributePolicy` to `ENABLED` (or `ADMIN_EDIT` / `ADMIN_VIEW`) to accept any attribute. A declared attribute is the
precise option; both stored the value in the measurement.

## `KeycloakUser.enabled` and `requiredActions` are create-only

`spec.enabled` is sent when the user is created and never again. Keycloak creates a user **disabled** when the create
body omits it, so declare `enabled: true` for an account that must be able to sign in. After create the controller does
not compare the field and does not send it, so another owner can change it: identity-lifecycle deactivates a leaver by
disabling the account through the admin API, and that stays in force across polls. Editing `spec.enabled` on the CR after
create changes nothing in Keycloak, and oasgen-provider 1.8.1 and later says so: the user reads `Ready=False` with reason
`SpecChangeOutsideCompareScope` naming the field until the edit is reverted (older releases ignore it silently). Disable or re-enable a user after create outside this resource. Every other field
(`firstName`, `lastName`, `email`, `emailVerified`, `credentials`) is still reconciled.

`spec.requiredActions` follows the same rule, so an initial-only action such as `UPDATE_PASSWORD` has a declarative shape:
it is sent on create, Keycloak removes it when the user completes it, and the controller does not put it back. Later
changes of the field on the CR are ignored (and reported the same way); to give an existing user a new required action, set it outside this resource.

This is a single manifest, so the two-step stopgap (create with `enabled: true`, wait for Ready, re-apply without the
field) is no longer needed: identity-lifecycle's leaver runbook can drop it once this ships.

How it works, with no custom code: the OAS asset declares the update request (`PUT /users/{id}`) as
`UserUpdateRepresentation`, the create body without `enabled` and `requiredActions`, so rest-dynamic-controller has no destination for the field
in an update. The RestDefinition sets `compareScope: updatable`, which narrows the drift comparison to the fields the update
body can express, so a field the update cannot send is not compared (comparing it would report drift every poll that no
update could fix). `hack/check-user-update-schema.py` (a lint gate) keeps `UserUpdateRepresentation` equal to
`UserRepresentation` minus those two fields. Informational only: from oasgen-provider 1.12.0 an update also sets the
`RequestBodyAddressable` condition to `False` naming them, and `UpdateBodyComplete` to `False`; neither is `Ready`.
Upgrading from a release where both fields were compared is safe for CRs already edited: oasgen records the applied value of each spec field in the `krateo.io/applied-spec-digest` annotation when it sends it (a CR without the annotation is baselined on its first observe), so an edit the old chart already applied is not read as a dropped one. The upgrade arm of the proof checks this.
Proof on kind with a real Keycloak: `tests/user-enabled/run.sh` (workflow `user-enabled-create-only`).

## `KeycloakClient.protocolMappers`

The list is a Kubernetes list-map keyed by `name` (`x-kubernetes-list-type: map`), and `name` is
required. Keycloak keeps mapper names unique per client and returns the mappers in its own order, so
the controller matches them by name, not by position (oasgen-provider >= 0.66.0).

Keycloak treats the list in a client PUT as authoritative (measured on 26.6.3):

| `spec.protocolMappers` | Keycloak after the update |
|---|---|
| present, with entries | exactly those mappers: a dropped one is deleted, a new one created, a changed one updated |
| `[]` | no mappers |
| absent | mappers left as they are (no opinion) |

Because a present list replaces the client's mappers, manage a client's mappers either inline here or
with `KeycloakProtocolMapper` objects, never both: an inline list deletes mappers created by the other
kind. Leave `protocolMappers` out to hand them to `KeycloakProtocolMapper`.

**Server-side apply and the empty list.** Under server-side apply a field manager that applies
`protocolMappers: []` to a list-map gives up its entries, and the API server then removes the field
(Kubernetes semantics, measured on 1.36: an atomic list keeps `[]`, a list-map does not). The CR ends
with no `protocolMappers`, which means "no opinion", so Keycloak keeps the mappers and the CR is
correctly Ready. To remove every mapper, write `[]` with an update or merge patch, which keeps it:
Helm upgrades (Krateo compositions included) do this, and `kubectl patch --type=merge` does too. Two
other SSA consequences: an entry also applied by a second field manager survives when one manager drops
it, and dropping one entry through Helm or SSA deletes that mapper in Keycloak (both measured).
