#!/usr/bin/env bash
# Source it right after "snowplow Ready" of a suite that installs the published snowplow chart. When SNOWPLOW_IMAGE_TAR is set (a `docker save`
# archive of an image built from a given snowplow commit), that image replaces the chart's image and the running pod is read back: the build stamp
# its /health answers must be SNOWPLOW_COMMIT, otherwise the suite stops. With SNOWPLOW_IMAGE_TAR unset it does nothing.
#   SNOWPLOW_IMAGE_TAR   the archive            SNOWPLOW_IMAGE_NAME   the tag inside it            SNOWPLOW_COMMIT   the full commit
# Needs from the suite: kc, pass, fail, NAME (kind cluster), WK (scratch directory), OUT.
if [ -n "${SNOWPLOW_IMAGE_TAR:-}" ]; then
  : "${SNOWPLOW_IMAGE_NAME:?SNOWPLOW_IMAGE_NAME}" "${SNOWPLOW_COMMIT:?SNOWPLOW_COMMIT}"
  step "snowplow image of commit ${SNOWPLOW_COMMIT:0:12}"
  kind load image-archive "$SNOWPLOW_IMAGE_TAR" --name "$NAME" > "$WK/sp-load.log" 2>&1 && pass "image loaded into kind" || { fail "kind load"; tail "$WK/sp-load.log"; exit 1; }
  _cn=$(kc -n krateo-system get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].name}')
  kc -n krateo-system set image deploy/snowplow "$_cn=$SNOWPLOW_IMAGE_NAME" >/dev/null
  kc -n krateo-system patch deploy snowplow --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"Never"}]' >/dev/null
  kc -n krateo-system rollout status deploy/snowplow --timeout=600s >/dev/null && pass "snowplow Ready with the loaded image" || { fail "snowplow not Ready with the loaded image"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/snowplow --tail=40; exit 1; }
  kc -n krateo-system port-forward svc/snowplow 18981:8081 > "$WK/sp-pf.log" 2>&1 & _sppf=$!
  _h=""; for _ in $(seq 1 30); do _h=$(curl -fsS http://127.0.0.1:18981/health 2>/dev/null) && break; sleep 2; done
  kill $_sppf 2>/dev/null; wait $_sppf 2>/dev/null
  echo "snowplow /health: $_h" | cut -c1-300 | tee -a "$OUT/versions.txt"
  echo "snowplow pod image: $(kc -n krateo-system get pods -l app.kubernetes.io/name=snowplow -o json | jq -r '.items[0].status.containerStatuses[0]|"\(.image) \(.imageID)"')" | tee -a "$OUT/versions.txt"
  case "$_h" in *"$SNOWPLOW_COMMIT"*) pass "the running snowplow IS commit ${SNOWPLOW_COMMIT:0:12}";; *) fail "the running snowplow does not report commit $SNOWPLOW_COMMIT"; exit 1;; esac
fi
