#!/usr/bin/env bash
# Offline test of scripts/clean-spike.sh with stub kubectl/helm/minikube (tests/stubs2). No cluster is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
nok()  { failn=$((failn+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else nok "$1"; fi; }

new_state() {
  STUB_STATE="$(mktemp -d)"; STUB_LOG="$STUB_STATE/log"; : >"$STUB_LOG"
  export STUB_STATE STUB_LOG
  printf '%s\n' deployment/s3 deployment/mlflow service/s3 service/mlflow configmap/t-py configmap/seed-py \
    configmap/train-py secret/s3-creds serviceaccount/llm-sa servingruntime/vllm-cu12 job/m04-train job/seed-base \
    inferenceservice/base configmap/kube-root-ca.crt serviceaccount/default >"$STUB_STATE/objects"
  printf 'docker.io/library/mlflow-s3:spike\ndocker.io/library/trainer-cu124:spike\ndocker.io/vllm/vllm-openai:v0.8.5.post1\n' >"$STUB_STATE/images"
  echo '[{"name":"kserve-platform-operator","namespace":"kserve-platform-system","chart":"kserve-platform-operator-0.1.0"},{"name":"old-op","namespace":"default","chart":"kserve-platform-operator-0.1.0"}]' >"$STUB_STATE/helm.json"
}
run() { WAIT_INTERVAL=0 PATH="$ROOT/tests/stubs2:$PATH" bash "$ROOT/scripts/clean-spike.sh" "$@" </dev/null >"$STUB_STATE/out" 2>&1; }

# 1. no confirmation: non-zero, nothing deleted
new_state; run; rc=$?
check "no confirmation exits non-zero" '[ $rc -ne 0 ]'
check "no confirmation deletes nothing" '! grep -qE "kubectl.* delete|helm uninstall|docker rmi" "$STUB_LOG"'
check "lists objects by name" 'grep -q "deployment/s3" "$STUB_STATE/out" && grep -q "mlflow-s3:spike" "$STUB_STATE/out"'

# 2. --yes: deletes spike objects, the two spike images, the mismatched release; keeps namespace and vLLM image
new_state; run --yes; rc=$?
check "--yes exits 0" '[ $rc -eq 0 ]'
check "deletes spike objects" 'grep -q "delete deployment/s3" "$STUB_LOG" && grep -q "delete inferenceservice/base" "$STUB_LOG" && grep -q "delete job/seed-base" "$STUB_LOG"'
check "removes only the two spike images" 'grep -q "docker rmi mlflow-s3:spike" "$STUB_LOG" && grep -q "docker rmi trainer-cu124:spike" "$STUB_LOG" && ! grep -q "rmi.*vllm" "$STUB_LOG"'
check "never deletes a namespace" '! grep -qE "delete (ns|namespace)" "$STUB_LOG"'
check "uninstalls only the mismatched release" 'grep -q "helm uninstall old-op -n default" "$STUB_LOG" && ! grep -q "uninstall kserve-platform-operator" "$STUB_LOG"'

# 3. unknown argument and GPU still in use
new_state; run --bogus; rc=$?
check "unknown argument rejected" '[ $rc -ne 0 ]'
new_state; STUB_GPU_USED=1 GPU_WAIT_S=1 run --yes; rc=$?
check "GPU quota used != 0 fails the exit check" '[ $rc -ne 0 ] && grep -q "still in use" "$STUB_STATE/out"'

# 4. foundation already applied (PVC s3-data): refuse
new_state; echo persistentvolumeclaim/s3-data >>"$STUB_STATE/objects"
sed -i 's#persistentvolumeclaim/s3-data#pvc/s3-data#' "$STUB_STATE/objects"
run --yes; rc=$?
check "refuses when PVC s3-data exists" '[ $rc -ne 0 ] && ! grep -q " delete " "$STUB_LOG"'


# 4. wrong kubectl context refused, nothing deleted; CONFIRM env no longer bypasses; kubectl failure in the exit check fails
new_state; STUB_CONTEXT=prod run --yes; rc=$?
check "non-minikube context refused" '[ $rc -ne 0 ] && grep -q "expected .minikube" "$STUB_STATE/out" && ! grep -q " delete " "$STUB_LOG"'
new_state; CONFIRM=yes run; rc=$?
check "CONFIRM=yes env does not confirm" '[ $rc -ne 0 ] && ! grep -q " delete " "$STUB_LOG"'
new_state; STUB_GET_FAIL=1 run --yes; rc=$?
check "kubectl failure is not read as a clean exit check" '[ $rc -ne 0 ] && ! grep -q "Exit check passed" "$STUB_STATE/out"'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
