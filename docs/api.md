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
| `KeycloakGroup` | findby + CRUD on `…/groups/{id}` | `name` → UUID via findby |
| `KeycloakUser` | findby + CRUD on `…/users/{id}`; credentials from a Secret, a password as a plain value or a [ready-made hash](#keycloakuser-password-as-a-ready-made-hash) | `username` → UUID via findby |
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
| `KeycloakClientDefaultClientScope` | assign/unassign on `…/clients/{uuid}/default-client-scopes/{scopeId}`, delegated to RESTActions | natural key `realm` + `clientId` + `clientScope` (the human names; the UUIDs are resolved) |
| `KeycloakClientEnablement` | findby, GET, PUT on `…/clients` (0.17.0) | natural key `clientId` under `realm`; adopt-only: never created, never deleted; the update writes `enabled` only |
| `KeycloakClientFlowBinding` | bind/clear on `…/clients/{uuid}` (the one key of `authenticationFlowBindingOverrides`), delegated to RESTActions (0.19.0) | natural key `realm` + `clientId` + `type`; the flow is named by `flowAlias`, the UUIDs are resolved |
| `KeycloakRealmFlowBinding` | set/rebind one flow field of the realm (`PUT /admin/realms/{realm}` with that one field), delegated to RESTActions | natural key `realm` + `type` (`browser`, `directGrant`, `resetCredentials`); the flow is named by `flowAlias` |
| `KeycloakAuthenticationExecution` | delegated — see below | `(realm, flowAlias, provider \| alias)` |
| `KeycloakServiceAccountRoleMapping` | delegated — see below (0.8.0) | `(realm, clientId, roleClientId)` |
| `KeycloakUserRealmRoleMapping` | delegated — see below | `(realm, username)` |
| `KeycloakUserGroupMembership` | delegated — see below (0.23.0) | `(realm, username or accountId, group)` |
| `KeycloakSubGroup` | delegated — see below | `(realm, parent path, name)` |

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

**`KeycloakRealmFlowBinding`** binds one authentication flow, named by alias, to a realm as its `browser`, `directGrant` or
`resetCredentials` flow. It is a kind of its own because a realm cannot name a custom flow when it is created (the flow lives in the
realm and cannot exist before it, so Keycloak answers 500) and because a realm flow can only be rebound, never unbound.

| Situation | Behaviour |
|---|---|
| apply | `PUT /admin/realms/{realm}` with **only** that one field. Keycloak leaves every field absent from the body as it is, so nothing else of the realm is read or written |
| realm or flow missing | not Ready; `status.reason` and the conditions say which one (`realm <r> not found`, `authentication flow with alias <a> not found in realm <r>`); nothing is written; it converges by itself once both exist, so the realm, the flow, its steps and the binding can be applied together |
| `spec.waitFor` (optional) | a gate evaluated **before the binding is first made**: `executions: N` = the flow must have at least N steps and sub-flows (the whole tree, requirement not `DISABLED`), `configured: M` = at least M of them must have an authenticator config. Until then nothing is written, the conditions say that the update failed (`authentication flow X is not complete: 2 of 3 steps, 1 of 1 configured`, or only that a message was withheld, depending on the snowplow version) and the binding retries by itself. A flow that is already bound stays bound, also if a step is removed later (unbinding would be worse). Without `waitFor` the realm is bound as soon as the flow exists, which is before all its steps are created (each step is created `DISABLED` and gets its requirement and config afterwards), so every sign-in in that window runs through a half-built flow. Set `waitFor` whenever the flow is applied together with its steps on a realm that is in use. Measured with browser sign-ins over the login page (four in parallel) while the flow is switched: with `waitFor` no sign-in that begins after the switch fails; a sign-in that is in flight at the very moment of the switch (or of the unbinding) can fail, and its person sees the sign-in form again, to be filled in once more. Without `waitFor`, hundreds of sign-ins failed with a 400 on the login page until the steps existed. A binding whose `flowAlias` is changed to a flow that does not exist yet keeps the old flow bound and names the missing flow in `status.reason`; it switches by itself once the flow and its steps are there. The same field exists on `KeycloakClientFlowBinding` |
| drift | another flow set by hand is put back at the next poll |
| edit `flowAlias` | re-points the binding; `realm` and `type` are immutable |
| delete (policy `delete`) | the realm is bound to the built-in flow of that type (`browser`, `direct grant`, `reset credentials`) and only then is the finalizer released, so the flow can be deleted afterwards. If the realm holds a different flow by then it is left alone |
| delete (policy `orphan`) | nothing changes |

One writer per key: do not name the same flow in `KeycloakRealm.spec.browserFlow`, `directGrantFlow` or `resetCredentialsFlow` for a realm that
has a `KeycloakRealmFlowBinding` of that type, and use one binding per realm and type: two bindings (or a binding and a `KeycloakRealm`) naming different flows for the same field overwrite each other at each poll, and the guard that the client binding has against a `KeycloakClient` does not exist for realms.

Two objects that write the same realm at the same moment can overwrite each other in Keycloak: it writes the whole realm, so the change that is stored last can bring back the other one's old value. While the objects exist, the next poll repairs it. When deleting several bindings of a realm, delete them one after the other and check the realm's flows afterwards: after a delete nobody repairs it, because the object is gone.

**One owner per slot (both flow bindings).** The slot of a `KeycloakRealmFlowBinding` is (realm, type); the slot of a
`KeycloakClientFlowBinding` is (realm, clientId, type). The owner of a slot is the holder of a claim: a `coordination.k8s.io` Lease in the release
namespace. Its name is a fixed-length checksum of the slot plus a prefix of the Keycloak address, so any realm or client id works however long; the full slot is in an annotation that is compared on every read, and a claim that names another slot is reported and left alone. A binding creates the claim (a 409 means it is held; held by itself counts as success) and
reads it back; only the holder writes. The others write nothing, are not Ready, and `status.reason` and the conditions name the holder. A claim is
taken over only when its holder is really gone (a read of the holder by namespace and name answers 404 or another uid; "being deleted" is not gone);
any other error writes nothing. The claim keeps `bound` (the last flow confirmed written) and `next` (the intention, written BEFORE the write to
Keycloak). Deleting the holder rebinds when Keycloak holds `bound` or `next` (so an edit of `flowAlias` followed by a delete cannot leave the earlier
flow bound), and never leaves the built-in flow while a successor exists: the successor with the same alias finds the field as it is, one with another
alias gets its flow bound if that flow exists and is complete (otherwise the built-in flow is bound). The successor is confirmed first by a read of that binding by namespace and name (found, the same uid, not being deleted, the same slot); if it
cannot be confirmed it counts as no successor, and its own next poll claims the slot. Every read of the claim, the holder, the list and the successor
carries an `owner` query of the reading binding's uid (the holder and own reads also the claim's resourceVersion), so only runs that saw the same claim share one request. A holder that is not found counts as gone only if this binding itself can be read by name in the same answer (a 404 can also mean that the API version is not served for a moment); otherwise nothing is taken over. The claim is then handed to the successor or
deleted (with uid and resourceVersion as preconditions). Deleting a non-holder writes nothing. If the claim cannot be read, nothing is written and a
delete waits. A binding made before the claim existed creates it at its next reconcile. `waitFor` holds back only the FIRST binding of an alias (not
the alias in `bound` or `next`): a flow this binding bound before is repaired whatever the flow looks like now. The controller needs get, create, update and
delete on leases of the release namespace and get/list of its own kind (the chart creates both, bound to that controller's identity only). Whoever can write leases in the release namespace can change owners, so keep that right to the controller. A list that comes back cut (a continue token), a holder that cannot be read, or a claim without a holder name is treated as unreadable: nothing is written. A binding being deleted while its holder is being deleted too waits for the holder.
Before upgrading from a version that had no claim, tidy up bindings that share a slot (list them with `kubectl get keycloakrealmflowbindings -A -o json | jq -r '.items | group_by([.spec.realm,.spec.type]) | .[] | select(length>1) | map(.metadata.namespace+"/"+.metadata.name) | join(" ")'`; for client bindings group by `[.spec.realm,.spec.clientId,.spec.type]` on `keycloakclientflowbindings`).
A write under way when the controller dies is repaired by the next poll. Two clusters managing the same realm are not covered. If somebody removes the finalizer of a binding by hand while its deletion is running, the protection does not hold (the claim may then be left with a holder that is gone; the next binding of the slot takes it over).

Known limit: two objects of different kinds that write the same realm at the same moment (for example the bindings of two different types, or a
binding and a `KeycloakRealm`) can still overwrite each other's field in Keycloak, issue 164. While they exist the next poll repairs it; after a delete nobody
does. When deleting several bindings of a realm, delete them one after the other and check the realm's flows.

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
`authentication/executions` API is create-then-mutate (`priority` honored at create; `requirement`
and, from Keycloak 25.0.0, `priority` by a flow-scoped PUT), so the four lifecycle verbs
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
- **update** — requirement mismatch, priority mismatch (one PUT of the entry with the new priority, which needs Keycloak 25.0.0 or later; the flow is read again and, if the
  priority is not the declared one, `status.reason` says so and nothing is deleted), or a declared-but-missing authenticator config.
- **delete** — plus a finalizer-verified `GET …/executions/{executionId}` that must
  404 before the finalizer is released.

**A step's config is written before the step is switched on.** Keycloak creates a step `DISABLED`. For a step that declares `spec.config` the update writes the config
first and switches the requirement on only when Keycloak shows a config on the step (the flow is read again in the same pass for this). Until then the requirement stays
as it is, `status.reason` says that the config is not on the step yet, and the object retries by itself. A step that is already on is never switched off by this: if
its config is missing, only the config is put back. Without `spec.config` nothing changes.

**Adding a sub-flow to a flow people already sign in through.** The steps of a sub-flow are separate objects, written one after the other, and a half-built
sub-flow that is already on can refuse people. With `spec.waitFor` (`executions: N`, `configured: M`; sub-flows only) it stays `DISABLED`, as Keycloak creates
it, until it holds N steps (at any depth, requirement not `DISABLED`), M of them with an authenticator config. `status.steps` and `status.stepsConfigured` hold the
same two numbers as they are now (sub-flows only), and it is switched on by itself once both are reached. A sub-flow that is already on is never switched off by the gate.

**Which entry an object is.** A flow can hold several steps of one kind (two `conditional-user-attribute` steps in one sub-flow, say), so an
object is not found by its provider alone. For a step, in this order: (1) the entry whose id is in the object's `status.id`, if it is a
step of this flow with this provider and the object is its owner (when several objects carry one id, the oldest by `creationTimestamp`, then
namespace, then name, is); (2) else an entry nobody owns with this provider and the object's `spec.priority` (two of them: the lower index
is taken, the other is only named in the message and never deleted); (3) else the only entry nobody owns, when no other object has this provider in
this flow; (4) else the step is created. So give every object of one provider in one flow its own `spec.priority`. Only objects with the same
`configurationRef`, realm and `flowAlias` count, whichever namespace they live in. An entry that carries another object's id is never taken,
changed or deleted by this one. Another object of the same configuration that declares or holds the same provider and priority makes the object
refuse to create the step or to move its priority: `status.reason` names it, the object is not Ready, and the step is created, or moved, as soon as the priority is free (nothing raises: the text of a raised error does not reach the user, and a failed create would leave the object unable to tell whether the step exists). A sub-flow is still found by its display name.
The other objects are read through the Kubernetes API (cluster-wide `list` of this kind, which the chart grants the controller with
`executionIdentity`, as for `KeycloakClientFlowBinding`); if that list fails or is refused the observe raises (only that: the text is not shown, the cause is in the controller's log), nothing is written, and a
delete waits. A step made by hand that no object stands for is left alone.
A step object that declares no `spec.priority` while another object has the same provider in the flow (and has no entry of its own yet) gets `status.reason` "set spec.priority on both" and creates nothing. A Keycloak before 25.0.0 does not report the priority of a step in the listing and ignores it at create, so two steps of
one provider cannot be told apart there: the second object gets a `status.reason` and creates nothing (a single step per provider is unaffected).
**Swapping the priorities of two steps** (10 and 20 to 20 and 10) is refused for both, `status.reason` names the other; go through a third value (10 to 30, 20 to 10, 30 to 20).
**Condition before the upgrade.** The controller's authn user (`keycloakauthenticationexecutions-<resourceGroup>-v1alpha1`) must be allowed to `list`
`keycloakauthenticationexecutions` of the resource group, cluster-wide. The chart grants it while `executionIdentity.enabled` is not `false`; with it switched
off, give the user that right yourself before the upgrade. Without it every step object (not sub-flows) is held until the right exists: the observe raises, nothing is written to Keycloak, and a delete waits.
Going back: 0.33.0 and 0.32.1 can be applied; 0.32.0 and older are refused by Helm (the status fields of a RestDefinition can only be appended, and `reason` was added in 0.32.1). With these versions keep to one step of each kind per flow: take the second one out before you go back. Flows with one step of each kind need nothing.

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

- **Identifiers:** `realm`, `username`, `group` (`accountId` can stand in for `username`, see below). The username is matched exactly and case-insensitively (Keycloak stores it in lower case).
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
- **`expectedUserId` (optional) guards against a name that now belongs to somebody else.** The user is found by NAME; if its account was deleted and the name taken again, the membership would otherwise be joined to the stranger, and a delete would remove the stranger's own membership. With `spec.expectedUserId` set, an account found under the name with any other id is a **mismatch**: `status.member` is `false` with `status.reason` `user id mismatch in realm <realm>: <username>` (the ids are not in it), the apply sends no `PUT`, and the delete sends no `DELETE` and verifies nothing, so the object goes and the stranger's membership stays. No account under the name is `user not found`, as before. The rule is written once (`keycloak-config-kog.membershipUser` in `_helpers.tpl`) and every stage that picks the user uses it. Unset, the stages behave as before. The field is immutable once set (`self == oldSelf`) and cannot be added to or removed from an existing object (a rule on the spec).
- **Memberships can be bound to an account id (`accountId`, optional, instead of `username`).** Exactly one of `username` and `accountId` is set (a CEL rule in the CRD, so `username` is no longer in `required`). With `accountId` the person is found **by the id of the account** (`GET /admin/realms/{realm}/users/{id}`, the id escaped as one path segment), whatever the account is called and also after it is renamed; no lookup by name happens, and a `username` that rest-dynamic-controller copies from the status into the request is ignored. `status.userId` is the id found and `status.username` the name the account has now (it is an identifier of the RestDefinition, which are immutable in oasgen-provider, so it stays one; for an `accountId` object it is written by the observe and is never an input). `accountId` is 1 to 255 characters, immutable, not allowed together with `expectedUserId` (which stays allowed only with `username`), and neither `username`, `accountId` nor `expectedUserId` can be added to or removed from an existing object. An id nobody has (`404`) is like a user that does not exist yet: `status.member=false`, `status.reason` is `user not found in realm <realm>: account id <id>`, nothing fails, and it converges once an account has that id. An answer that is not a clear `404` is never read as "absent": any other failure raises (the observe fails, a delete holds its finalizer), and so does an answer that is not one object carrying exactly the asked id. An object without `accountId` sends the same requests and composes the same status and messages as before.
- **Going back to a chart older than the one that added `accountId`.** The older chart does not know the field (its CRD requires `username` and has no `accountId`), so it cannot serve an object that carries `accountId`. Memberships by `username` are not affected in either direction, and a chart change never removes anybody from a group. The supported order is: **replace the objects that carry `accountId` by objects that carry the `username` first**, and only then go back. Put `krateo.io/deletion-policy: orphan` on the old object before deleting it: the delete then does not leave the group, so the person is never out of it, and the replacement finds the membership already there. Without the annotation the delete leaves the group and the replacement joins again, so the person is out of the group for a moment; the upgrade leg of `user-group-membership` measures that time (`WAYBACK-MEASURE plain order`; 7 s and 11 s in two runs). An `accountId` object that is left in place stays a member while nothing changes: in the `user-group-membership` upgrade leg (published 0.31.0, then forward again) the person stayed in the group in both directions and the object stayed Ready. But the older chart's CRD does not know the field and prunes it from the object once the older controller writes it, so the object ends with neither `username` nor `accountId`. A change of its `spec` is then refused by the exactly-one rule of this chart; replace such an object (the orphan order above) instead of editing it. Deleting it works: in the upgrade leg (Kubernetes v1.37.0) the delete finished, the finalizer was released and the person LEFT the group, so use the orphan order above if the person has to stay. On that cluster a label edit of such an object was accepted with a warning ("spec: Invalid value: exactly one of username and accountId must be set"), while a change of its `spec` was refused: the API server only warns about, and does not refuse, an update that leaves the checked part of the object untouched. Not measured: clusters without that behaviour (CRD validation ratcheting; the Kubernetes documentation names it stable since 1.33 and, before that, behind a feature gate); there even the removal of the finalizer could be refused by the rule, so replace such objects BEFORE going back.
- **Status fields:** `member`, `userId`, `groupId`, `reason` (and `username`, the name the account has now, for an object that uses `accountId`).
- **Bounds.** The membership test reads all the groups of the user in one call (`GET /users/{id}/groups`), without paging.
- **Namespace allowlist.** The `admission` ValidatingAdmissionPolicy matches the whole `resourceGroup`, so this kind is covered with no further wiring.

Same deployment requirements as `KeycloakServiceAccountRoleMapping` (Snowplow + authn wired into the rest-dynamic-controller
deployment, the Endpoint Secret, and the controller identity the chart renders).

## KeycloakSubGroup — the delegated contract

One **subgroup** of a realm group, at any depth, identified by `realm` + the full path of its **parent** + its `name` (its own path is
`parent + "/" + name`). `KeycloakGroup` stays as it is and only creates **top-level** groups; Keycloak creates a child with
`POST /groups/{parentId}/children`, addressed by the parent's UUID, so the verbs are delegated to Snowplow `RESTAction`s
(`rd-subgroup.yaml` + `restactions-subgroup.yaml`) that resolve the parent and the child by path with `GET /group-by-path/<path>`
(spliced with snowplow's `segments()`, so snowplow 1.12.66 or later). Same shape as `KeycloakUserGroupMembership`: no `get` verb.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakSubGroup
metadata:
  name: tenants-team-a
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: master
  parent: /tenants
  name: team-a
  attributes:
    tier:
    - gold
```

- **Design choice.** A new kind, not a `parent` field on `KeycloakGroup`: `KeycloakGroup` keeps its CRD, its verbs and its CRs byte for
  byte (no schema change that could alter an existing object), and the delegated shape is the one this repo already uses for resources
  Keycloak addresses by UUID. The only chart addition is the `restDefinitions.subgroup` key.
- **Identifiers:** `realm`, `parent`, `name`. `parent` is a full path (`/tenants`, `/tenants/team-a` for a depth-3 subgroup): a leading slash, non-empty
  segments, no trailing slash, no `.` or `..` segment (CRD pattern `^(/([^/.][^/]*|\.[^/.][^/]*|\.\.[^/]+))+$`). `name` is one segment.
- **Create** under an existing parent (`POST /groups/{parentId}/children` with the name and `spec.attributes`). The parent may be a `KeycloakGroup`, another
  `KeycloakSubGroup` or a group made by hand.
- **Adopt.** A subgroup that already exists at that path (made by hand) is the one the CR manages: it becomes Ready with the same id, nothing is
  duplicated and nothing is written unless `spec.attributes` declares a key that differs.
- **Update** owns only the attribute KEYS listed in `spec.attributes`: a key changed by hand is written back, the group's other attributes are kept (the
  update merges the declared keys into what the group holds, because Keycloak's group `PUT` replaces the whole attribute map), and its role mappings,
  members and children are never read nor changed. `parent` and `name` are **immutable** (CEL `self == oldSelf`, refused at admission): a rename or a move
  would create a second group and leave the first in place, so delete the CR and create another. `realm` is create-only like the other delegated kinds.
- **Delete** removes exactly that subgroup (`DELETE /groups/{id}`, then it re-reads the path and holds the finalizer until it is gone). Keycloak deletes a
  group together with its subtree: the subgroup's own children disappear with it, its members stay users and only lose the membership, its role mappings
  go with it. The parent and the siblings are untouched. `krateo.io/deletion-policy: orphan` (handled by the controller, as for every kind) leaves the
  group in Keycloak.
- **A missing parent** is waited for: the CR is not Ready, nothing is created, the controller does not restart, `status.reason` says
  `parent group not found in realm <realm>: <parent>`, and it converges once the parent exists.
- **Declaring a child and its parent together** (what one helm release does) works but is not instant: the child's first apply finds no parent and is a no-op, and the controller applies it again only at its next resync (rest-dynamic-controller's resync interval, a few minutes by default; 60 to 165 seconds measured in CI) or a watch event, and only then creates the group. Until then `status.found` is false. `Ready` is reliable from oasgen-provider 1.16.0 (verified on 1.16.0 and 1.17.0: no `Ready=True` while `found` is not true). On <= 1.15.0 the controller can show `Ready=True` for a moment right after that no-op apply (oasgen#1282), so there a caller that needs the group must check `status.found` (or Keycloak), not only `Ready`.
- **Drift** (deleted by hand, a declared attribute changed) is repaired by the next reconcile with no change to the CR.
- **Status fields:** `found`, `id`, `parentId`, `attributesInSync`, `reason`.
- **No sibling limit.** The apply decides create versus adopt by searching the parent's children by exact name (`GET /groups/{parentId}/children?exact=true&search=<name>`, which Keycloak 26.6.3 and 26.8.3 both take: `GroupResource.getSubGroups`), so it does not depend on how many siblings there are. A read by path is not used there because a stage that answers 404 does not let the stages that depend on it run (measured in CI).
- **Namespace allowlist.** The `admission` ValidatingAdmissionPolicy matches the whole `resourceGroup`, so this kind is covered with no further wiring.

Same deployment requirements as `KeycloakUserGroupMembership` (Snowplow + authn wired into the rest-dynamic-controller deployment, the Endpoint Secret,
and the controller identity the chart renders).

## `KeycloakUser` `credentials[].applyOn`

`spec.credentials[].applyOn` (`always` | `create`; absent means `always`, there is no schema default) chooses when a credential is sent to Keycloak.

- `always` (what an absent field means, and the behaviour of every release before this field): the credential is sent on create **and on every
  update**, so the password in `valueSecretRef` is re-applied whenever the user is updated (rotation).
- `create`: the credential is sent **only when the user is created**. The update request drops it, so a password the user later
  changed (for example after a forced `UPDATE_PASSWORD`) is never reset by a later update of the `KeycloakUser`, whatever the Secret
  holds afterwards. Use it for a human's initial password. Changing `applyOn` on an existing user changes nothing in Keycloak by itself.

`temporary: true` is sent on create like any credential field, so Keycloak adds `UPDATE_PASSWORD`; `requiredActions` is create-only
as before. A new initial password for a user that already exists is a deliberate act outside this resource (reset it in Keycloak).

### Passwords taken from one Secret

Several `KeycloakUser` objects can take their password from keys of one Secret (`credentials[].valueSecretRef`, one key each).
Measured on Keycloak 26.8.3 with KOG 0.32.0 and 0.28.0 (0.28.0 twice: moved from 0.32.0 in place, and installed fresh; two users of a realm, one Secret with a key each, a person's own password set in Keycloak, then the Secret written):

- **Any write to the Secret counts for every user that reads it** (oasgen-provider up to 1.21; from 1.22.0 on only a changed value does), also a write that touches only another key, or only a label: the Secret's `resourceVersion`
  changes and, with `applyOn: always` (also what an absent field means), the controller sends the password of each of those users again. Writing nothing sends nothing
  (5 minutes without a write: no request to Keycloak; measured on 0.32.0).
- **Without a password history** the password in the Secret is accepted again and **overwrites the one the person set**. The person's own password stopped working
  and the Secret's worked: first seen between 30 and 91 seconds after the write to the Secret (three runs), and between 61 and 152 seconds after a write of only a label (two runs,
  one on each release). The controller looks at intervals and the samples are 30 seconds apart, so these are ranges and not speeds of a release. The users stay Ready and Synced
  throughout: nothing says it happened. The credential's creation date changes for every user that reads the Secret, also for the
  ones whose password did not change.
- **Deleting the Secret and creating it again with the same values** sends the passwords again as well (the credential's creation date changed, about 8 seconds after the
  new Secret).
- **With a password history in the realm** (`passwordPolicy` with `passwordHistory(5)`) Keycloak refuses the same password again: HTTP 400, "Invalid password: must not be equal to any of
  last 5 passwords". The `KeycloakUser` objects are Ready=False with reason `ResourceNotUpToDate` and Synced=False (`update failed: unexpected status: 400`), for every user that reads
  the Secret, also those whose password is the one Keycloak already holds. The person's own password keeps working and the Secret's does not. Leaving the Secret alone does not repair it: the failed update is repeated.
  What helps is `applyOn: create` on the credential (measured below), or a value in the Secret that the history does not hold (not measured). Same on 0.28.0 and 0.32.0, also after a write of only a label (Ready=False first seen between 61 and 92 seconds after it on 0.28.0).

What to do:

- For people, set `applyOn: create` on the credential: the password is sent only when the user is created. Measured with the same steps (no history in the realm): after the write to the Secret the user stays
  Ready and Synced, the person's own password keeps working, the credential is not touched (id and creation date unchanged; the user itself is still updated, without the credential).
  A later change of the key in the Secret does not reach Keycloak either (the new value does not sign in): a new password for an existing person is set in Keycloak.
  It also holds for a user that exists already: with `applyOn: create` added to the object after the person had changed the password (0.28.0), adding it changed nothing for the password
  (304 seconds observed, the user is updated once without the credential), and a write to the Secret afterwards left the person's own password alone (304 seconds, credential id and creation date unchanged),
  without and with `passwordHistory(5)`. The user without `applyOn` in the same realm had its credential sent again, or went Ready=False with the history.
- For a technical account whose password must follow the Secret (a rotation), give each account its own Secret, so that a write for one account does not reach the others (not measured: a rotation to a value the history does not hold).

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: alice
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: demo
  username: alice
  credentials:
    - type: password
      temporary: true
      applyOn: create          # a later write to the Secret never resets what alice chose
      valueSecretRef:
        name: initial-passwords   # a Secret in the namespace of the KeycloakUser
        key: alice
```

## `KeycloakUser` password as a ready-made hash

A password can be set as a ready-made hash from a Secret. A `type: password` credential takes **exactly one** of

- `valueSecretRef`: the Secret key holds the plain password (unchanged), or
- `secretDataSecretRef` with `credentialData`: the Secret key holds the hash and its salt, `credentialData` says how it was made.

`applyOn` and `temporary` mean the same for both. The object carries only the reference and the public parameters.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: alice-password-hash
stringData:
  password: '{"value":"<the hash, Base64 with padding>","salt":"<the salt, Base64>"}'
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: alice
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: demo
  username: alice
  enabled: true
  credentials:
    - type: password
      secretDataSecretRef:
        name: alice-password-hash   # a Secret in the namespace of the KeycloakUser
        key: password
      credentialData: '{"hashIterations":5,"algorithm":"argon2","algorithmData":{"type":["id"],"version":["1.3"],"hashLength":["32"],"memory":["7168"],"parallelism":["1"]}}'
```

The two texts, in Keycloak's own form:

| Algorithm | Secret key (`secretData`) | `credentialData` |
|---|---|---|
| argon2id | `{"value":"<32 bytes in Base64>","salt":"<16 bytes in Base64>"}` | `{"hashIterations":5,"algorithm":"argon2","algorithmData":{"type":["id"],"version":["1.3"],"hashLength":["32"],"memory":["7168"],"parallelism":["1"]}}` |
| PBKDF2 with SHA-512 | `{"value":"<64 bytes in Base64>","salt":"<16 bytes in Base64>"}` | `{"hashIterations":210000,"algorithm":"pbkdf2-sha512","algorithmData":{}}` |

`memory` is in KiB, `hashIterations` is argon2's time cost, and every entry of `algorithmData` is a list with one **text**. `pbkdf2-sha256` and `pbkdf2` are
accepted as well. This is not the `$argon2id$v=19$…` form that many tools print: take the salt and the hash out of it and add the missing `=` at the end.
An example that is no real password (the word `example`, salt `0123456789abcdef`, PBKDF2 with SHA-512):

```bash
python3 -c 'import base64, hashlib; print(base64.b64encode(hashlib.pbkdf2_hmac("sha512", b"example", b"0123456789abcdef", 210000, 64)).decode())'
```

`hack/make-password-hash.py` makes both texts for a password it asks for.

**What is refused.** Keycloak stores a hash as it is given and answers 204 even when nobody can sign in with it, so the chart checks it first:

- both references or neither, a hash without `credentialData`, or a hash next to an inline `value`: the API server refuses the object;
- a Secret key that holds no JSON object, no usable `value` or `salt`, an algorithm Keycloak does not have, `hashIterations` that is no whole number, or
  an argon2 parameter that is missing: the object is `Synced=False` with a message that names the field and never quotes it, nothing is sent, and the password
  the person has stays as it is. Look at `Synced`: `Ready` can stay `True` from before. A new object is `Ready=False` and nobody is created;
- a Secret or a key that does not exist: the same, and the message names it;
- an empty Secret key, also for a plain value in `valueSecretRef`: the same. Keycloak would take it for a credential without a hash.

A hash that is well-formed but belongs to another password, or was made with other parameters than `credentialData` says, can't be recognised: sign in once to check.

**What to know** (measured on Keycloak 26.8.3 with oasgen-provider 1.18.0 and 1.26.0):

- Keycloak cannot check a hash against the realm's password policy: with `length(60)` the hash of a shorter password was accepted and signed in, where the plain
  value was refused. That is up to whoever makes the hash.
- With `applyOn: always` every update of the object sends the hash again, as it does a plain value. Nothing is sent while neither the object nor the Secret changes. Keycloak
  accepts the same hash each time, also with a password history of 3 (the plain value is refused there with HTTP 400), and the password's date changes each time.
  If the person has chosen another password since, an update replaces it. With `applyOn: create` four updates and a changed Secret left the password alone.
- Keycloak can make the hash again at the first sign-in, when it was made with another algorithm than the realm's: a `pbkdf2-sha512` hash became an `argon2` one. The password stays
  the same and nothing is sent because of it.
- From a plain value to a hash, to another hash and back, each under a new Secret name: the new password signed in after 5 to 6 seconds and the old one no longer did.

**When a changed Secret reaches Keycloak** (a plain value and a hash alike, `applyOn: always`). The controller notes in the object's `status` which Secrets it
sent last, and looks at each poll:

- the object has that note: a changed Secret is noticed and sent at the next poll, by default within 3 minutes (measured: 41 and 61 seconds). With oasgen-provider up to 1.21
  every write to the Secret counts, also one of only a label (measured on 1.18.0: sent once more); from 1.22.0 on only a changed value does (measured on 1.26.0: nothing sent);
- the object has no note yet: it was just made for a person who exists in Keycloak already, or was deleted with `krateo.io/deletion-policy: orphan` and made
  again. The controller then takes the Secret as it is **now** for known and sends nothing, so the person keeps the
  password Keycloak holds, even if the Secret changed in between. The next change of the object or of the Secret sends it. Moving oasgen-provider from below 1.22.0 to 1.22.0
  or later renews the note in the same way once.

To be sure that a password is sent, change the object, for example by naming a new Secret.

**Going back to 0.37.0** (measured with both versions of oasgen-provider). Nobody's password changes, and everybody can still sign in. Objects with a plain value work as
before. Objects with a hash need a look:

- left alone, they stay Ready;
- changed, they are `Synced=False` (`…valueSecretRef.name" not found on the custom resource`) and nothing of the change is sent. This goes for `applyOn: create` too;
- a new object with a hash creates nobody;
- deleting works, and with a plain value (`valueSecretRef`) the object works again. With `applyOn: create` that leaves the password alone.

Coming forward again, the waiting changes and new people are sent without further steps.

## `KeycloakRealm.emailTheme`

`spec.emailTheme` (string, optional) names the theme Keycloak uses for the emails it sends from the realm (set-password,
verify-email, forgot-password), the counterpart of `loginTheme`. It is handled exactly like `loginTheme`: sent on create
and on update, and compared at every poll, so a different value set in Keycloak is repaired. A CR that omits it declares
nothing about the field, so Keycloak's value is left alone. The theme must exist on the server (`keycloak` and `base` are
stock). Proof on kind with a real Keycloak: `tests/realm-theme/run.sh` with `THEME_FIELD=emailTheme` (workflow `realm-theme`).

## `KeycloakRealm.accountTheme`

`spec.accountTheme` (string, optional) names the theme of the account console, the page where a user of the realm manages
their own account. It is handled exactly like `loginTheme` and `emailTheme`: sent on create and on update, and compared at
every poll, so a different value set in Keycloak is repaired. A CR that omits it declares nothing about the field, so
Keycloak's value is left alone. The theme must exist on the server (`keycloak.v3` and `base` are stock). Proof on kind with
a real Keycloak: `tests/realm-theme/run.sh` with `THEME_FIELD=accountTheme` (workflow `realm-theme`).

## Flow binding: `KeycloakIdentityProvider.postBrokerLoginFlowAlias`

An optional string holding the **alias** of an authentication flow (a `KeycloakAuthenticationFlow` or a built-in one): the flow that runs after every
sign-in through the identity provider (`firstBrokerLoginFlowAlias` is the one that runs on the first). A CR that omits it sends nothing for it.
Measured by `tests/auth-flow-bindings/run.sh` (workflow `auth-flow-bindings`) on a real Keycloak, 26.8.3 among them; the Keycloak source
at that tag agrees with every line below.

| | `postBrokerLoginFlowAlias` |
|---|---|
| set, change | applied by an update, compared at every poll |
| changed in Keycloak | repaired back to the CR |
| removed in Keycloak | put back by the next poll (the field is declared in `requirePresentFields`, so an absent value is drift) |
| the CR no longer names it | **the flow is removed** by the update the change of the CR causes |
| `""` | removes the flow |
| any other update, field omitted | the flow is removed: Keycloak reads an absent alias on a provider update as "no flow" |
| set by hand, CR never names it | left alone **until the provider is next updated** (any field), which removes it |
| an alias that does not exist | not applied, Keycloak keeps what it had; the CR shows `Ready=False (ResourceNotUpToDate)` "field ...: values differ (drift check n of 5 ...)" and `Synced=False (ReconcileError)` "update failed: unexpected status: 500" |

- **Order for taking a flow away.** Keycloak refuses to delete a flow that a provider (first or post broker) or a realm still uses, and
  the `KeycloakAuthenticationFlow` stays `Deleting` with `delete failed: ... unexpected status: 500` and retries on its own. So: first take the flow off the provider
  (`""` or remove the field), then delete the flow. Nothing is ever left pointing at a deleted flow.
- **A provider's flow is exactly what its CR names whenever an update is sent.** Any provider update that omits the flow (any other field of the provider
  changed, by the CR or by the controller repairing drift) removes a flow someone set by hand. Name the flow in the CR rather than setting it by hand.

## `KeycloakRealm.editUsernameAllowed`

`spec.editUsernameAllowed` (boolean, optional) is Keycloak's "Edit username" realm setting: whether a user may change their own username. It is
handled like `loginTheme`: sent on create and on update, and compared at every poll, so a value changed in the console is put back at the next
poll. A CR that omits it declares nothing about the field, so Keycloak's value is left alone; `false` is a declaration (usernames are not
editable), not an omission. A new realm holds `false` in Keycloak. Proof on kind with a real Keycloak: `tests/realm-theme/run.sh` with
`THEME_FIELD=editUsernameAllowed FIELD_TYPE=boolean` (workflow `realm-theme`).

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
