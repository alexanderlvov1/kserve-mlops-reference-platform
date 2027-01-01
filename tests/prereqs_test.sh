#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# expect_pass <name> [VAR=val...]
expect_pass() {
  local name=$1; shift
  if out=$(env "$@" "$ROOT/scripts/prereqs.sh" 2>&1); then ok "$name"; else nok "$name: $out"; fi
}
# expect_fail <name> <item named in the message> [VAR=val...]
expect_fail() {
  local name=$1 item=$2; shift 2
  out=$(env "$@" "$ROOT/scripts/prereqs.sh" 2>&1); rc=$?
  if ((rc != 0)) && [[ $out == *"[$item]"* && $(wc -l <<<"$out") -eq 1 ]]; then ok "$name"; else nok "$name (rc=$rc): $out"; fi
}

src=$(mktemp -d); trap 'rm -rf "$src"' EXIT
mkdir -p "$src/charts/kserve-platform-operator"; touch "$src/Dockerfile" "$src/charts/kserve-platform-operator/Chart.yaml"

expect_pass "all good (16852713472 B minikube, WSL 31912 MiB)"
expect_pass "operator checkout at pinned commit" OPERATOR_SRC="$src"
expect_fail "docker down"          docker         STUB_DOCKER_DOWN=1
expect_fail "minikube stopped"     minikube       STUB_MINIKUBE_DOWN=1
expect_fail "wrong context"        minikube       STUB_CONTEXT=docker-desktop
expect_fail "no allocatable GPU"   gpu            STUB_GPU=0
expect_fail "no GPU value"         gpu            STUB_GPU=
expect_fail "cert-manager down"    cert-manager   STUB_CERT_DOWN=1
expect_fail "no nvidia-smi"        driver/CUDA    STUB_NO_NVIDIA_SMI=1
expect_fail "hf-upstream-gpu on driver 555/CUDA 12.5" driver/CUDA SERVING_VARIANT=hf-upstream-gpu
expect_fail "unknown variant"      driver/CUDA    SERVING_VARIANT=nope
expect_fail "WSL2 16000 MiB"       "WSL2 memory"  STUB_WSL_MEM_MB=16000
expect_fail "minikube 8283750400 B" "minikube memory" STUB_MINIKUBE_MEM_B=8283750400
expect_fail "minikube memory unreadable" "minikube memory" STUB_MINIKUBE_MEM_B=
expect_fail "operator checkout at wrong commit" "operator source" OPERATOR_SRC="$src" STUB_GIT_HEAD=deadbeef
expect_fail "operator checkout incomplete" "operator source" OPERATOR_SRC="$src/nope"
expect_fail "ls-remote fails"      "operator source" STUB_GIT_FAIL=1
finish
