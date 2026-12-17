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

Placeholders (`__NS__`, `__PUBLIC__`, `__INTERNAL__`, `__SAML_CERT__`) are replaced by `ci/run.sh`. Secrets, never in a CR: the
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
