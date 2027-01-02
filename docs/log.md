---
type: Log
title: keycloak-config-kog — log
description: Curated chronological history of keycloak-config-kog — notable changes, validation milestones and design decisions, not a generated changelog.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
tags: [log, history, keycloak]
timestamp: 2026-08-11T00:00:00Z
---

# Log

Curated history; release notes live in GitHub Releases.

## 0.40.0 — The chart's queries can be placed in a namespace of their own

The chart's queries can be placed in a namespace of their own. `snowplow.restActionsNamespace` (new, empty by default = the release namespace) names it. The RESTActions of every delegated kind, the references to them and the Roles for `get` on them go there together, each Role bound to its own controller's identity; the endpoint Secret stays in the release namespace. The namespace must exist before the value is set. Empty, the rendered objects are those of 0.39.0. `hack/check-restactions-namespace.py` finds a RESTAction or a reference that is left behind. See `configuration.md`.

**Way back.** Take the value out first and check that it is out, then go back to 0.39.0: the RESTActions are made in the release namespace again. A chart before 0.40.0 ignores the value without refusing it. How to see that a move is done, there and back: count the RESTActions in both namespaces (`configuration.md`).

## 0.39.0 — External Secrets gets access to just the accounts the chart uses

The chart can give External Secrets access to just the one account it uses: `auth.externalSecret.controllerServiceAccount` (new, off by default) names the controller's service account, which may then create a token for the account of each SecretStore this chart makes, by name, and for no other. For an External Secrets installed with `rbac.serviceAccountTokenCreate: false`; set it before that is switched off. Without a name the rendered objects are those of 0.38.0.

**Way back.** To 0.38.0 in one step where External Secrets may create tokens for every account; otherwise switch that on again first.

## 0.38.0 — KeycloakUser: a password can be set as a ready-made hash from a Secret

**What.** A `type: password` credential takes either `valueSecretRef` (the plain value, unchanged) or `secretDataSecretRef` with `credentialData` (a hash made elsewhere, in Keycloak's form). Each mapping runs only when its own reference is there; both or neither is refused by the API server, and a hash that cannot work is refused before anything is sent, because Keycloak stores it unchecked. An empty Secret key is refused as well, also for a plain value. `hack/make-password-hash.py` makes the two texts. See `api.md`.

**Objects that exist.** Nothing to do, unless a password Secret is empty: that is refused now. With a plain value the create and update requests are the same (`hack/check-password-hash.py`; live: `tests/password-hash`). `inBody` and `inCustomResource` of the plain value's mapping must stay as they are: they are part of the recorded digest of each user's Secrets. An object with an inline `value` and no reference, which always failed, is sent now: remove the `value` and name a Secret.

**Way back.** To 0.37.0 without steps for plain values. An object with a hash keeps its person and password there, but a change of it is not sent until the chart is forward again or the object names a plain value. See `api.md`.

## 0.37.0 — Installations can limit who may add people to chosen groups

`admission.membershipWriters` (new, off by default): each writer has a list of the groups it may put people into, through the membership kind or a new user's `spec.groups`. `mode: report` warns and records, `mode: refuse` refuses. Objects that exist stay valid. See `configuration.md`.

## 0.36.1 — Text fields are checked and quoted

Text fields are checked and quoted: names, namespaces, kinds, Secret keys and the API group have a pattern and a maximum length in `values.schema.json`, and the templates quote them; `keycloak.baseUrl` must be an address on one line. The rendered objects are unchanged. `auth.externalSecret.clientId` is form-encoded in the token request: write the client id as it is in Keycloak, not already encoded.

## 0.36.0 — KeycloakClientProfiles: client-uri-fields takes every client URI field

`client-uri-fields` accepts every client URI field Keycloak 26.8 knows.

## 0.35.0 — A group that was deleted in Keycloak is created again

**What.** The create (`POST /groups`) has its own schema, `GroupCreateRepresentation`: the same properties as `GroupRepresentation` without `id`. Keycloak gives a new group its id, so the create body carries none. The update and the reads keep `GroupRepresentation`. `status.id` is still in the CRD and is filled with the id of the group that exists. The CRDs of every kind and the status fields of every RestDefinition are unchanged. `hack/check-group-create-body.py` (`--selftest` is its red control) keeps the two schemas in step.

**A group made again is a new group.** It has a new id, and Keycloak does not give it the members of the deleted one. Memberships that a `KeycloakUserGroupMembership` declares are put back at its next pass; the others have to be added again.

**Upgrade and way back.** Nothing to do: a group that exists keeps its id, in both directions (`tests/group-recreate`, also the way back to 0.34.0). Do not delete a group by hand in Keycloak while an older version runs.

**Other kinds.** Their create bodies are unchanged. `tests/group-recreate` deletes an object of each of them in Keycloak and checks what comes back.

## 0.34.0 — KeycloakAuthenticationExecution: executions of one kind in the same flow are told apart, and a step's config is written before the step is switched on

**Why.** A flow can hold several executions of one provider, for example two `conditional-user-attribute` steps in one sub-flow. Executions of one kind in the same flow are told apart.

**What.** The entry an object is has one rule, written once (`executionKey`, `_helpers.tpl`) and used by the observe, create, update and delete stages: the entry whose id is in `status.id` (the oldest object is the owner when several carry one id), else an unowned entry with the object's provider and `spec.priority` (the lowest index, the other is only named), else the only unowned entry when no other object has this provider in this flow, else it is created. Another object of the same configuration that holds the provider and priority makes the object refuse, naming it. The other objects, and this one by its uid, are read through the Kubernetes API (cluster-wide `list` of the kind, granted to the controller by `delegation-identity.yaml`); if that fails the object raises and writes nothing, and a delete waits. An entry that carries another object's id is never taken, changed or deleted.

**Priority in place.** Keycloak applies a changed `priority` of the entry given to `PUT .../flows/{alias}/executions` (read in the source of 25.0.0, 26.0.8 and 26.8.3, and not in 23.0.7, 24.0.0, 24.0.5). The update sends the entry once with the requirement and the priority, and the observe says in `status.reason` when the step has another priority than declared. A step is never deleted to move its priority. **Changed behaviour:** on Keycloak 24 and older a priority changed after creation is no longer applied by recreating the step: `status.reason` says "a changed priority needs Keycloak 25.0.0 or later". What changes: on older versions a changed priority is reported (and no longer reached by deleting). A Keycloak before 25.0.0 also does not report the priority of a step or honour it at create (read in the source of 24.0.5 and 25.0.0), so two steps of one provider in one flow need 25.0.0 or later.

**Needs, before the upgrade.** The controller's authn user must be allowed to `list` `keycloakauthenticationexecutions` cluster-wide. The chart grants it unless `executionIdentity.enabled` is `false`; with it off, grant it yourself first, or every step object (not sub-flows) is held (raises, writes nothing, a delete waits) until the right exists.

**A step's config is written before the step is switched on.** Keycloak creates a step `DISABLED`. For a step that declares `spec.config` the update writes the config first (`configcreate`, `configupdate`), reads the flow again when a config was written, and switches the requirement on only when Keycloak shows a config on the step; the PUT of the step sends the entry as it is then, so the config stays on it. A step that is still `DISABLED` also waits when writing or updating its config reported an error in that pass. A step that is already on is never switched off by this: if its config is missing only the config is put back. Until the config is on the step `status.reason` says so, the object is not Ready and it retries by itself. Without `spec.config` nothing changes: same calls, same order. Measured on Keycloak 26.8.3 and read in the source of 26.6.3 and 26.8.3: a config is accepted on a `DISABLED` step, and the PUT of a step applies only its requirement and priority.

**Reasons are a status field.** The text of an error raised in a RESTAction is withheld by snowplow, so the reason an object has no step of its own (another object holds the provider and priority, no priority next to another object, a step left over) or its step is not as declared is `status.reason`, appended to the status fields (empty when there is nothing to say; every reason that applies is in it, joined by `; `), and the object is not reported absent while it holds, so the create is not called.

**Upgrade.** Nothing else to do: the id of every step is in its object's `status`, so each object keeps its entry. Give every object of one provider in one flow its own `spec.priority`.

**Going back.** 0.33.0 and 0.32.1 can be applied; 0.32.0 and older are refused by Helm (the status fields of a RestDefinition can only be appended, and `reason` was added in 0.32.1). With these versions keep to one step of each kind per flow: take the second one out before you go back. Flows with one step of each kind need nothing. A step made by hand that no object stands for is left alone.

**Not proven.** `tests/execution-key` (offline) proves the rule and the wiring over fixtures; the CI leg that runs it against Keycloak is `tests/execution-key/e2e.sh`. That snowplow answers a cluster-wide list of this kind in time after an upgrade is the known limit described for `KeycloakClientFlowBinding`.

## 0.33.0 — TLS for internal connections as an option

**Why.** A Keycloak server that is reached over https with a certificate of a private certificate authority needs that authority on each connection that calls it. These values name it.

**What.** Two optional values, both off by default; with nothing set the render is identical to 0.32.1.

- Documentation: the pages that tell a person to create the client `krateo-kog` (README, QUICKSTART, configuration) now say that Keycloak 26.8.2 or later needs the built-in client scope `kc-admin-api` as a default scope on it, and point to `docs/usage.md`.
- Documentation: `docs/api.md` says what a write to a Secret does to every `KeycloakUser` that takes its password from it, and when to set `applyOn: create`.
- `auth.externalSecret.caProvider` (`type` ConfigMap or Secret, `name`, `key`): the authority for the token call, rendered as `spec.caProvider` of the External Secrets Webhook generator.
- `keycloak.caSecretRef` (`namespace`, `name`, `key`): a Secret that holds only the public certificate. The ExternalSecret that already writes the token into the endpoint Secret also writes `certificate-authority-data` (base64 of the PEM, which every kind of endpoint accepts), reading the Secret through an External Secrets Kubernetes SecretStore whose ServiceAccount may `get` exactly that one Secret.

The render refuses a name without a key, a CA while the URL is not https, `auth.externalSecret.enabled` false and no delegated kind enabled (the option would do nothing). The controller pods' part is set in oasgen-provider's values, not in this chart; the README names it.

**Decisions.** The Secret must exist before the option is switched on: while it is missing the endpoint ExternalSecret cannot be written, so the token in the endpoint Secret is not renewed. After a renewal the endpoint Secret follows within `auth.externalSecret.refreshInterval`, so the old and the new authority have to sit side by side for longer than that.

**Upgrade.** No change when the values are left empty. This version carries the declared status field `reason` of 0.32.1, so it can go back to 0.32.1.

## 0.32.1 — a version to go back to from a later one

oasgen-provider lets the status fields of a RestDefinition only be appended. A later version adds `reason` to KeycloakAuthenticationExecution, so 0.32.0 would be refused after it. 0.32.1 is 0.32.0 with `reason` declared ahead as a status field: no change in behaviour, nothing in it writes the field. Later versions can go back to this one.

## 2026-12-24 — 0.32.0: memberships can be bound to an account id; the languages of a realm

### KeycloakUserGroupMembership.accountId: memberships can be bound to an account id

**Why.** A membership found its person by username, and a username can change (a rename) or later belong to somebody else. `expectedUserId` (0.29.0) refuses another account under the name, but a renamed account is then reported as "user id mismatch" and has to be recreated. An account id never changes.

**What.** `spec.accountId` (optional, 1 to 255 characters, immutable) instead of `username`. The CRD requires exactly one of the two (CEL; `username` is no longer in `required`), allows `expectedUserId` only with `username`, and refuses adding or removing any of the three on an existing object. The user stage of the observe, apply and delete RESTActions asks `GET /admin/realms/{realm}/users/{id}` (the id as one escaped path segment) when `spec.accountId` is set, and the exact username search otherwise: the path is one define (`keycloak-config-kog.membershipUserPath`) and the choice of the account stays in the one define that every stage uses (`keycloak-config-kog.membershipUser`). `404` is "user not found in realm <realm>: account id <id>" (waits, no failure); any other failure raises as before; so does an answer that is not an object with exactly the asked id (the observe and delete filters raise, every iterator acts on nothing). `status.userId` is the id found and `status.username` the name the account has now.

**Decisions.** The `identifiers` of the RestDefinition are unchanged (`realm`, `username`, `group`): they are immutable in oasgen-provider, and every RESTAction already receives the whole spec, so the fields are read from `.spec`. An identifier missing from the spec is read from the status by rest-dynamic-controller, which for an `accountId` object is the name the account had at the last observe; the define reads only `spec.accountId`, so that name never decides anything. An object without `accountId` is unchanged: same requests, same status, same messages (asserted offline, and compared with the previous chart over 3000 evaluations of every path, iterator and filter).

**Upgrade.** The CRD is regenerated: `username` stops being required and `accountId` is added. An object made before stays valid, with its username, and keeps its membership (`user-group-membership` runs an upgrade leg from the published chart).

**Going back.** A chart older than this one cannot serve an object that carries `accountId`; replace such objects by `username` objects before going back (docs/api.md, KeycloakUserGroupMembership). The `user-group-membership` upgrade leg goes back to the published chart and forward again. Measured (CI, published 0.31.0): memberships by name stay Ready and the people stay in their groups in both directions; an `accountId` object keeps its member state, but the older CRD prunes the field once the older controller writes the object, leaving neither field; a change of its spec is then refused by this chart (it has to be replaced), and deleting it works (Kubernetes v1.37.0: the finalizer is released and the person leaves the group; a label edit of such an object is accepted with a warning). Not measured: clusters without CRD validation ratcheting, where even the removal of its finalizer could be refused, so replace such objects before going back. The replacement order with `krateo.io/deletion-policy: orphan` on the old object leaves nobody out of the group; the plain order took 7 s and 11 s out of the group in two runs.

**Not proven by the offline tests.** That snowplow accepts the `if` expression in `path` and the `.spec` in it, and that an id holding `/` is refused rather than split: those are the CI legs of `user-group-membership`.

### KeycloakRealm: `supportedLocales`

`KeycloakRealm.spec.supportedLocales` (array of strings, `uniqueItems: true`, so the CRD gets `x-kubernetes-list-type: set`) was missing although
`internationalizationEnabled` and `defaultLocale` were there, so a realm could not be given a second language through the chart. Optional; omitted
= the realm keeps what it holds. Keycloak keeps the locales as a set and answers in its own order: the controller compares it as a set (oasgen-provider
0.62.0 or later, as for `enabledEventTypes`). An older chart prunes the field at admission without an error. No `additionalStatusFields` changed.
Proof: `tests/realm-theme` with `FIELD_TYPE=set` (create in an unsorted order, removal, drift repair, left alone when omitted, and no update call
for the order Keycloak answers in; editing the list writes once, also when only its order changes), one more matrix entry of the `realm-theme` workflow.

## 2026-12-23 — 0.31.0: KeycloakAuthenticationExecution: `spec.waitFor`, a sub-flow is switched on only when it is complete

A sub-flow added to a flow that is in use was switched on as soon as it existed, before its own steps were all there; a sign-in in those seconds could be
refused. `spec.waitFor` (`executions`, `configured`) keeps it `DISABLED` until its steps are there. Optional and only for sub-flows; without it nothing changes.
New status fields on sub-flows, `steps` and `stepsConfigured`: the two numbers as they are now.

## 2026-12-23 — 0.31.0: KeycloakAuthenticationExecution: the config VALUES are compared, and the config update path is Keycloak's

**Why.** The execution kind adopts the steps of a realm's built-in flows (for example `reset-credential-email` of "reset credentials") and sets an
authenticator config on them. Drift detection of that config was presence-only: once a config was attached, changing a value in `spec.config` (say
`force-login` `"true"` to `"false"`) changed nothing, because the requirement was unchanged and so no update ran; a change made in Keycloak behind the
controller's back was never repaired either. Writing a setting back to Keycloak's original value was therefore impossible. Also, the update
stage that PUTs a config used `/admin/realms/{realm}/authenticator-config/{id}`, which Keycloak does not serve (its path is `/authentication/config/{id}`);
the failure was swallowed by `continueOnError`, so the PUT never took effect.

**What.** The observe RESTAction reads the attached config (`GET /authentication/config/{id}`, only when the matched execution has one) and composes its
values into a new status field `configValues`; `upToDateExpr` adds: every key declared in `spec.config` equals the live value. Only declared keys are compared.
The config PUT now addresses `/authentication/config/{id}`.

**Secrets.** `status.configValues` never holds a secret value. The observe also reads Keycloak's description of the step's settings
(`GET /authentication/config-description/{providerId}`); a setting flagged `secret`, or of type Password or Secret, is left out of `configValues`, its name is
listed in the new status field `configNotCompared`, and it is not compared. A setting the description does not know (for example `default.reference.*`) is
compared as before. When the description cannot be read, no value is reported and none is compared (`configNotCompared` is `["*"]`), so a failed lookup never
puts a secret in the status. Consequence: a change of a secret's value alone in `spec.config` is not seen as drift; it is sent with the next update, which any
change of a compared value (or the requirement) triggers, because the update sends every declared key.

**Unknown is not drift.** An execution that has a config id but whose config could not be read (the read answered 403 or 503, or nothing) reports no value and
compares nothing (`configNotCompared` is `["*"]`, `configValues` is `{}`), so a failing read never causes an update at every pass. A config that was read and
is really empty, with a declared key, is drift. An empty declared value and a key Keycloak does not hold (missing or null) count as equal, so an empty value does
not flap.

**What existing installations notice.** Before this version only a missing config was noticed. From now on a value changed by hand in Keycloak for a key the CR
declares is put back at the next resync, and the update sends the declared keys as a whole, so a key somebody added by hand to that config goes away with it
(the real-Keycloak rows c and f of `tests/execution-config` show this). Only objects whose declared config differs from what Keycloak holds are written again, once.
The config PUT used `/admin/realms/{realm}/authenticator-config/{id}`, a path Keycloak's admin API does not have (its config path is
`/authentication/config/{id}`); the failure was hidden by `continueOnError`, so a changed value in `spec.config` did not reach Keycloak before this version.

**Upgrading.** No new spec field. A CR that declares no `config` is unaffected. A CR whose declared config already matches Keycloak's is unchanged; one that
differs (never applied before) is now updated once. oasgen-provider regenerates the CRD for the new status field; the delegation-wiring tests
(`tests/delegation/run.py`) cover the composed status and the predicate, and `tests/execution-config/run.sh` proves it on a real Keycloak (workflow
`execution-config`): adopt, a value-only change, repair of a change behind the controller's back, no flapping, requirement, orphan deletion, and a step with a secret setting (the registration form's reCAPTCHA step): no secret value in `.status`, no flapping, a compared change applied.

## 0.28.1 — a version to go back to from 0.31.0

oasgen-provider lets the status fields of a RestDefinition only be appended. 0.31.0 has four new ones on KeycloakAuthenticationExecution (`configValues`, `configNotCompared`,
`steps`, `stepsConfigured`), so 0.28.0 is refused after it. 0.28.1 is 0.28.0 with these four declared and not filled: from 0.31.0 go back to 0.28.1, not to 0.28.0.

## 2026-12-22 — 0.28.0: KeycloakRealmFlowBinding

**Why.** A new realm cannot name a custom authentication flow when it is created (Keycloak answers 500: the flow does not exist yet and cannot exist
before the realm), and a realm flow can only be rebound, never unbound.

**Known limits of this version** (both flow bindings unless said otherwise): (1) do not change `flowAlias` and delete the object before the change is applied: the earlier flow then stays bound and has no owner; (2) one `KeycloakRealmFlowBinding` per realm and type: with two, both can say Ready, and deleting one binds the built-in flow until the other one's next poll (up to 3 minutes); (3) the progress of `waitFor` is shown in the conditions, not in `status.reason`; (4) while `waitFor` is not met, a flow bound by hand is not put back either; (5) two bindings of one realm deleted at the same moment can leave one field on the removed flow (Keycloak writes the whole realm; issue 164).

**What.** A new kind `KeycloakRealmFlowBinding`, modelled on `KeycloakClientFlowBinding` and delegated to three RESTActions: `realm` + `type`
(`browser`, `directGrant`, `resetCredentials`) + `flowAlias`. The write is a `PUT` on the realm carrying only that one field; the whole realm is
compared before and after in the test. A missing realm or flow is a waiting state that converges by itself; drift is put back; deleting rebinds the
built-in flow before the finalizer is released (policy `orphan`: nothing changes). The only new values key is `restDefinitions.realmflowbinding.{enabled,kind}`.
Both flow bindings (realm and client) take an optional `spec.waitFor` (`executions`, `configured`): the flow is bound only once it has that many steps (and configs),
so a flow applied together with its steps is never live half-built; without it the behaviour is as before. Proven by the `realm-flow-binding` workflow, including a sign-in loop
that sees no failed sign-in while flow, steps and binding are applied and deleted.

## 2026-12-22 — 0.28.0: `KeycloakIdentityProvider.postBrokerLoginFlowAlias`

**Why.** Requiring a second factor at every sign-in route needs the flow that runs after a sign-in through an identity provider to be declared, as
`firstBrokerLoginFlowAlias` already is.

**What.** One optional string field, declared like its siblings in `assets/identityprovider.yaml`; a CR without it is unchanged. It is listed in
`requirePresentFields`, so a flow removed in Keycloak is put back at the next poll instead of reading as up to date. Measured on a real Keycloak
(26.8.3 among them) by the `auth-flow-bindings` workflow, and written down in [api.md](api.md): set, change and drift repair work; removing the field or `""`
removes the flow, and **any update that does not name the flow removes one set by hand**; an unknown alias leaves Keycloak as it was and shows on the CR
(`Ready=False`, `Synced=False` "update failed: unexpected status: 500"); a flow in use cannot be deleted, so unbind first.

## 2026-12-22 — 0.30.0: `KeycloakRealm.editUsernameAllowed`

**Why.** A username names one person in the records of every connected system, so an installation may want it fixed. A realm could not declare
the setting, so a change made in the console stayed.

**What.** `spec.editUsernameAllowed` (boolean) is added next to `accountTheme`, one property in `assets/realm.yaml`, handled like `loginTheme`:
create, update and the drift comparison take it from the request schema, so there is no RestDefinition change and no new status field. A CR that
omits it leaves Keycloak's value alone. The proof `tests/realm-theme/run.sh` now takes a field type (`FIELD_TYPE`, string or boolean) and the
value to set by hand in the "unset" arm (`THEME_U`), and the workflow `realm-theme` runs the boolean as a third field on the same oasgen and
Keycloak versions.

## 2026-12-22 — 0.28.0: `KeycloakRealm.accountTheme`

**Why.** A realm's account console could not be given a theme declaratively, so a realm using a custom account theme had
it set by hand.

**What.** `spec.accountTheme` is added next to `emailTheme`, one property in `assets/realm.yaml`, handled like
`loginTheme`: create, update and the drift comparison take it from the request schema, so there is no RestDefinition
change and no new status field. A CR that omits it leaves Keycloak's value alone. The proof for `emailTheme` is now one
test for any realm theme field: `tests/realm-email-theme/run.sh` moved to `tests/realm-theme/run.sh`, which takes the
field and two stock themes of its type from `THEME_FIELD`, `THEME_A` and `THEME_B`, and the workflow `realm-email-theme`
became `realm-theme`, running both fields on the same oasgen and Keycloak versions as before.

## 2026-12-20 — KeycloakSubGroup

**Why.** Nothing declared a subgroup: `KeycloakGroup` posts to `/groups`, which only creates top-level groups, so subgroups such as `/tenants/team-a`
were made by hand.

**What.** A new kind `KeycloakSubGroup` (not a field on `KeycloakGroup`, so existing `KeycloakGroup` CRs and their CRD are untouched), delegated to
three RESTActions like `KeycloakUserGroupMembership`: identified by `realm` + parent path + name, created with `POST /groups/{parentId}/children`,
resolved with `GET /group-by-path`, any depth, an existing subgroup adopted, `spec.attributes` merged by key, `parent` and `name` immutable, a missing parent
waited for. The only new values key is `restDefinitions.subgroup.{enabled,kind}`. Proven by the `subgroup` workflow on Keycloak 26.6.3 and 26.8.3.

## 2026-12-19 — KeycloakClientDefaultClientScope

**Why.** Keycloak 26.8.2 enforces an audience and scope check on the Admin REST API (CVE-2026-19688): a token needs the built-in
`kc-admin-api` client scope, which the migration assigns only to `admin-cli` and `security-admin-console`. A service-account
client that calls the Admin API got 401. `defaultClientScopes` is create-only on a client PUT and the optional-scope kind does not
put a scope into a token unrequested, so an existing client had no declarative way to get a default scope.

**What.** `KeycloakClientDefaultClientScope`, a sibling of `KeycloakClientOptionalClientScope` (observe/apply/delete RESTActions, no get
verb), on `…/clients/{uuid}/default-client-scopes/{scopeId}`. Proven by the `client-default-scope` workflow on Keycloak 26.6.3 and 26.8.3,
including the 401 before / 200 after proof for a service account with `view-users`.

## 2026-12-19 — Keycloak 26.8.3 proven; SAML single logout without `singleLogoutServiceUrl`

**What.** Every e2e workflow has a Keycloak 26.8.3 leg (blueprint charts 0.10.0: operator 26.8.3, Krateo server image 26.8.3-0.1.3, selected by `KC_CHART_VERSION`; the default leg stays on 0.4.2 / 26.6.3). The remember-me measurement is identical on both (A and B refused at t+20s, C at t+900s).

**Finding.** `demo/brokered-idp` control arm `slo0` (right Destination, no `singleLogoutServiceUrl` on the downstream provider) fails on 26.6.3 (the logout is undone) and works on 26.8.3: Keycloak 26.8.0 (commit 715cb9c3ed, #53242) skips the `LogoutResponse` instead (`IdP '...' has no Single Logout Service URL; skipping LogoutResponse`). The run now gates the control on the server version, so `singleLogoutServiceUrl` is required below 26.8.0 and recommended from it. The operator 26.8 also needs the chart's `keycloaksamlclients` CRD and RBAC (chart 0.4.2 predates it: operator crash loop), shipped in 0.10.0.

## 2026-12-19 — brokered identity provider: what ends a downstream session

**What.** `demo/brokered-idp` (workflow `brokered-idp`) proves with CRs only an upstream realm brokered into a downstream realm over OIDC and SAML, with a wrong-certificate control, and measures what an upstream logout, disable or delete does to a downstream session on Keycloak 26.6.3.

**Findings.**
- OIDC upstream to downstream back-channel logout has no receiver in Keycloak's broker (only `GET .../endpoint/logout_response`; POSTs answer 405). Nothing declarable makes it work.
- SAML back-channel logout works when the `Destination` of the upstream's `LogoutRequest` is the downstream realm's own URL for the broker endpoint: the upstream client's `saml_single_logout_service_url_post` and the downstream realm's `attributes.frontendUrl` are the same URL, and the assertion carries a `SessionIndex` (`saml.authnstatement`). Otherwise the downstream drops it with a WARN event (`error="invalid_saml_response", reason="invalid_destination"`) that only shows on the downstream side, and the session survives. Second condition, measured with a control: the downstream `KeycloakIdentityProvider` must carry `config.singleLogoutServiceUrl`, else the request is received but the session survives. All three are CR-declarable; the failing arms are the controls.
- A SOAP single logout service (`saml_single_logout_service_url_soap`) does not help: the downstream endpoint has no SOAP binding (HTML error page, `SOAPExceptionImpl: Invalid Content-Type:text/html` upstream).
- Disabling or deleting the upstream user sends no logout on either protocol.
- Bound that always works: the downstream `ssoSessionIdleTimeout` / `ssoSessionMaxLifespan` on the `KeycloakRealm` CR.

## 2026-12-17 — KeycloakRealm password policy and brute-force protection

**Why.** A realm's password policy and brute-force detection could only be set by hand in the admin console, so they were not reproducible from Git.

**What.** `KeycloakRealm` gains `passwordPolicy`, `bruteForceProtected`, `permanentLockout`, `maxTemporaryLockouts`, `failureFactor`,
`waitIncrementSeconds`, `maxFailureWaitSeconds`, `minimumQuickLoginWaitSeconds`, `quickLoginCheckMilliSeconds` and `maxDeltaTimeSeconds`, with
Keycloak 26's names and types. All are optional and an omitted field is not sent, so existing `KeycloakRealm` resources are unaffected.
`tests/realm-password-policy/run.sh` (workflow `realm-password-policy`) proves that, with a hand-set policy and brute force surviving an update, and
the declared path: read-back, weak password refused and strong accepted, lockout after 5 failures and recovery after the wait, expiry (a user re-imported with a past credential createdDate), and SSO session caps (max lifespan and idle timeout measured).

## 2026-12-19 — 0.24.0: `KeycloakUserProfile` applies a policy added to an otherwise matching profile

Keycloak returns `unmanagedAttributePolicy` from `GET /users/profile` only once a policy is set, and the default compare skips a spec key the
observed object lacks. So adding the policy to a profile whose attributes already matched read "up to date" and was never sent (measured in the
`user-attributes` run on oasgen-provider 1.15.0 and 1.16.0: one update at the first apply, then only "External resource is up to date" for 7
minutes after the policy was added). The RestDefinition now lists `unmanagedAttributePolicy` in `requirePresentFields`; a spec that leaves the
policy out is not compared. Proof: step F of `tests/user-attributes/run.sh`.

## 2026-12-19 — 0.24.0: `KeycloakUser.attributes` (create-only)

**Why.** A realm standing in for an external identity provider needs test users with attributes (for example `department=engineering`)
that a client mapper puts into a claim or SAML attribute, which the broker then maps to a group. The user kind had no way to declare
them.

**Ownership, and why create-only.** identity-lifecycle writes user attributes: it stamps one on the users it creates, and the realm chart
writes none. Keycloak's `PUT /users/{id}` replaces the whole attribute map when the body has an `attributes` field and leaves the
attributes alone when it has none (measured in CI, `tests/user-attributes`), and rest-dynamic-controller's update body cannot express
"only the declared keys". A reconciled map would erase the other writer's attributes, so `attributes` is on the create body only
(`UserUpdateRepresentation` lacks it, `compareScope: updatable`), the mechanism `enabled` and `requiredActions` already use
(#111). An attribute set outside the resource survives every update; editing the CR field after create changes nothing in Keycloak.

**Realm prerequisite.** Keycloak 26 drops an attribute its user profile does not declare unless `unmanagedAttributePolicy` allows it
(measured: dropped silently on create in `master`). Declare the attribute through `KeycloakUserProfile`, or set the policy.
Gate: `hack/check-user-update-schema.py` now lists `attributes` as create-only. Proof: `tests/user-attributes/run.sh`.

## 2026-12-17 — 0.23.0: KeycloakUserGroupMembership

**Why.** `KeycloakUser.groups` applies only when the user is created (Keycloak's user update ignores it), so a user created without a group, or whose
membership has to change later, had no declarative way to join or leave one. The `groups` descriptions already promised "group-membership resources".

**What.** `KeycloakUserGroupMembership`, one user in one group, keyed `(realm, username, group)`; `restDefinitions.usergroupmembership.{enabled,kind}`, on by default.
Delegated to three Snowplow RESTActions like `KeycloakClientOptionalClientScope` (the chain resolves the user by username, the group with one `group-by-path` call, and reads the user's groups).
No get verb. Create and update are the same idempotent `PUT /users/{id}/groups/{groupId}`; delete is the `DELETE` plus a re-read that holds the finalizer until the user has left.
The group is addressed by **path**, not name, because a name is unique only among the groups of one parent. It is resolved with `GET /group-by-path/<path>`, the path spliced with snowplow's `segments()` (see the 2026-12-19 entry below): a plain interpolated value holding a slash, literal or `%2F`, is refused by snowplow (`InvalidPath`, measured in CI), which failed every nested path until the e2e's nested case caught it.

**Decisions.**
- `username` and `group` are **immutable** (CEL `self == oldSelf`): with no get verb nothing could find and remove the old membership, so an edit would only add the new one.
- The observe is **never "absent"** (`notFoundExpr: 'false'`, `upToDateExpr: .status.member`). The first design used `found` as the absent flag and the CI run showed that
  rest-dynamic-controller then writes no status at all, so a missing group could not be named in `status.reason`. Same choice as `KeycloakClientFlowBinding`.
- A membership removed by hand is **re-joined** by the next reconcile: measured in CI at 53 to 85 s (75 s in the last two runs, one per oasgen-provider version).
- The namespace allowlist policy covers the new kind with no wiring (it matches the whole `resourceGroup`); asserted in helm-unittest and in the e2e (refused in an unlisted namespace, accepted in the release namespace).

**Proof.** helm-unittest, `tests/delegation` (the exact jq programs on fixtures, with negative controls), and the `user-group-membership` workflow on kind with a real Keycloak at
oasgen-provider 1.11.0 and 1.15.0: join, leave (the user and both groups survive), re-join, the measured drift, a missing group named then converging, immutability, admission.
The nested path `/parent/child` is proven end to end (the subgroup fixture is made through the admin API, since `KeycloakGroup` creates top-level groups only), with a same-leaf-name negative control under another parent.

## 2026-12-19 — nested group paths: snowplow's path guard and segments()

**Why.** snowplow's path-injection guard (#1123) refuses an interpolated request-path value that contains `/` (literal or `%2F`): the stage is not sent and the reason is `InvalidPath`. `GET /group-by-path/{path}` therefore failed for every nested path (`/org-a/dev`), and with it the observe and the delete of `KeycloakUserGroupMembership`.

**What.** The three RESTActions splice the path with snowplow's declared multi-segment value, `"/group-by-path/" + segments(.group | ltrimstr("/"))`, the same form `KeycloakGroup` uses. Contract (snowplow `howto/restactions.md`, "Edge cases of segments(E)"): `E` is split on `/`, each piece is escaped as one segment, `.`, `..` and empty pieces are refused, and `segments()` is refused in the query part. It is stable since snowplow 1.12.66, which is the minimum snowplow version for this kind (CI runs 1.12.90). `segments()` is on the `GET group-by-path` stages only; every mutating stage (`PUT`/`DELETE /users/{id}/groups/{groupId}`) uses the resolved ids, asserted offline. The earlier attempt to search `/groups?search=<leaf>` was dropped. The CRD also refuses a malformed `spec.group` at admission (`pattern`, `maxLength: 1024`; `/a//b`, `/a/../b`, `a/b`, a trailing slash and the empty string), so the guard is defence in depth.

**Rule.** Never feed `segments()` caller-controlled input on a stage whose credential the caller does not hold. Here `spec.group` is trusted input: it is written by a party that RBAC authorised to create the CR, in a namespace the KOG's ValidatingAdmissionPolicy allowlists (`admission.*`), and it is read from the CR's own spec, never from `/call` extras. The stage runs with the KOG's Keycloak credential, not the author's, and the splice can only name a group path inside the declared realm: the guard still refuses `.`/`..`/empty pieces.

**Proof.** `tests/delegation` (the exact jq programs with a model of `segments()` including its refusals; the schema pattern accepts `/org/team` and refuses the malformed paths; no mutating stage carries `segments()`) and the `user-group-membership` workflow: the nested join and leave, a same-leaf negative control (`/parent/child` against `/parent2/child`), a malformed `spec.group` refused by kubectl at admission with a control accepted, and Ready sampled through create, the nested join and the missing-group case. On oasgen-provider 1.16.0 (oasgen#1282 fixed) no sample may be Ready=True while `status.member` is false; on 1.11.0 and 1.15.0 that window is a labelled KNOWN-FAIL.

## 2026-12-16 — namespace allowlist admission policy (admission.*)

**Why.** A KOG resource names its `<Kind>Configuration` through `spec.configurationRef`, in any namespace, and rest-dynamic-controller reads it
with its own identity (`definitiongetter.processConfigurationRef`). Anyone granted `create` on any KOG kind in any namespace therefore acted with
the Keycloak admin token.

**What.** A `ValidatingAdmissionPolicy` and binding (`failurePolicy: Fail`, `Deny`) over the whole `resourceGroup` (the generated kinds and their
Configuration kinds), CREATE only, accepting the release namespace plus `admission.allowedNamespaces` (default empty, `admission.enabled`
default `true`) plus the namespaces matching `admission.namespaceSelector` (a LabelSelector, absent by default; `{}` is refused because an empty selector matches every namespace), for dynamically created tenant namespaces. CREATE only because the namespace is immutable and a validated UPDATE would block the controller's finalizer writes on objects
that predate the policy. Proven by helm-unittest (what renders, the closed schema) and by `ci/admission-e2e.sh` in the rehearsal: a create in an
unlisted namespace is refused with the message naming the namespace and the value, the same resource is accepted in a listed one, and an object
created before the policy in a now-refused namespace is still updated and deleted after the upgrade. The rehearsal installs list the namespaces
it creates KOG resources in (`e2e-tenant-a`, `e2e-tenant-b`, `e2e-admission-allowed`); the policy is never switched off.

**Rollout.** Every namespace that already holds, or will be given, KOG resources must be in `admission.allowedNamespaces` before the chart that
carries the policy is installed: a create there is refused afterwards. Existing objects are untouched.

## 2026-12-14 — 0.21.1: no self-read grant for KeycloakUserRealmRoleMapping

The observe RESTAction already receives the whole `spec` in its request extras (rest-dynamic-controller `buildExtras`, used by
`observeViaRestAction`; every supported oasgen-provider has it), so `KeycloakUserRealmRoleMapping`'s observe reads the declared roles as
`.spec.roles` and no longer reads its own CR through the Kubernetes API. The `<namespace>-<release>-userrealmrolemapping-get-self`
ClusterRole and ClusterRoleBinding of 0.21.0 are removed (an upgrade deletes them), and with them the "cannot read the resource itself" reason.
The reasons, the per-role lookup and `upToDateExpr` are unchanged; the `user-realm-roles` e2e keeps its stability, positive and spec-edit controls,
and the rehearsal upgrades a 0.21.0 install with a missing role and asserts the grant is gone and the reason unchanged.

## 2026-12-13 — 0.21.0: KeycloakUserRealmRoleMapping, and a create-only credential on KeycloakUser

**Why.** A named, permanent administrator can replace Keycloak 26's temporary bootstrap admin: its initial password is generated outside
Keycloak, and Keycloak forces a password change and TOTP setup at first sign-in. Two capabilities were missing.

**What.** (1) `KeycloakUserRealmRoleMapping`: the exact set of realm roles of one user by `(realm, username)`, delegated to RESTActions
like `KeycloakClientOptionalClientScope` (no get verb, self-verifying delete). Keycloak maps the realm's default role onto every user,
so that role is outside the managed set unless declared; otherwise "exactly [admin]" would strip it and the user's account access with it.
(2) `KeycloakUser.spec.credentials[].applyOn` (`always` when absent, `create`): a `create` credential is dropped from the update request by
the update `requestTransform`, so a password the user changed is never reset by a later update.
A declared realm role that does not exist is named in `KeycloakUserRealmRoleMapping.status.reason`, composed by the observe alone from the
request extras' spec and one `GET /roles/<name>` per declared role. snowplow withholds the value of a jq error, so a raised message cannot carry it.

**Evidence.** tests/delegation covers the filters, iterators and the update transform. The `user-realm-roles` workflow
(tests/user-realm-roles/run.sh) runs the full stack on kind with a real Keycloak: the mappings minus the default role are exactly
[admin]; a hand-added role is removed; an out-of-band password survives a KeycloakUser update (direct grant against master, and the
password credential's id and createdDate unchanged) while the applyOn=always control is reset; deleting the mapping removes admin.

## 2026-12-13 — 0.20.2: the flow-binding second-writer guard lists KeycloakClients cluster-wide

**Why.** A KeycloakClient in another namespace that declares the same override key writes the same Keycloak client, so it is a
second writer too. The 0.20.1 stage listed the binding's namespace (a namespaced path under an iterator over `.namespace`); with the
ClusterRoleBinding, snowplow served that as a frozen snapshot of only the release namespace (snowplow#1815), so rivals elsewhere were missed.

**What.** The `kclients` stage is one cluster-scope list (`/apis/<group>/<version>/keycloakclients`, no iterator, no namespace
segment) through the Kubernetes API as the controller's authn identity; the selection stays realm, clientId and key, with no namespace
filter. The failure message now says "(cluster-wide)". The RBAC of 0.20.1 already allows that list.

**Evidence (rehearsal, run 49107822647 and the next one).** Fresh install (the stage writes snowplow's cell first), both fresh arms: the
cluster-scope stage names a rival in another namespace that existed before the binding, a rival created after the binding was bound and a
listed KeycloakClient updated to declare the key; those assertions are required, and so is a new rival after a `kubectl rollout restart` of
snowplow (measured: named; snowplow had predicted stale). The namespaced stage of 0.20.1 with the same ClusterRoleBinding returned a frozen
list of only the release namespace's KeycloakClients (diagnostic run 49091809316). In the arm "upgraded from 0.20.1" (no snowplow restart after
the helm upgrade) the four rival assertions are `KNOWN-FAIL (snowplow#1815)` (measured: not named); after one snowplow restart the rivals created
before the upgrade and a new one are required to be named. The same sequences run on snowplow 1.12.93, the version the demo runs.

**Known limitation (snowplow#1815).** After an upgrade from 0.20.1, snowplow (1.12.90 in CI) keeps serving the stale cluster-wide list until it
is restarted, so a rival can be missed and the binding may overwrite its override: restart snowplow once after the upgrade. Detection then holds,
including after later restarts (measured in the fresh arms). Do not declare authenticationFlowBindingOverrides on a KeycloakClient whose client
has a KeycloakClientFlowBinding.

## 2026-12-12 — 0.20.1: the flow-binding second-writer guard works in every namespace, and fails closed

**Why.** A KeycloakClientFlowBinding created in a namespace other than the release namespace never bound (measured on a live
cluster, read-only): `bound: false`, `currentFlowId` empty, reason "binding to flow ... not applied yet", Ready=False, retried
forever. The controller's update failed its `kclients` stage with Forbidden: the identity (group `krateo:rdc`) could list
keycloakclients in the release namespace only, and snowplow skips a stage whose `dependsOn` failed even with
`continueOnError`, so `bind` never ran. The comment that said a failed list was "skipped, never fatal" was wrong.

**What.** (1) The namespaced Role and the group RoleBinding are replaced by a ClusterRole (only `list` on `keycloakclients`)
and a ClusterRoleBinding to only the flow-binding controller's authn `User`, rendered with the other identity objects (enabled,
and `executionIdentity` not disabled). (2) The guard fails closed: a failed or missing list makes the observe compose
`bound: false` with "cannot check for a second writer: listing KeycloakClients in <ns> failed: <why>" and makes the apply write
nothing and raise it, instead of the misleading "not applied yet" (a missing client or flow is still named first). (3) The
delete does not use the list, so a failed list never blocks a deletion. Upgrading removes the old Role and RoleBinding.

**Evidence.** tests/delegation covers the filters, the iterator and the RBAC objects (rendered when enabled, absent when
disabled, subject is the User). The stepup-ladder rehearsal (ci/binding-e2e.sh section 8) puts a binding, its client and its flow
in a non-release namespace: bound with the override on the real client; a KeycloakClient declaring the key in a second non-release namespace
is named in the reason; with the ClusterRoleBinding removed the binding says it cannot check, does not bind and leaves a wrong
override alone, and re-points it once the grant is back; each negative is paired with a positive control.

**Known limitation (snowplow#1815).** Measured in the same rehearsal: outside the release namespace the guard does not detect a
rival KeycloakClient, whether it exists before the binding's first observe or is created or updated after it (the list
snowplow serves for those namespaces does not show it), so the binding may overwrite the rival's override. Inside the release
namespace a rival is detected. Those assertions stay in the rehearsal as `KNOWN-FAIL (snowplow#1815)` and turn into a failure
if they start to pass. Until it ships, do not declare `authenticationFlowBindingOverrides` on a KeycloakClient whose client
has a KeycloakClientFlowBinding.

## 2026-12-12 — 0.20.0: `KeycloakRealm.emailTheme`

`spec.emailTheme` is added next to `loginTheme`, for realms whose set-password and verify-email mails use a custom email
theme. It is one property in `assets/realm.yaml`; create, update and the drift comparison take it from the request schema,
as for `loginTheme`, so there is no RestDefinition change and no new status field. A CR that omits it leaves Keycloak's
value alone. Proof: `tests/realm-email-theme/run.sh` on a real Keycloak (create, update, drift repair, unset), workflow
`realm-email-theme`.

## 2026-12-10 — 0.19.1: `KeycloakUser.enabled` and `requiredActions` are create-only (#111)

**Why.** Two owners wrote a user's `enabled`: this chart's controller and identity-lifecycle, which deactivates a leaver
through the admin API. With `enabled: true` declared the controller re-enabled the account at its next poll (measured on
0.16.0, about 3 minutes); with it omitted Keycloak created the user disabled. The only working sequence was create with
`enabled: true`, wait for Ready, re-apply without the field.

**What.** The mechanism is the one rest-dynamic-controller already has for a field its update cannot send, not new code:
`assets/user.yaml` declares the update body as `UserUpdateRepresentation` (the create body without `enabled` and `requiredActions`) and
`rd-user.yaml` sets `compareScope: updatable`, so `enabled` is sent on create and neither compared nor sent afterwards.
The generated CRD is unchanged (the spec comes from the create body), so existing users and manifests keep working. A
manifest that declared `enabled` on an existing user now has the declaration ignored after create; one that relied on the
controller re-enabling a disabled account no longer gets that. identity-lifecycle's two-step can be removed once this ships.
Gate: `hack/check-user-update-schema.py`. Proof: `tests/user-enabled/run.sh`, fresh and 0.17.2 -> this chart.

**Also create-only: `requiredActions`.** Keycloak removes a required action once the user completes it, and a compared
field was re-sent at every resync, so a user who had set a new password was asked to change it again. It is sent on
create only and later edits of the field are ignored, by the same mechanism.

## 2026-12-10 — status fields resolve for every delegated kind (0.19.1)

oasgen types the generated status from one source. A kind with `observeApiRef.statusSchema` is typed from that map alone, so
an identifier missing from it (KeycloakClientFlowBinding's `realm`, `clientId`, `type`, `flowAlias`, and
KeycloakClientOptionalClientScope's three) is generated as a string all the same and reported only as
`StatusFieldsResolved=False`, with `Ready=True`. A kind with a get or findby verb is typed from that response schema, which
lacked the identifiers of KeycloakAuthenticationExecution and KeycloakServiceAccountRoleMapping. All four now declare their
identifiers where oasgen reads (`statusSchema`, or a synthetic typing entry in the response schema), and each observe
RESTAction composes them, so the schema never names a field nothing fills. The CRD types are unchanged, except
KeycloakAuthenticationExecution `status.subFlow`, now `boolean` (it mirrors the spec field; it was never written before).
`hack/check-status-fields-resolved.py` runs oasgen's own generator over every RestDefinition the chart installs and fails on
any `StatusFieldNotFound`; the stepup-ladder rehearsal asserts `StatusFieldsResolved` on the live RestDefinitions, after the
install and after the upgrade.

## 2026-12-10 — flow binding: definite apply, and the status-field rule

The apply's client and flows lookups tolerate failure (`continueOnError` + `errorKey`) so the filter always decides: a
realm, client or flow that does not exist yet raises a retryable "not found" before any write. The observe never reports
not-found, so the controller only ever updates a binding, and an update error is simply retried.

**Maintainer rule.** A RestDefinition's `additionalStatusFields` is append-only: once the CRD has been generated, existing
entries cannot be removed, renamed, reordered or changed, and `helm upgrade` is refused when they are
("AdditionalStatusFields is append-only"). Never rename or remove a status field; add a new one at the end. The upgrade arm
of the rehearsal (published 0.19.0 with the binding demo applied, then this chart) guards the path every install takes.

## 2026-12-09 — KeycloakClientFlowBinding, bind a flow to a client by alias (0.19.0, #110)

**Why.** A client's flow override takes the flow's server-generated UUID, which a CR cannot reference, so binding a flow
to a client needed two applies, and a flow recreated with a new UUID left the client pointing at a stale one.

**What.** `KeycloakClientFlowBinding` (spec: `realm`, `clientId`, `type` browser|direct_grant, `flowAlias`), lifecycle
delegated to three RESTActions like `KeycloakClientOptionalClientScope`: observe (resolve client by `clientId`, flow by
alias, compare the client's override with the flow's id, compose `bound`, `clientUuid`, `flowId`, `currentFlowId`,
`reason`), apply (PUT `/clients/{uuid}` with `clientId` and the one override key), delete (PUT the key empty, re-read, raise
while it is still set). No get verb. The observe never reports not-found (a binding is a declaration, and a create that cannot be confirmed would also block its
deletion), so the work is the update path: a missing client or flow composes `bound:false` with a reason, and the apply
writes nothing and raises a message that names it.

**Single writer.** The PUT body carries only that key, and Keycloak applies override keys one by one, so the write never
reads or sends the rest of the client. `KeycloakClient` keeps its `authenticationFlowBindingOverrides` field for existing
users (removing a spec field would break them); documented as one writer per key. The step-up demo moved to the new kind,
its two-step apply is gone, and its rehearsal now builds the chart from the commit and runs `ci/binding-e2e.sh`.

## 2026-12-06 — `KeycloakUser` adopting a user that lacks firstName, lastName or email (#102)

**Why.** Keycloak omits `firstName`, `lastName` and `email` from `GET /users/{id}` while they are unset.
rest-dynamic-controller skips a spec key the observed object does not carry, so a `KeycloakUser` that adopted such a user
(`spec.firstName: Adopted`) read Ready/Synced, sent no PUT, and Keycloak kept no `firstName`.

**What.** The `KeycloakUser` RestDefinition declares `requirePresentFields: [firstName, lastName, email]`: for those paths
an absent observed key is drift, so the adoption sends one PUT. Each path was declared only after measuring on Keycloak
26.6.3 that the key is absent while unset and echoed once set; a path Keycloak never echoes would PUT on every resync.
A spec that does not set the field is unaffected (only declared spec paths are compared). Credentials are write-only and
are deliberately not listed. The generated CRD is unchanged: this is resource configuration.

## 2026-12-06 — explicit `inQuery` mappings on four findby verbs (oasgen-provider 1.9.0 readiness)

**Why.** oasgen-provider / rest-dynamic-controller 1.9.0 stops filling a findby verb's query parameters from the spec
field of the same name, and does so silently: the request is sent without the filter. An audit of this chart found four
unmapped parameters, each the kind's identifier filter: `KeycloakClientEnablement` (`clientId`),
`KeycloakClientRegistrationPolicy` and `KeycloakDefaultClientRegistrationPolicy` (`name`) and `KeycloakUser` (`username`).

**What.** Each findby verb now carries a self-sourced `requestFieldMapping` (`inQuery: <p>`, `inCustomResource: spec.<p>`).
The source must be the parameter's own field: any other source removes the property from the generated CRD and the
apiserver prunes it from CRs. These mappings look redundant and must not be simplified away; they exist because 1.9.0
removed the auto-fill. `hack/check-findby-query-mapped.py` (lint workflow) fails when a findby query parameter is
uncovered or an `inQuery` mapping is not self-sourced. Not a coupled upgrade: the mappings work on the oasgen-provider
pinned today, so this lands first and 1.9.0 becomes safe only after it is pinned.

## 2026-12-05 — KeycloakClientEnablement, adopt-only (0.17.0)

**Why.** identity-lifecycle#63: a decider approves each anonymously self-registered MCP client, which the realm chart's
`agentRegistration` policies create **disabled**. The approval must flip `enabled` on that existing client without handing
identity-lifecycle `view-clients` or `manage-clients`, both of which expose every confidential client's secret (measured on
26.6.3). This KOG already holds the realm admin credential, so the flip is a CR.

**What.** `KeycloakClientEnablement`: findby, get and update on `/admin/realms/{realm}/clients`, **no create and no delete**.
Spec: `realm`, `clientId`, `enabled`. The update body is a two-field schema (`clientId`, `enabled`), not the client
representation, so Keycloak keeps every other field (it ignores an absent field of a client update). Status mirrors `name`,
`redirectUris`, `defaultClientScopes`, `optionalClientScopes` from the client representation (Keycloak returns the scopes on
it, so no second call). The asset declares no `secret`, and the findby sends `?clientId=`, so it never lists other clients.
Name: `Keycloak` + the noun the CR owns, like `KeycloakClientOptionalClientScope` (the client's optional-scope assignment).
`partialFields` is not used: it merges an object-typed field, and this body has none.

**Validated live on kind** (Keycloak 26.6.3, oasgen-provider and rest-dynamic-controller 0.91.1, the realm chart rendered
with `agentRegistration.enabled`): see the pull request for the numbers.

## 2026-12-01 — retracted-versions.yaml: empty list, no known harmful keycloak-config-kog version

**retracted-versions.yaml** at the repo root lists published chart versions that must not be pinned. A tag cannot be
withdrawn, so this is how a release is marked bad where a pinning session will see it: installer's CI refuses a pin on a
listed version once this repo is declared in installer's `.github/retraction-sources.yaml`. The list is empty on purpose: no
published `keycloak-config-kog` version is known to be actively harmful, and an absent file would say nothing at all.

## 2026-11-25 — a policy whose `config` is all `[]` converges on oasgen-provider 0.93.0

oasgen-provider 0.93.0 (#926) fixes #912: an observed object that is present but empty no longer reads as "not there" when
every key under it is in `requirePresentFields` and declared empty. So a single-key `KeycloakClientRegistrationPolicy` set to
`[]` (Allowed Registration Web Origins) converges. No chart change: the floor stays `>= 0.91.1`, and on older releases the
usage note's advice still applies (keep one other key, or remove the CR).

**Validated live on kc-roll057** (Keycloak 26.6.3, the 0.16.0 kind, throwaway realms, removed afterwards), same script on
both versions, checking the running rest-dynamic-controller image first:
- 0.92.0, the negative control: 4 updates, one per 3-minute resync, then "Drift is not converging" and `Ready=False` /
  `DriftNotConverging`;
- 0.93.0: 0 updates from apply and over the following 420 s, `Ready=True`;
- the control, a two-key Allowed Client Scopes policy with one key `[]`: 0 updates and `Ready=True` on both.

The roll 0.92.0 → 0.93.0 itself, with nothing else changed: 51 controllers onto rest-dynamic-controller 0.93.0 (one
ReplicaSet each), no CR recreated, the RestDefinition CRD's template byte-identical.

## 2026-11-24 — the repository is `keycloak-provider-kog`

Renamed from `krateo-keycloak-operator-kog` (krateo-blueprints repository standard, R1), through `keycloak-operator-kog` for an
hour: R1 keeps `-operator-kog` for a repository that wraps a Kubernetes operator, and this one wraps the Admin REST API. GitHub
redirects both old names; never create a repository under either. The published chart keeps its name, `keycloak-config-kog`.
Added `LICENSE` (Apache-2.0). `home` and `sources` name the repository, and the shared release workflows move to
krateo-blueprints/charts 1.11.0, whose publisher resolves a renamed owner.

## 2026-11-24 — KeycloakDefaultClientRegistrationPolicy, adopt-only (0.16.0)

**Why.** On a fresh install the registration-policy CRs race the realm they belong to. Keycloak refuses the create while the
realm does not exist (404); a second later the realm exists **with its own default policies**, and rest-dynamic-controller
retries the create without looking again (oasgen-provider #919). Keycloak does not refuse a second policy of the same name, so
the realm ended with two "Trusted Hosts", two "Allowed Client Scopes" and two "Max Clients Limit", and the CRs matched two
and could not converge. It failed closed (anonymous registration refused). Two earlier fresh installs had converged by luck.

**What.** `KeycloakDefaultClientRegistrationPolicy`: findby, get and update, **no create and no delete**. It waits until the
realm has the policy (Ready False `NoCreateVerbDeclared` until then, recovering by itself), keeps it as declared, and leaves
it as it is when the CR is deleted, whatever the deletion policy says. Same spec as `KeycloakClientRegistrationPolicy`, which
stays for policies the realm does not have. The `clientoptionalclientscope` schema description names its own kind.

**Validated live on kc-roll057** (oasgen 0.91.1, Keycloak 26.6.3): the race provoked on purpose, 3 CRs applied before each of
16 realms was created at once. New kind: 24/24 Ready, 3 policies in each of 8 realms. Control, the existing kind: 0/24 Ready,
6 policies in each of 8 realms. Then 48 observes without an update over 420 s, a hand change reverted in 19 s, and a CR
deleted with `deletion-policy: delete` left its policy in place.

## 2026-11-24 — KeycloakClientOptionalClientScope, missing policy keys are drift, realm offline sessions (0.15.0)

**Needs oasgen-provider (and its CRDs) >= 0.91.1.** An older RestDefinition CRD prunes `statusSchema` and
`requirePresentFields` silently, and before 0.89.0 rejects the new kind.

**What.**
- `KeycloakClientOptionalClientScope`: one client scope assigned to one client as optional, by their names. Keycloak ignores
  `optionalClientScopes` on a client update, and a requested scope the client does not hold is a hard `invalid_scope`.
  Delegated to RESTActions. Its observe raises on any failure that is not a 404, so "unknown" never reads as "absent"; its
  delete re-reads the client's scopes and raises while the scope is still there. Both are needed: snowplow answers 200 when
  a stage failed and rest-dynamic-controller only warns, and Keycloak's DELETE answers 204 whether or not it removed
  anything. No `get`: Keycloak has none for an assignment, and a list `get` would hold the finalizer forever.
- `KeycloakClientRegistrationPolicy`: every `config` key is `requirePresentFields`. Keycloak's defaults omit keys, and a
  declared key missing from Keycloak's object was ignored, so an adopted policy read Ready while its restriction was never
  sent. **An upgrade sends such keys**: check the policies you adopted. An empty list clears a key (the only way to: the
  component PUT keeps a key left out of it). Limit: a policy whose whole `config` ends up empty keeps being re-sent
  (oasgen-provider #912).
- `KeycloakRealm`: `offlineSessionIdleTimeout`, `offlineSessionMaxLifespanEnabled`, `offlineSessionMaxLifespan`.

**Validated live on kc-roll057** (oasgen 0.91.1, Keycloak 26.6.3, throwaway realms, test variants removed):
- assign → Ready with typed status; quiet over 400 s; a hand unassign re-assigned (129 s); the client's other scopes
  unchanged throughout;
- observe broken with a non-404 → `ObserveFailed`, not re-created; a DELETE without effect, and a refused lookup → finalizer
  held (11 and 12 refused retries), then released once restored; realm deleted first → released;
- a declared key Keycloak lacked was sent, then quiet; the 0.14.0 kind beside it stayed Ready without it (control); `[]`
  cleared it in one update and settled, and drift on the neighbouring key was still corrected afterwards; a single-key
  policy set to `[]` kept being re-sent (#912).

**Corrected while building it.** `continueOnError` on a mutation stage was never needed for Keycloak's empty 204s (snowplow
>= 1.12.48 accepts them); removing it does not make a delete failure propagate either. A first draft refused empty lists at
admission: wrong, 5 of the 8 keys are legitimately empty.

## 2026-11-22 — KeycloakClientScopeProtocolMapper and an optional KeycloakClientScope id (0.14.0)

**Why.** Anonymously registered agent clients get their audience, groups and username claims from a shared client scope
(`mcp`), and the audience follows a cluster's hostname, so the scope's mappers must stay in sync. Keycloak ignores
`protocolMappers` on a client-scope PUT (and `defaultClientScopes` on a client PUT): both are create-only (measured on
26.6.3). Client PUTs DO update inline `protocolMappers`.

**What.** `KeycloakClientScopeProtocolMapper` (CRUD on `/client-scopes/{clientScopeId}/protocol-mappers/models`, findby on
`name`, `partialFields: config`), and `KeycloakClientScope` `spec.id` (optional, sent on create) so a chart can give a scope
a deterministic id. Removing `id` from the scope's excludedSpecFields left `spec.required` unchanged (measured on oasgen
0.80.0), so existing CRs are unaffected.

**Validated live on kc-roll057** (oasgen 0.80.0, throwaway realm, test variants removed afterwards): a scope created with a
chosen id got exactly that id; three scope mappers (audience, groups, username) created; an audience change in the CR
reached Keycloak; across two resyncs only `External resource is up to date`; a hand overwrite reverted in 62 s; deleting
one mapper CR removed only that mapper.

**A false alarm, recorded so it is not repeated.** A raw `PUT .../protocol-mappers/models/{id}` without `id` in the body
returns 500, which read as "KeycloakProtocolMapper updates never worked". Live, the installed kind updates fine: with
`partialFields` the rdc merges Keycloak's current object, `id` included, into the PUT body. A raw-API imitation of the
rdc is not the rdc; no change was made to `KeycloakProtocolMapper`.

## 2026-11-22 — KeycloakClientRegistrationPolicy (0.13.0)

**Why.** The third kind for personal-agent sign-in: anonymous dynamic client registration has to be limited to
loopback redirects and the `mcp` scope, and registered clients must start disabled (Diego's decision).

**Measured first** (Keycloak 26.6.3, throwaway realms, deleted): the realm's internal id is a UUID, not its name, and a
POST without `parentId` attaches the component to the realm; the 201 Location ends in the new id; a PUT with only the
spec fields (no id, no parentId) is accepted and keeps the component under the realm; config round-trips exactly as
lists of strings; `GET ...?name=` returns BOTH subTypes of a default and a `subType` parameter is ignored.

**One defect found live and fixed before release.** With the default `identifiersMatchPolicy` (OR) the findby returned on
the first identifier that agreed (`name`) and never compared `subType` (rdc: "findby adopted an external resource on a
SUBSET of the declared identifiers ... notConsulted [subType]"); it adopted the right twin only because the anonymous one
is listed first. The findby now declares `identifiersMatchPolicy: AND`, proved by a CR for the authenticated
`Allowed Client Scopes` adopting the authenticated component (status.id equal), not the anonymous one.

**Validated live on kc-roll057** (oasgen 0.80.0): two anonymous defaults adopted by name + subType and updated
(`Trusted Hosts` to loopback-only, `Allowed Client Scopes` to `mcp` only), the authenticated twin adopted and left as it
was, a new `client-disabled` component created; every CR's status.id equals the Keycloak component it should own;
across two resyncs only `External resource is up to date`; a hand overwrite reverted in 139 s with one update; deleting
the CRs removed only the created component (`delete`) and kept the adopted ones (`orphan`). A first run's update of
`Allowed Client Scopes` was refused by Keycloak because the test realm had no `mcp` scope: documented in usage.

## 2026-11-21 — KeycloakClientProfiles and KeycloakClientPolicies (0.12.0)

**Why.** Personal agents (OpenClaw via anonymous dynamic client registration, Hermes pre-registered) will sign in to
agentiko-mcp-server's `/mcp` as their users. Diego's decisions: loopback-only redirects, anonymously registered
clients disabled until an admin enables them, no CIMD. Enforcing that on registration needs Keycloak's client
policies, which no kind could express.

**Measured before writing the schema** (Keycloak 26.6.3, throwaway realms, deleted): a new realm has empty profiles and
policies; a PUT round-trips exactly (configuration stored verbatim, a boolean stays a boolean and the string
`"true"` a string); an unknown executor is refused (400). So the kinds are typed: executor and condition ids are
enums, configuration keys typed from the serverinfo configProperties of each provider.

**Validated live on kc-roll057** (oasgen 0.80.0): both RestDefinitions Ready and their CRDs generated with the enum and
the typed keys; the CRs reached Ready and Keycloak's documents equal the spec; across two resyncs each controller
logged only `External resource is up to date` (no write), while a hand overwrite was reverted in 140 s with exactly one
`Successfully requested update of external resource` (the positive control for the quiet count); deleting the CRs left
both documents in place. A first run's quiet count was void (a log filter that matched nothing) and was redone with
the controller's own messages.

## 2026-11-18 — KeycloakUser findby asks for ONE user instead of reading Keycloak's first page

**Measured defect.** The user `findby` listed `GET /admin/realms/{realm}/users` with no parameters, and Keycloak 26
answers that with a default page of **100** users. In a throwaway realm with 105 unmanaged users, a KeycloakUser whose
username sorted **after** the page was created once (Keycloak count 1) and then never found again: the existence check
listed the first page, matched nothing, and the CR went to `CreateOutcomeUnknown` and stayed there. A user sorting
inside the page (the control) reached Ready. So any realm with more than 100 users could strand a managed user right
after creating it, and could not adopt an existing user beyond the page. **Only users page**: in the same realm
`/groups`, `/clients` and `/client-scopes` returned every item (105, 111 and 119).

**Fix.** The asset declares the `username` and `exact` query parameters on that operation. `username` is filled from
`spec.username`; `exact` is a `configurationFields` constant for the `findby` action, so the search is an exact match
and is **not** a CR field (a user cannot turn it off, and a configuration value wins over a same-named spec field).
The Configuration CR carries it at `spec.configuration.query.findby.exact: true`. Exact matters beyond paging: from
oasgen-provider 0.83.0 a findby **refuses** two matching items, and Keycloak's default `username` search is a substring
match. Adding `configurationFields` to an RD that had none is accepted by admission (measured with a server dry-run),
and the provider regenerates the Configuration CRD on the `spec.resource` hash change.

## 2026-11-18 — 0.11.0: floors 0.78.0; KeycloakUser `groups` is create-only

**Floors raised to oasgen-provider and oasgen-provider-crd `>= 0.78.0`.** oasgen-provider retracted
0.77.0: on a findby-addressed kind a create whose outcome cannot be determined stays Creating forever
instead of reaching `CreateOutcomeUnknown`. Measured on this chart's kinds on 0.78.0 and 0.80.0
(disposable GKE, through the installer): the arm reaches `CreateOutcomeUnknown`, with no extra POSTs.

**`KeycloakUser.spec.groups` applies on create only.** Measured on 0.10.0 / oasgen 0.80.0: a user
created with `groups: [tenants]` joined `tenants`; there were 0 updates over two resyncs (no drift
loop); and changing `groups` to `[platform-admins]` sent exactly one update and changed **no**
membership, because Keycloak's user PUT ignores the field. The description said "create/update" and
now says create-only. Membership changes after create belong to group-membership resources.

## 2026-11-16 — 0.10.0: Keycloak's own keys in a map survive an update; group attributes are lists

**Partial fields.** Keycloak fills some maps with keys the CR does not declare, and an update sent each
map whole. Seven update verbs now declare those maps as `partialFields`, so the controller merges the
CR's keys over what Keycloak holds instead of replacing the map: realm `attributes`; client
`attributes` and `authenticationFlowBindingOverrides`; client scope `attributes`; group `attributes`
and `clientRoles`; and the `config` of identity-provider mappers, protocol mappers and required
actions. `KeycloakIdentityProvider` is left out: its `config` carries `clientSecret`, which Keycloak
returns masked, and a CR without `clientSecretRef` would replay the mask as the secret
(oasgen-provider #739).

Measured on a disposable GKE cluster through the installer (Keycloak 26, krateo-keycloak-realm 0.5.3),
with a free-form probe key seeded into every map through the Admin API, then a spec change through the
installer, and Keycloak read before and after:

| | oasgen-provider 0.74.0, no partial fields | oasgen-provider 0.77.0, this release |
|---|---|---|
| realm `attributes` | probe and `realmReusableOtpCode` **deleted** (seven `ciba*`/`oauth2Device*`/`par*` defaults regenerated by Keycloak) | **all 15 keys kept**, probe included |
| client `attributes` | nothing deleted: Keycloak's client update keeps omitted keys | nothing deleted |
| group `attributes` | not measurable (the type bug below refused the change) | the CR's key added, existing keys kept |

No value in any declared map came back masked. Every key seeded through the Admin API, including
names no schema declares, was returned by the read.

**Floors: oasgen-provider and oasgen-provider-crd >= 0.77.0, both, and in that order.** On an older
RestDefinition CRD the field is pruned at admission and the RD stays Ready, so the release is a silent
no-op: measured, all 13 stored RDs without the field after a clean upgrade. And installing this release
first and the CRD later does not repair it: helm's three-way diff does not re-send a field the cluster
pruned, so the RDs stay without it until a later chart change touches those lines (measured; a rollback
and re-upgrade restored it). 0.77.0 rather than 0.76.0 because from 0.76.0 a lost create response on a
kind with an `observeApiRef` stuck at `CreateOutcomeUnknown` until a person cleared it; 0.77.0
re-checks it on the next pass, so nothing needs doing by hand. Of this chart's two such kinds,
`KeycloakAuthenticationExecution` creates and was exposed; `KeycloakServiceAccountRoleMapping`, as the
realm chart deploys it, does not: its service-account user already exists, so it reconciles through
an update (measured) and never takes the create path.

**Group attributes are lists of strings.** The bundled group OpenAPI typed each attribute value as a
string, while Keycloak holds `Map<String, List<String>>`, so the generated `KeycloakGroup` CRD refused
every group attribute the realm chart sent (`spec.attributes.pf in body must be of type string`). It went
unnoticed because the default groups carry none. Now typed as Keycloak types it; measured, a group
attribute `pf: ["077"]` reaches Keycloak. CI now compares every bundled asset with Keycloak's own
OpenAPI (`hack/check-assets-vs-upstream.py`: 13 assets, 170 shared properties; the realm's
`smtpServer`, typed for validation, is the one listed difference), so a drift like this fails the PR.

## 2026-11-15 — 0.9.2: the Remember me session timeouts are declared

KeycloakRealm declared `rememberMe` but not `ssoSessionIdleTimeoutRememberMe` and
`ssoSessionMaxLifespanRememberMe`, so the CRD pruned them and a Remember me session could only use the
ordinary SSO timeouts. Both are now declared (int32; 0 = use the ordinary timeouts), as in Keycloak's
RealmRepresentation. krateo-keycloak-realm 0.5.3 renders them and requires this release. Measured on a
disposable GKE cluster (oasgen-provider 0.71.0, Keycloak 26.6.3): set to 28800 / 36000 they reach Keycloak
with one realm PUT and no further PUT; with 0.9.1's CRD the same values are pruned from the stored CR
while it stays Ready (the reason the realm chart pins this release). No other change.

## 2026-11-14 — 0.9.1: oasgen-provider floor 0.67.0

Raises `krateo.io/requires-oasgen-provider` to `>= 0.67.0`; nothing else changes. On oasgen-provider
0.66.0 (now retracted) a `KeycloakUserProfile` whose realm does not exist at its first observe, which
is every fresh krateo-keycloak-realm install because the realm and its profile are created together,
re-queued about 5 times a second and never turned Ready, even after the realm existed, until its
controller restarted (oasgen-provider #674; 0.65.0 backed off and recovered). 0.67.0 fixes it and keeps
0.66.0's keyed comparison of `protocolMappers`. Verified on a disposable GKE cluster with Keycloak 26.6.3,
each arm on a userprofile controller running rest-dynamic-controller 0.67.0 from start to end (pod
restart count and start time unchanged): a profile on a missing realm logged 2 "create not requested"
lines in 13 minutes instead of about 295 a minute, and turned Available about 6 minutes after the
realm was created, without a restart. krateo-keycloak-realm installed fresh on a realm that did not
exist yet hit the race (the profile's first observe in the same second as the realm's create) and every
object was Ready within 7 minutes, `krateo-ide` with no update. An orphaned `*Configuration` CRD
(foreign owner annotation, stale schema) is adopted in place, same UID, schema replaced.

## 2026-11-14 — 0.9.0: a client's protocol mappers are matched by name

Keycloak returns a client's protocol mappers in its own order: stable for one object across reads, PUTs
and restarts, but neither the declared order nor the same between objects. The comparison was
positional, so a client whose mappers came back reordered was re-PUT on every resync until
`DriftNotConverging` latched (krateo-ide's MCP client is one). `KeycloakClient.protocolMappers` is now
declared a list-map keyed by `name` (`name` required), which oasgen-provider 0.66.0 carries into the CRD
and uses to match entries by key. Floor raised to oasgen-provider >= 0.66.0.
Proven on a disposable GKE cluster (oasgen-provider 0.66.0, Keycloak 26.6.3): under the 0.8.1 CRD a
five-mapper client served as `[m5, m4, groups, mcp-audience, m3]` was PUT four times in ten minutes; the
upgrade to this chart regenerated the CRD from the changed asset alone (RestDefinition generation
unchanged, controller not restarted) and the same client took no further PUT. Clients created under
0.8.1 kept working. Mapper removal was measured through Helm and server-side apply, and Keycloak's PUT
was measured directly: a present list is authoritative, `[]` removes all, absent keeps all
([api.md](api.md#keycloakclientprotocolmappers) has the table and the SSA empty-list caveat).

## 2026-11-13 — status fields audited against a live Keycloak (CI)

rest-dynamic-controller skips a declared status field the server does not return without any error, so
a field that can never populate looks like a working one on a Ready CR (found in another KOG: a Nova
field gated behind a microversion). `hack/audit-status-fields-live.py` reads every non-delegated kind's
`additionalStatusFields` and get/findby paths from the rendered RestDefinitions, creates one object per
kind and checks each field in the get response and the findby item. Against Keycloak 26.6.3 all ten
are returned, except `KeycloakUserProfile.unmanagedAttributePolicy`, which Keycloak omits until a
policy is set (measured: absent unset, `ADMIN_VIEW` once set) and is documented as conditional. It runs
in CI (`status-fields`, a throwaway Keycloak container), so a Keycloak bump that drops a field fails a
check instead of going quiet. Delegated kinds compose their status in RESTActions and stay covered by
`tests/delegation`.
Hardened after a review by aruba-provider-kog: every field gets one verdict (`ok`, `ABSENT`, `NOT-MEASURED`
for a failed question such as a non-2xx get or an unresolved path parameter, `cond`, or `STALE` for an
exemption that no longer holds), findby reports `NOT-CHECKED(<reason>)` rather than a silent skip, the
run prints its denominator and fails on zero fields or a kind without a fixture, kinds are reconciled
before anything is created, and teardown runs in `finally`. `--selftest` drives each verdict offline.

## 2026-11-13 — 0.8.1: the token endpoint follows `keycloak.baseUrl`

`auth.externalSecret.tokenEndpoint` defaults to empty, meaning `<keycloak.baseUrl>/realms/master/protocol/openid-connect/token`.
It was a separate hard-coded default (`keycloak-service.keycloak-system…`), so an install that pointed
`keycloak.baseUrl` at another namespace, or at a Keycloak served under a path prefix (keycloak chart
0.4.0 `keycloak.http.relativePath`, needed by path-mode gateways), had to set the same Keycloak twice,
and a mismatch minted the token at a different or non-existent Keycloak. An explicit value still wins.
With the default `baseUrl` the derived URL is the previous default byte for byte, and releases upgraded
with `--reuse-values` keep their explicit value. CI gate `hack/check-token-endpoint.py`.

## 2026-11-13 — 0.8.0: KeycloakServiceAccountRoleMapping; client URI and scope lists are sets

**`KeycloakServiceAccountRoleMapping`**: the exact set of one client's roles held by another client's
service-account user (first user: identity-lifecycle's client, `realm-management` `manage-users`,
`view-users`, `query-groups`). Keycloak addresses both by UUID only and has no set-replace call, so the
lifecycle is delegated to Snowplow RESTActions (observe / apply / delete), like
`KeycloakAuthenticationExecution`. Proven in-cluster on a disposable GKE cluster with the pinned stack
(oasgen-provider 0.63.1 with the rdc snowplow/authn wiring, snowplow 1.12.67, authn 0.46.0, Keycloak
26.6.3): the CRD generates with typed status (`roles` a string array), the role set converges, a role
added and a role removed by hand are both reverted at the next reconcile, and deleting the CR (deletion
policy `delete`) removes every held role and releases the finalizer once the get reads an empty list.
After an update, Ready is set at once and `status.roles` catches up at the next observe. Offline: 30
assertions in `tests/delegation`; live replay: `hack/validate-serviceaccountrolemapping-live.sh` (17).

**Client lists are sets.** `KeycloakClient` `redirectUris`, `webOrigins`, `defaultClientScopes` and
`optionalClientScopes` are `uniqueItems`: Keycloak keeps them as sets and returns them in its own order
(measured: declared `[localhost, 127.0.0.1, zzz]` came back `[127.0.0.1, zzz, localhost]`), so a client
with two or more redirect URIs was re-PUT on every reconcile until the controller latched
`DriftNotConverging`. With sets (oasgen-provider >= 0.62.0 compares them as sets) the same client
converges with no update. Still order-sensitive: `protocolMappers`, a list of objects, which the
controller compares by position; a client declaring two or more mappers latches `DriftNotConverging`
(the client itself is correct in Keycloak). That needs keyed comparison in rest-dynamic-controller.

## 2026-11-12 — 0.7.3: upgrades with `helm upgrade --reuse-values` from 0.6.0 work

`helm upgrade --reuse-values` from 0.6.0 to 0.7.0, 0.7.1 or 0.7.2 failed: `nil pointer evaluating
interface {}.enabled` on `restDefinitions.userprofile`. Reuse-values upgrades with the previous
release's values, which have no `userprofile`, and does not apply the new chart's values.yaml defaults
(measured on GKE, and with a server-side dry-run against a 0.6.0 release). Every template now reads
`restDefinitions` through one helper that merges the chart's defaults under the supplied values. The
defaults are in `files/restDefinitions.defaults.yaml`, because Helm does not expose values.yaml through
`.Files`; CI keeps that file equal to values.yaml's `restDefinitions`. A fresh install renders
byte-identically to 0.7.2. CI gate `hack/check-reuse-values.py` renders the chart under the values of
0.6.0, 0.7.0, 0.7.1 and 0.7.2 and requires the same objects as a default render.

## 2026-11-12 — 0.7.2: restDefinitions.user is declared in the schema

`values.schema.json` never declared `restDefinitions.user` (missing from 0.6.0 to 0.7.1) although
`values.yaml` sets it, so the key could not be set through a Krateo Composition or an installer that
mirrors the schema: it was pruned silently and the default always applied. It is declared now, and CI
gate `hack/check-values-declared.py` requires every `values.yaml` key to be declared. No asset,
template or default changed: a schema widening only. Found by the installer session.

## 2026-11-12 — 0.7.1: the realm's event types and listeners are sets

`enabledEventTypes` and `eventsListeners` declare `uniqueItems: true` (the CRD gets
`x-kubernetes-list-type: set`). With oasgen-provider 0.62.0, which compares such arrays as sets, the
order Keycloak returns them in is no longer drift. Requires oasgen-provider >= 0.62.0 (Chart.yaml
annotation `krateo.io/requires-oasgen-provider`). Descriptions and docs no longer name
`SEND_EXECUTE_ACTIONS`/`SEND_ERROR`, which are not Keycloak EventTypes.

Measured on GKE (Keycloak 26.6.3), one realm with 23 event types, before and after on the same cluster:
oasgen-provider 0.61.0 PUT it at 15:16:30, 15:19:30, 15:22:30 and 15:25:30Z and then stopped ("Drift is
not converging"), leaving it `Ready=False`; 0.62.0 issued no PUT over 15 minutes, observing it up to
date every 3 minutes, `Ready=True`. Positive control: removing `LOGIN` from the live realm produced
exactly one restoring PUT, then up to date again.

## 2026-11-12 — 0.7.0: KeycloakUserProfile

New kind `KeycloakUserProfile`: a realm's declarative user profile (attributes, who may view and
edit them, validators). Keycloak keeps one profile per realm and it always exists, so the kind has
no create and no delete verb: it adopts the realm's profile and replaces it whole (PUT) when it
differs, and deleting the CR leaves the profile in place. The schema is typed (the built-in
validators are modelled), so the generated CRD validates it. See [usage](usage.md).

Measured on a disposable GKE cluster against the shipped stack (Keycloak 26.6.3, keycloak-operator
and keycloak 0.2.6, oasgen-provider 0.60.0), with krateo-keycloak-realm rendering the CR:

- Before the profile existed (realm chart 0.2.0), an attribute set at user creation was dropped.
- After it: the profile was applied with one PUT. The live profile equals the CR except
  `multivalued: false`, Keycloak's default, which is not treated as drift: no further PUT over the
  following minutes, only periodic up-to-date observations.
- Users created before the profile existed (one with only a username, one with every field) both
  accepted admin updates afterwards (204).
- An attribute with view/edit `[admin]`: kept on create, found by `?q=<name>:<value>`, a 37-character
  value refused by `length.max: 36` (400). The user does not see it in the account API, and the
  account API refuses the user's attempt to set it (400 `error-user-attribute-read-only`) while a
  normal profile change by the same user succeeds (204).
- An out-of-band profile edit removing the attribute was reverted by the controller after 63 s. A
  user's stored value survived the window in which the attribute was undeclared.
- Removing the CR (the realm chart with `userProfile.enabled: false`, orphan policy) left the realm's
  profile unchanged; re-enabling adopted it again.

The first reconcile can log one `Cannot observe` (the token Secret is forbidden) when the CR and its
Configuration are created in the same apply: the RBAC that the Configuration grants arrives a moment
later, and the next reconcile succeeds (1.4 s in the run above).

Also: `hack/gen_oas_assets.py` is removed. It no longer reproduced four of the shipped assets, so
running it would have reverted released fixes; the assets are hand-curated and are the source of
truth. README and docs/release.md now describe the current CI and release workflow.

## 2026-11-11 — 0.6.0: realm mail (password and XOAUTH2), events and action-link lifetimes

`KeycloakRealm` gains `smtpServer` (password or token authentication), the user-event settings, the
action-token lifespans and `verifyEmail`, for an access-request flow where an administrator approves a
request and Keycloak emails the new user a set-password link. SMTP credentials are Secret-sourced
(`smtpCredentialsRef`: the user, and the password or the OAuth2 client secret) and never stored in the
CR. Validated live on disposable GKE clusters against the shipped stack (keycloak-operator 0.2.4,
keycloak 0.2.5 on CloudNativePG, Keycloak 26.6.3) on rest-dynamic-controller 0.56.0 and 0.59.0, with
Keycloak admin events as the oracle for every write: a real set-password email delivered through
SMTP AUTH (password) and through `AUTH XOAUTH2` (token, against a stub that accepts only the token it
issued); the masked secret is never compared and an idle realm is never re-PUT; a masked value echoed
back never overwrites the stored one; wrong credentials fail the send with HTTP 500. Two findings went
into the docs and upstream: Keycloak stores no `SEND_EXECUTE_ACTIONS`/`SEND_ERROR` events for an
admin-triggered email, and an in-place change of a referenced Secret never reaches the vendor
(rotate by repointing to a new Secret; oasgen-provider#598).

## 2026-08-11 — Documentation Standard adoption

The repo adopts the Krateo Documentation Standard (OKF): the invariant docs bundle
(`docs/{index,overview,usage,configuration,api,examples,release,log}.md` + `llms.txt`),
a runnable `examples/sso-realm`, and the shared `lint-docs` check wired into a new
`lint.yaml`. The pre-existing `docs/ARCHITECTURE.md` and `docs/images/README.md` gain
OKF frontmatter (type `Architecture`). `README.md` is restructured into the six
standard sections.

## 2026-07-21 — KeycloakAuthenticationExecution proven in-cluster

The full step-up ladder reconciled on a kind cluster with published images only
(oasgen-provider 0.12.0 / rdc 0.11.0 / snowplow 1.7.13 cache-off / authn 0.24.0):
`kubectl apply` of the 9-CR sample converged the complete LoA ladder into a live
Keycloak 26 — exact order by declarative priority, requirements, both LoA configs —
and `kubectl delete` held the finalizer until the single-execution GET returned a real
404. Mid-run Keycloak restarted and wiped its dev database; the controllers rebuilt the
whole ladder from the CRs unattended. `KeycloakAuthenticationFlow` and `KeycloakRealm`
also reconciled Ready=True in the same e2e.

## Earlier — the seven core resources validated

`KeycloakRealm`, `KeycloakGroup`, `KeycloakClientScope`, `KeycloakClient`,
`KeycloakProtocolMapper`, `KeycloakIdentityProvider` and
`KeycloakIdentityProviderMapper` each reconciled into a real Keycloak 26.6.3 on a live
kind cluster (`oasgen-provider` 0.10 + rest-dynamic-controller). Findings baked into
the design:

- Path params must be declared at the **operation** level in the OAS asset
  (oasgen-provider ignores path-item-level parameters).
- The server-generated `{id}` must be excluded from spec and sourced from `status.id`
  via `requestFieldMapping`.
- Nested array fields (`protocolMappers`) need a named `$ref`, not an inline object.
- `KeycloakIdentityProviderMapper` needs both `alias` (path) **and**
  `identityProviderAlias` (body) — omitting the latter yields a misleading
  `409 Duplicate resource`.
- The ESO admin-token path works end-to-end on ESO ≥ 0.19: the client-secret Secret
  must carry the `external-secrets.io/type: webhook` label, the `krateo-kog` client
  needs `serviceAccountsEnabled` + admin rights, the `ExternalSecret` is
  `external-secrets.io/v1`, and `result.jsonPath: "$"` returns the whole token
  response so the template can pick `.access_token`.

## Design origin

Two deliverables bring Keycloak into the platform: this **configuration** KOG and the
sibling **lifecycle** blueprint that wraps the official Keycloak Operator. The
operator-for-lifecycle / KOG-for-config split avoids two systems owning the same
realm; the Bitnami chart was intentionally avoided (deprecated Aug 2025). Every OAS
asset patches in a `bearer` `securityScheme` (Keycloak's published OAS omits one), so
no auth-bridge proxy is required.
