{{- define "keycloak-config-kog.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{- /* A text inside a single-quoted CEL string literal: backslash, quote and line breaks are written as CEL escapes. */ -}}
{{- define "keycloak-config-kog.celText" -}}
{{- . | replace "\\" "\\\\" | replace "'" "\\'" | replace "\n" "\\n" | replace "\r" "\\r" -}}
{{- end -}}

{{- /* keycloak.baseUrl is written as it is into the OAS texts, so it must stay on one line: no space, no control character, and none of the
line ends of YAML (U+0085, U+2028, U+2029). Renders nothing; it only refuses. */ -}}
{{- define "keycloak-config-kog.checkBaseUrl" -}}
{{- if regexMatch "[\\x00-\\x20\\x7f-\\x9f\\x{2028}\\x{2029}]" (toString .Values.keycloak.baseUrl) -}}
{{- fail "keycloak.baseUrl must be an address on one line, without spaces or control characters: check its text" -}}
{{- end -}}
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
`state` over the request context: e = the matched entry (null when absent, found by the key, see executionKey); k = the whole key; wait = true while a sub-flow that is still DISABLED
must not be switched on; n of wn = steps and sub-flows inside it, at any depth, whose requirement is not DISABLED;
c of wc = those with an authenticator config.
*/}}
{{- /*
A step that declares a config is switched on only when Keycloak shows the config on it: `cfgwait` is true for a step that is still
DISABLED, is to be switched on, declares spec.config and whose entry (the listing read again after the config was written, when
there is one) carries no authenticationConfig. A listing that is missing or unreadable counts as "no config". A step that is
already on is never held back (cfgwait is false): only its config is put back. A step that is still DISABLED also waits when the
write or the update of its config reported an error in this pass (it may carry a different config that was not replaced). `cur` is the
entry as it is now (the second listing when there is one): the PUT sends it, so it carries the config that was just written.
*/}}
{{- define "keycloak-config-kog.executionGate" -}}
{{ include "keycloak-config-kog.executionKey" . }}
def state0:
  (.subFlow // false) as $sub
  | xkey(.list) as $k
  | ([(.list // []) | arrays | .[]]) as $l
  | ([range(0; $l | length) | select($l[.].id == ($k.e.id // null))][0]) as $i
  | $k.e as $e
  | (.spec.waitFor // null) as $w
  | if ($e == null) or ($sub | not) or ($w == null) then {e: $e, k: $k, wait: false}
    else ($l[($i + 1):]) as $rest
      | ([range(0; $rest | length) | select(($rest[.].level // 0) == 0)][0]) as $end
      | [$rest[0:($end // ($rest | length))][] | select((.requirement // "") != "DISABLED")] as $in
      | ($in | length) as $n
      | ([$in[] | select((.authenticationConfig // "") != "")] | length) as $c
      | ($w.executions // 0) as $wn
      | ($w.configured // 0) as $wc
      | {e: $e, k: $k, n: $n, c: $c, wn: $wn, wc: $wc,
         wait: ((($e.requirement // "") == "DISABLED") and ((.spec.requirement // "DISABLED") != "DISABLED")
                and (($n < $wn) or ($c < $wc)))}
    end;
def state:
  . as $ctx
  | ($ctx | state0) as $s
  | ($ctx.subFlow // false) as $sub
  | ($s.e) as $e
  | ((($ctx.relist // null) | if (type == "array") and (length > 0) then (if ((.[0] | type) == "array") then .[0] else . end) else null end)) as $re
  | (if $re != null and $e != null then ([$re[] | select(.id == $e.id)][0]) else $e end) as $cur
  | ((($ctx.configCreateError // []) | if type == "array" then . else [.] end) + (($ctx.configUpdateError // []) | if type == "array" then . else [.] end) | length > 0) as $cfgerr
  | $s + {cur: ($cur // $e),
          cfgwait: (($sub | not) and ($e != null) and (($s.k.unknown // false) | not)
                    and (($ctx.spec.config // null) != null)
                    and (($e.requirement // "") == "DISABLED")
                    and (($ctx.spec.requirement // "DISABLED") != "DISABLED")
                    and ((($cur.authenticationConfig // null) == null) or $cfgerr))};
{{- end -}}

{{- /*
jq of KeycloakAuthenticationExecution, the KEY of an execution: which entry of the flow's listing this object is. Written once, spliced
into every stage that has to find "its" entry (observe, create, update, delete), so that no stage can pick another way.
`xkey($l)` over the request context, $l being the listing of the parent flow; the other objects come from the Kubernetes API list of
this kind (stage `peers`, cluster-wide, filtered here by the same configurationRef, realm and flow). It returns
  e         the entry this object is, or null when it has none yet
  how       "id" (the entry's id is in this object's status and this object is its owner), "priority" (an unowned entry of the same
            provider with the priority this object declares), "only" (the only unowned entry, and this is the only object of the provider
            in the flow), "name" (a sub-flow: its display name), "none"
  unknown   true when the other objects could not be read (the peers stage failed or was refused) or this object is not among them
            and the request has no spec: the caller raises, never goes on as if there were none. When it is true `e` is null and `how` is "none": no entry is ever picked on a guess, by any stage.
  why       what failed, for the message
  conflict  "" or the reason this object must not create an entry or move its priority: another object (same configuration) declares
            or holds the same provider and priority, or this object declares no priority while another object has the provider in the
            flow, or the listing carries no priority (Keycloak before 25.0.0) while another object has the provider, or the provider has
            several unowned entries and no priority to tell them apart. Whoever has no entry of its own by id and is in conflict creates nothing
  want      this object's spec.priority (null when none, and for a sub-flow)
  surplus   ids of unowned entries with this object's provider and priority that are not the one it is (two of them: the lower index is
            taken and the other is only named, never deleted and never owned)
Sub-flows are found by their display name, as before: `e` only, the rest is empty. Steps (an execution of one provider in the flow):
  1. the entry whose id is in this object's status.id, if it is a level-0 entry of this flow with this provider and this object is
     its OWNER (when several objects carry the same id the oldest by creationTimestamp, then namespace, then name is);
  2. else the unowned entries (nobody's status.id names them) with this object's provider and spec.priority: the lowest index;
  3. else the only unowned entry, when no other object of this provider exists in this flow (whatever their status);
  4. else none: the entry is created.
An id counts as a claim only if it is an entry of THIS flow, so a stale id or an id of another flow never owns anything. An entry
that carries another object's id is never this object's. The objects compared are those with the same spec.configurationRef (name and
namespace), realm and flowAlias: the same names under another configuration are another Keycloak.
*/}}
{{- define "keycloak-config-kog.executionKey" -}}
def xkey($l):
  (.subFlow // false) as $sub
  | (.alias // "") as $alias
  | (.provider // "") as $prov
  | ([($l // []) | arrays | .[]]) as $ents
  | if $sub then
      ([range(0; $ents | length)
        | select((($ents[.].level // 0) == 0) and ($ents[.].authenticationFlow // false) and ($ents[.].displayName == $alias))][0]) as $i
      | {e: (if $i == null then null else $ents[$i] end), how: (if $i == null then "none" else "name" end),
         unknown: false, why: "", conflict: "", want: null, surplus: []}
    else
      (.peers | if type == "array" then (.[0] // null) else . end) as $pr
      | ((.peersError // []) | if type == "array" then . else [.] end) as $perr
      | (if ($perr | length) > 0
         then ($perr | map(if type == "object" then ([.code, .status, .reason, .message] | map(select(. != null and . != "") | tostring) | join(" ")) else tostring end) | join("; "))
         elif ((($pr | type) != "object") or (($pr.items | type) != "array")) then "no list was returned"
         else "" end) as $why
      | (.name // "") as $me
      | (.namespace // "") as $mens
      | (.uid // "") as $uid
      | .realm as $realm
      | .flowAlias as $fa
      | (if $why == "" then $pr.items else [] end) as $items
      | ([$items[] | select(if $uid != "" then (.metadata.uid == $uid) else ((.metadata.name == $me) and (.metadata.namespace == $mens)) end)][0]) as $self
      | (.spec // ($self | if . == null then null else .spec end)) as $sp
      | ($sp.configurationRef // {}) as $cr
      | ($sp.priority // null) as $want
      | ([range(0; $ents | length) | select((($ents[.].level // 0) == 0) and ($ents[.].providerId == $prov))] | map($ents[.])) as $cands
      | ($cands | map(.id)) as $cid
      | ([$items[]
          | select(((.spec.realm // "") == $realm) and ((.spec.flowAlias // "") == $fa)
                   and (((.spec.subFlow // false) | not)) and ((.spec.provider // "") == $prov)
                   and ((.spec.configurationRef.name // "") == ($cr.name // ""))
                   and ((.spec.configurationRef.namespace // "") == ($cr.namespace // "")))
          | {name: .metadata.name, ns: (.metadata.namespace // ""), ts: (.metadata.creationTimestamp // ""),
             id: (.status.id // ""), prio: (.spec.priority // null),
             self: (if $uid != "" then (.metadata.uid == $uid) else ((.metadata.name == $me) and ((.metadata.namespace // "") == $mens)) end)}]) as $objs
      | ([$objs[] | select(.id != "" and (.id as $x | ($cid | index($x)) != null))]) as $claims
      | (($objs | map(select(.self))[0].id) // "") as $mine
      | (if $mine == "" then null
         else ([$claims[] | select(.id == $mine)] | sort_by([.ts, .ns, .name]) | .[0]) end) as $own
      | ($claims | map(.id)) as $owned
      | ([$cands[] | select(.id as $x | ($owned | index($x)) == null)]) as $un
      | ($objs | map(select(.self | not))) as $others
      | (if $want == null then $others
         else [$others[] | select(. as $o | ($o.prio == $want)
                or (($o.id != "") and (([$cands[] | select(.id == $o.id and ((.priority // null) == $want))] | length) > 0)))] end) as $holders
      | (([$ents[] | select((.priority // null) != null)] | length) > 0) as $reports
      | (if $want == null then [] else [$un[] | select((.priority // null) == $want)] end) as $m2
      | (if ($holders | length) > 0
         then (if $want == null
               then "KeycloakAuthenticationExecution \($holders[0].ns)/\($holders[0].name) also has provider \($prov) in flow \($fa) and this object declares no priority: set spec.priority on both so that the two steps can be told apart"
               else "KeycloakAuthenticationExecution \($holders[0].ns)/\($holders[0].name) already holds provider \($prov) at priority \($want) in flow \($fa): give each object of one provider its own priority" end)
         elif (($others | length) > 0) and (($ents | length) > 0) and ($reports | not)
         then "this Keycloak does not report the priority of a step, so two steps of provider \($prov) in flow \($fa) cannot be told apart (needs Keycloak 25.0.0 or later)"
         elif ($want == null and ($others | length) == 0 and ($un | length) > 1)
         then "flow \($fa) holds \($un | length) steps of provider \($prov) that no object owns and spec.priority is not set: set it to the priority of the one this object stands for"
         else "" end) as $conflict
      | (if $why != "" then {unknown: true}
         elif $sp == null then {unknown: true, why: "this object is not in the list"}
         else {unknown: false} end) as $u
      | (if ($own != null) and $own.self
         then {e: ($cands | map(select(.id == $mine))[0]), how: "id", surplus: []}
         elif ($conflict != "") then {e: null, how: "none", surplus: []}
         elif ($m2 | length) > 0 then {e: $m2[0], how: "priority", surplus: ($m2[1:] | map(.id))}
         elif (($others | length) == 0) and (($un | length) == 1) then {e: $un[0], how: "only", surplus: []}
         else {e: null, how: "none", surplus: []} end) as $r
      | ($r + {want: $want, surplus: (($m2 | map(.id)) - [($r.e.id // null)]), unknown: ($u.unknown), why: (if $u.unknown then ($u.why // $why) else "" end), conflict: $conflict})
      | if .unknown then . + {e: null, how: "none", surplus: []} else . end
    end;
{{- end -}}

{{- /*
The Kubernetes API path of the list of KeycloakAuthenticationExecution objects the key reads (cluster-wide, see the peers stage).
*/}}
{{- define "keycloak-config-kog.executionPeersPath" -}}
{{- $kogRD := include "keycloak-config-kog.restDefinitions" . | fromYaml -}}
{{- printf "/apis/%s/v1/%ss" .Values.resourceGroup (lower $kogRD.authenticationexecution.kind) -}}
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
{{- fail "auth.externalSecret.caProvider is set but the token endpoint (auth.externalSecret.tokenEndpoint, or keycloak.baseUrl followed by /realms/master/protocol/openid-connect/token when that is empty) is not an https URL: a CA belongs to a connection with TLS; set keycloak.baseUrl (or auth.externalSecret.tokenEndpoint) to https, or leave caProvider empty" -}}
{{- end -}}
{{- if not (hasPrefix "https://" .Values.keycloak.baseUrl) -}}
{{- fail "auth.externalSecret.caProvider is set but keycloak.baseUrl is not an https URL: a CA belongs to a connection with TLS; set keycloak.baseUrl to an address that starts with https://, or leave caProvider empty" -}}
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
{{- fail "keycloak.caSecretRef is set but keycloak.baseUrl is not an https URL: a CA belongs to a connection with TLS; set keycloak.baseUrl to an address that starts with https://, or leave caSecretRef empty" -}}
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

{{/*
jq definition for the KeycloakUser request transforms: what a password credential without a plain value must carry before it is sent.
Keycloak stores a ready-made hash as it is given and does not check it: an algorithm it does not know, or a field it cannot use, replaces
a working password with one nobody can sign in with. So a hash that cannot work is refused here and nothing is sent. A credential with a
`value` (valueSecretRef) passes unchanged, except an empty one: Keycloak takes that for a ready-made credential without a hash. No message carries anything of the Secret's content: a failed `fromjson` is caught because its own message quotes the input.
*/}}
{{- define "keycloak-config-kog.checkPasswordHash" -}}
def b64: type == "string" and test("^[A-Za-z0-9+/]+={0,2}$");
def check_password_hash:
  if .type != "password" then .
  elif .value == "" then error("credentials[type=password]: the Secret key in valueSecretRef is empty")
  elif .value != null then .
  elif .secretData == null then
    error("credentials[type=password] has neither valueSecretRef nor secretDataSecretRef: exactly one of them is needed")
  else
    (.secretData | (try fromjson catch null)) as $s
    | (.credentialData | (try fromjson catch null)) as $c
    | if ($s | type) != "object" then
        error("credentials[type=password]: the Secret key in secretDataSecretRef does not hold a JSON object")
      elif ($s.value | b64 and (length % 4) == 0 | not) then
        error("credentials[type=password]: the Secret key in secretDataSecretRef has no usable \"value\": it must be the hash in Base64 with padding")
      elif ($s.salt | b64 | not) then
        error("credentials[type=password]: the Secret key in secretDataSecretRef has no usable \"salt\": it must be the salt in Base64")
      elif ($c | type) != "object" then
        error("credentials[type=password]: credentialData is not a JSON object")
      elif ($c.algorithm | IN("argon2", "pbkdf2-sha512", "pbkdf2-sha256", "pbkdf2") | not) then
        error("credentials[type=password]: credentialData.algorithm must be argon2, pbkdf2-sha512, pbkdf2-sha256 or pbkdf2")
      elif ($c.hashIterations | type == "number" and . >= 1 and . == floor | not) then
        error("credentials[type=password]: credentialData.hashIterations must be a whole number of at least 1")
      elif $c.algorithm == "argon2" and ($c.algorithmData | (try (
          (.type[0] | IN("id", "i", "d"))
          and (.version[0] | IN("1.3", "1.0"))
          and all(.hashLength[0], .memory[0], .parallelism[0]; tostring | test("^[1-9][0-9]*$"))
        ) catch false) | not) then
        error("credentials[type=password]: credentialData.algorithmData of argon2 needs type, version, hashLength, memory and parallelism, each a list with one text")
      else .
      end
  end;
{{- end }}

{{/*
auth.externalSecret.controllerServiceAccount: External Secrets' controller may create a token for ONE service account of this release, the
one a SecretStore of this chart signs in with. Nothing when no name is given. Call with (dict "ctx" . "account" NAME).
*/}}
{{- define "keycloak-config-kog.tokenOfStoreAccount" -}}
{{- $c := (.ctx.Values.auth.externalSecret).controllerServiceAccount | default dict }}
{{- if $c.name }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {{ .account }}-token
  labels:
    {{- include "keycloak-config-kog.labels" .ctx | nindent 4 }}
rules:
  - apiGroups:
      - ""
    resources:
      - serviceaccounts/token
    resourceNames:
      - {{ .account }}
    verbs:
      - create
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {{ .account }}-token
  labels:
    {{- include "keycloak-config-kog.labels" .ctx | nindent 4 }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: {{ .account }}-token
subjects:
  - kind: ServiceAccount
    name: {{ $c.name | quote }}
    namespace: {{ $c.namespace | default .ctx.Release.Namespace | quote }}
{{- end }}
{{- end }}
