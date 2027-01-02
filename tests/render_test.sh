#!/usr/bin/env bash
# scripts/render.sh must pass on the repo manifests and fail on mutated copies. Offline.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()  { pass=$((pass+1)); echo "ok   - $1"; }
nok() { failn=$((failn+1)); echo "FAIL - $1"; }

bash "$ROOT/scripts/render.sh" >/dev/null 2>&1 && ok "repo manifests pass" || nok "repo manifests pass"

# expect_fail <name> <file relative to copy> <sed expr> [output pattern]
expect_fail() {
  local copy out
  copy="$(mktemp -d)"
  cp -r "$ROOT/config" "$ROOT/deploy" "$ROOT/jobs" "$ROOT/images" "$copy/"
  sed -i "$3" "$copy/$2"
  if cmp -s "$ROOT/$2" "$copy/$2"; then nok "$1 (mutation did not change the file)"; rm -rf "$copy"; return; fi
  out="$(bash "$ROOT/scripts/render.sh" "$copy" 2>&1)"; rc=$?
  if [ $rc -ne 0 ] && grep -q "${4:-RENDER FAIL}" <<<"$out"; then ok "$1"; else nok "$1 (rc=$rc)"; fi
  rm -rf "$copy"
}

expect_fail "gpu quota 2 fails"            deploy/platform/kserveplatform.yaml 's/gpu: "1"/gpu: "2"/' 'quota.gpu'
expect_fail "gpu disabled fails"           deploy/platform/kserveplatform.yaml 's/enabled: true/enabled: false/' 'gpu.enabled'
expect_fail "memory quota 12Gi fails"      deploy/platform/kserveplatform.yaml 's/"14Gi"/"12Gi"/' 'quota.memory'
expect_fail "missing limits fails"         deploy/s3/seaweedfs.yaml 's/limits: {cpu: "1", memory: 512Mi}/limits: {cpu: "1"}/' 'lacks limits.memory'
expect_fail "memory-limit sum > 11Gi fails" deploy/mlflow/mlflow.yaml 's/memory: 3Gi/memory: 4Gi/' 'memory-limit sum 11.50Gi'
expect_fail "S3_ARGS drift fails"          config/versions.env 's/-volume.max=40/-volume.max=41/' 'S3_ARGS'
# M2: limit-sum terms come from the Job manifests.
expect_fail "finetune limit 7Gi breaks the sum" jobs/finetune/job.yaml.tmpl 's/memory: 6Gi, nvidia/memory: 7Gi, nvidia/' 'memory-limit sum 11.50Gi'
expect_fail "seed-base limit 2Gi breaks the sum" jobs/seed-base/job.yaml.tmpl 's/memory: 1Gi}/memory: 2Gi}/' 'memory-limit sum 11.50Gi'
expect_fail "eval without a GPU request fails" jobs/eval/job.yaml.tmpl 's/memory: 3Gi, nvidia.com\/gpu: "1"/memory: 3Gi/' 'eval: every term inside max()'
expect_fail "finetune without a GPU limit fails" jobs/finetune/job.yaml.tmpl 's/memory: 6Gi, nvidia.com\/gpu: "1"/memory: 6Gi/' 'finetune: every term inside max()'
expect_fail "seed-base with a GPU fails"    jobs/seed-base/job.yaml.tmpl 's/limits: {cpu: "1", memory: 1Gi}/limits: {cpu: "1", memory: 1Gi, nvidia.com\/gpu: "1"}/' 'seed-base Job must not request'
expect_fail "Job without memory limit fails" jobs/eval/job.yaml.tmpl 's/limits: {cpu: "4", memory: 4Gi, /limits: {cpu: "4", /' 'lacks limits.memory'
expect_fail "requests over the quota fail"  jobs/finetune/job.yaml.tmpl 's/requests: {cpu: "1", memory: 4Gi/requests: {cpu: "1", memory: 12Gi/' 'exceed the 14Gi'
expect_fail "missing eval Job fails"        jobs/eval/job.yaml.tmpl 's/name: eval-\${RUN_ID}/name: evaluate-${RUN_ID}/' 'expected object or field missing'
expect_fail "Job image pull policy fails"   jobs/seed-base/job.yaml.tmpl 's/imagePullPolicy: Never/imagePullPolicy: Always/' 'imagePullPolicy Never'
expect_fail "lock torch drift fails"        images/trainer/requirements.lock 's/torch==2.6.0+cu124/torch==2.6.0/' 'requirements.lock torch'
expect_fail "lock numpy 2 fails"            images/trainer/requirements.lock 's/numpy==1.26.4/numpy==2.0.0/' 'TRAINER_PY_PINS numpy<2'
expect_fail "lock transformers drift fails" images/trainer/requirements.lock 's/transformers==4.51.3/transformers==4.52.0/' 'TRAINER_PY_PINS transformers'
expect_fail "lock index drift fails"        images/trainer/requirements.lock 's/whl\/cu124/whl\/cu121/' 'extra-index-url'
expect_fail "unpinned lock line fails"      images/trainer/requirements.lock 's/boto3==1.45.11/boto3/' 'unpinned'
# M3: promote Job term from its manifest; serving runtimes and the InferenceService.
expect_fail "promote limit 7Gi breaks the sum"  jobs/promote/job.yaml.tmpl 's/memory: 6Gi, nvidia/memory: 7Gi, nvidia/' 'memory-limit sum 11.50Gi'
expect_fail "promote without a GPU request fails" jobs/promote/job.yaml.tmpl 's/memory: 4Gi, nvidia.com\/gpu: "1"/memory: 4Gi/' 'promote: every term inside max()'
expect_fail "missing promote Job fails"         jobs/promote/job.yaml.tmpl 's/name: promote-\${RUN_ID}/name: merge-${RUN_ID}/' 'expected object or field missing'
expect_fail "promote image pull policy fails"   jobs/promote/job.yaml.tmpl 's/imagePullPolicy: Never/imagePullPolicy: Always/' 'imagePullPolicy Never'
expect_fail "ISVC memory 7Gi breaks the sum"    deploy/serving/inferenceservice.yaml.tmpl 's/memory: 6Gi, nvidia/memory: 7Gi, nvidia/' 'memory-limit sum 11.50Gi'
expect_fail "ISVC memory differs from runtime"  deploy/serving/inferenceservice.yaml.tmpl 's/memory: 6Gi, nvidia/memory: 5Gi, nvidia/' 'inferenceservice: memory limit 5Gi differs'
expect_fail "ISVC without a GPU limit fails"    deploy/serving/inferenceservice.yaml.tmpl 's/memory: 6Gi, nvidia.com\/gpu: "1"/memory: 6Gi/' 'inferenceservice: serving must request and limit'
expect_fail "ISVC without llm-sa fails"         deploy/serving/inferenceservice.yaml.tmpl 's/serviceAccountName: llm-sa/serviceAccountName: default/' 'serviceAccountName llm-sa'
expect_fail "ISVC with a fixed storageUri fails" deploy/serving/inferenceservice.yaml.tmpl 's/storageUri: \${PROD_URI}/storageUri: s3:\/\/models\/base\//' 'runtime/storageUri/modelFormat'
expect_fail "ISVC with a fixed runtime fails"   deploy/serving/inferenceservice.yaml.tmpl 's/runtime: \${SERVING_RUNTIME}/runtime: vllm-cu12/' 'runtime/storageUri/modelFormat'
expect_fail "hf-cu12 runtime memory 7Gi fails"  deploy/serving/runtime-hf-cu12.yaml 's/memory: 6Gi, nvidia/memory: 7Gi, nvidia/' 'memory-limit sum 11.50Gi'
expect_fail "hf-upstream-gpu without GPU fails" deploy/serving/runtime-hf-upstream-gpu.yaml 's/memory: 6Gi, nvidia.com\/gpu: "1"/memory: 6Gi/' 'runtime hf-upstream-gpu: serving must request'
expect_fail "hf-cu12 marked verified fails"     deploy/serving/runtime-hf-cu12.yaml 's/verified-live: "false"/verified-live: "true"/' "hf-cu12: verified-live annotation 'true'"
expect_fail "hf-cu12 verified in env too fails" config/serving-variants.env 's/HF_CU12_VERIFIED_LIVE=false/HF_CU12_VERIFIED_LIVE=true/' "HF_CU12_VERIFIED_LIVE 'true'"
expect_fail "vllm-cu12 marked unverified fails" deploy/serving/runtime-vllm-cu12.yaml 's/verified-live: "true"/verified-live: "false"/' "vllm-cu12: verified-live annotation 'false'"
expect_fail "hf-upstream image drift fails"     config/serving-variants.env 's/huggingfaceserver:v0.21.0-gpu/huggingfaceserver:v0.22.0-gpu/' 'runtime-hf-upstream-gpu.yaml image'
expect_fail "vllm image drift fails"            deploy/serving/runtime-vllm-cu12.yaml 's/v0.8.5.post1@/v0.9.0@/' 'runtime-vllm-cu12.yaml image'
expect_fail "hf-cu12 model format drift fails"  config/serving-variants.env 's/HF_CU12_MODEL_FORMAT=huggingface/HF_CU12_MODEL_FORMAT=vLLM/' 'does not support HF_CU12_MODEL_FORMAT'
expect_fail "missing OpenAI path fails"         config/serving-variants.env 's/^HF_CU12_OPENAI_PATH=.*//' 'HF_CU12_OPENAI_PATH missing'
expect_fail "runtime renamed fails"             deploy/serving/runtime-hf-cu12.yaml 's/name: hf-cu12$/name: hf-cu13/' 'ServingRuntimes'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
