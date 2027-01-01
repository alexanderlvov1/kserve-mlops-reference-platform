#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
. "$ROOT/scripts/lib.sh"
export WAIT_INTERVAL=0

id=$(mint_run_id vllm-cu12)
[[ $id =~ ^[0-9]{8}-[0-9]{6}-vllm-cu12$ && ${#id} -le 40 ]] && ok "mint_run_id $id" || nok "mint_run_id $id"
id=$(mint_run_id "HF_Upstream_GPU_with_a_very_long_variant_name")
[[ $id =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ && ${#id} -le 40 ]] && ok "long variant sanitised ($id)" || nok "long variant $id"

(wait_for 2 "true" true) && ok "wait_for success" || nok "wait_for success"
out=$( (wait_for 0 "never" false) 2>&1); [[ $? -ne 0 && $out == *"never"* ]] && ok "wait_for timeout" || nok "wait_for timeout"

# wait_gpu_free in a subshell: die exits the subshell.
free_case() { # free_case <name> <want: pass|fail> [VAR=val...]
  local name=$1 want=$2 got=fail; shift 2
  env "$@" bash -c '. "$1/scripts/lib.sh"; WAIT_INTERVAL=0; wait_gpu_free ns 0' _ "$ROOT" >/dev/null 2>&1 && got=pass
  [[ $got == "$want" ]] && ok "wait_gpu_free: $name" || nok "wait_gpu_free: $name (got $got)"
}
free_case "idle"                    pass STUB_QUOTA_USED=0
free_case "quota used 1"            fail STUB_QUOTA_USED=1
free_case "quota missing"           fail STUB_QUOTA_MISSING=1
free_case "empty jsonpath"          fail STUB_QUOTA_USED=
free_case "running GPU pod"         fail 'STUB_PODS=Running 1 \n'
free_case "pending GPU pod"         fail 'STUB_PODS=Pending 1 \n'
free_case "succeeded GPU pod"       pass 'STUB_PODS=Succeeded 1 \nFailed 1 \n'
free_case "running non-GPU pod"     pass 'STUB_PODS=Running  \nRunning 0 \n'
# Missing quota must fail immediately, not after the timeout.
s=$SECONDS; STUB_QUOTA_MISSING=1 bash -c '. "$1/scripts/lib.sh"; wait_gpu_free ns 30' _ "$ROOT" >/dev/null 2>&1
((SECONDS - s < 5)) && ok "missing quota fails immediately" || nok "missing quota waited"
finish
