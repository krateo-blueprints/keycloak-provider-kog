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
The CLAIM of a flow-binding slot (shared by KeycloakRealmFlowBinding and KeycloakClientFlowBinding).
A slot is what one binding writes: (realm, type) for the realm kind, (realm, clientId, type) for the client kind. Its owner is whoever
holds the CLAIM: one coordination.k8s.io Lease in the release namespace with a FIXED name derived from the slot (and from the Keycloak
address), so that the API server, not a list, makes the owner unique: POST creates it (201), 409 means somebody holds it.
holderIdentity is the holder's uid; annotations carry the holder's namespace and name, and what the holder bound:
  kog.krateo.io/bound = the last flow CONFIRMED bound, kog.krateo.io/next = the flow about to be bound (written BEFORE the write to
  Keycloak), so a delete finds the flow whatever happened in between. Every read of the claim and of the holder is a GET by name with a
  query (?pretty=false), which snowplow always sends to the API server (never to its copy). Writes carry the claim's resourceVersion.
*/ -}}
{{- define "keycloak-config-kog.claim.prefix" -}}
{{- .Values.keycloak.baseUrl | sha256sum | trunc 10 -}}
{{- end -}}
{{- define "keycloak-config-kog.claim.defs" -}}
def encok: all(explode[]; . < 1296);
def enc: "0123456789abcdefghijklmnopqrstuvwxyz" as $d | explode | map(if . < 1296 then ($d[(. / 36 | floor):((. / 36 | floor) + 1)] + $d[(. % 36):((. % 36) + 1)]) else "zz" end) | join("");
def lname($key): "kogflow-{{ include "keycloak-config-kog.claim.prefix" . }}-" + ($key | map(enc) | join("-"));
def keybad($key): (($key | all(.[]; encok)) | not) or ((lname($key) | length) > 253);
def keymsg: "the names of this binding cannot be turned into the name of its claim (a character outside the supported range, or the names are too long: at most about 100 characters in all): nothing is written";
def lpath($key): "/apis/coordination.k8s.io/v1/namespaces/{{ .Release.Namespace }}/leases/" + lname($key);
def hard($e): ([($e // []) | .[] | select((type != "object") or (.code != 404))] | length) > 0;
def has404($e): ([($e // []) | .[] | select((type == "object") and (.code == 404))] | length) > 0;
def has409($e): ([($e // []) | .[] | select((type == "object") and (.code == 409))] | length) > 0;
def hardp($e): ([($e // []) | .[] | select((type != "object") or ((.code != 404) and (.code != 409) and (.code != 201)))] | length) > 0;
def claim: (.claimget | if type == "object" and .kind == "Lease" then . else null end);
def holder: claim.spec.holderIdentity // "";
def ann($k): (claim.metadata.annotations // {})[$k] // "";
def cbound: ann("kog.krateo.io/bound");
def cnext: ann("kog.krateo.io/next");
def holderref: (ann("kog.krateo.io/holder-namespace") + "/" + ann("kog.krateo.io/holder-name"));
def mine: (claim != null) and (holder == .uid);
def claimunknown: hard(.claimGetError) or ((claim == null) and (has404(.claimGetError) | not));
def holdergone: has404(.holderError) or (((.holderobj | type) == "object") and ((.holderobj.metadata.uid // "") != holder));
def claimbody($key; $b; $n): {apiVersion: "coordination.k8s.io/v1", kind: "Lease",
  metadata: {name: lname($key), namespace: "{{ .Release.Namespace }}",
             annotations: {"kog.krateo.io/holder-namespace": .namespace, "kog.krateo.io/holder-name": .name, "kog.krateo.io/bound": $b, "kog.krateo.io/next": $n}},
  spec: {holderIdentity: .uid}};
def withann($base; $b; $n): $base | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/bound": $b, "kog.krateo.io/next": $n});
def takeoverbody: .uid as $u | .namespace as $ns | .name as $nm | claim
  | .spec.holderIdentity = $u
  | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/holder-namespace": $ns, "kog.krateo.io/holder-name": $nm});
def handoverbody($cl; $suid; $sns; $sname; $sb): $cl
  | .spec.holderIdentity = $suid
  | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/holder-namespace": $sns, "kog.krateo.io/holder-name": $sname, "kog.krateo.io/bound": $sb, "kog.krateo.io/next": ""});
def othermsg: "another binding holds the claim of this slot (\(holderref), the first to claim it); this one writes nothing";
def gatew($w; $ex): if $w == null then {ok: true}
  else ([($ex // []) | arrays | .[] | select((.requirement // "") != "DISABLED")]) as $e
    | ($e | length) as $n
    | ([$e[] | select((.authenticationConfig // "") != "")] | length) as $c
    | ($w.executions // 0) as $wn | ($w.configured // 0) as $wc
    | {ok: (($n >= $wn) and ($c >= $wc)), n: $n, c: $c, wn: $wn, wc: $wc} end;
def gatemsgw($fa; $w; $ex): gatew($w; $ex) | "authentication flow \($fa) is not complete: \(.n) of \(.wn) steps, \(.c) of \(.wc) configured";
{{- end -}}
{{- /* The four claim stages of an APPLY (POST claim, GET it fresh, GET the holder, take over a holder that is gone). Params: root, after, hdr, key, guard, plural. */ -}}
{{- define "keycloak-config-kog.claim.take" -}}
{{- $r := .root }}
- name: claimpost
  dependsOn:
    name: {{ .after }}
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      {{ .hdr }}
      {{ .key }} as $key
      | if ({{ .guard }}) and (keybad($key) | not) then [{body: claimbody($key; ""; "")}] else [] end
  verb: POST
  headers:
    - "Content-Type: application/json"
  path: /apis/coordination.k8s.io/v1/namespaces/{{ $r.Release.Namespace }}/leases
  payload: '${ .body }'
  continueOnError: true
  errorKey: claimPostError
- name: claimget
  dependsOn:
    name: claimpost
  path: >-
    ${ {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
    {{ .hdr }}
    lpath({{ .key }}) + "?pretty=false" }
  continueOnError: true
  errorKey: claimGetError
- name: holderobj
  dependsOn:
    name: claimget
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      if (claim != null) and (mine | not)
      then [{ns: ann("kog.krateo.io/holder-namespace"), n: ann("kog.krateo.io/holder-name")}] else [] end
  path: '${ "/apis/{{ $r.Values.resourceGroup }}/v1/namespaces/" + (.ns | @uri) + "/{{ .plural }}/" + (.n | @uri) + "?pretty=false" }'
  continueOnError: true
  errorKey: holderError
- name: takeover
  dependsOn:
    name: holderobj
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      {{ .hdr }}
      {{ .key }} as $key
      | if (claim != null) and (mine | not) and holdergone then [{path: lpath($key), body: takeoverbody}] else [] end
  verb: PUT
  headers:
    - "Content-Type: application/json"
  path: '${ .path }'
  payload: '${ .body }'
  continueOnError: true
  errorKey: takeoverError
{{- end -}}

{{- /* The delete decision of KeycloakRealmFlowBinding (the execs, rebind, handover and claimdel iterators and the filter share it): see restactions-realmflowbinding.yaml. */ -}}
{{- define "keycloak-config-kog.realmflowbinding.decide" -}}
def decide:
  .flowAlias as $fa | .realm as $realm | .type as $t | .uid as $u
  | {browser: "browserFlow", directGrant: "directGrantFlow", resetCredentials: "resetCredentialsFlow"}[.type] as $field
  | {browser: "browser", directGrant: "direct grant", resetCredentials: "reset credentials"}[.type] as $builtin
  | (if (.rlm | type) == "object" and ((.rlm.realm // "") != "") then .rlm else null end) as $r
  | (($r[$field]) // "") as $cur
  | cbound as $b
  | cnext as $n
  | (.peers | if type == "object" and ((.items | type) == "array") then .items else null end) as $pl
  | (($pl // []) | map(select((.spec.realm == $realm) and (.spec.type == $t) and (.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))) | sort_by([.metadata.creationTimestamp, .metadata.uid])) as $others
  | ($others[0]) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | has404(.claimGetError) as $noclaim
  | {realm: $realm, type: $t, field: $field, sa: $sa, swait: ($s.spec.waitFor // null), suid: ($s.metadata.uid // ""), sns: ($s.metadata.namespace // ""), sname: ($s.metadata.name // "")}
    + (if $r == null then {gone: true, release: true, sbound: ""}
       elif claimunknown then {unknown: "the claim of this slot cannot be read"}
       elif ($noclaim | not) and (mine | not) then {release: false, write: false}
       elif $noclaim and ($pl == null) then {unknown: "the list of bindings cannot be read and no claim exists"}
       elif $noclaim and (($others | length) > 0) then {release: false, write: false}
       else (($cur == $fa) or (($b != "") and ($cur == $b)) or (($n != "") and ($cur == $n))) as $holds
         | if ($holds | not) then {release: true, write: false, sbound: (if ($sa != "") and ($cur == $sa) then $sa else "" end)}
           elif $s == null then {release: true, write: true, target: $builtin, sbound: ""}
           elif $sa == $cur then {release: true, write: false, sbound: $sa}
           elif ($sf != null) and (gatew($s.spec.waitFor // null; .execs).ok) then {release: true, write: true, target: $sa, sbound: $sa}
           else {release: true, write: true, target: $builtin, sbound: ""} end
       end);
{{- end -}}

{{- /* The delete decision of KeycloakClientFlowBinding (the execs, clear, handover and claimdel iterators and the filter share it): see restactions-clientflowbinding.yaml. */ -}}
{{- define "keycloak-config-kog.clientflowbinding.decide" -}}
def decide:
  .flowAlias as $fa | .realm as $realm | .clientId as $cid | .type as $t | .uid as $u
  | ((([.client // [] | arrays | .[] | select(.clientId == $cid)])[0]) // null) as $c
  | (.peers | if type == "object" and ((.items | type) == "array") then .items else null end) as $pl
  | (($pl // []) | map(select((.spec.realm == $realm) and (.spec.clientId == $cid) and (.spec.type == $t) and (.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))) | sort_by([.metadata.creationTimestamp, .metadata.uid])) as $others
  | ($others[0]) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | ((($c.authenticationFlowBindingOverrides // {})[$t]) // "") as $cur
  | has404(.claimGetError) as $noclaim
  | {realm: $realm, type: $t, cid: $cid, cu: ($c.id // ""), sa: $sa, swait: ($s.spec.waitFor // null), suid: ($s.metadata.uid // ""), sns: ($s.metadata.namespace // ""), sname: ($s.metadata.name // "")}
    + (if $c == null then {gone: true, release: true, sbound: ""}
       elif claimunknown then {unknown: "the claim of this slot cannot be read"}
       elif ($noclaim | not) and (mine | not) then {release: false, write: false}
       elif $noclaim and ($pl == null) then {unknown: "the list of bindings cannot be read and no claim exists"}
       elif $noclaim and (($others | length) > 0) then {release: false, write: false}
       elif ((($c.authenticationFlowBindingOverrides // {}) | has($t)) | not) then {release: true, write: false, sbound: ""}
       elif $s == null then {release: true, write: true, target: "", sbound: ""}
       elif ($sf != null) and ($sf.id == $cur) then {release: true, write: false, sbound: $sa}
       elif ($sf != null) and (gatew($s.spec.waitFor // null; .execs).ok) then {release: true, write: true, target: $sf.id, sbound: $sa}
       else {release: true, write: true, target: "", sbound: ""} end);
{{- end -}}
