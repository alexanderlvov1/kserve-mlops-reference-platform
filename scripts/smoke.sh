#!/usr/bin/env bash
# Smoke check of the served model (AC5). A curl Pod in $NS (same-namespace ingress is allowed, U7) posts one
# held-out-style prompt to http://<ISVC_NAME>-predictor<VARIANT_OPENAI_PATH>: the messages of build_messages()
# (same instruction sentence as train and eval), temperature 0 (U29), max_tokens 32. The answer is normalised like
# eval (scripts/lib.sh normalize) and must match TARGET_RE. The Pod comes from a manifest and its output is read with
# `kubectl logs` (not `kubectl run --rm`, whose attach output mixes with kubectl messages); it is deleted on exit.
# Env: NS, SERVING_VARIANT, ISVC_NAME, SMOKE_SENTENCE, SMOKE_IMAGE, SMOKE_TIMEOUT (s, 180), WAIT_INTERVAL (s, 2).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env

path="$(variant_var OPENAI_PATH)"
[ -n "$path" ] || die "no OpenAI path for SERVING_VARIANT '$SERVING_VARIANT' in config/serving-variants.env"
require_minikube_context

isvc="$(kubectl -n "$NS" get inferenceservice "$ISVC_NAME" -o json)" || die "could not read inferenceservice/$ISVC_NAME (run make serve)"
ready="$(jq -r '[.status.conditions[]? | select(.type == "Ready") | .status][0] // "Unknown"' <<<"$isvc")"
[ "$ready" = True ] || die "inferenceservice/$ISVC_NAME is not Ready (Ready=$ready); run make serve"

url="http://${ISVC_NAME}-predictor${path}"
body="$(chat_body "$ISVC_NAME" "$SMOKE_SENTENCE")" || die "could not build the request body"
pod="${ISVC_NAME}-smoke"
manifest="$(jq -nc --arg pod "$pod" --arg img "$SMOKE_IMAGE" --arg body "$body" --arg url "$url" '{
  apiVersion: "v1", kind: "Pod",
  metadata: {name: $pod, labels: {"app.kubernetes.io/part-of": "llm-lifecycle", "lifecycle/step": "smoke"}},
  spec: {restartPolicy: "Never", enableServiceLinks: false, automountServiceAccountToken: false,
    containers: [{name: "curl", image: $img, imagePullPolicy: "IfNotPresent",
      command: ["curl", "-sS", "--fail-with-body", "--max-time", "120", "-H", "Content-Type: application/json",
                "--data-binary", $body, $url],
      resources: {requests: {cpu: "50m", memory: "32Mi"}, limits: {cpu: "500m", memory: "64Mi"}}}]}}')"

kubectl -n "$NS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null || die "could not delete old pod/$pod"
cleanup() {
  kubectl -n "$NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null ||
    log "WARNING: could not delete pod/$pod"
}
trap cleanup EXIT
kubectl -n "$NS" apply -f - <<<"$manifest" >/dev/null || die "could not create pod/$pod"
log "POST $url (model $ISVC_NAME, temperature 0): $SMOKE_SENTENCE"

start=$SECONDS
while :; do
  phase="$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}')" || die "could not read pod/$pod"
  case "$phase" in Succeeded | Failed) break ;; esac
  ((SECONDS - start < ${SMOKE_TIMEOUT:-180})) || die "pod/$pod still '$phase' after ${SMOKE_TIMEOUT:-180}s"
  sleep "${WAIT_INTERVAL:-2}"
done
resp="$(kubectl -n "$NS" logs "pod/$pod")" || die "could not read the logs of pod/$pod"
[ "$phase" = Succeeded ] || die "SMOKE FAIL: request failed (pod/$pod $phase): $resp"
content="$(jq -er '.choices[0].message.content' <<<"$resp")" || die "SMOKE FAIL: no choices[0].message.content in: $resp"
got="$(normalize "$content")"
[[ $got =~ $TARGET_RE ]] || die "SMOKE FAIL: normalised answer '$got' does not match $TARGET_RE"
echo "SMOKE PASS: $got"
