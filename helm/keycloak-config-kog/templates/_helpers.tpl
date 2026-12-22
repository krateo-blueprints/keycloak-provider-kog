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
jq definitions shared by the flow-binding RESTActions (realm and client kind): WHICH binding owns a slot.
A slot is what one binding writes: (realm, type) for KeycloakRealmFlowBinding, (realm, clientId, type) for KeycloakClientFlowBinding.
The caller passes `slot` as a filter over one binding object of the list (`.spec...`), written in terms of variables it has bound.
The list is the cluster-wide list of the kind's own objects (stage `peers`), the objects being deleted included while they still
have the finalizer. The owner is the OLDEST of them by creationTimestamp, then uid. Only the owner writes.
Input of every definition: the RESTAction's root (extras: uid, name, namespace, ...; stage results: peers, peersError).
An unreadable list, or a list that does not contain this very object (a stale list), is UNKNOWN, never "no other binding".
*/ -}}
{{- define "keycloak-config-kog.owner.defs" -}}
def perrs: (.peersError // []) | if type == "array" then . else [.] end;
def plist: if (perrs | length) > 0 or ((.peers | type) != "object") or ((.peers.items | type) != "array") then null else .peers.items end;
def slotof(f): ((plist // []) | map(select(f))) | sort_by([.metadata.creationTimestamp, .metadata.uid]);
def me(f): .uid as $u | (slotof(f) | map(select(.metadata.uid == $u)))[0];
def ownerof(f): slotof(f)[0];
def known(f): (plist != null) and (me(f) != null);
def amowner(f): .uid as $u | ownerof(f).metadata.uid == $u;
def ownername(f): ownerof(f) | "\(.metadata.namespace)/\(.metadata.name)";
def boundflow(f): me(f).status.boundFlow // "";
def pmsg: if plist == null then "cannot determine which binding owns this slot: listing the bindings failed" else "cannot determine which binding owns this slot: this object is not in the list yet" end;
def gatew($w; $ex): if $w == null then {ok: true}
  else ([($ex // []) | arrays | .[] | select((.requirement // "") != "DISABLED")]) as $e
    | ($e | length) as $n
    | ([$e[] | select((.authenticationConfig // "") != "")] | length) as $c
    | ($w.executions // 0) as $wn | ($w.configured // 0) as $wc
    | {ok: (($n >= $wn) and ($c >= $wc)), n: $n, c: $c, wn: $wn, wc: $wc} end;
def gatemsgw($fa; $w; $ex): gatew($w; $ex) | "authentication flow \($fa) is not complete: \(.n) of \(.wn) steps, \(.c) of \(.wc) configured";
{{- end -}}

{{- /* The delete decision of KeycloakRealmFlowBinding (used by the iterator of the rebind stage and by the filter): see restactions-realmflowbinding.yaml. */ -}}
{{- define "keycloak-config-kog.realmflowbinding.decide" -}}
def decide:
  .flowAlias as $fa | .realm as $realm | .type as $t | .uid as $u
  | {browser: "browserFlow", directGrant: "directGrantFlow", resetCredentials: "resetCredentialsFlow"}[.type] as $field
  | {browser: "browser", directGrant: "direct grant", resetCredentials: "reset credentials"}[.type] as $builtin
  | (if (.rlm | type) == "object" and ((.rlm.realm // "") != "") then .rlm else null end) as $r
  | (($r[$field]) // "") as $cur
  | boundflow((.spec.realm == $realm and .spec.type == $t)) as $bf
  | known((.spec.realm == $realm and .spec.type == $t)) as $kn
  | (if $kn then amowner((.spec.realm == $realm and .spec.type == $t)) else false end) as $own
  | ((slotof((.spec.realm == $realm and .spec.type == $t)) | map(select((.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))))[0]) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | {realm: $realm, field: $field, flow: $fa} + (
      if $r == null then {gone: true}
      elif ($cur != $fa) and (($bf == "") or ($cur != $bf)) then {write: false}
      elif ($kn | not) then {unknown: true}
      elif ($own | not) then {write: false}
      elif $s == null then {write: true, target: $builtin}
      elif $sa == $cur then {write: false}
      elif ($sf != null) and (gatew($s.spec.waitFor // null; .execs).ok) then {write: true, target: $sa}
      else {write: true, target: $builtin} end);
{{- end -}}

{{- /* The delete decision of KeycloakClientFlowBinding (used by the iterator of the clear stage and by the filter): see restactions-clientflowbinding.yaml. */ -}}
{{- define "keycloak-config-kog.clientflowbinding.decide" -}}
def decide:
  .clientId as $cid | .realm as $realm | .type as $t | .uid as $u | .flowAlias as $fa
  | ((([.client // [] | arrays | .[] | select(.clientId == $cid)])[0]) // null) as $c
  | known((.spec.realm == $realm and .spec.clientId == $cid and .spec.type == $t)) as $kn
  | (if $kn then amowner((.spec.realm == $realm and .spec.clientId == $cid and .spec.type == $t)) else false end) as $own
  | ((slotof((.spec.realm == $realm and .spec.clientId == $cid and .spec.type == $t)) | map(select((.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))))[0]) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | ((($c.authenticationFlowBindingOverrides // {})[$t]) // "") as $cur
  | {realm: $realm, type: $t, cid: $cid} + (
      if $c == null then {gone: true}
      elif ((($c.authenticationFlowBindingOverrides // {}) | has($t)) | not) then {write: false}
      elif ($kn | not) then {unknown: true}
      elif ($own | not) then {write: false}
      elif $s == null then {write: true, target: "", cu: $c.id}
      elif ($sf != null) and ($sf.id == $cur) then {write: false}
      elif ($sf != null) and (gatew($s.spec.waitFor // null; .execs).ok) then {write: true, target: $sf.id, cu: $c.id}
      else {write: true, target: "", cu: $c.id} end);
{{- end -}}
