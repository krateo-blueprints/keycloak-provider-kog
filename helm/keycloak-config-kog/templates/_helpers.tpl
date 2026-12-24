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
def fieldof($t): {browser: "browserFlow", directGrant: "directGrantFlow", resetCredentials: "resetCredentialsFlow"}[$t];
def b36: ("0123456789abcdefghijklmnopqrstuvwxyz") as $d | if . < 36 then $d[.:(. + 1)] else ((. / 36 | floor) | b36) + $d[(. % 36):((. % 36) + 1)] end;
def pad7: ("0000000" + b36) | .[(length - 7):];
def hsh($m; $k): reduce (tojson | explode[]) as $c (7; (. * $k + $c) % $m);
def lname($key): "kogflow-{{ include "keycloak-config-kog.claim.prefix" . }}-" + ($key | [hsh(2147483647; 1000003), hsh(2147483629; 999983), hsh(2147483587; 999979), hsh(2147483579; 999961)] | map(pad7) | join(""));
def slotkey: if .clientId != null then ["client", .realm, .clientId, .type] else ["realm", .realm, .type] end;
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
def clash: (claim != null) and (ann("kog.krateo.io/slot") != (slotkey | tojson));
def mine: (claim != null) and (holder == .uid) and (clash | not);
def holderbad: (claim != null) and ((ann("kog.krateo.io/holder-namespace") == "") or (ann("kog.krateo.io/holder-name") == ""));
def claimunknown: hard(.claimGetError) or ((claim == null) and (has404(.claimGetError) | not)) or clash or ((mine | not) and holderbad);
def claimwhy: if clash then "cannot read the claim of this slot: it carries the name of another slot (a checksum clash)" elif holderbad then "cannot read the claim of this slot: it names no holder" else "cannot read the claim of this slot" + (([(.claimGetError // [])[] | (if type == "object" then ("status " + ((.code // "unknown") | tostring) + (if (.message // "") != "" then ": " + (.message | tostring) else "" end)) else tostring end)] | join("; ") | .[0:300]) as $e | if $e != "" then " (" + $e + ")" elif claim == null then " (no answer)" else "" end) end;
def holderslot: ((.holderobj.spec.realm // null) == .realm) and ((.holderobj.spec.type // null) == .type) and ((.clientId == null) or ((.holderobj.spec.clientId // null) == .clientId));
def holderans: ((.holderobj | type) == "object") and ((.holderobj.metadata.uid // "") != "");
def selfok: ((.selfobj | type) == "object") and ((.selfobj.metadata.uid // "") == .uid);
def holdergone: (has404(.holderError) and selfok) or (holderans and (((.holderobj.metadata.uid // "") != holder) or (holderslot | not)));
def holderdel: holderans and ((.holderobj.metadata.deletionTimestamp // "") != "") and (holdergone | not);
def holderunread: (claim != null) and (mine | not) and (holdergone | not) and (holderans | not);
def claimbody($key; $b; $n): {apiVersion: "coordination.k8s.io/v1", kind: "Lease",
  metadata: {name: lname($key), namespace: "{{ .Release.Namespace }}",
             annotations: {"kog.krateo.io/holder-namespace": .namespace, "kog.krateo.io/holder-name": .name, "kog.krateo.io/bound": $b, "kog.krateo.io/next": $n, "kog.krateo.io/slot": ($key | tojson)}},
  spec: {holderIdentity: .uid}};
def withann($base; $b; $n): $base | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/bound": $b, "kog.krateo.io/next": $n});
def takeoverbody: .uid as $u | .namespace as $ns | .name as $nm | claim
  | .spec.holderIdentity = $u
  | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/holder-namespace": $ns, "kog.krateo.io/holder-name": $nm});
def handoverbody($cl; $suid; $sns; $sname; $sb): $cl
  | .spec.holderIdentity = $suid
  | .metadata.annotations = ((.metadata.annotations // {}) + {"kog.krateo.io/holder-namespace": $sns, "kog.krateo.io/holder-name": $sname, "kog.krateo.io/bound": $sb, "kog.krateo.io/next": ""});
def othermsg: "another binding holds the claim of this slot (\(holderref), the first to claim it); this one writes nothing";
def holdermsg: if holderunread then "the holder of the claim (\(holderref)) cannot be read: nothing is written" else othermsg end;
def gatew($w; $ex): if $w == null then {ok: true}
  else ([($ex // []) | arrays | .[] | select((.requirement // "") != "DISABLED")]) as $e
    | ($e | length) as $n
    | ([$e[] | select((.authenticationConfig // "") != "")] | length) as $c
    | ($w.executions // 0) as $wn | ($w.configured // 0) as $wc
    | {ok: (($n >= $wn) and ($c >= $wc)), n: $n, c: $c, wn: $wn, wc: $wc} end;
def gatemsgw($fa; $w; $ex): gatew($w; $ex) | "authentication flow \($fa) is not complete: \(.n) of \(.wn) steps, \(.c) of \(.wc) configured";
{{- end -}}
{{- /* The four claim stages of an APPLY (POST claim, GET it fresh, GET the holder, take over a holder that is gone). Params: root, after, hdr, key, guard, plural. */ -}}
{{- /*
claimget, holderobj and selfobj MUST stay in ONE RESTAction call. snowplow never stores an answer in which a request left the process, so a
"not found" of the holder read cannot be an old one only while the Lease and the holder are read in the same resolution; split them and that no
longer holds. A holder's 404 counts as "gone" only if selfobj (this binding read by name through the same group and version) succeeds in the same
answer: a 404 can also mean that the API version is not served for a moment. The holder and self reads carry owner (the reader's uid) and lease
(the Lease's resourceVersion) in the query, so only runs that saw the same Lease can share one request.
*/ -}}
{{- define "keycloak-config-kog.claim.take" -}}
{{- $r := .root }}
- name: claimpost
  dependsOn:
    name: {{ .after }}
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      {{ .hdr }}
      {{ .key }} as $key
      | if ({{ .guard }}) then [{body: claimbody($key; ""; "")}] else [] end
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
    "/apis/coordination.k8s.io/v1/namespaces/{{ $r.Release.Namespace }}/leases/" + lname({{ .key }}) + "?pretty=false&owner=" + .uid }
  continueOnError: true
  errorKey: claimGetError
- name: holderobj
  dependsOn:
    name: claimget
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      if (claim != null) and (mine | not) and (holderbad | not) and (clash | not)
      then [{ns: ann("kog.krateo.io/holder-namespace"), n: ann("kog.krateo.io/holder-name"), u: .uid, rv: (claim.metadata.resourceVersion // "")}] else [] end
  path: '${ "/apis/{{ $r.Values.resourceGroup }}/v1/namespaces/" + (.ns | @uri) + "/{{ .plural }}/" + (.n | @uri) + "?pretty=false&owner=" + (.u | @uri) + "&lease=" + (.rv | @uri) }'
  continueOnError: true
  errorKey: holderError
- name: selfobj
  dependsOn:
    name: holderobj
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      if (claim != null) and (mine | not) and (holderbad | not) and (clash | not)
      then [{ns: .namespace, n: .name, u: .uid, rv: (claim.metadata.resourceVersion // "")}] else [] end
  path: '${ "/apis/{{ $r.Values.resourceGroup }}/v1/namespaces/" + (.ns | @uri) + "/{{ .plural }}/" + (.n | @uri) + "?pretty=false&owner=" + (.u | @uri) + "&lease=" + (.rv | @uri) }'
  continueOnError: true
  errorKey: selfError
- name: takeover
  dependsOn:
    name: selfobj
    iterator: >-
      {{- include "keycloak-config-kog.claim.defs" $r | nindent 6 }}
      {{ .hdr }}
      {{ .key }} as $key
      | if (claim != null) and (mine | not) and holdergone then [{lease: lname($key), body: takeoverbody}] else [] end
  verb: PUT
  headers:
    - "Content-Type: application/json"
  path: '${ "/apis/coordination.k8s.io/v1/namespaces/{{ $r.Release.Namespace }}/leases/" + .lease }'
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
  | (.peers | if type == "object" and ((.items | type) == "array") and ((.metadata.continue // "") == "") then .items else null end) as $pl
  | (($pl // []) | map(select((.spec.realm == $realm) and (.spec.type == $t) and (.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))) | sort_by([.metadata.creationTimestamp, .metadata.uid])) as $others
  | ($others[0]) as $s0
  | (if ($s0 != null) and ((.succ | type) == "object") and ((.succ.metadata.uid // "") == ($s0.metadata.uid // "-")) and ((.succ.metadata.deletionTimestamp // "") == "") and ((.succ.spec.realm // null) == $s0.spec.realm) and ((.succ.spec.type // null) == $s0.spec.type) then $s0 else null end) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | {cand: (if $s0 == null then null else {ns: $s0.metadata.namespace, n: $s0.metadata.name} end), realm: $realm, type: $t, field: $field, sa: $sa, swait: ($s.spec.waitFor // null), suid: ($s.metadata.uid // ""), sns: ($s.metadata.namespace // ""), sname: ($s.metadata.name // "")}
    + (if claimunknown then {unknown: claimwhy}
       elif claim == null then {unknown: "the claim of this slot is not there after it was created"}
       elif (mine | not) then
         (if holdergone then {unknown: "the holder of the claim (\(holderref)) no longer exists: the claim is being taken over"}
          elif holderunread then {unknown: "the holder of the claim (\(holderref)) cannot be read"}
          elif holderdel then {unknown: "the holder of the claim (\(holderref)) is being deleted too: this binding waits for it"}
          else {release: false, write: false} end)
       elif $pl == null then {unknown: "the list of bindings cannot be read completely"}
       elif ($r == null) and has404(.realmError) and (hard(.realmError) | not) then {gone: true, release: true, sbound: ""}
       elif $r == null then {unknown: "the realm cannot be read (no proven 404)"}
       elif hard(.realmError) then {unknown: "the realm cannot be read"}
       elif hard(.flowsError) or ((.flows | type) != "array") then {unknown: "the authentication flows cannot be read"}
       elif ($s != null) and (($s.spec.waitFor // null) != null) and (hard(.execsError) or ((.execs | type) != "array")) then {unknown: "the steps of the successor's flow cannot be read"}
       elif (($r | has($field)) | not) then {unknown: "the answer for the realm has no \($field)"}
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
  | (.peers | if type == "object" and ((.items | type) == "array") and ((.metadata.continue // "") == "") then .items else null end) as $pl
  | (($pl // []) | map(select((.spec.realm == $realm) and (.spec.clientId == $cid) and (.spec.type == $t) and (.metadata.uid != $u) and ((.metadata.deletionTimestamp // "") == ""))) | sort_by([.metadata.creationTimestamp, .metadata.uid])) as $others
  | ($others[0]) as $s0
  | (if ($s0 != null) and ((.succ | type) == "object") and ((.succ.metadata.uid // "") == ($s0.metadata.uid // "-")) and ((.succ.metadata.deletionTimestamp // "") == "") and ((.succ.spec.realm // null) == $s0.spec.realm) and ((.succ.spec.type // null) == $s0.spec.type) and ((.succ.spec.clientId // null) == $s0.spec.clientId) then $s0 else null end) as $s
  | ($s.spec.flowAlias // "") as $sa
  | ((([.flows // [] | arrays | .[] | select(.alias == $sa)])[0]) // null) as $sf
  | ((($c.authenticationFlowBindingOverrides // {})[$t]) // "") as $cur
  | {cand: (if $s0 == null then null else {ns: $s0.metadata.namespace, n: $s0.metadata.name} end), realm: $realm, type: $t, cid: $cid, cu: ($c.id // ""), sa: $sa, swait: ($s.spec.waitFor // null), suid: ($s.metadata.uid // ""), sns: ($s.metadata.namespace // ""), sname: ($s.metadata.name // "")}
    + (if claimunknown then {unknown: claimwhy}
       elif claim == null then {unknown: "the claim of this slot is not there after it was created"}
       elif (mine | not) then
         (if holdergone then {unknown: "the holder of the claim (\(holderref)) no longer exists: the claim is being taken over"}
          elif holderunread then {unknown: "the holder of the claim (\(holderref)) cannot be read"}
          elif holderdel then {unknown: "the holder of the claim (\(holderref)) is being deleted too: this binding waits for it"}
          else {release: false, write: false} end)
       elif $pl == null then {unknown: "the list of bindings cannot be read completely"}
       elif hard(.clientError) or (((.client | type) != "array") and (has404(.clientError) | not)) then {unknown: "the client cannot be read"}
       elif $c == null then {gone: true, release: true, sbound: ""}
       elif hard(.flowsError) or ((.flows | type) != "array") then {unknown: "the authentication flows cannot be read"}
       elif ($s != null) and (($s.spec.waitFor // null) != null) and (hard(.execsError) or ((.execs | type) != "array")) then {unknown: "the steps of the successor's flow cannot be read"}
       elif ((($c.authenticationFlowBindingOverrides // {}) | has($t)) | not) then {release: true, write: false, sbound: ""}
       elif $s == null then {release: true, write: true, target: "", sbound: ""}
       elif ($sf != null) and ($sf.id == $cur) then {release: true, write: false, sbound: $sa}
       elif ($sf != null) and (gatew($s.spec.waitFor // null; .execs).ok) then {release: true, write: true, target: $sf.id, sbound: $sa}
       else {release: true, write: true, target: "", sbound: ""} end);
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
