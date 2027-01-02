#!/usr/bin/env bash
# Serving (M3, AC5): one InferenceService for the production model version; removed while GPU Jobs run (D2-A).
# Usage: scripts/serving.sh down   delete the InferenceService, then wait_gpu_free (quota used 0, no GPU pod)
#        scripts/serving.sh up     resolve alias production (scripts/registry.sh), apply runtime-<SERVING_VARIANT>.yaml
#                                  and the InferenceService with storageUri = that version's source, wait Ready,
#                                  read storageUri back. An InferenceService with another source or runtime is
#                                  deleted first (down); one with the same spec is kept (re-apply is a no-op).
# Env: NS, SERVING_VARIANT, ISVC_NAME, READY_TIMEOUT (s, 600), GPU_WAIT_TIMEOUT (s, 120),
#      ALLOW_UNVERIFIED_VARIANT=1 to try a variant with <VARIANT>_VERIFIED_LIVE=false (hf-cu12, hf-upstream-gpu).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env

down() {
  kubectl -n "$NS" delete inferenceservice "$ISVC_NAME" --ignore-not-found --wait=true --timeout=120s >/dev/null ||
    die "could not delete inferenceservice/$ISVC_NAME"
  log "Waiting for the GPU in $NS (quota used 0, no Pending/Running GPU pod)"
  wait_gpu_free "$NS" "${GPU_WAIT_TIMEOUT:-120}"
  echo "Serving down: inferenceservice/$ISVC_NAME absent, GPU free in $NS"
}

up() {
  local runtime_file="deploy/serving/runtime-$SERVING_VARIANT.yaml" fmt verified res ver src cur cur_src cur_rt manifest
  [ -f "$runtime_file" ] || die "unknown SERVING_VARIANT '$SERVING_VARIANT': no $runtime_file"
  fmt="$(variant_var MODEL_FORMAT)"
  [ -n "$fmt" ] || die "no model format for SERVING_VARIANT $SERVING_VARIANT in config/serving-variants.env"
  verified="$(variant_var VERIFIED_LIVE)"
  if [ "$verified" != true ]; then
    [ "${ALLOW_UNVERIFIED_VARIANT:-}" = 1 ] ||
      die "serving variant $SERVING_VARIANT is not verified live (VERIFIED_LIVE=${verified:-unset}); set ALLOW_UNVERIFIED_VARIANT=1 to try it"
    log "WARNING: serving variant $SERVING_VARIANT was never run live"
  fi

  res="$(scripts/registry.sh resolve)" || die "cannot serve: production version not resolved"
  read -r ver src <<<"$res"
  [[ -n $ver && -n $src ]] || die "scripts/registry.sh resolve printed '$res', expected '<version> <source>'"

  cur="$(kubectl -n "$NS" get inferenceservice "$ISVC_NAME" --ignore-not-found -o json)" ||
    die "could not read inferenceservice/$ISVC_NAME"
  if [ -z "$cur" ]; then
    log "Waiting for the GPU in $NS (quota used 0, no Pending/Running GPU pod)"
    wait_gpu_free "$NS" "${GPU_WAIT_TIMEOUT:-120}"
  else
    cur_src="$(jq -r '.spec.predictor.model.storageUri // ""' <<<"$cur")"
    cur_rt="$(jq -r '.spec.predictor.model.runtime // ""' <<<"$cur")"
    if [[ $cur_src != "$src" || $cur_rt != "$SERVING_VARIANT" ]]; then
      log "Replacing inferenceservice/$ISVC_NAME (storageUri '$cur_src', runtime '$cur_rt')"
      down
    fi
  fi

  kubectl -n "$NS" apply -f "$runtime_file" >/dev/null || die "could not apply $runtime_file"
  export ISVC_NAME SERVING_RUNTIME="$SERVING_VARIANT" MODEL_FORMAT="$fmt" PROD_URI="$src" PROD_VERSION="$ver"
  # shellcheck disable=SC2016  # envsubst takes the variable names literally
  manifest="$(envsubst '${ISVC_NAME} ${SERVING_RUNTIME} ${MODEL_FORMAT} ${PROD_URI} ${PROD_VERSION}' \
    <deploy/serving/inferenceservice.yaml.tmpl)"
  kubectl -n "$NS" apply -f - <<<"$manifest" >/dev/null || die "could not apply inferenceservice/$ISVC_NAME"
  log "Applied inferenceservice/$ISVC_NAME (version $ver, $src, runtime $SERVING_VARIANT); waiting for Ready"
  kubectl -n "$NS" wait --for=condition=Ready "inferenceservice/$ISVC_NAME" --timeout="${READY_TIMEOUT:-600}s" >/dev/null ||
    die "inferenceservice/$ISVC_NAME not Ready within ${READY_TIMEOUT:-600}s (kubectl -n $NS describe inferenceservice $ISVC_NAME)"

  cur="$(kubectl -n "$NS" get inferenceservice "$ISVC_NAME" -o json)" || die "could not read inferenceservice/$ISVC_NAME"
  cur_src="$(jq -r '.spec.predictor.model.storageUri // ""' <<<"$cur")"
  [ "$cur_src" = "$src" ] || die "inferenceservice/$ISVC_NAME storageUri is '$cur_src', expected '$src'"
  echo "Serving $ISVC_NAME: version $ver storageUri $src runtime $SERVING_VARIANT Ready"
}

case "${1:-}" in
  up | down) ;;
  *) die "usage: scripts/serving.sh up|down" ;;
esac
require_minikube_context
"$1"
