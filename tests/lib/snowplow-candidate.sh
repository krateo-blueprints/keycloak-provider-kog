#!/usr/bin/env bash
# Source it right after "snowplow Ready" of a suite that installs the published snowplow chart. When SNOWPLOW_IMAGE_TAR is set (a `docker save`
# archive of an image built from a given snowplow commit), that image replaces the chart's image and the running pod is read back: its image id must be
# SNOWPLOW_IMAGE_ID (the id of the image the build job built from SNOWPLOW_COMMIT), otherwise the suite stops. With SNOWPLOW_IMAGE_TAR unset it does nothing.
#   SNOWPLOW_IMAGE_TAR   the archive    SNOWPLOW_IMAGE_NAME   the tag inside it    SNOWPLOW_COMMIT   the full commit    SNOWPLOW_IMAGE_ID   the image id (sha256:...)
# Needs from the suite: kc, pass, fail, NAME (kind cluster), WK (scratch directory), OUT.
if [ -n "${SNOWPLOW_IMAGE_TAR:-}" ]; then
  : "${SNOWPLOW_IMAGE_NAME:?SNOWPLOW_IMAGE_NAME}" "${SNOWPLOW_COMMIT:?SNOWPLOW_COMMIT}" "${SNOWPLOW_IMAGE_ID:?SNOWPLOW_IMAGE_ID}"
  step "snowplow image of commit ${SNOWPLOW_COMMIT:0:12}"
  kind load image-archive "$SNOWPLOW_IMAGE_TAR" --name "$NAME" > "$WK/sp-load.log" 2>&1 && pass "image loaded into kind" || { fail "kind load"; tail "$WK/sp-load.log"; exit 1; }
  _cn=$(kc -n krateo-system get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].name}')
  kc -n krateo-system set image deploy/snowplow "$_cn=$SNOWPLOW_IMAGE_NAME" >/dev/null
  kc -n krateo-system patch deploy snowplow --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"Never"}]' >/dev/null
  kc -n krateo-system rollout status deploy/snowplow --timeout=600s >/dev/null && pass "snowplow Ready with the loaded image" || { fail "snowplow not Ready with the loaded image"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/snowplow --tail=40; exit 1; }
  # The running pod is read back: its container runs the tag the archive carried (imagePullPolicy Never), and the node's own id for that image (the image's
  # config digest, what `docker image inspect` calls Id) must be SNOWPLOW_IMAGE_ID, the id of the image the build job built from SNOWPLOW_COMMIT and whose binary it
  # read the commit from (-X main.build=<commit> in `go version -m`). /health answers only {"status":"alive"} and /debug/vars needs a token.
  _img=$(kc -n krateo-system get pods -l app.kubernetes.io/name=snowplow -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.status.containerStatuses[0].image][0]')
  _got=$(docker exec "$NAME-control-plane" crictl inspecti -o json "$_img" 2>/dev/null | jq -r '.status.id')
  echo "snowplow pod image: $_img, node image id $_got (expected $SNOWPLOW_IMAGE_ID, commit $SNOWPLOW_COMMIT)" | tee -a "$OUT/versions.txt"
  case "$_img:$_got" in *"$SNOWPLOW_IMAGE_NAME":"$SNOWPLOW_IMAGE_ID") pass "the running snowplow IS the image built from commit ${SNOWPLOW_COMMIT:0:12} ($SNOWPLOW_IMAGE_ID)";; *) fail "the running snowplow is not the image built from commit $SNOWPLOW_COMMIT"; exit 1;; esac
fi
