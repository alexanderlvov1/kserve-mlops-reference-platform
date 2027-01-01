#!/usr/bin/env bash
# AC1: ordered prerequisite checks. Prints one line naming the failed item and exits non-zero.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$ROOT/scripts/lib/cuda_compat.sh"
load_env

fail() { die "prereqs FAIL [$1]: $2"; }

docker info >/dev/null 2>&1 || fail docker "daemon not reachable (start Docker Desktop / dockerd)"

minikube status >/dev/null 2>&1 || fail minikube "not running (minikube start)"
[[ $(kubectl config current-context 2>/dev/null) == minikube ]] ||
  fail minikube "kubectl context is not 'minikube' (kubectl config use-context minikube)"

gpus=$(kubectl get nodes -o jsonpath='{.items[*].status.allocatable.nvidia\.com/gpu}' 2>/dev/null || true)
# shellcheck disable=SC2086  # word splitting over one value per node is intended
awk 'BEGIN{for(i=1;i<ARGC;i++) if (ARGV[i]+0>0) ok=1; exit !ok}' $gpus ||
  fail gpu "no node with allocatable nvidia.com/gpu > 0 (nvidia device plugin / minikube --gpus)"

kubectl -n cert-manager wait --for=condition=Available deployment --all --timeout=10s >/dev/null 2>&1 ||
  fail cert-manager "deployments not Available in namespace cert-manager"

driver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 || true)
driver_cuda=$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9.]*\).*/\1/p' | head -1 || true)
[[ -n $driver && -n $driver_cuda ]] || fail driver/CUDA "nvidia-smi gave no driver or CUDA version"
prefix=$(printf '%s' "$SERVING_VARIANT" | tr '[:lower:]-' '[:upper:]_')
image_var=${prefix}_IMAGE_CUDA need_var=${prefix}_NEEDS_DISABLE_REQUIRE
[[ -n ${!image_var:-} ]] || fail driver/CUDA "unknown SERVING_VARIANT '$SERVING_VARIANT' (no $image_var in config/serving-variants.env)"
cuda_ok "$driver_cuda" "${!image_var}" "${!need_var:-false}" ||
  fail driver/CUDA "serving variant $SERVING_VARIANT needs CUDA ${!image_var}, driver $driver supports $driver_cuda"
trainer_cuda=$(sed -n 's/.*cu\([0-9]*\)\([0-9]\)$/\1.\2/p' <<<"$TRAINER_TORCH_INDEX")
cuda_ok "$driver_cuda" "$trainer_cuda" false ||
  fail driver/CUDA "trainer needs CUDA $trainer_cuda, driver $driver supports $driver_cuda"

wsl_mb=$(free -m | awk '/^Mem:/{print $2}')
((wsl_mb >= MIN_WSL_MEM_MB)) ||
  fail "WSL2 memory" "${wsl_mb} MiB < ${MIN_WSL_MEM_MB} MiB (raise memory= in %UserProfile%\\.wslconfig, then wsl --shutdown)"

mk_bytes=$(docker inspect minikube --format '{{.HostConfig.Memory}}' 2>/dev/null || true)
[[ $mk_bytes =~ ^[0-9]+$ ]] || fail "minikube memory" "could not read HostConfig.Memory of container minikube"
((mk_bytes / 1048576 >= MIN_MINIKUBE_MEM_MB)) ||
  fail "minikube memory" "$((mk_bytes / 1048576)) MiB < ${MIN_MINIKUBE_MEM_MB} MiB (recreate with minikube start --memory=16384)"

if [[ -n ${OPERATOR_SRC:-} ]]; then
  [[ -f $OPERATOR_SRC/Dockerfile && -f $OPERATOR_SRC/charts/kserve-platform-operator/Chart.yaml ]] ||
    fail "operator source" "$OPERATOR_SRC lacks Dockerfile or charts/kserve-platform-operator/Chart.yaml"
  [[ $(git -C "$OPERATOR_SRC" rev-parse HEAD 2>/dev/null) == "$OPERATOR_COMMIT" ]] ||
    fail "operator source" "$OPERATOR_SRC is not at commit $OPERATOR_COMMIT"
else
  git ls-remote "$OPERATOR_REPO" >/dev/null 2>&1 ||
    fail "operator source" "OPERATOR_SRC unset and git ls-remote $OPERATOR_REPO failed"
fi

log "prereqs OK (driver $driver, CUDA $driver_cuda, WSL2 ${wsl_mb} MiB, minikube $((mk_bytes / 1048576)) MiB, variant $SERVING_VARIANT)"
