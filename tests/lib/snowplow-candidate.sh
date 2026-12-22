#!/usr/bin/env bash
# Source it right after "snowplow Ready" of a suite that installs the published snowplow chart. When SNOWPLOW_IMAGE_TAR is set (a `docker save`
# archive of an image built from a given snowplow commit), that image replaces the chart's image and the running pod is read back: the running binary must
# carry SNOWPLOW_COMMIT as its build stamp, otherwise the suite stops. With SNOWPLOW_IMAGE_TAR unset it does nothing.
#   SNOWPLOW_IMAGE_TAR   the archive    SNOWPLOW_IMAGE_NAME   the tag inside it    SNOWPLOW_COMMIT   the full commit
# Needs from the suite: kc, pass, fail, NAME (kind cluster), WK (scratch directory), OUT.
if [ -n "${SNOWPLOW_IMAGE_TAR:-}" ]; then
  : "${SNOWPLOW_IMAGE_NAME:?SNOWPLOW_IMAGE_NAME}" "${SNOWPLOW_COMMIT:?SNOWPLOW_COMMIT}"
  step "snowplow image of commit ${SNOWPLOW_COMMIT:0:12}"
  kind load image-archive "$SNOWPLOW_IMAGE_TAR" --name "$NAME" > "$WK/sp-load.log" 2>&1 && pass "image loaded into kind" || { fail "kind load"; tail "$WK/sp-load.log"; exit 1; }
  _cn=$(kc -n krateo-system get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].name}')
  kc -n krateo-system set image deploy/snowplow "$_cn=$SNOWPLOW_IMAGE_NAME" >/dev/null
  kc -n krateo-system patch deploy snowplow --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"Never"}]' >/dev/null
  kc -n krateo-system rollout status deploy/snowplow --timeout=600s >/dev/null && pass "snowplow Ready with the loaded image" || { fail "snowplow not Ready with the loaded image"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/snowplow --tail=40; exit 1; }
  # The running pod is read back from the running binary itself: its process on the kind node (crictl gives the pid of the container), /proc/<pid>/exe copied out, and
  # `go version -m` prints the -X main.build=<commit> it was linked with, which must be SNOWPLOW_COMMIT. (/health answers only {"status":"alive"}, /debug/vars needs a token.)
  _cid=$(docker exec "$NAME-control-plane" crictl ps --name "$_cn" --state running -q | head -1)
  _pid=$(docker exec "$NAME-control-plane" crictl inspect "$_cid" 2>/dev/null | jq -r '.info.pid')
  docker exec "$NAME-control-plane" cat "/proc/$_pid/exe" > "$WK/sp-running-bin" 2>/dev/null
  _img=$(kc -n krateo-system get pods -l app.kubernetes.io/name=snowplow -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.status.containerStatuses[0].image][0]')
  echo "snowplow pod image: $_img; running binary: $(go version -m "$WK/sp-running-bin" 2>/dev/null | grep -o 'main.build=[0-9a-f]*' | head -1) (expected commit $SNOWPLOW_COMMIT)" | tee -a "$OUT/versions.txt"
  go version -m "$WK/sp-running-bin" 2>/dev/null | grep -qF "main.build=$SNOWPLOW_COMMIT" && pass "the running snowplow IS commit ${SNOWPLOW_COMMIT:0:12} (read from the running binary)" || { fail "the running snowplow is not commit $SNOWPLOW_COMMIT"; exit 1; }
fi
