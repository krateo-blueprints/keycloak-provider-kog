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
(the username) and the lookup answer in .user. It binds $found (the account under the name, case-insensitively, or
null), $mismatch (spec.expectedUserId is set and $found has another id) and $usr (what the stage acts on: $found, or
null on a mismatch, which every stage reads as "nothing to act on"). Written once so that no stage can pick the user
by name alone. spec.expectedUserId unset or empty: $usr is $found, exactly as without the field.
*/}}
{{- define "keycloak-config-kog.membershipUser" -}}
((([.user // [] | arrays | .[] | select(((.username // "") | ascii_downcase) == ($u | ascii_downcase))])[0]) // null) as $found
          | ((.spec.expectedUserId // "") as $want | $found != null and $want != "" and ($found.id // "") != $want) as $mismatch
          | (if $mismatch then null else $found end) as $usr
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
