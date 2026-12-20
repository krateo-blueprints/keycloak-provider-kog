# Brokered external identity provider

A generic scenario: an **upstream** realm plays the external identity provider (it authenticates users and says which team each one
is in), and a **downstream** realm trusts it over OIDC and over SAML 2.0, turning the upstream team into a downstream group. All of
it is declared with the keycloak-config-kog custom resources; nothing is created through the admin API.

| File | Declares |
| --- | --- |
| `00-configurations.yaml` | one `Keycloak<Kind>Configuration` per kind (admin bearer token) |
| `10-upstream.yaml` | realm `upstream`, groups `team-a` / `team-b`, an OIDC confidential client and a SAML client, both with protocol mappers that put the user's groups in the id-token `groups` claim and the SAML `groups` attribute |
| `20-upstream-users.yaml` | six users (`oidc-a`, `oidc-b`, `oidc-none`, `saml-a`, `saml-b`, `saml-none`); passwords from Secrets `pw-<username>` |
| `30-downstream-oidc.yaml` | realm `downstream`, groups `downstream-a` / `downstream-b`, the application client, the `upstream-oidc` identity provider and its `oidc-advanced-group-idp-mapper` mappers |
| `40-downstream-saml.yaml` | the `upstream-saml` identity provider, `saml-user-attribute-idp-mapper` mappers for email and names, and the `saml-advanced-group-idp-mapper` mappers |
| `50-saml-badcert.yaml` | a second SAML provider that pins a wrong certificate (negative control) |
| `70-saml-descriptor.yaml` | three SAML providers with no pinned certificate: signing keys from a metadata descriptor URL (right realm, another realm, flag off) |
| `60-saml-slo.yaml` | a third realm served under the URL the upstream realm calls, with its SAML provider: the arm where SAML single logout works |

Placeholders (`__NS__`, `__PUBLIC__`, `__INTERNAL__`, `__DSLO_URL__`, `__UPSTREAM_URL__`, `__SAML_CERT__`) are replaced by `ci/run.sh`. Secrets, never in a CR: the
upstream OIDC client secret (`broker-client-secret`, key `password`, used by both the upstream client and the downstream provider)
and the user passwords. The SAML provider needs the upstream realm's signing certificate, which exists only after the realm does:
`ci/run.sh` reads it from the realm's public SAML descriptor and renders it into `40-downstream-saml.yaml`.

`ci/run.sh` is the CI proof (workflow `brokered-idp`): it installs the chart on kind, applies the manifests, and plays a browser's
brokered sign-in with curl per protocol, then reads the admin API (read-only) for the federated identity link and group membership.

## What else the run measures

- **Separate host name**: the upstream realm sets `attributes.frontendUrl` to a second in-cluster Service of the same Keycloak. Its
  `.well-known` issuer and SAML descriptor endpoints must use that host while the downstream realm keeps the default one, and both
  brokered sign-ins still pass through one cookie jar.
- **User status**: a user created disabled is refused over both protocols. `KeycloakUser.enabled` is create-only, so the run measures
  that editing it on the CR changes nothing. For a user removed upstream after signing in, it prints what the already-federated
  downstream user does (still enabled, sessions, whether its refresh token still works).
- **Propagation**: with `syncMode: FORCE` on the providers and mappers, a changed team moves the downstream user from one group to
  the other at the next sign-in and only then. The SAML arm deletes and re-declares the upstream user (group membership is create-only
  on the CR); the OIDC arm changes the mapper CR, because the OIDC link is keyed by the upstream user id.
- **Groups**: a `KeycloakGroup` attribute update is read back through the admin API, a rename is attempted, and deleting the CR removes
  the group while the other group is untouched.

`MEASURED` lines are facts recorded for the report, `FINDING` lines are limits of the chart, and neither counts as a failure.

## Signature check and revocation

- `50-saml-badcert.yaml` declares a second SAML provider (with its own upstream client) that pins a different, run-time generated
  certificate: its sign-in must be refused and create no downstream user, while the provider with the right certificate accepts.
- Revocation is measured, not assumed. The upstream OIDC client declares a back-channel logout URL and the SAML client a logout service
  URL, both pointing at the downstream providers; the run then ends the upstream user's sessions, disables the user, and deletes the
  user, and prints for each whether the downstream session count drops and whether a downstream refresh is refused (`VERDICT` lines).
- Bound: the downstream realm's `ssoSessionIdleTimeout` is shortened on the `KeycloakRealm` CR and an idle downstream session's refresh
  is refused while one that keeps refreshing stays valid.

## SAML without a pinned certificate: keys from a descriptor URL

Keycloak (read in 26.6.3 and 26.8.3; the three classes below are identical in both) can take the IdP's signing keys from its SAML
descriptor at sign-in time instead of from `signingCertificate`:

```yaml
config:
  singleSignOnServiceUrl: <upstream>/realms/<realm>/protocol/saml    # explicit: it is NOT derived from the descriptor
  metadataDescriptorUrl: <upstream>/realms/<realm>/protocol/saml/descriptor
  useMetadataDescriptorUrl: "true"                                   # without this the URL is only used by the admin console import
  validateSignature: "true"
```

- `SAMLEndpoint.getIDPKeyLocator()` uses a `SamlMetadataKeyLocator` only when `metadataDescriptorUrl` is non-blank **and**
  `useMetadataDescriptorUrl` is true; otherwise it builds a `HardcodedKeyLocator` from `signingCertificate`, which is empty here, so every
  signed assertion fails. The locator is consulted only when `validateSignature` is true (`SAMLEndpoint` checks `config.isValidateSignature()`
  before verifying a response, an assertion or a logout request); with it false nothing is verified at all.
- The keys are fetched with an HTTP GET of the descriptor on the first sign-in, by `SamlMetadataPublicKeyLoader` through the
  `PublicKeyStorageProvider` cache, and reloaded when the cached entry expires (the descriptor's `validUntil` / `cacheDuration`) or when no
  cached key matches the signature's key name. Only the first `X509Certificate` of each `KeyDescriptor` is used. Nothing is fetched at create
  time: creating the provider does not contact the URL.
- `SAMLIdentityProviderConfig.validate()` rejects `useMetadataDescriptorUrl: "true"` with a blank `metadataDescriptorUrl`.

The run declares three providers in `70-saml-descriptor.yaml`, each with its own upstream client and user, all with the same advanced
group mapper as `upstream-saml`:

| Provider | Descriptor URL | `useMetadataDescriptorUrl` | Expected, and checked |
| --- | --- | --- | --- |
| `upstream-saml-desc` | the upstream realm's | `"true"` | sign-in succeeds and the user lands in `downstream-a` |
| `upstream-saml-descwrong` | another realm's (different keys) | `"true"` | refused, no downstream user (control) |
| `upstream-saml-descoff` | the upstream realm's | `"false"` | refused, no downstream user (control) |

Measured on Keycloak 26.6.3 and 26.8.3 (both oasgen legs): the first provider signs in (`RESULT=callback`, one federated identity
`upstream-saml-desc`, group `/downstream-a`); both controls are refused at the broker endpoint with HTTP 400 and create no downstream
user. So `useMetadataDescriptorUrl: "true"`, `metadataDescriptorUrl` and an explicit `singleSignOnServiceUrl` are enough: no
`signingCertificate` is needed, and the keys follow the descriptor. The descriptor URL alone, without the flag, is not enough (second
control). The email, first name and last name are imported by `saml-user-attribute-idp-mapper` mappers as for `upstream-saml`; without
them the first broker login stops at a profile page.

## Does an upstream logout, disable or delete end the downstream session?

Measured on Keycloak 26.6.3 (`MEASURED` / `VERDICT` / `PASS` lines in the run log, each with a control):

| Upstream action | OIDC provider | SAML provider |
| --- | --- | --- |
| admin logout of the user's sessions | downstream session survives | survives, **unless** the logout URL is the downstream realm's own URL (below) |
| user deleted through its CR | survives, no logout is sent | survives, no logout is sent |
| user disabled | upstream session survives too, nothing is sent | same |

- **OIDC back-channel logout cannot work.** Keycloak's OIDC broker has no receiver for a `logout_token`: its endpoint class only has
  the `GET .../endpoint/logout_response` that completes a logout the downstream started, and every POST (`logout_response`,
  `backchannel-logout`, the provider root) answers 405. Declaring `backchannel.logout.url` on the upstream client and
  `backchannelSupported` on the provider is accepted and has no effect on the downstream session.
- **SAML single logout works, with one condition, and it is a URL, not a binding.** The upstream tries a SOAP back-channel first
  (`Can't do SOAP backchannel logout. No SingleLogoutService SOAP Binding registered for client ...; fallback on legacy backchannel
  logout`) and falls back to a signed, form-posted `LogoutRequest` to `saml_single_logout_service_url_post` of the upstream client.
  The downstream provider refuses a request whose `Destination` is not its own URL for the endpoint
  (`SAMLEndpoint`, `DestinationValidator`); it logs the event `IDENTITY_PROVIDER_RESPONSE_ERROR ... error="invalid_saml_response",
  reason="invalid_destination"` and nothing at the other levels, so the session survives silently. A realm whose URL is the public host
  therefore cannot be reached on an in-cluster URL; in the working arm the downstream realm's `frontendUrl` is the very URL the upstream
  client calls. Second condition, **below Keycloak 26.8.0 only**: the downstream provider must declare `config.singleLogoutServiceUrl` (the upstream's
  logout endpoint) on its `KeycloakIdentityProvider` CR; the request is then processed and its `LogoutResponse` can be built. Without it the
  run measures (26.6.3) that the session survives although the request was received (`** logout request` debug line). From 26.8.0
  (keycloak/keycloak commit 715cb9c3ed, #53242: absent in 26.7.5 and 26.6.10) a provider without the URL skips the `LogoutResponse`
  (`IdP '...' has no Single Logout Service URL; skipping LogoutResponse`, debug) and the logout completes (measured on 26.8.3: downstream
  session ended, refresh refused). The URL stays **recommended** there: without it no `LogoutResponse` goes back to the upstream IdP. The run
  gates its negative control on the server version (`/admin/serverinfo`) and fails on a version it cannot parse. Both client attributes (`saml_single_logout_service_url_post`, `saml.authnstatement` so that the assertion carries the
  `SessionIndex` the provider uses to find the session) are declared on the `KeycloakClient` CR; the realm URL is `attributes.frontendUrl`
  on the `KeycloakRealm` CR.
- **A SOAP single logout service does not help.** Declaring `saml_single_logout_service_url_soap` on the client makes the upstream POST
  a SOAP envelope; the downstream endpoint has no SOAP binding, answers an HTML error page, and the upstream logs
  `SOAPExceptionImpl: Invalid Content-Type:text/html`. The session survives.
- **Disable and delete send nothing.** Only an explicit logout of sessions makes the upstream attempt a logout (and `KeycloakUser.enabled`
  is create-only, so disabling is a test-only admin call in the run).
- **What always bounds a downstream session**: the downstream realm's `ssoSessionIdleTimeout` (an idle session's refresh is refused, one that
  keeps refreshing is not; Keycloak adds a 120 s window) and `ssoSessionMaxLifespan` (the cap for an active one), both on the `KeycloakRealm`
  CR. Outside the CRs, a downstream user can be disabled or its sessions logged out through the admin API.

Debug logging of `org.keycloak.broker.saml` and `org.keycloak.protocol.saml` is switched on for the CI Keycloak only
(`keycloak.additionalOptions` `log-level` of the chart, `KC_LOG_LEVEL` in `tests/lib/kind-stack.sh`).
