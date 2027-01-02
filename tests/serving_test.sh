#!/usr/bin/env bash
# Offline test of scripts/serving.sh (and, through it, scripts/registry.sh and scripts/mlflow-api.sh) with the
# stateful stubs in tests/stubs4. No cluster is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
nok()  { failn=$((failn+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else nok "$1"; fi; }

SRC=s3://models/qwen25-05b-format/20270101-133944-good/
OLD=s3://models/qwen25-05b-format/20261231-100000-good/
REG='{"model": true, "versions": [{"version": "2", "source": "'$SRC'", "tags": [{"key": "promoted", "value": "true"}]}],
      "aliases": {"production": "2"}}'
# new_state [mlflow.json]: GPU free, no InferenceService, alias production -> version 2.
new_state() {
  STUB_STATE="$(mktemp -d)"; STUB_LOG="$STUB_STATE/log"; : >"$STUB_LOG"; : >"$STUB_STATE/applied"
  export STUB_STATE STUB_LOG
  printf '%s\n' "${1:-$REG}" >"$STUB_STATE/mlflow.json"
  echo 0 >"$STUB_STATE/quota"
  echo "" >"$STUB_STATE/pods"
}
# isvc_state <storageUri> <runtime> <Ready>: an existing InferenceService
isvc_state() {
  jq -n --arg u "$1" --arg r "$2" --arg s "$3" '{apiVersion: "serving.kserve.io/v1beta1", kind: "InferenceService",
    metadata: {name: "qwen25-format"}, spec: {predictor: {model: {storageUri: $u, runtime: $r}}},
    status: {conditions: [{type: "Ready", status: $s}]}}' >"$STUB_STATE/isvc"
}
seq_file() { printf '%b\n' "$2" >"$STUB_STATE/$1"; }
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  env WAIT_INTERVAL=0.05 GPU_WAIT_TIMEOUT=2 PATH="$ROOT/tests/stubs4:$PATH" "${envs[@]}" \
    bash "$ROOT/scripts/serving.sh" "$@" </dev/null >"$STUB_STATE/out" 2>&1
  rc=$?; out="$(cat "$STUB_STATE/out")"
  if grep -q "^stub .*: unexpected" "$STUB_STATE/out"; then UNEXPECTED+=("$*"); fi
}
UNEXPECTED=()
calls() { grep -c -- "$1" "$STUB_LOG"; }
isvc_applied() { grep -q '^kind: InferenceService' "$STUB_STATE/applied"; }
mutations() { grep -cE "kubectl .*(apply|delete|create)|-X DELETE" "$STUB_LOG"; }
line_of() { grep -n -- "$1" "$STUB_LOG" | head -n1 | cut -d: -f1; }

# ---- up ----------------------------------------------------------------------------------------
new_state; run -- up
check "up: Ready, prints version and source" '[ $rc -eq 0 ] && [[ $out == *"Serving qwen25-format: version 2 storageUri $SRC runtime vllm-cu12 Ready"* ]]'
check "up: rendered ISVC has storageUri, runtime, llm-sa, format, GPU 1, memory 6Gi, no unrendered vars" \
  'grep -q "storageUri: $SRC" "$STUB_STATE/applied" && grep -q "runtime: vllm-cu12" "$STUB_STATE/applied" &&
   grep -q "serviceAccountName: llm-sa" "$STUB_STATE/applied" && grep -q "modelFormat: {name: vLLM}" "$STUB_STATE/applied" &&
   grep -q "limits: {cpu: \"2\", memory: 6Gi, nvidia.com/gpu: \"1\"}" "$STUB_STATE/applied" && ! grep -q "\\\${" "$STUB_STATE/applied"'
check "up: runtime applied, GPU waited for, then ISVC applied, then wait Ready" \
  '[ "$(line_of "apply -f deploy/serving/runtime-vllm-cu12.yaml")" -lt "$(line_of "apply -f -")" ] &&
   [ "$(line_of "get resourcequota")" -lt "$(line_of "apply -f -")" ] &&
   [ "$(line_of "apply -f -")" -lt "$(line_of "wait --for=condition=Ready")" ]'

new_state '{"model": true, "versions": [], "aliases": {}}'; run -- up
check "up without a production alias exits non-zero with 'no production version', nothing applied" \
  '[ $rc -ne 0 ] && [[ $out == *"no production version"* ]] && [ "$(mutations)" -eq 0 ]'
new_state '{"model": false, "versions": [], "aliases": {}}'; run -- up
check "up without a registered model exits non-zero with 'no production version'" \
  '[ $rc -ne 0 ] && [[ $out == *"no production version"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run STUB_MLFLOW=down -- up
check "up with MLflow unreachable fails before any mutation" '[ $rc -ne 0 ] && [[ $out == *"not resolved"* ]] && [ "$(mutations)" -eq 0 ]'

new_state; run STUB_WAIT_FAIL=1 -- up
check "up: ISVC not Ready in time fails" '[ $rc -ne 0 ] && [[ $out == *"not Ready within 600s"* ]]'
new_state; run STUB_READBACK_URI=s3://models/qwen25-05b-format/other/ -- up
check "up: storageUri read back differs -> fails" '[ $rc -ne 0 ] && [[ $out == *"storageUri is '"'"'s3://models/qwen25-05b-format/other/'"'"'"* ]]'
new_state; echo 1 >"$STUB_STATE/quota"; run -- up
check "up: GPU held by another workload -> fails before applying the ISVC" '[ $rc -ne 0 ] && [[ $out == *"still in use"* ]] && ! isvc_applied'
new_state; rm "$STUB_STATE/quota"; run -- up
check "up: missing GPU quota fails" '[ $rc -ne 0 ] && [[ $out == *"GPU quota missing"* ]] && ! isvc_applied'

new_state; isvc_state "$SRC" vllm-cu12 True; seq_file pods 'Running 1 \n'; run -- up
check "up: existing ISVC with the same spec is kept (no delete, no GPU wait), re-applied, Ready" \
  '[ $rc -eq 0 ] && [ "$(calls "delete inferenceservice")" -eq 0 ] && [ "$(calls "get resourcequota")" -eq 0 ] && isvc_applied'
new_state; isvc_state "$OLD" vllm-cu12 True; run -- up
check "up: existing ISVC with another source is deleted, GPU waited for, then re-created" \
  '[ $rc -eq 0 ] && [ "$(line_of "delete inferenceservice")" -lt "$(line_of "get resourcequota")" ] &&
   [ "$(line_of "get resourcequota")" -lt "$(line_of "apply -f -")" ] && [[ $out == *"Replacing"*"$OLD"* ]] && grep -q "storageUri: $SRC" "$STUB_STATE/applied"'
new_state; isvc_state "$SRC" hf-cu12 True; run -- up
check "up: existing ISVC with another runtime is replaced" '[ $rc -eq 0 ] && [ "$(calls "delete inferenceservice")" -eq 1 ]'

new_state; run SERVING_VARIANT=hf-cu12 -- up
check "up: unverified variant refused without ALLOW_UNVERIFIED_VARIANT" '[ $rc -ne 0 ] && [[ $out == *"not verified live"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run SERVING_VARIANT=hf-cu12 ALLOW_UNVERIFIED_VARIANT=1 -- up
check "up: unverified variant with ALLOW_UNVERIFIED_VARIANT=1 renders its runtime and format" \
  '[ $rc -eq 0 ] && [[ $out == *"WARNING"* ]] && grep -q "runtime: hf-cu12" "$STUB_STATE/applied" && grep -q "modelFormat: {name: huggingface}" "$STUB_STATE/applied" && [ "$(calls "runtime-hf-cu12.yaml")" -eq 1 ]'
new_state; run SERVING_VARIANT=tgi -- up
check "up: unknown variant refused" '[ $rc -ne 0 ] && [[ $out == *"unknown SERVING_VARIANT"* ]] && [ "$(mutations)" -eq 0 ]'

# ---- down --------------------------------------------------------------------------------------
new_state; isvc_state "$SRC" vllm-cu12 True; seq_file quota '1\n0'; run -- down
check "down: deletes the ISVC, waits until GPU quota used is 0" \
  '[ $rc -eq 0 ] && [ ! -f "$STUB_STATE/isvc" ] && [ "$(calls "get resourcequota")" -ge 2 ] && [[ $out == *"Serving down"* ]]'
new_state; run -- down
check "down without an ISVC is a no-op that still checks the GPU" '[ $rc -eq 0 ] && [ "$(calls "get resourcequota")" -eq 1 ]'
new_state; seq_file pods 'Running 1 '; run -- down
check "down: a GPU pod still running (terminating) until timeout fails" '[ $rc -ne 0 ] && [[ $out == *"still in use after 2s"* ]]'
new_state; isvc_state "$SRC" vllm-cu12 True; run STUB_DELETE_FAIL=1 -- down
check "down: failed delete fails" '[ $rc -ne 0 ] && [[ $out == *"could not delete inferenceservice/qwen25-format"* ]]'
new_state; rm "$STUB_STATE/quota"; run -- down
check "down: missing GPU quota fails" '[ $rc -ne 0 ] && [[ $out == *"GPU quota missing"* ]]'

# ---- refusals ------------------------------------------------------------------------------------
new_state; isvc_state "$SRC" vllm-cu12 True; run STUB_CONTEXT=docker-desktop -- down
check "down refuses another kubectl context before mutating" '[ $rc -ne 0 ] && [[ $out == *"expected '"'"'minikube'"'"'"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run STUB_CONTEXT=docker-desktop -- up
check "up refuses another kubectl context before mutating" '[ $rc -ne 0 ] && [ "$(mutations)" -eq 0 ]'
new_state; run -- restart
check "unknown command prints usage" '[ $rc -ne 0 ] && [[ $out == *"usage: scripts/serving.sh up|down"* ]] && [ "$(mutations)" -eq 0 ]'
check "no stub saw an unexpected call in any case" '[ ${#UNEXPECTED[@]} -eq 0 ] || { echo "  unexpected in: ${UNEXPECTED[*]}"; false; }'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
