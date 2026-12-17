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
