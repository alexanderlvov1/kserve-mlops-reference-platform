#!/usr/bin/env bash
# Offline test of scripts/smoke.sh with the stateful stub kubectl in tests/stubs4 (the curl runs inside the Pod, so
# its output is the stub's pod logs). No cluster is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
nok()  { failn=$((failn+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else nok "$1"; fi; }

# answer <content>: an OpenAI chat completion as vLLM returns it
answer() { jq -nc --arg c "$1" '{id: "chatcmpl-1", object: "chat.completion", model: "qwen25-format",
  choices: [{index: 0, message: {role: "assistant", content: $c}, finish_reason: "stop"}]}'; }
# new_state [Ready]: a Ready InferenceService, the Pod runs then succeeds, and answers in the target format.
new_state() {
  STUB_STATE="$(mktemp -d)"; STUB_LOG="$STUB_STATE/log"; : >"$STUB_LOG"; : >"$STUB_STATE/applied"
  export STUB_STATE STUB_LOG
  jq -n --arg s "${1:-True}" '{kind: "InferenceService", metadata: {name: "qwen25-format"},
    status: {conditions: [{type: "PredictorReady", status: "True"}, {type: "Ready", status: $s}]}}' >"$STUB_STATE/isvc"
  printf 'Pending\nRunning\nSucceeded\n' >"$STUB_STATE/phase"
  answer $'name=Greta;city=Lisbon;year=1987\n' >"$STUB_STATE/podlogs"
}
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  env WAIT_INTERVAL=0.05 PATH="$ROOT/tests/stubs4:$PATH" "${envs[@]}" bash "$ROOT/scripts/smoke.sh" "$@" </dev/null \
    >"$STUB_STATE/out" 2>&1
  rc=$?; out="$(cat "$STUB_STATE/out")"
  if grep -q "^stub .*: unexpected" "$STUB_STATE/out"; then UNEXPECTED+=("$*"); fi
}
UNEXPECTED=()
pod_json() { sed '/^---$/d' "$STUB_STATE/applied"; }
cmd_arg() { pod_json | jq -r ".spec.containers[0].command[$1]"; }
calls() { grep -c -- "$1" "$STUB_LOG"; }
mutations() { grep -cE "kubectl .*(apply|delete|create|run)" "$STUB_LOG"; }

new_state; run --
check "format answer passes and prints the normalised answer" '[ $rc -eq 0 ] && [[ $out == *"SMOKE PASS: name=Greta;city=Lisbon;year=1987"* ]]'
check "Pod from a manifest (apply), logs read, not kubectl run; deleted before and after" \
  '[ "$(calls "apply -f -")" -eq 1 ] && [ "$(calls "logs pod/qwen25-format-smoke")" -eq 1 ] && [ "$(calls " run ")" -eq 0 ] &&
   [ "$(calls "delete pod qwen25-format-smoke --ignore-not-found --wait=true")" -eq 1 ] && [ "$(calls "delete pod qwen25-format-smoke --ignore-not-found --wait=false")" -eq 1 ]'
body="$(cmd_arg 8)"
want_content="$(python3 -I - "$ROOT/jobs/common" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from prompting import build_messages
print(json.dumps(build_messages("Greta moved to Lisbon in 1987.")))
PY
)"
check "request: build_messages() messages, temperature 0, max_tokens 32, model = ISVC name" \
  '[ "$(jq -c .messages <<<"$body")" = "$(jq -c . <<<"$want_content")" ] && [ "$(jq .temperature <<<"$body")" = 0 ] &&
   [ "$(jq .max_tokens <<<"$body")" = 32 ] && [ "$(jq -r .model <<<"$body")" = qwen25-format ]'
check "request goes to the predictor Service on VLLM_CU12_OPENAI_PATH" '[ "$(cmd_arg 9)" = http://qwen25-format-predictor/v1/chat/completions ]'
check "Pod: curl image SMOKE_IMAGE, --fail-with-body, limits set, no SA token" \
  '[ "$(pod_json | jq -r ".spec.containers[0].image")" = curlimages/curl:8.11.1 ] && [ "$(cmd_arg 0) $(cmd_arg 2)" = "curl --fail-with-body" ] &&
   [ "$(pod_json | jq -r ".spec.containers[0].resources.limits.memory")" = 64Mi ] && [ "$(pod_json | jq -r .spec.automountServiceAccountToken)" = false ]'

new_state; answer $'\n  name=Greta;city=Lisbon;year=1987  \nextra' >"$STUB_STATE/podlogs"; run --
check "answer normalised like eval (first non-empty line, stripped)" '[ $rc -eq 0 ] && [[ $out == *"SMOKE PASS: name=Greta;city=Lisbon;year=1987"* ]]'

new_state; answer 'Name=Greta;City=Lisbon;Year=1987.' >"$STUB_STATE/podlogs"; run --
check "capitalised keys (the base model's answer) fail" '[ $rc -ne 0 ] && [[ $out == *"SMOKE FAIL: normalised answer '"'"'Name=Greta;City=Lisbon;Year=1987.'"'"'"* ]]'
new_state; answer 'Lisbon, Greta (1987)' >"$STUB_STATE/podlogs"; run --
check "the bad adapter's format fails" '[ $rc -ne 0 ] && [[ $out == *"SMOKE FAIL"* ]]'
new_state; answer '' >"$STUB_STATE/podlogs"; run --
check "empty answer fails" '[ $rc -ne 0 ] && [[ $out == *"SMOKE FAIL: normalised answer '"''"'"* ]]'
new_state; echo '{"object":"error","message":"model not found"}' >"$STUB_STATE/podlogs"; run --
check "response without choices fails" '[ $rc -ne 0 ] && [[ $out == *"no choices[0].message.content"* ]]'
new_state; echo 'curl: (22) The requested URL returned error: 404' >"$STUB_STATE/podlogs"; printf 'Running\nFailed\n' >"$STUB_STATE/phase"; run --
check "failed request (Pod Failed) fails with the curl output" '[ $rc -ne 0 ] && [[ $out == *"request failed (pod/qwen25-format-smoke Failed)"*"error: 404"* ]]'
new_state; echo Running >"$STUB_STATE/phase"; run SMOKE_TIMEOUT=1 --
check "Pod that never finishes times out and is deleted" \
  '[ $rc -ne 0 ] && [[ $out == *"still '"'"'Running'"'"' after 1s"* ]] && [ "$(calls "delete pod qwen25-format-smoke --ignore-not-found --wait=false")" -eq 1 ]'

new_state False; run --
check "InferenceService not Ready fails before creating the Pod" '[ $rc -ne 0 ] && [[ $out == *"not Ready (Ready=False)"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; rm "$STUB_STATE/isvc"; run --
check "missing InferenceService fails before creating the Pod" '[ $rc -ne 0 ] && [[ $out == *"could not read inferenceservice/qwen25-format"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run STUB_CONTEXT=docker-desktop --
check "another kubectl context is refused before any mutation" '[ $rc -ne 0 ] && [[ $out == *"expected '"'"'minikube'"'"'"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run SERVING_VARIANT=tgi --
check "variant without an OpenAI path fails" '[ $rc -ne 0 ] && [[ $out == *"no OpenAI path"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run SERVING_VARIANT=hf-cu12 --
check "hf-cu12 posts to its (unverified) OpenAI path" '[ "$(cmd_arg 9)" = http://qwen25-format-predictor/openai/v1/chat/completions ]'

check "no stub saw an unexpected call in any case" '[ ${#UNEXPECTED[@]} -eq 0 ] || { echo "  unexpected in: ${UNEXPECTED[*]}"; false; }'
echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
