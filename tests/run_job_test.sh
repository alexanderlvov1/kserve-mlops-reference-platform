#!/usr/bin/env bash
# Offline test of scripts/run-job.sh with stateful stub kubectl/minikube (tests/stubs3). No cluster is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
nok()  { failn=$((failn+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else nok "$1"; fi; }

IMAGE="$(bash -c 'set -euo pipefail; . "$1/scripts/lib.sh"; load_env; trainer_image' _ "$ROOT")"
RID=20270101-120000-good

# new_state [quota-lines]: GPU free, no pods, Job completes, no events, trainer image present.
new_state() {
  STUB_STATE="$(mktemp -d)"; STUB_LOG="$STUB_STATE/log"; : >"$STUB_LOG"; : >"$STUB_STATE/applied"
  export STUB_STATE STUB_LOG
  printf '%b\n' "${1-0}" >"$STUB_STATE/quota"
  echo "" >"$STUB_STATE/pods"
  echo "|Complete" >"$STUB_STATE/job"
  echo "" >"$STUB_STATE/events"
  echo "docker.io/library/$IMAGE" >"$STUB_STATE/images"
}
seq_file() { printf '%b\n' "$2" >"$STUB_STATE/$1"; }
# run [VAR=val...] -- args: run-job.sh with stubs first on PATH; sets rc, out, secs.
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  local s=$SECONDS
  env WAIT_INTERVAL=0.05 GPU_WAIT_TIMEOUT=2 PATH="$ROOT/tests/stubs3:$PATH" "${envs[@]}" \
    bash "$ROOT/scripts/run-job.sh" "$@" </dev/null >"$STUB_STATE/out" 2>&1
  rc=$?; out="$(cat "$STUB_STATE/out")"; secs=$((SECONDS - s))
}
calls() { grep -c -- "$1" "$STUB_LOG"; }
job_applied() { grep -q '^kind: Job' "$STUB_STATE/applied"; }

# ---- GPU wait (plan M2 cases) ---------------------------------------------------------
new_state '1\n0'; run -- eval "$RID"
check "used 1 then 0 passes" '[ $rc -eq 0 ] && [ "$(calls "get resourcequota")" -ge 2 ] && job_applied'

new_state 1; run -- eval "$RID"
check "used 1 until timeout fails" '[ $rc -ne 0 ] && [[ $out == *"still in use after 2s"* ]] && ! job_applied'

new_state 0; seq_file pods 'Running 1 \nRunning 1 \nRunning 1 \n'; run -- eval "$RID"
check "used 0, terminating GPU pod (Running) blocks until it disappears" \
  '[ $rc -eq 0 ] && [ "$(calls "get pods")" -ge 4 ] && job_applied'

new_state 0; seq_file pods 'Succeeded 1 \\nFailed 1 \\n'; run -- eval "$RID"
check "used 0 with only Succeeded/Failed GPU pods passes at once" \
  '[ $rc -eq 0 ] && [ "$(calls "get resourcequota")" -eq 1 ] && job_applied'

new_state 0; seq_file pods 'Pending 1 '; run -- eval "$RID"
check "used 0 with a Pending GPU pod blocks" '[ $rc -ne 0 ] && [[ $out == *"still in use"* ]] && ! job_applied'

new_state 0; rm "$STUB_STATE/quota"; run WAIT_INTERVAL=1 GPU_WAIT_TIMEOUT=30 -- eval "$RID"
check "ResourceQuota NotFound fails immediately" \
  '[ $rc -ne 0 ] && [ $secs -lt 5 ] && [[ $out == *"GPU quota missing"* ]] && ! job_applied'

new_state ''; run WAIT_INTERVAL=1 GPU_WAIT_TIMEOUT=30 -- eval "$RID"
check "empty used jsonpath fails immediately" \
  '[ $rc -ne 0 ] && [ $secs -lt 5 ] && [[ $out == *"GPU quota missing"* ]] && ! job_applied'

# ---- Job wait -------------------------------------------------------------------------------
new_state; run -- eval "$RID"
check "Complete returns 0 and prints logs" '[ $rc -eq 0 ] && [[ $out == *"stub logs"* && $out == *"job/eval-$RID Complete"* ]]'

new_state; seq_file job '1|\n|Failed'; run -- eval "$RID"
check "Failed returns non-zero with logs" '[ $rc -ne 0 ] && [[ $out == *"job/eval-$RID Failed"* && $out == *"stub logs"* ]]'

new_state; seq_file job '|'; run JOB_TIMEOUT=1 -- eval "$RID"
check "Job timeout fails" '[ $rc -ne 0 ] && [ "$(calls "delete job eval-$RID --wait=false")" -ge 1 ] && [[ $out == *"timeout after 1s waiting for job/eval-$RID"* ]]'

new_state; echo "" >"$STUB_STATE/oldjob"; run -- eval "$RID"
check "an active old Job of the same name is not replaced" '[ $rc -ne 0 ] && [[ $out == *"still running"* ]] && ! job_applied'
new_state; echo "Failed" >"$STUB_STATE/oldjob"; run -- eval "$RID"
check "a finished old Job is replaced" '[ $rc -eq 0 ] && [ "$(calls "delete job eval-$RID --wait=true")" -ge 1 ]'

new_state; seq_file job '|'; seq_file events 'exceeded quota: kserve-platform-quota, requested: requests.nvidia.com/gpu=1'
run FAILEDCREATE_GRACE=1 JOB_TIMEOUT=60 -- eval "$RID"
check "FailedCreate longer than the grace fails with the event message" \
  '[ $rc -ne 0 ] && [ $secs -lt 10 ] && [[ $out == *"FailedCreate"*"exceeded quota: kserve-platform-quota"* ]]'

new_state; seq_file job '1|\n1|\n1|\n1|Complete'; seq_file events 'old FailedCreate'; run FAILEDCREATE_GRACE=0 -- eval "$RID"
check "FailedCreate while the Job has an active pod does not fail" '[ $rc -eq 0 ]'

# ---- rendering, image, identity -------------------------------------------------------------
new_state; run VARIANT=bad -- finetune
id="$(sed -n 's/.*RUN_ID=\([0-9]\{8\}-[0-9]\{6\}-bad\)$/\1/p' <<<"$out" | tail -n1)"
check "finetune mints RUN_ID <ts>-bad" '[ $rc -eq 0 ] && [ -n "$id" ] && grep -q "name: finetune-$id" "$STUB_STATE/applied"'
check "rendered Job: trainer image, variant, no unrendered vars" \
  'grep -q "image: $IMAGE" "$STUB_STATE/applied" && grep -q "value: \"bad\"" "$STUB_STATE/applied" && ! grep -q "\\\${" "$STUB_STATE/applied"'
check "code ConfigMap applied before the Job" \
  '[ "$(grep -n "kind: ConfigMap" "$STUB_STATE/applied" | cut -d: -f1)" -lt "$(grep -n "^kind: Job" "$STUB_STATE/applied" | cut -d: -f1)" ]'

new_state; rm "$STUB_STATE/quota"; run -- seed-base
check "seed-base (CPU) does not wait for the GPU" '[ $rc -eq 0 ] && [ "$(calls "get resourcequota")" -eq 0 ] && grep -q "name: seed-base" "$STUB_STATE/applied"'

new_state; : >"$STUB_STATE/images"; run -- image
check "absent trainer image is built with TRAINER_BASE" \
  '[ $rc -eq 0 ] && grep -q "minikube image build -t $IMAGE --build-opt=build-arg=TRAINER_BASE=python:3.11-slim images/trainer" "$STUB_LOG"'
new_state; run -- image
check "present trainer image is not rebuilt" '[ $rc -eq 0 ] && [ "$(calls "image build")" -eq 0 ]'
new_state; : >"$STUB_STATE/images"; run STUB_BUILD_NOOP=1 -- image
check "build that leaves no image fails" '[ $rc -ne 0 ] && [[ $out == *"trainer image not in node after build"* ]]'

# ---- promote (M3): GPU Job like eval, code ConfigMap carries promote.py ----------------------------------
new_state '1\n0'; run -- promote "$RID"
check "promote waits for the GPU, then applies job/promote-<RUN_ID>" \
  '[ $rc -eq 0 ] && [ "$(calls "get resourcequota")" -ge 2 ] && grep -q "name: promote-$RID" "$STUB_STATE/applied" && [[ $out == *"job/promote-$RID Complete"* ]]'
check "promote Job: promote.py, GPU 1, memory limit 6Gi, trainer image" \
  'grep -q "command: \[python, /app/promote.py\]" "$STUB_STATE/applied" && grep -q "limits: {cpu: \"4\", memory: 6Gi, nvidia.com/gpu: \"1\"}" "$STUB_STATE/applied" && grep -q "image: $IMAGE" "$STUB_STATE/applied"'
check "code ConfigMap includes jobs/promote/promote.py" 'grep -q -- "--from-file=jobs/promote/promote.py" "$STUB_LOG"'
new_state 1; run -- promote "$RID"
check "promote with the GPU busy until timeout fails without applying" '[ $rc -ne 0 ] && [[ $out == *"still in use after 2s"* ]] && ! job_applied'
new_state; seq_file job '1|\n|Failed'; run -- promote "$RID"
check "promote Job Failed (e.g. gate refusal) returns non-zero with logs" '[ $rc -ne 0 ] && [[ $out == *"job/promote-$RID Failed"* && $out == *"stub logs"* ]]'

# ---- refusals before any mutation -------------------------------------------------------
mutations() { grep -cE "kubectl .*(apply|delete|create)|minikube image build" "$STUB_LOG"; }
new_state; run STUB_CONTEXT=docker-desktop -- eval "$RID"
check "wrong kubectl context refuses before mutating" '[ $rc -ne 0 ] && [[ $out == *"expected '"'"'minikube'"'"'"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run -- eval
check "eval without RUN_ID fails" '[ $rc -ne 0 ] && [[ $out == *"eval needs RUN_ID"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run -- eval Bad_Run
check "invalid RUN_ID fails" '[ $rc -ne 0 ] && [[ $out == *"DNS-1123"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run -- deploy "$RID"
check "unknown job fails" '[ $rc -ne 0 ] && [[ $out == *"usage:"*"promote RUN_ID"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run -- promote
check "promote without RUN_ID fails" '[ $rc -ne 0 ] && [[ $out == *"promote needs RUN_ID"* ]] && [ "$(mutations)" -eq 0 ]'
new_state; run VARIANT=ugly -- finetune
check "unknown VARIANT fails" '[ $rc -ne 0 ] && [[ $out == *"VARIANT must be good or bad"* ]] && [ "$(mutations)" -eq 0 ]'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
