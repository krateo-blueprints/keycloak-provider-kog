{{- define "keycloak-config-kog.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* configmap name holding the OAS for a given resource key */}}
{{- define "keycloak-config-kog.cmName" -}}
{{- printf "%s-%s" .root.Release.Name .key -}}
{{- end -}}

{{- /*
The effective restDefinitions: this chart's own values.yaml defaults, with the supplied values merged
over them. `helm upgrade --reuse-values` upgrades with the PREVIOUS release's values and does not apply
the new chart's defaults, so a key added since (e.g. userprofile in 0.7.0) would be missing and a
template reading it would fail with a nil pointer. Helm does not expose values.yaml through .Files,
so the defaults live in files/restDefinitions.defaults.yaml (CI keeps it equal to values.yaml's).
Every template reads restDefinitions through this helper.
*/ -}}
{{- define "keycloak-config-kog.restDefinitions" -}}
{{- $defaults := .Files.Get "files/restDefinitions.defaults.yaml" | fromYaml | default dict -}}
{{- toYaml (mergeOverwrite (deepCopy $defaults) (.Values.restDefinitions | default dict)) -}}
{{- end -}}

{{- /* The client_credentials token endpoint: auth.externalSecret.tokenEndpoint when set, otherwise derived
from keycloak.baseUrl, so the token is minted by the same Keycloak the controllers call (a path prefix
in baseUrl, e.g. /keycloak, is carried over). */ -}}
{{- define "keycloak-config-kog.tokenEndpoint" -}}
{{- $te := (.Values.auth.externalSecret).tokenEndpoint | default "" -}}
{{- if $te -}}
{{- $te -}}
{{- else -}}
{{- printf "%s/realms/master/protocol/openid-connect/token" (.Values.keycloak.baseUrl | trimSuffix "/") -}}
{{- end -}}
{{- end -}}

{{- /*
The account a KeycloakUserGroupMembership stage acts on, as jq text to splice into a filter or an iterator that has $u
(the username) and the lookup answer in .user. Written once so that no stage can pick the user another way.
It binds:
  $aid       spec.accountId ("" when unset). Set: the account is found BY THAT ID and the username is ignored, also the one
             the controller copies from the status into the extras (it is the account's current name, not an input).
  $who       what the reason messages call the account: the username, or "account id <id>".
  $found     the account: by name (the lookup answers a list; the name is matched case-insensitively, or null) or by id (the
             lookup answers ONE object, which counts only if it carries exactly the asked id).
  $unsure    by id only: the answer is not an object with the asked id and not a recorded 404 either (another id, a body
             that is not an object, an empty answer). Never read as "absent": the observe and the delete filters raise on it,
             the iterators act on nothing.
  $mismatch  by name only: spec.expectedUserId is set and $found has another id.
  $usr       what the stage acts on: $found, or null on a mismatch or an unsure answer ("nothing to act on").
spec.accountId and spec.expectedUserId unset: $usr is $found, exactly as before these fields existed.
*/}}
{{- define "keycloak-config-kog.membershipUser" -}}
(.spec.accountId // "") as $aid
          | (if $aid != "" then "account id " + $aid else $u end) as $who
          | ([.userError // [] | .[] | select(type == "object" and .code == 404)] | length > 0) as $gone
          | (if $aid == "" then ((([.user // [] | arrays | .[] | select(((.username // "") | ascii_downcase) == ($u | ascii_downcase))])[0]) // null)
             elif (.user | type) == "object" and ((.user.id // "") == $aid) then .user
             else null end) as $found
          | ($aid != "" and $found == null and ((.user | type) != "null" or ($gone | not))) as $unsure
          | ((.spec.expectedUserId // "") as $want | $aid == "" and $found != null and $want != "" and ($found.id // "") != $want) as $mismatch
          | (if $mismatch or $unsure then null else $found end) as $usr
{{- end }}

{{- /*
The path of the account lookup of a KeycloakUserGroupMembership stage, as jq text for a `${ }` path. By id (spec.accountId set):
GET /users/<id>, the id escaped as ONE path segment (@uri; 404 when nobody has it). By name: the exact username search, as before.
*/}}
{{- define "keycloak-config-kog.membershipUserPath" -}}
if (.spec.accountId // "") != "" then "/admin/realms/" + .realm + "/users/" + (.spec.accountId | @uri) else "/admin/realms/" + .realm + "/users?exact=true&username=" + (.username|@uri) end
{{- end }}

{{- /*
jq of the update RESTAction of KeycloakAuthenticationExecution (spec.waitFor), one text for the write and for the message.
`state` over the request context: e = the matched entry (null when absent); wait = true while a sub-flow that is still DISABLED
must not be switched on; n of wn = steps and sub-flows inside it, at any depth, whose requirement is not DISABLED;
c of wc = those with an authenticator config.
*/}}
{{- define "keycloak-config-kog.executionGate" -}}
def state:
  (.subFlow // false) as $sub
  | (.alias // "") as $alias
  | (.provider // "") as $prov
  | ([(.list // []) | arrays | .[]]) as $l
  | ([range(0; $l | length)
      | select((($l[.].level // 0) == 0)
          and (if $sub then (($l[.].authenticationFlow // false) and ($l[.].displayName == $alias))
               else ($l[.].providerId == $prov) end))][0]) as $i
  | (if $i == null then null else $l[$i] end) as $e
  | (.spec.waitFor // null) as $w
  | if ($e == null) or ($sub | not) or ($w == null) then {e: $e, wait: false}
    else ($l[($i + 1):]) as $rest
      | ([range(0; $rest | length) | select(($rest[.].level // 0) == 0)][0]) as $end
      | [$rest[0:($end // ($rest | length))][] | select((.requirement // "") != "DISABLED")] as $in
      | ($in | length) as $n
      | ([$in[] | select((.authenticationConfig // "") != "")] | length) as $c
      | ($w.executions // 0) as $wn
      | ($w.configured // 0) as $wc
      | {e: $e, n: $n, c: $c, wn: $wn, wc: $wc,
         wait: ((($e.requirement // "") == "DISABLED") and ((.spec.requirement // "DISABLED") != "DISABLED")
                and (($n < $wn) or ($c < $wc)))}
    end;
{{- end -}}

{{- /* TLS for internal connections, as an option: the CA of the token call (auth.externalSecret.caProvider). Renders nothing; it only refuses.
One named check so that it can be changed in one place. */ -}}
{{- define "keycloak-config-kog.checkCA" -}}
{{- $ca := (.Values.auth.externalSecret).caProvider | default dict -}}
{{- if or $ca.name $ca.key -}}
{{- if not (and $ca.name $ca.key) -}}
{{- fail "auth.externalSecret.caProvider needs both name and key: the name of the ConfigMap or Secret and the key that holds the CA in PEM form" -}}
{{- end -}}
{{- if not (hasPrefix "https://" (include "keycloak-config-kog.tokenEndpoint" .)) -}}
{{- fail (printf "auth.externalSecret.caProvider is set but the token endpoint %q is not an https URL: a CA belongs to a connection with TLS; set keycloak.baseUrl (or auth.externalSecret.tokenEndpoint) to https, or leave caProvider empty" (include "keycloak-config-kog.tokenEndpoint" .)) -}}
{{- end -}}
{{- if not (hasPrefix "https://" .Values.keycloak.baseUrl) -}}
{{- fail (printf "auth.externalSecret.caProvider is set but keycloak.baseUrl %q is not an https URL: a CA belongs to a connection with TLS" .Values.keycloak.baseUrl) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* TLS for internal connections, as an option: the CA of the endpoint Secret (keycloak.caSecretRef). Renders nothing; it only refuses. */ -}}
{{- define "keycloak-config-kog.checkCASecret" -}}
{{- $cs := (.ctx.Values.keycloak).caSecretRef | default dict -}}
{{- if or $cs.name $cs.key $cs.namespace -}}
{{- if not (and $cs.name $cs.key) -}}
{{- fail "keycloak.caSecretRef needs both name and key: the name of the Secret that holds only the public CA certificate, and the key in it" -}}
{{- end -}}
{{- if not (hasPrefix "https://" .ctx.Values.keycloak.baseUrl) -}}
{{- fail (printf "keycloak.caSecretRef is set but keycloak.baseUrl %q is not an https URL: a CA belongs to a connection with TLS" .ctx.Values.keycloak.baseUrl) -}}
{{- end -}}
{{- if not .ctx.Values.auth.externalSecret.enabled -}}
{{- fail "keycloak.caSecretRef is set but auth.externalSecret.enabled is false: the endpoint Secret that carries the CA is written by that ExternalSecret" -}}
{{- end -}}
{{- if not .delegated -}}
{{- fail "keycloak.caSecretRef is set but no delegated kind is enabled: only the endpoint Secret of the delegated kinds carries the CA, so it would have no effect" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* Name of the objects that read the CA Secret (keycloak.caSecretRef): <release>-ca, and <namespace>-<release>-ca when the Secret is in
another namespace, because the Role and RoleBinding then live THERE and two releases of the same name in different namespaces would meet.
At most 56 characters (the suffix -reader keeps it within 63): longer names are cut and given a hash of the whole. */ -}}
{{- define "keycloak-config-kog.caName" -}}
{{- $ns := ((.Values.keycloak).caSecretRef).namespace | default .Release.Namespace -}}
{{- $n := printf "%s-ca" .Release.Name -}}
{{- if ne $ns .Release.Namespace -}}{{- $n = printf "%s-%s-ca" .Release.Namespace .Release.Name -}}{{- end -}}
{{- if gt (len $n) 56 -}}{{- $n = printf "%s-%s" ($n | trunc 47 | trimSuffix "-") (sha256sum $n | trunc 8) -}}{{- end -}}
{{- $n -}}
{{- end -}}

