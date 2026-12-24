---
type: Usage
title: keycloak-config-kog — usage
description: How to install the blueprint — via Helm or as a Krateo Composition — wire the ESO admin token, apply the sample CRs (configurations, SSO realm, MFA ladder), and watch reconcile.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
tags: [keycloak, install, helm, composition, eso]
timestamp: 2026-08-11T00:00:00Z
---

# Usage

## Prerequisites

- A running Keycloak (the sibling
  [`krateo-keycloak-blueprint`](https://github.com/krateo-blueprints/krateo-keycloak-blueprint)
  stands one up), reachable at `keycloak.baseUrl`.
- The KOG toolchain: `oasgen-provider` (with its bundled rest-dynamic-controller) **>= 0.67.0**
  since 0.9.1 (Chart.yaml annotation `krateo.io/requires-oasgen-provider`; >= 0.66.0 in 0.9.0,
  >= 0.62.0 from 0.7.1). On 0.66.0 a `KeycloakUserProfile` created before its realm exists (as a fresh
  realm install does) re-queues several times a second and never turns Ready until its controller
  restarts (oasgen-provider #674, fixed in 0.67.0).
  0.66.0 matches a client's `protocolMappers` by mapper name: Keycloak returns them in its own
  per-object order, so on older releases a client whose mappers come back reordered is re-PUT and
  then latches `Ready=False` (measured on the 0.8.1 CRD: a five-mapper client, four PUTs in ten
  minutes; none after the upgrade). 0.62.0 compares the
  realm's `enabledEventTypes` and `eventsListeners` as sets; Keycloak returns them in its own order,
  so on older releases a realm with more than a couple of event types is re-PUT a few times and then
  latches `Ready=False` (measured on 0.61.0: four PUTs, then "Drift is not converging").
- [External Secrets Operator](https://external-secrets.io) ≥ 0.19 for the default
  short-lived-token wiring.
- A service-account client in Keycloak (`krateo-kog` by default) with
  `serviceAccountsEnabled` and the `realm-management` roles for the resources you
  manage.
- For the delegated kinds only (`KeycloakAuthenticationExecution`,
  `KeycloakServiceAccountRoleMapping`): Snowplow + authn wired into the rdc deployment
  (`URL_SNOWPLOW`/`URL_AUTHN` + a projected authn token).

## Install with Helm

```console
$ helm install oasgen-provider krateo/oasgen-provider -n krateo-system --create-namespace

# Pre-create the service-account client secret ESO uses to mint admin tokens.
# The Secret must carry the ESO webhook label or ESO refuses to read it.
$ kubectl -n krateo-system create secret generic keycloak-kog-client \
    --from-literal=clientSecret='<krateo-kog client secret>'
$ kubectl -n krateo-system label secret keycloak-kog-client external-secrets.io/type=webhook

$ helm install keycloak-config-kog ./chart -n krateo-system \
    --set keycloak.baseUrl=https://<KEYCLOAK_HOST>
```

Or from the published OCI chart:

```console
$ helm install keycloak-config-kog \
    oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog \
    --version <X.Y.Z> -n krateo-system \
    --set keycloak.baseUrl=https://<KEYCLOAK_HOST>
```

## Install as a Krateo Composition

The blueprint registers itself with Krateo through its `compositiondefinition.yaml` (attached, stamped, to each GitHub release, and shipped inside the chart archive). Once
the `CompositionDefinition` is applied (its Kind is `KeycloakConfigKog`, derived from
the chart name), install a Composition instance — the runnable manifest is
`examples/composition.yaml` ([examples](./examples.md)):

```console
$ kubectl apply -f compositiondefinition.yaml   # the asset of the release you install
$ kubectl apply -f examples/composition.yaml
```

See [api](./api.md) for the `CompositionDefinition` CRD contract and the
value-to-CRD derivation.

## Apply the resource CRs

Installing the chart registers the `RestDefinition`s and generates the CRDs; it does
**not** create any Keycloak resources. Apply your own CRs once the CRDs exist. The
`samples/` are ready to edit:

```console
# 1) One <Kind>Configuration per resource, all pointing at the ESO-managed
#    keycloak-admin-token Secret.
$ kubectl apply -f samples/00-configurations.yaml

# 2) An end-to-end SSO realm: krateo realm + groups mapper + keystone and
#    krateo-authn clients + an OpenStack project group.
$ kubectl apply -f samples/10-sso-realm.yaml

# 3) (optional) The MFA step-up ladder: OTP/WebAuthn realm policy, required
#    actions, a browser flow, its executions, and the acr.loa.map client.
$ kubectl apply -f samples/20-authentication-mfa.yaml

$ kubectl -n krateo-system get keycloakclients.keycloak.ogen.krateo.io -w
```

Each CR references a `<Kind>Configuration` (`configurationRef`) that carries the
bearer `tokenRef` — the ESO-rotated `keycloak-admin-token` Secret. Replace the
`<KRATEO_HOST>` / `<KEYSTONE_HOST>` / `<APP_HOST>` placeholders in the samples with
your real ingress hostnames.

## Realm outgoing mail, events and action links (0.6.0)

`KeycloakRealm` carries the realm's SMTP server, its user-event settings and the lifetime of the
action links Keycloak emails (set-password, verify-email). The SMTP **user and password never sit in
the CR**: `smtpCredentialsRef` names one Secret in the CR's own namespace, and the controller writes
its two keys into `smtpServer.user` / `smtpServer.password` on create and update.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakRealm
metadata:
  name: krateo
  namespace: krateo-system
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  registrationAllowed: false
  resetPasswordAllowed: true
  verifyEmail: true
  actionTokenGeneratedByAdminLifespan: 259200   # seconds; the set-password link stays valid 72 h
  eventsEnabled: true
  enabledEventTypes: [LOGIN, LOGIN_ERROR, UPDATE_CREDENTIAL]
  eventsListeners: [jboss-logging]
  smtpServer:                                   # every value is a string, as Keycloak stores it
    host: smtp-relay.gmail.com
    port: "587"
    from: noreply@example.com
    auth: "true"
    starttls: "true"
    ssl: "false"
  smtpCredentialsRef:                           # Secret keys, not values
    name: keycloak-smtp
    userKey: username
    passwordKey: password
```

What was measured live (Keycloak 26.4 via keycloak-operator, rest-dynamic-controller 0.59.0):

- The realm holds exactly the CR: the SMTP user equals the Secret's key. Keycloak returns the
  password masked (`**********`), so it is never compared, and an idle realm is never re-PUT
  (no `UPDATE REALM` admin events across several resyncs).
- A realm PUT that echoes the masked value back does **not** overwrite the stored password.
- With a wrong password, `PUT .../users/{id}/execute-actions-email` answers **HTTP 500**, nothing is
  sent, and the server log reports `KC-SERVICES0029 ... AuthenticationFailedException`.

**An email an administrator triggers (the admin API's execute-actions-email) records no user event**,
whether it succeeds or fails. Success appears only as an admin event (`ACTION` on `USER`); a failed
send records nothing. Whoever calls the admin API must treat a non-204 answer as the failure signal.
(Up to 0.7.0 this page, and krateo-keycloak-realm up to 0.3.0, named `SEND_EXECUTE_ACTIONS` and
`SEND_ERROR`: neither is a Keycloak EventType. Keycloak stored them, recorded nothing, and answered
HTTP 500 to event queries by them.)

### Rotating SMTP credentials

Since oasgen-provider 0.65.0 (krateo-platformops/oasgen-provider#598) the controller notices when a Secret
the update refers to was written, by its `resourceVersion`, and sends the realm again at its next
resync (about 3 minutes); any write counts, also one that leaves the content as it was. The first resync
of a CR only records the current state (`status.resolvedResolversDigest`). This is read from the
controller's code; it is not measured with a realm's SMTP Secret. Before 0.65.0 a change to the Secret's
content alone did not reach Keycloak until some other spec change (measured then).

The measured way, on every version: create a **new** Secret and point `smtpCredentialsRef.name` at it, then delete the old
Secret; the way back is the old name. The spec change bumps the CR's generation, and the controller re-sends with the new Secret's
values: measured between 2 seconds and about a minute after the change. Verify with a test
email: the CR's Ready says nothing about it, because Keycloak does not try the credentials when they are
stored. The same holds for every other `*SecretRef` in this chart (IdP and client secrets).

### Token authentication (XOAUTH2), e.g. Microsoft 365

Providers that disable password SMTP AUTH (Microsoft 365 does, for SMTP client submission) need
Keycloak's token mode (Keycloak >= 26.2): Keycloak fetches an OAuth2 access token with the client
credentials grant and logs in with `AUTH XOAUTH2`. The Secret then carries the client secret instead
of a password:

```yaml
  smtpServer:
    host: smtp.office365.com
    port: "587"
    from: noreply@example.com
    auth: "true"                 # required in both modes
    starttls: "true"
    ssl: "false"
    authType: token              # basic (default) | token
    authTokenUrl: https://login.microsoftonline.com/<tenant-id>/oauth2/v2.0/token
    authTokenClientId: <application (client) id>
    authTokenScope: https://outlook.office365.com/.default
  smtpCredentialsRef:
    name: keycloak-smtp
    userKey: username            # the sending mailbox: the XOAUTH2 user
    clientSecretKey: clientSecret
```

The scope Microsoft documents for SMTP client credentials is `https://outlook.office365.com/.default`;
the Keycloak server admin guide's example shows `https://outlook.office.com/.default`.

Measured against a token endpoint and an SMTP server that accept only `AUTH XOAUTH2` with the exact
token issued:

- Keycloak POSTs `grant_type=client_credentials` with the client id, the Secret's client secret and
  the scope, then logs in as `smtpServer.user` with that token. `authTokenClientSecret` reads back
  masked, like the password.
- Keycloak caches the token per realm and, when SMTP rejects it (e.g. revoked or expired), fetches a
  new one and retries once. An expired token therefore heals itself while the client secret is valid.
- A wrong client secret makes the token request fail (401) and execute-actions-email answer HTTP 500,
  with `KC-SERVICES0029 ... Connect failed for SMTP` in the server log.

Client secrets of Microsoft Entra applications **expire** (at most 24 months). Rotation is therefore
routine, not exceptional: create the new Secret and repoint the ref as described above, before the old
secret expires.

## Realm languages: `supportedLocales`

`KeycloakRealm` carries the languages of the realm's sign-in pages, account pages and mails, next to the two fields it
already had:

```yaml
spec:
  internationalizationEnabled: true
  supportedLocales:
    - en
    - it
  defaultLocale: en
```

- `supportedLocales` is a set. Keycloak returns it in its own order, so the controller compares it as a set (oasgen-provider
  0.62.0 or later, the same floor as `enabledEventTypes`): listing the members in another order changes nothing, removing
  one is an update, and `[]` removes them all. Leave the field out and the realm keeps what it holds.
- Keycloak does not check the codes against the installed themes. A language no theme has texts for shows English.
- The three fields work together: the list is used only while `internationalizationEnabled` is `true`.
- The field exists from the chart version that adds it. An older chart's `KeycloakRealm` CRD does not know it, so the
  API server PRUNES it at admission without an error: a realm applied with it on an older chart silently has no languages.
  Install the chart first, then the realm.

## Realm user profile (0.7.0)

Keycloak (24 and later) keeps one declarative **user profile** per realm: the list of user attributes
that exist, who may view and edit each one, and their validators. An attribute that the profile does
not declare is dropped when a user is created or updated (unless the realm's
`unmanagedAttributePolicy` opens undeclared attributes, which this kind leaves to you).

`KeycloakUserProfile` manages that document. It has no create and no delete verb: a realm always has
a profile, so the controller reads it (GET) and replaces it with the CR's (PUT) whenever they differ,
including after a change made in the admin console. Deleting the CR leaves the realm's profile as it
is. Because the document is replaced whole, **the CR owns the entire profile**: list every attribute
the realm keeps, the built-in `username`, `email`, `firstName` and `lastName` included, exactly as
Keycloak's default declares them, or existing users meet different rules on their next update.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUserProfile
metadata:
  name: krateo-user-profile
  namespace: krateo-system
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  attributes:
    # ...Keycloak's default username, email, firstName and lastName first, verbatim...
    - name: krateo-access-request-uid
      displayName: Access request
      permissions:
        view:
          - admin
        edit:
          - admin
      validations:
        length:
          max: 36
  groups:
    - name: user-metadata
      displayHeader: User metadata
      displayDescription: Attributes, which refer to user metadata
```

`permissions` take `admin` (the Admin API and console) and `user` (the user, in the account console
and on login pages). An attribute with `view` and `edit` set to `[admin]` is invisible to the user,
and the account API refuses a value the user sends for it (HTTP 400,
`error-user-attribute-read-only`) without touching the stored one. Keycloak fills `multivalued: false`
on attributes that omit it; the controller does not treat that default as drift. The validators are typed:
`length`, `email`, `pattern`, `options`, `uri`, `integer`, `double`, `local-date`, `iso-date`,
`multivalued`, `username-prohibited-characters`, `up-username-not-idn-homograph` and
`person-name-prohibited-characters`. A validator outside that list is pruned by the API server.

The [krateo-keycloak-realm](https://github.com/krateo-blueprints/krateo-keycloak-realm) chart
(0.3.0 and later) renders this CR from Keycloak's default profile plus its `userProfile.attributes`
values, so most installs never write it by hand.


## Realm client policies (0.12.0)

Keycloak's client policies enforce rules on clients when they are registered, updated or used. Two documents per
realm hold them: the **profiles** (bundles of executors, such as `pkce-enforcer` or `secure-redirect-uris-enforcer`)
and the **policies** (which profiles apply to the clients a set of conditions matches). `KeycloakClientProfiles` and
`KeycloakClientPolicies` manage them. Like `KeycloakUserProfile` they have no create and no delete verb: a realm
always has both documents (a new realm starts with empty lists), so each CR adopts the realm's document, replaces it
whole on every difference, and leaves it in place when the CR is deleted. The CR owns the realm's WHOLE list;
Keycloak's built-in global profiles and policies are not part of it.

The schema is typed, not free-form: the executor and condition ids are enums of the providers this chart models, and
each `configuration` declares exactly their keys, with the types Keycloak reports for them. Keycloak stores
configuration verbatim (a boolean stays a boolean, the string `"true"` stays a string), so a typed CR compares
cleanly; an executor or condition outside the enum is refused at admission rather than having its configuration
dropped. Modelled: executors `pkce-enforcer`, `secure-redirect-uris-enforcer`, `secure-client-uris-pattern`,
`full-scope-disabled`, `consent-required`; conditions `client-updater-context`, `client-access-type`, `any-client`.

Example: enforce PKCE and loopback-only redirects on anonymously registered clients (dynamic client registration):

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientProfiles
metadata:
  name: krateo-client-profiles
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  profiles:
    - name: agent-dcr
      executors:
        - executor: pkce-enforcer
          configuration: {auto-configure: true}
        - executor: secure-redirect-uris-enforcer
          configuration: {allow-ipv4-loopback-address: true, allow-http-scheme: true}
        - executor: secure-client-uris-pattern
          configuration:
            client-uri-fields: [redirectUris]
            allowed-patterns: ['^http://127\.0\.0\.1/oauth/mcp/callback$']
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientPolicies
metadata:
  name: krateo-client-policies
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  policies:
    - name: agent-dcr
      enabled: true
      conditions:
        - condition: client-updater-context
          configuration: {update-client-source: [ByAnonymous, ByRegistrationAccessToken]}
      profiles: [agent-dcr]
```


## Client registration policies (0.13.0)

Dynamic client registration (`/realms/<realm>/clients-registrations/...`) is constrained by **client registration
policies**: Keycloak components of providerType `org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy`,
each with a `subType` of `anonymous` (no token) or `authenticated` (an initial access or registration token).
`KeycloakClientRegistrationPolicy` manages one.

A new realm **already has a default set** (Keycloak 26.6.3): `Trusted Hosts`, `Consent Required`, `Full Scope Disabled`,
`Max Clients Limit`, `Allowed Client Scopes`, `Allowed Protocol Mapper Types` and `Allowed Registration Web Origins` for
`anonymous`, and the last three again for `authenticated`. So **a CR naming a default adopts it** and replaces its
config; a CR with a new name creates a new component. The natural key is `name` **and** `subType`, matched with
`identifiersMatchPolicy: AND`: the same name exists for both subTypes and Keycloak ignores a subType filter, so a
name-only match would adopt the wrong twin (measured).

- **Adopting a default: set `krateo.io/deletion-policy: orphan`.** Deleting a CR with the default `delete` policy
  removes the component, so deleting the CR for an adopted `Trusted Hosts` would remove that constraint from the realm.
- `config` values are **lists of strings**, as Keycloak stores them (`["true"]`, `["200"]`), and round-trip exactly.
- The component type is a constant from the Configuration CR (`spec.configuration.query.findby.type`), so a CR can never
  list or adopt another kind of component.
- `allowed-client-scopes` names must exist in the realm; Keycloak refuses the update otherwise (measured).

Example: anonymous registration limited to loopback hosts and the `mcp` scope, with new clients created disabled:

```yaml
apiVersion: keycloak.ogen.krateo.io/v1alpha1
kind: KeycloakClientRegistrationPolicyConfiguration
metadata:
  name: keycloak-admin
spec:
  authentication:
    bearer:
      tokenRef: {name: keycloak-admin-token, key: token, namespace: krateo-system}
  configuration:
    query:
      findby:
        type: org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientRegistrationPolicy
metadata:
  name: krateo-anon-trusted-hosts
  annotations: {krateo.io/deletion-policy: orphan}      # an adopted default
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  name: Trusted Hosts
  subType: anonymous
  providerId: trusted-hosts
  providerType: org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy
  config:
    trusted-hosts: ["127.0.0.1"]
    host-sending-registration-request-must-match: ["false"]
    client-uris-must-match: ["true"]
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientRegistrationPolicy
metadata:
  name: krateo-anon-client-disabled
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  name: krateo client-disabled
  subType: anonymous
  providerId: client-disabled
  providerType: org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy
  config: {}
```



**Use `KeycloakDefaultClientRegistrationPolicy` for the realm's defaults (0.16.0)** (Trusted Hosts, Allowed Client Scopes,
Max Clients Limit, ...). Keycloak creates them with the realm, so creating one is never right, and Keycloak does not refuse
a second one with the same name. The kind has no create and no delete verb: it waits until the realm has the policy, then
keeps it as declared, and deleting the CR leaves the policy as it is. Its spec is the same. `KeycloakClientRegistrationPolicy`
is for policies the realm does not have (such as a `client-disabled` one): on a fresh realm it can make a second copy of a
default (oasgen-provider #919), which then matches two and cannot converge.

**A declared key Keycloak lacks is drift (0.15.0).** Keycloak's default policies omit keys (Allowed Client Scopes has no
`allowed-client-scopes`), and before 0.15.0 a declared key missing from Keycloak's object was ignored: the policy read Ready
while its restriction was never sent. Every `config` key is now required to be present. **An empty list clears a key**: it
is the only way to clear one (Keycloak keeps the value of a key left out of the update), and Keycloak stores it as absent,
which then agrees with the declared `[]`. A policy whose whole `config` ends up empty this way (a single-key policy such
as Allowed Registration Web Origins set to `[]`) needs **oasgen-provider >= 0.93.0** (#926): on older releases the
controller keeps re-sending it until its drift latch stops it at `Ready=False` / `DriftNotConverging` (#912); there, keep
one other key or remove the CR. Measured on kc-roll057 (Keycloak 26.6.3, 2026-11-25): on 0.92.0, 4 updates then the
latch; on 0.93.0, 0 updates from apply and `Ready=True`, with a two-key policy as the control (0 updates on both).

## Client scope mappers and fixed scope ids (0.14.0)

Keycloak **ignores `protocolMappers` on a client-scope update** (measured on 26.6.3: a `PUT /client-scopes/{id}` with a
changed mapper list returns 204 and changes nothing). A scope's mappers are therefore managed one by one with
`KeycloakClientScopeProtocolMapper`, under `realm` + `clientScopeId`, the same shape as `KeycloakProtocolMapper` for
clients.

To address a scope's mappers without looking the scope up, give the scope a **fixed id**: `KeycloakClientScope` takes an
optional `spec.id`, sent only on create (Keycloak honours a caller-chosen client-scope id, measured). Leave it unset for a
server-generated id; existing CRs are unaffected (it is optional).

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientScope
metadata:
  name: krateo-mcp
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  id: 5e7d2c1a-3b4f-5a6e-8d9c-0b1a2c3d4e5f    # fixed, so the mappers below can name it
  name: mcp
  protocol: openid-connect
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientScopeProtocolMapper
metadata:
  name: krateo-mcp-audience
spec:
  configurationRef: {name: keycloak-admin, namespace: krateo-system}
  realm: krateo
  clientScopeId: 5e7d2c1a-3b4f-5a6e-8d9c-0b1a2c3d4e5f
  name: mcp-audience
  protocol: openid-connect
  protocolMapper: oidc-audience-mapper
  config:
    included.custom.audience: https://cmp.example.com/mcp
    access.token.claim: "true"
    id.token.claim: "false"
```


## Optional client scopes on an existing client (0.15.0)

Keycloak ignores `optionalClientScopes` on a client update (create-only, measured on 26.6.3), and answers a requested
scope the client does not hold with a hard `invalid_scope`. `KeycloakClientOptionalClientScope` assigns **one** scope to
**one** client, by their names, through Keycloak's dedicated endpoint, so it works on a client that already exists. It owns
that one assignment: the client's other optional scopes (`offline_access`, ...) are never touched.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientOptionalClientScope
metadata:
  name: krateo-ide-mcp
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  clientId: krateo-ide
  clientScope: mcp
```

Until the client and the scope both exist the CR stays unready and retries. A scope the client already holds as a
**default** scope is not moved, and the CR stays unready. Deleting the CR unassigns the scope, and the finalizer is held
until Keycloak no longer lists it: the delete re-reads the list, and only a 404 (the realm or the client is gone) counts as
done. A lookup that fails in any other way never reads as "absent". Delegated to Snowplow RESTActions, so it needs what
`KeycloakServiceAccountRoleMapping` needs.

## Default client scopes on an existing client

Keycloak ignores `defaultClientScopes` on a client update (create-only, measured on 26.6.3), and a scope that is only
OPTIONAL reaches a token only when the caller requests it. `KeycloakClientDefaultClientScope` assigns **one** scope to
**one existing** client as a **default** scope, by their names, through Keycloak's dedicated endpoint
(`PUT …/clients/{uuid}/default-client-scopes/{scopeId}`). It owns that one assignment: the client's other default scopes
are never touched, a scope removed by hand is re-added on the next reconcile, and deleting the CR removes only that scope.
Until the client and the scope both exist it stays not Ready and retries; nothing else is affected. A scope the client holds
as optional is not moved by Keycloak (measured in the `client-default-scope` workflow, 26.6.3 and 26.8.3): the CR stays not Ready
until the optional assignment is removed. Same shape and requirements as
`KeycloakClientOptionalClientScope` (Snowplow RESTActions). Sample: `samples/32-client-default-client-scope.yaml`.

Use it for **Keycloak >= 26.8.2**, whose Admin REST API answers 401 to a token that does not carry the built-in `kc-admin-api`
scope (CVE-2026-19688): a service-account client that calls `/admin/realms/...` needs `kc-admin-api` as a default scope.
Keycloak assigns it only to `admin-cli` and `security-admin-console`.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientDefaultClientScope
metadata:
  name: my-admin-client-kc-admin-api
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: my-realm
  clientId: my-admin-client
  clientScope: kc-admin-api
```

## Subgroups (`/tenants/team-a`)

`KeycloakGroup` creates top-level groups only. `KeycloakSubGroup` declares **one subgroup** by the full path of its parent and its name, at any
depth. The parent must exist (a `KeycloakGroup`, another `KeycloakSubGroup`, or a group made by hand); until it does the CR is not Ready and retries.
A subgroup that already exists at that path is **adopted**: Ready with the same id, no duplicate, nothing changed. `spec.attributes` (optional) owns
only the keys it lists. `parent` and `name` cannot be changed after create (delete the CR and create another). Deleting the CR removes that subgroup and,
with it, its own children (Keycloak deletes the subtree); its members stay users, and the parent and siblings are untouched. Contract:
[api.md](api.md#keycloaksubgroup--the-delegated-contract). Sample: `samples/33-subgroup.yaml`. Proven by the `subgroup` workflow on Keycloak 26.6.3 and 26.8.3.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakSubGroup
metadata:
  name: tenants-team-a-proj
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: my-realm
  parent: /tenants/team-a     # depth 3: /tenants/team-a/proj
  name: proj
```

## Approve a client that registered itself disabled (0.17.0)

A realm that lets agents register themselves (dynamic client registration with the `client-disabled` anonymous policy)
creates each client **disabled**, and somebody has to approve it. `KeycloakClientEnablement` is the narrow kind for that:
it adopts **one existing client** by `clientId` and writes `enabled`, nothing else. The caller needs no client-management
role: this KOG already holds the realm admin credential, and `view-clients` and `manage-clients` both expose every
confidential client's secret (measured on Keycloak 26.6.3).

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientEnablement
metadata:
  name: openclaw-approve
  annotations:
    krateo.io/deletion-policy: orphan
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  clientId: 3f1c6a52-0d5e-4a43-9c0e-2b1f8f6d7a10   # the clientId Keycloak generated for the registration
  enabled: true
```

- **Adopt-only.** The kind has no create verb. A `clientId` that does not exist creates nothing: the CR reports
  `Ready=False` and adopts the client as soon as it exists.
- **Never deletes.** The kind has no delete verb, so deleting the CR (with any `krateo.io/deletion-policy`) releases the
  finalizer and leaves the client exactly as it is, enabled or not.
- **Writes `enabled` only.** The update body is `clientId` and `enabled`; Keycloak keeps every other field of a client
  update that is absent from the body, so the client's redirect URIs, scopes, attributes and mappers round-trip unchanged
  (a live before/after diff of the whole representation shows only `enabled` changed). The kind is level-based like the
  others: a client disabled by hand is enabled again on the next resync.
- **Status mirrors, read-only:** `name`, `redirectUris`, `defaultClientScopes`, `optionalClientScopes` (and `id`,
  `clientId`), for a decider page to show. There is no `secret` field in the asset, so no status field can carry one, and
  the findby sends `?clientId=<clientId>`, so Keycloak answers with that one client rather than listing the realm's.
- `status.name` is absent when the client has no name (Keycloak omits an unset `name`), e.g. a registration without `client_name`.
- `enabled: false` disables a client the same way. Do not also declare `enabled` on a `KeycloakClient` CR of the same
  client: the two CRs would undo each other.

## Bind an authentication flow to a client by alias (0.19.0)

Keycloak stores a client's flow binding as `authenticationFlowBindingOverrides.<browser|direct_grant> = <flow UUID>`, and a
custom resource cannot reference another resource's status, so putting the UUID in `KeycloakClient` took two applies (apply
the flow, read its `status.id`, apply the client). `KeycloakClientFlowBinding` names the flow by **alias** and the client by
`clientId`; the controller resolves both at reconcile time and writes that one override key.

```yaml
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientFlowBinding
metadata:
  name: stepup-test-browser
spec:
  configurationRef:
    name: keycloak-admin
    namespace: krateo-system
  realm: krateo
  clientId: stepup-test
  type: browser            # browser | direct_grant
  flowAlias: stepup-browser
```

- **One apply, any order.** The binding can sit in the same manifest (or Helm release) as the flow and the client. Until
  both exist it is not Ready, and `status.reason` says which is missing (`client ... not found in realm ...`,
  `authentication flow with alias ... not found in realm ...`); it converges when they do. Nothing crash-loops.
- **Self-healing.** Each reconcile compares the client's current override with the id of the flow that has that alias. A
  flow recreated with a new id (a restored Keycloak, a re-imported realm), or an override changed by hand, is re-bound on the
  next reconcile, within the wait of the `KeycloakClient`/flow kinds (minutes on oasgen-provider 0.9x, seconds on 1.11.0).
  `status` carries `bound`, `flowId`, `currentFlowId`, `clientUuid` and `reason`.
  Measured in CI on Keycloak 26.6.3: a flow deleted out of band and recreated by its `KeycloakAuthenticationFlow` CR came back
  with the same id, so the new-id case is covered by pointing the override at another flow out of band, which the binding
  re-points within about a minute; a flow lost and recreated is re-bound in about three minutes (oasgen-provider 1.11.0).
  A missing client or flow shows in `status.reason` and in the Ready/Synced conditions (the apply's message).
- **Delete clears only that key.** Deleting the CR empties `authenticationFlowBindingOverrides.<type>` and nothing else: the
  client, the flow and the client's other override key stay. The finalizer is held until Keycloak no longer shows the key.
  (Keycloak refuses to delete a flow that a client still binds, so delete the binding before the flow.)
- **Validation.** `type` is an enum, `clientId`, `type` and `flowAlias` are required, and `clientId` and `type` are
  immutable after create (a change would bind the new target and leave the old override in place). `flowAlias` may be edited
  to re-point the binding.
- **How it writes.** One `PUT /clients/{uuid}` whose body is only `clientId` and the one override key. Keycloak's client
  update applies a representation field by field and each override key on its own (an empty value removes it), so there is
  no read-modify-write of the client, nothing to race a `KeycloakClient` update, and no other field is sent.
- **One writer per key, detected.** If a `KeycloakClient` of the same realm and `clientId` also declares
  `authenticationFlowBindingOverrides.<type>`, both controllers would write that key forever. The binding lists the
  `KeycloakClient` CRs of its namespace (Kubernetes API, as the controller's authn identity, which this chart lets `list
  keycloakclients` in the release namespace) and, when it finds one, reports `status.bound: false` with a `status.reason`
  that names it, shows a not-Ready condition, and writes nothing; the `KeycloakClient` keeps its value. Remove the key from
  the `KeycloakClient` and the binding becomes Ready. The check needs that list permission: for a binding in another
  namespace than the release, or with `executionIdentity.enabled: false` and no equivalent grant, the list is refused and
  the check is skipped (the binding still works). A `KeycloakClient` that omits the field leaves the override alone (its
  update merges that map with what Keycloak holds, `partialFields`; the CI e2e edits the client and checks the override
  survives).
- Delegated to Snowplow RESTActions, so it needs what `KeycloakClientOptionalClientScope` needs.

## Verify the admin-token path

ESO mints a fresh admin bearer token from Keycloak's token endpoint into
`keycloak-admin-token`; rest-dynamic-controller reads it per reconcile:

```console
$ kubectl -n krateo-system get externalsecret keycloak-admin-token
$ kubectl -n krateo-system get secret keycloak-admin-token -o jsonpath='{.data.token}' | base64 -d | cut -c1-20
```

If a CR stalls `Ready=False`, check the rdc logs and confirm the token Secret is
being refreshed (a stale token surfaces as 401s from the Admin API).

## A deletion that hangs

`kubectl delete` on a Keycloak CR can stay pending with the finalizer held. Two different causes
produce the same symptom; read the CR's `Ready` condition to tell which one you have. Both were
measured on oasgen-provider 0.80.0 with this chart's 0.10.0 (2026-11-17).

| `Ready` condition | cause | what clears it |
|---|---|---|
| `False/Creating`, message ends `existence check: reading external state via findby: unexpected status: 401` | the CR's credential is rejected while a create's outcome is still pending | **restore the credential** (normally the ESO-minted admin token). The delete then completes by itself: measured 66 s after the token came back, with no duplicate. The wait is bounded by the outage, not by the controller. |
| `False/CreateOutcomeUnknown`, message `cannot determine creation result - remove the krateo.io/external-create-pending annotation if it is safe to proceed` | a create's response was lost and the object cannot be found at Keycloak by the CR's identity | if the object **does** exist at Keycloak under that identity, the next existence check matches it and the delete proceeds. If you have **verified in Keycloak** that it was never created, remove the `krateo.io/external-create-pending` annotation. To release the CR without touching Keycloak at all, set `krateo.io/deletion-policy: orphan` first, but read the note below. |

**Orphan is not free in Keycloak.** Nothing is billed, but the object stays **live**: an orphaned
user can still sign in, an orphaned client keeps its secret and roles, and an orphaned group or role
mapping keeps granting access. A later CR with the same identity also **adopts** it silently, since
existence checks find objects by name. So orphan only after deciding that the object should keep
existing (or after removing it in Keycloak yourself). Otherwise a hung delete is the safer failure:
it is visible, and the case needs a person anyway.

A CR that also carries `krateo.io/external-create-succeeded` is not in the second state: its create was
recorded. **Do not remove the finalizer by hand**: under the default deletion policy that skips the
Keycloak delete and leaves the object behind with nothing pointing at it.

## The OAS assets

`helm/keycloak-config-kog/assets/<key>.yaml` is the hand-curated OpenAPI 3.0 subset each kind is
generated from, and it is the source of truth: edit it to change a kind's field surface. Field names
stay verbatim from Keycloak's official OAS so request bodies remain wire-compatible. (Until 0.7.0 the
README pointed at a generator script, `hack/gen_oas_assets.py`; it had stopped matching the shipped
assets several releases earlier and was removed.)
