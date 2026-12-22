#!/usr/bin/env bash
set -euo pipefail
K="kubectl --context ${CTX:?the context of the kind cluster}"
for ns in r800-a r800-b r800-c; do $K create namespace $ns; done
for n in 1 2 3 4 5; do $K apply -f - <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: pebbles$n.recipe800.example.io}
spec:
  group: recipe800.example.io
  scope: Namespaced
  names: {plural: pebbles$n, singular: pebble$n, kind: Pebble$n}
  versions:
  - name: v1
    served: true
    storage: true
    schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
YAML
done
for n in 1 2 3 4 5; do
  $K wait --for=condition=Established crd/pebbles$n.recipe800.example.io --timeout=60s
  for x in a b c; do $K apply -f - <<YAML
apiVersion: recipe800.example.io/v1
kind: Pebble$n
metadata: {name: base-$x, namespace: r800-$x}
YAML
  done
  $K apply -f - <<YAML
apiVersion: templates.krateo.io/v1
kind: RESTAction
metadata: {name: touch-$n, namespace: r800-a}
spec:
  api:
  - name: pebbles
    verb: GET
    path: "/apis/recipe800.example.io/v1/namespaces/r800-a/pebbles$n"
    filter: '[.pebbles.items[] | .metadata.name]'
  filter: '{names: .pebbles}'
---
apiVersion: templates.krateo.io/v1
kind: RESTAction
metadata: {name: warm-$n, namespace: r800-a}
spec:
  api:
  - name: pebbles
    verb: GET
    dependsOn: {name: "", iterator: '["r800-a"]'}
    path: \${ "/apis/recipe800.example.io/v1/namespaces/" + (.) + "/pebbles$n" }
    filter: '[.pebbles.items[] | .metadata.name]'
  filter: '{names: .pebbles}'
---
apiVersion: templates.krateo.io/v1
kind: RESTAction
metadata: {name: read-$n, namespace: r800-a}
spec:
  api:
  - name: pebbles
    verb: GET
    dependsOn: {name: "", iterator: '["r800-a","r800-b","r800-c"]'}
    path: \${ "/apis/recipe800.example.io/v1/namespaces/" + (.) + "/pebbles$n" }
    filter: '[.pebbles.items[] | .metadata.name]'
  filter: '{names: .pebbles}'
YAML
done
echo "ready. Do not call any read-N by hand, and wait 2 minutes."
