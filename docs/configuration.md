---
type: Configuration
title: keycloak-config-kog — configuration
description: The whole chart values surface — the Keycloak target, the ESO-minted admin token, which RestDefinitions to emit, and the Snowplow delegation used by KeycloakAuthenticationExecution.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
tags: [keycloak, values, eso, snowplow, restdefinitions]
timestamp: 2026-08-11T00:00:00Z
---

# Configuration

Everything is `chart/values.yaml`, typed by `chart/values.schema.json`
(title `Keycloak Config KOG`). The top-level keys are `keycloak`, `auth`,
`restDefinitions`, `snowplow`, `executionIdentity`, `admission`, `resourceGroup`.

## Keycloak target (`keycloak.*`)

| key | default | effect |
|---|---|---|
| `keycloak.baseUrl` | `http://keycloak-service.keycloak-system.svc.cluster.local:8080` | Base URL of the Keycloak server the generated controllers call (**no trailing slash**). Injected into every OAS asset's `servers[0].url` via Helm `tpl`. The default points at the in-cluster Service created by the operator blueprint. |
| `keycloak.caSecretRef` | empty (off) | TLS for internal connections, as an option: `namespace` (empty = the release's), `name` and `key` of a Secret that holds ONLY the public CA certificate (one or several, in PEM form), never the Secret in which a CA issuer keeps its private key. The endpoint ExternalSecret reads it through a Kubernetes SecretStore whose ServiceAccount may `get` exactly that one Secret, and writes it as `certificate-authority-data` (base64 of the PEM, which every kind of endpoint accepts) into the endpoint Secret. A renewed CA reaches that Secret within `auth.externalSecret.refreshInterval`: keep the old and the new CA side by side in the key for longer than that. Needs an https `keycloak.baseUrl`, `auth.externalSecret.enabled` and at least one delegated kind. |

## Admin bearer token (`auth.*`)

rest-dynamic-controller reads a bearer token from a Secret referenced by each CR's
`<Kind>Configuration`. Because Keycloak admin tokens are short-lived, the chart does
**not** store a static token: ESO mints a fresh one on a sub-TTL interval.

| key | default | effect |
|---|---|---|
| `auth.secretName` | `keycloak-admin-token` | the Secret ESO writes the token into; every `<Kind>Configuration.spec.authentication.bearer.tokenRef` points here. |
| `auth.secretKey` | `token` | the key within that Secret. |
| `auth.externalSecret.enabled` | `true` | render the ESO `Webhook` generator + `ExternalSecret`. Set `false` to supply the token Secret yourself. |
| `auth.externalSecret.refreshInterval` | `30s` | must stay **well below** the Keycloak access-token lifespan so the bearer never goes stale. The master realm defaults to 60 s (measured `exp - iat = 60`), so 30 s leaves half a lifetime of margin. |
| `auth.externalSecret.generatorRef` | `Webhook` `keycloak-admin-token-webhook` | the ESO Generator (preferred) or SecretStore that yields the token. |
| `auth.externalSecret.tokenEndpoint` | `""` = `<keycloak.baseUrl>/realms/master/protocol/openid-connect/token` | Keycloak's `client_credentials` token endpoint the generator POSTs to. Empty derives it from `keycloak.baseUrl` (a path prefix such as `/keycloak` is carried over), so the token and the admin calls go to the same Keycloak; set it only to mint the token elsewhere. Before 0.8.1 it was a separate hard-coded default. |
| `auth.externalSecret.caProvider` | empty (off) | TLS for internal connections, as an option: the CA that signed the certificate of the token endpoint, as `spec.caProvider` of the Webhook generator. `type` (`ConfigMap` default, or `Secret`), `name` and `key` (the key that holds the CA in PEM form), all in the release namespace. `name` and `key` go together; the render refuses one without the other, and refuses a CA while `keycloak.baseUrl` or the token endpoint is not https. |
| `auth.externalSecret.controllerServiceAccount.name` / `.namespace` | empty (off) / this release's namespace | the service account of External Secrets' own controller. With a name, it may create a token for just the accounts of this chart's SecretStores (`<release>-bootstrap-reader` with `auth.bootstrap.enabled`, `<release>-ca-reader` with `keycloak.caSecretRef`): a Role with `create` on `serviceaccounts/token` for that one name, and its RoleBinding. Needed where External Secrets is installed with `rbac.serviceAccountTokenCreate: false`; otherwise it changes nothing. Set it before you switch that off. Who installs this chart must be allowed to give the right. |
| `auth.externalSecret.clientId` | `krateo-kog` | the service-account client that mints the token. Needs `serviceAccountsEnabled` + `realm-management` roles. On Keycloak 26.8.2 or later it also needs the built-in client scope `kc-admin-api` as a default scope, otherwise the admin REST API answers 401 (see `docs/usage.md`, "Default client scopes on an existing client"). |
| `auth.externalSecret.clientSecretRef.name` / `.key` | `keycloak-kog-client` / `clientSecret` | a **pre-existing** Secret holding the client secret (never stored in values). The Secret must carry the `external-secrets.io/type: webhook` label or ESO refuses to read it. |

### Authenticating as the blueprint's bootstrap service account (`auth.bootstrap.*`)

| key | default | effect |
|---|---|---|
| `auth.bootstrap.enabled` | `false` | authenticate as the bootstrap admin service account that krateo-keycloak-blueprint (>= 0.2.3) creates, instead of `auth.externalSecret.clientId` / `clientSecretRef`. A fresh install then needs **no hand-made client**. |
| `auth.bootstrap.namespace` | `""` | namespace of the blueprint's Keycloak (where its bootstrap Secret lives). **Required** when enabled. |
| `auth.bootstrap.secretName` | `keycloak-bootstrap-service` | the blueprint's bootstrap service-account Secret (keys `client-id`, `client-secret`). |

ESO generators only read Secrets in their own namespace, so the chart copies that ONE Secret
into the release namespace: an ESO Kubernetes `SecretStore` whose ServiceAccount has a Role in
the Keycloak namespace granting `get` on exactly that Secret (by `resourceNames`), plus an
`ExternalSecret` that writes the copy with the `external-secrets.io/type=webhook` label the
generator requires. Verified live against blueprint 0.2.3 + its operator: the copy matches the
source, the reader can get nothing else (not the bootstrap user's Secret, not the DB Secret, no
`list`), and the minted token (`azp=krateo-bootstrap`) reads (200) and writes (201) the admin API.

The bootstrap service account is **temporary** by Keycloak's definition. In the planned end
state, the KOG uses it to create its permanent `krateo-kog` client, switches to it, and deletes
the bootstrap accounts. That step is not shipped yet.

The generated `ExternalSecret` is `external-secrets.io/v1` (v1beta1 is removed); the
Webhook body references the secret as `.kog.clientSecret` (name-then-key), and
`result.jsonPath: "$"` returns the whole token response so the template can pick
`.access_token`.

## Which RestDefinitions to emit (`restDefinitions.*`)

Each entry maps 1:1 to an `assets/<key>.yaml` OAS and, when `enabled: true`, renders a
`RestDefinition` + its OAS `ConfigMap`. `kind` is intentionally prefixed `Keycloak` to
avoid crdgen collisions with same-named lowercase body properties (the Nova KOG's
`Server` vs `server` failure mode).

| key | default kind | enabled |
|---|---|---|
| `realm` | `KeycloakRealm` | `true` |
| `client` | `KeycloakClient` | `true` |
| `protocolmapper` | `KeycloakProtocolMapper` | `true` |
| `clientscope` | `KeycloakClientScope` | `true` |
| `group` | `KeycloakGroup` | `true` |
| `user` | `KeycloakUser` | `true` |
| `identityprovider` | `KeycloakIdentityProvider` | `true` |
| `idpmapper` | `KeycloakIdentityProviderMapper` | `true` |
| `authenticationflow` | `KeycloakAuthenticationFlow` | `true` |
| `requiredaction` | `KeycloakRequiredAction` | `true` |
| `userprofile` | `KeycloakUserProfile` | `true` |
| `clientprofiles` | `KeycloakClientProfiles` | `true` |
| `clientpolicies` | `KeycloakClientPolicies` | `true` |
| `clientregistrationpolicy` | `KeycloakClientRegistrationPolicy` | `true` |
| `defaultclientregistrationpolicy` | `KeycloakDefaultClientRegistrationPolicy` | `true` |
| `clientscopeprotocolmapper` | `KeycloakClientScopeProtocolMapper` | `true` |
| `clientoptionalclientscope` | `KeycloakClientOptionalClientScope` | `true` |
| `clientdefaultclientscope` | `KeycloakClientDefaultClientScope` | `true` |
| `clientenablement` | `KeycloakClientEnablement` | `true` |
| `clientflowbinding` | `KeycloakClientFlowBinding` | `true` |
| `realmflowbinding` | `KeycloakRealmFlowBinding` | `true` |
| `authenticationexecution` | `KeycloakAuthenticationExecution` | `true` |
| `serviceaccountrolemapping` | `KeycloakServiceAccountRoleMapping` | `true` |
| `userrealmrolemapping` | `KeycloakUserRealmRoleMapping` | `true` |
| `usergroupmembership` | `KeycloakUserGroupMembership` | `true` |
| `subgroup` | `KeycloakSubGroup` | `true` |

`KeycloakUser.spec.attributes` is create-only and needs the realm's user profile to declare each attribute (or `unmanagedAttributePolicy` set); see [api.md](api.md#keycloakuserattributes-is-create-only).

`KeycloakUser` requires oasgen-provider **>= 0.56.0** (the release ships
rest-dynamic-controller at the same version). 0.56.0 is the first release that both
provisions the per-namespace Role granting the controller read access to each user's
Secrets (krateo-platformops/oasgen-provider#510), and honours the per-credential guard that
makes a password-only (or OTP-only) user valid (krateo-platformops/oasgen-provider#524, #20).
On 0.53.0 – 0.55.x no `KeycloakUser` reconciles at all; on 0.20.0 – 0.52.0 only users
carrying both a password and an OTP credential do.

Upgrade the **`oasgen-provider-crds`** chart to the same version as the provider. The
RestDefinition CRD carries the new status fields (`secretRefDigest`, `secretRefRBACNamespaces`)
and `resolver.when`. If the provider moves without its CRD chart, the API server prunes those
fields: the guard disappears, and the provider re-runs Update on every pass while revocation
silently does nothing.

**Secret access follows users on the provider's poll, not instantly.** The Role granting
the controller read access to a user's Secrets is created and trimmed on oasgen-provider's
drift poll (3 minutes by default). After you delete a `KeycloakUser`, its Secrets stay
readable by the controller until the next poll; we measured 61–101 s on kind. Nothing
watches the generated kind yet (krateo-platformops/oasgen-provider#510).

**Password-only users need the #524 guard, and an older controller drops it silently.** Each
credential mapping in `rd-user.yaml` carries `resolver.when.customResourceFieldPresent`. On an
oasgen-provider without #524, the RestDefinition CRD's `resolver` schema has no such field and no
`x-kubernetes-preserve-unknown-fields`, so the API server **prunes `when` at apply time without an
error**: the chart installs cleanly, and every password-only `KeycloakUser` then fails as in #20. To
check that the guard survived, read it back from the live object rather than trusting a successful
apply:

```bash
kubectl -n <ns> get restdefinition <release>-user \
  -o jsonpath='{.spec.resource.verbsDescription[*].fieldMapping[*].resolver.when}'
```

An empty result means the controller is too old for this chart.

**`KeycloakUser` Secret format** (measured against Keycloak 26.4):

- the password key holds the plain password, or, for a password given as a hash, Keycloak's JSON form of it (see [api.md](api.md#keycloakuser-password-as-a-ready-made-hash));
- the OTP key holds Keycloak's JSON form `{"value":"<shared secret>"}`, not a bare seed
  (a bare seed fails the create with HTTP 500, `JsonParseException`). The `value` string is
  itself the TOTP key; an authenticator app needs its Base32 encoding;
- `spec.username` must be at least 3 characters (Keycloak's default user profile;
  shorter is refused with `error-invalid-length`, HTTP 400).
- **OTP is enrolled once, at create.** Updates keep sending the password (so it rotates) but
  never the OTP credential: Keycloak refuses to recreate an existing OTP (HTTP 409, reported as
  "User exists with same username or email"), which used to make every spec update of an OTP
  user fail. To change an OTP seed, recreate the `KeycloakUser`.
- **Rotating a password:** update the Secret. The controller notices it at its next poll; see [api.md](api.md#passwords-taken-from-one-secret) for what a write to
  a Secret that several users share does.

Disable any
resource you do not need by setting `restDefinitions.<key>.enabled: false`.

## Snowplow delegation (`snowplow.*`)

Used by the two delegated kinds, `restDefinitions.authenticationexecution` and
`restDefinitions.serviceaccountrolemapping`. Keycloak's executions API is create-then-mutate, and its
role-mapping API has no set-replace call, so those resources delegate their lifecycle verbs to
Snowplow `RESTAction`s.

| key | default | effect |
|---|---|---|
| `snowplow.endpointSecretName` | `keycloak-admin-endpoint` | the Snowplow Endpoint-shaped Secret (keys: `server-url`, `token`) the `KeycloakAuthenticationExecution` and `KeycloakServiceAccountRoleMapping` RESTActions call Keycloak through. Rendered in the release namespace by `templates/externalsecret.yaml` (same rotated admin token as `auth.secretName`). If `auth.externalSecret.enabled` is `false`, supply this Secret yourself. |
| `snowplow.restActionsNamespace` | `""` | the namespace the chart's RESTActions live in; empty = the release namespace. See below. |

### A namespace of their own for the RESTActions

The chart's RESTActions can live in a namespace of their own: set `snowplow.restActionsNamespace` to its name.

- **What moves:** the RESTActions of every delegated kind, every `observeApiRef`, `createApiRef`, `updateApiRef` and `deleteApiRef` that names
  one, and the Role and RoleBinding for `get` on them. Each Role is then bound to the identity of its own kind's controller only (a `User` named
  like the controller's ServiceAccount, see [Execution identity](#execution-identity-executionidentity)), not to `executionIdentity.group`.
- **What stays in the release namespace:** everything else, also the endpoint Secret, its ExternalSecret and the admin token; each
  `endpointRef` names the Secret there.
- **The namespace must exist before the value is set.** The chart neither creates nor deletes it. While it is missing, `helm upgrade` stops with
  `namespaces "<name>" not found` before it changes a RestDefinition, so the kinds go on with the RESTActions they have; create the namespace and
  upgrade again. With Helm, an upgrade that stopped for this reason and was taken back leaves the newer version label on the controllers' authn
  entries; the next successful upgrade corrects it. A composition stops in the same way until the namespace is there.
- **One release per namespace:** Helm refuses a second release of the same name there.
- **Do not delete the namespace while the release uses it.** Without its RESTActions a delegated kind is neither changed nor deleted in Keycloak;
  create the namespace again and run `helm upgrade`. An authentication step or a client scope assignment that was created in the meantime can go on
  waiting after that; its condition then names the annotation `krateo.io/external-create-pending`. Check in Keycloak that it is not there, then
  remove the annotation from the object, and it is created.
- **With `executionIdentity.enabled: false`** give each controller's identity `get` on its RESTActions in that namespace yourself, before the
  value is set.
- **The order of the move:** the RESTActions and Roles in the new namespace are made first, then the references change, then the old ones are
  removed. No controller has to be stopped or restarted.
- **Done when the counts are right**, which `Ready` alone does not say. With every delegated kind enabled:

  ```bash
  kubectl get restactions.templates.krateo.io -n <namespace> --no-headers | grep -c '^<release>-'          # 28 in the new namespace, 0 in the release namespace
  kubectl get roles,rolebindings -n <namespace> -o name | grep -c '/<release>-.*-restactions$'             # 18 (9 and 9) in the new namespace, 0 in the release namespace
  kubectl get restdefinitions.ogen.krateo.io -n <release namespace> -o json | jq -r '.items[].spec.resource
    | (.observeApiRef, .createApiRef, .updateApiRef, .deleteApiRef) | select(.) | .namespace' | sort | uniq -c   # 36, all with the new namespace
  ```

- **Back:** set the value to `""`. The RESTActions are made in the release namespace again and removed from the other one; the same counts hold
  the other way round.
- **Back to a chart before 0.40.0:** take the value out first, and check that it is out (`helm get values <release>`, or the composition's
  `spec.snowplow`). An older chart ignores `snowplow.restActionsNamespace` without refusing it: its RESTActions are in the release namespace
  whatever the value says, and a later update to 0.40.0 would move them again.

This surface additionally requires Snowplow + authn wired into the rdc deployment
(`URL_SNOWPLOW`/`URL_AUTHN` + a projected authn token) — the stock oasgen rdc
templates do **not** set these.

## Execution identity (`executionIdentity.*`)

`KeycloakAuthenticationExecution` and `KeycloakServiceAccountRoleMapping` delegate their lifecycle to
Snowplow `RESTAction`s, and their controllers authenticate to snowplow through authn. For each of the
two that is enabled, the chart renders what that needs, so nothing is applied by hand:

| key | default | effect |
|---|---|---|
| `executionIdentity.enabled` | `true` | render the objects below. Requires the authn CRDs (`serviceaccount.authn.krateo.io`). |
| `executionIdentity.group` | `krateo:rdc` | authn group the controller's identity joins. |
| `executionIdentity.snowplowServiceAccount.name` / `.namespace` | `snowplow` / release namespace | snowplow's ServiceAccount. |

- an authn `ServiceAccount` allowlist CR for the kind's controller, named the way oasgen names its
  ServiceAccount (`<lowercase kind>s-<resourceGroup>-v1alpha1`);
- a Role granting `get` on **only** this chart's RESTActions of that kind (four for executions, three
  for service-account role mappings), bound to that group, or, with `snowplow.restActionsNamespace` set, in that namespace and bound to that
  controller's identity only;
- for `KeycloakClientFlowBinding` only: a ClusterRole allowing **only** `list` on `keycloakclients`, bound by a
  ClusterRoleBinding to **only** that controller's authn identity (a `User` named like the ServiceAccount above, not
  the shared group). The binding lists the KeycloakClients of the whole cluster to find a second writer of the same
  override key (a KeycloakClient in any namespace writes the same Keycloak client), so the grant is cluster-wide. Before 0.20.1 this was a Role
  in the release namespace bound to the group, so the guard was blind everywhere else (see the log);
- a Role letting snowplow `get` **only** the Endpoint Secret (`snowplow.endpointSecretName`).

Verified live: with these objects removed, the execution controller is refused by authn (`403 no
ServiceAccount mapping … not in the exchange allowlist`); with the chart rendering them, every
execution reconciles. The controllers still need the RDC wiring (`URL_SNOWPLOW`, `URL_AUTHN`, the
projected authn token), which are oasgen-provider chart values (see ARCHITECTURE).

## Which namespaces may hold KOG resources (`admission.*`)

A KOG resource names, through `spec.configurationRef`, the `<Kind>Configuration` (and so the Keycloak admin token Secret) it acts with,
in **any** namespace, and rest-dynamic-controller reads that Configuration with its own identity, not the requester's. Create rights on a KOG
kind in any namespace are therefore Keycloak admin rights. The chart closes that with a native `ValidatingAdmissionPolicy` and binding
(`templates/admission-policy.yaml`, `failurePolicy: Fail`, action `Deny`): a resource of `resourceGroup` created in a namespace that is not
accepted is refused, even where RBAC allows the create.

| key | default | effect |
|---|---|---|
| `admission.enabled` | `true` | render the policy and its binding. Needs Kubernetes **>= 1.30** (`admissionregistration.k8s.io/v1`); on an older cluster the install fails on the unknown kind rather than silently running without it. |
| `admission.allowedNamespaces` | `[]` | namespaces that may hold KOG resources **in addition to the release namespace**. Each entry is a DNS-1123 label (the schema refuses anything else, and duplicates). |
| `admission.namespaceSelector` | *(absent)* | a Kubernetes `LabelSelector` (`matchLabels`, `matchExpressions` with `In`/`NotIn`/`Exists`/`DoesNotExist`): namespaces whose labels match are accepted too, for namespaces created dynamically (one per tenant, say) that cannot be listed. **Absent means no selector.** An empty selector matches **every** namespace in Kubernetes, so `{}`, an empty `matchLabels` and an empty `matchExpressions` are refused by the schema, and `In`/`NotIn` without values (or `Exists`/`DoesNotExist` with values) by the template. |

- **Allowed = the release namespace (always) + `allowedNamespaces` + the namespaces matching `namespaceSelector`.** Empty list and no selector
  mean the release namespace only. The selector is evaluated in the same validation as the list (CEL on `namespaceObject.metadata.labels`), so
  there is one refusal and one message, which names the namespace, the accepted list and the selector. A binding-level `namespaceSelector` was not
  used: it chooses where a policy applies, so it could only exempt namespaces and cannot state "not matching". Whoever may label a namespace
  may opt it in, a cluster-level permission, so the selector does not widen who can open a namespace. Pick a label that only the platform
  sets (the selfservice blueprint's tenant host namespaces carry `krateo.io/tenant: "true"`, stamped by its tenant-onboarding policy).
- **The release namespace is always accepted**, so an empty list means "the release namespace only", never "nothing". The chart's own
  token Secret, ExternalSecret and Configurations live there.
- **Scope is the API group, not a list of kinds.** Every kind the enabled RestDefinitions generate (`<resourceGroup>/v1`) and every
  `<Kind>Configuration` companion (`<resourceGroup>/v1alpha1`) share `resourceGroup`, so a kind added to `restDefinitions` is covered with no
  change to the policy.
- **CREATE only, on purpose.** `metadata.namespace` is immutable, so refusing the create keeps a resource out of a namespace for good.
  Validating UPDATE too would block the controller's finalizer and metadata writes on objects that predate the policy and leave their deletion
  hanging. Such an object keeps working and can be deleted (the rehearsal proves it on an upgrade).
- **Before installing or upgrading, list every namespace something creates KOG resources in.** A composition of `krateo-keycloak-realm` creates
  its KOG resources in the composition's own namespace, a tenant in its own; a create anywhere else is refused with
  `<group> resources are accepted only in namespaces [...], not in "<ns>"; add "<ns>" to admission.allowedNamespaces of the keycloak-config-kog release ...`.
  Never switch the policy off to get past a refusal: add the namespace.
- The policy and binding are cluster-scoped and named `<release namespace>-<release name>-namespace-allowlist`.
- `helm upgrade --reuse-values` from a release without the key still gets the policy (on, release namespace only).

```yaml
admission:
  enabled: true
  allowedNamespaces:
    - tenant-a
    - tenant-b
  namespaceSelector:
    matchLabels:
      krateo.io/tenant: "true"
```

### Who may put a person into which group (`admission.membershipWriters`)

Installations can limit who may add people to chosen groups. Off by default. With `mode: report` or `mode: refuse` two more
ValidatingAdmissionPolicies (Kubernetes >= 1.30) check the membership kind (`spec.group`) and the user kind (`spec.groups`):

| key | default | effect |
|---|---|---|
| `admission.membershipWriters.mode` | `off` | `off`, `report` (the request goes through, with a warning to the writer and an entry in the API server's audit log) or `refuse` |
| `admission.membershipWriters.protected` | `[]` | full group paths, each with everything below it, that no prefix ever covers |
| `admission.membershipWriters.allowed` | `[]` | the writers: `name`; who (`users`, `userPrefixes` of a ServiceAccount's username, `userGroups`); which groups (`memberships`, exactly as written, and `membershipPrefixes`) |

- Nobody but a listed writer may put a person into a group, and a writer only into its groups. A protected group has to be in `memberships` itself.
- identity-lifecycle's controller writes one membership object per `GroupMembership` and needs an entry: `membershipPrefixes: ["/"]`, and in
  `memberships` the protected groups that a writer may name in its own setting (`groupMemberships.writers`).
- Memberships are checked at the create (their user, group and realm are immutable). Users are checked at an update too: the groups that are
  new in the list, and all of them when the username, the realm or the configuration changes. Objects that exist stay valid.
- A path with an empty, `.` or `..` part, a `/` at the end, `%2e` or `%2f` is refused for every writer.
- The setting covers these two kinds.

## Password policy and brute-force protection (`KeycloakRealm` spec)

`KeycloakRealm` declares a realm's password policy and brute-force detection with the Keycloak 26 `RealmRepresentation` names and types:

| field | type | Keycloak meaning |
|---|---|---|
| `passwordPolicy` | string | the policy expression, policies joined by ` and `, e.g. `length(12) and upperCase(1) and lowerCase(1) and digits(1) and specialChars(1) and notUsername and notEmail and passwordHistory(5) and forceExpiredPasswordChange(90)` |
| `bruteForceProtected` | boolean | lock a user out after failed logins |
| `permanentLockout` | boolean | lock permanently instead of temporarily |
| `maxTemporaryLockouts` | int32 | temporary lockouts before the lockout becomes permanent (Keycloak 26.1 and later) |
| `failureFactor` | int32 | failures that trigger a lockout |
| `waitIncrementSeconds` | int32 | seconds of lockout, multiplied by the failure cycles |
| `maxFailureWaitSeconds` | int32 | upper bound of a temporary lockout |
| `minimumQuickLoginWaitSeconds` | int32 | lockout after failures faster than `quickLoginCheckMilliSeconds` |
| `quickLoginCheckMilliSeconds` | int64 | failures closer together than this are quick failures |
| `maxDeltaTimeSeconds` | int32 | window after which the failure count resets |

An omitted field is not sent, so a `KeycloakRealm` that predates these fields leaves whatever the realm holds (a policy set in the admin console,
Keycloak's defaults) untouched across an update; `tests/realm-password-policy/run.sh` measures it, with a control that a declared value is
applied. Declaring `passwordPolicy: ""` clears the policy (measured: Keycloak then holds none). A declared value is applied on create and on update and drift-repaired. `forceExpiredPasswordChange(N)` counts days from the password
credential's creation date, so it takes effect at the user's next browser sign-in after N days (the page shown is update-password); the password grant
(direct access) does not evaluate it. The e2e plants the age with a test fixture: partialImport (`POST /admin/realms/{realm}/partialImport`, `users[].credentials[].createdDate` in epoch ms) re-imports a user declared through KOG with a credential 89 and 91 days old, reads the date back, and asserts the sign-in.

`ssoSessionMaxLifespan` and `ssoSessionIdleTimeout` (seconds) are declarable on the same resource. Keycloak ends a session at the limit
(measured on 26.6.3 and 26.8.3: with an idle timeout of 60 s a refresh was refused after 60 to 70 s, with a max lifespan of 120 s after 120 to 121 s); the e2e prints the measured seconds for a continuously refreshed session (max lifespan) and for an unrefreshed one (idle).

## Post-broker login flow (`KeycloakIdentityProvider` spec)

`KeycloakIdentityProvider` declares the flow that runs after a sign-in through the provider with `postBrokerLoginFlowAlias`, next to
`firstBrokerLoginFlowAlias`. It is the alias of a flow and optional; an omitted field is not sent. What it does when it is set, changed, removed
or wrong, and the order in which a flow can be taken away, is in [api.md](api.md#flow-binding-keycloakidentityproviderpostbrokerloginflowalias),
measured by `tests/auth-flow-bindings/run.sh`. A provider's flow is whatever its CR names at the time of any update, so name the flow in the CR rather
than setting it by hand.

## Group (`resourceGroup`)

| key | default | effect |
|---|---|---|
| `resourceGroup` | `keycloak.ogen.krateo.io` | the Kubernetes API group the generated CRDs register under. Resource kinds are `<resourceGroup>/v1` (each OAS asset's `info.version`); their `<Kind>Configuration` companions are `<resourceGroup>/v1alpha1`. |

## Debugging a resource (per-resource verbose)

Verbosity is set **per custom resource**, not by this chart. The generated controller reads
`krateo.io/connector-verbose` from the resource it is reconciling and from nothing else, so
annotate the one resource you are debugging:

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: alice
  annotations:
    krateo.io/connector-verbose: "true"   # dumps this resource's HTTP exchanges to the controller log
spec:
  # ...
```

or on a live resource:

```bash
kubectl annotate keycloakuser alice krateo.io/connector-verbose=true      # on
kubectl annotate keycloakuser alice krateo.io/connector-verbose-          # off
```

Each request and response is then written to the log of that kind's controller
(`<release>-<kind>-controller` in the release namespace), headers and body included.
On the supported controller floor (oasgen-provider >= 0.56.0), **requests** are redacted: the
`Authorization` header and every secretRef-resolved value (passwords, OTP seeds, client
secrets) are written as `***REDACTED***`.

**Responses are NOT redacted: they are dumped verbatim, headers included, whether or not pretty
JSON is on** (oasgen-provider#566). Keycloak's admin API returns some
secrets in its responses. Measured on 0.56.0: with verbose on a `KeycloakClient`, the findby
response (`GET …/clients`, the realm's whole client list) wrote the client secret of every
confidential client in the realm into the controller log. **Never enable verbose on
`KeycloakClient`** in a cluster whose logs anyone else can read, and treat any log captured
with it as containing those secrets. Remember that controller logs are usually shipped to a
central store, read by more people than can run `kubectl logs`. `KeycloakUser` and `KeycloakIdentityProvider` responses
were checked and do not carry their secrets: Keycloak never returns passwords and masks an
IdP's clientSecret as `**********`.

Below oasgen-provider 0.26.1 even the request bearer token was dumped in cleartext, so do not
enable it on an older install. Turn it off when you are done: the dump is per request and noisy.

Before 0.4.7 this chart had a `verbose` value that put the annotation on each
`RestDefinition`. Nothing reads it there, so it never had any effect, and it was removed
in 0.4.7. A values file that still sets `verbose` installs unchanged and the key is ignored.
