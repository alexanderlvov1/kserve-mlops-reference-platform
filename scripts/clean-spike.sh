#!/usr/bin/env bash
# Remove the M0 spike leftovers before the first `make foundation` (plan M1 pre-step).
# Lists by name, then needs explicit confirmation (--yes, or typing `yes`); otherwise exits non-zero
# having deleted nothing. Never deletes namespace llm-team or the vLLM image.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
require_minikube_context

NS="${NS:-llm-team}"
OP_RELEASE=kserve-platform-operator
OP_NS=kserve-platform-system
SPIKE_IMAGES=(mlflow-s3:spike trainer-cu124:spike)
SPIKE_OBJECTS=(deployment/s3 deployment/mlflow service/s3 service/mlflow
  configmap/t-py configmap/seed-py configmap/train-py secret/s3-creds serviceaccount/llm-sa
  servingruntime/vllm-cu12 job/m04-train job/seed-base)

confirmed=no
for a in "$@"; do
  case "$a" in
    --yes) confirmed=yes ;;
    *) die "unknown argument: $a (usage: clean-spike.sh [--yes])" ;;
  esac
done

# Foundation-owned objects share these names; never touch them once the PVCs exist.
pvc="$(kubectl -n "$NS" get pvc/s3-data --ignore-not-found -o name)"
if [ -n "$pvc" ]; then
  die "PVC s3-data exists: foundation already applied, refusing to delete same-named objects"
fi

# ---- gather -----------------------------------------------------------------------
objects=()
for o in "${SPIKE_OBJECTS[@]}"; do
  found="$(kubectl -n "$NS" get "$o" --ignore-not-found -o name)"
  [ -z "$found" ] || objects+=("$o")
done
isvcs="$(kubectl -n "$NS" get inferenceservice -o name)"
while IFS= read -r o; do [ -n "$o" ] && objects+=("$o"); done <<<"$isvcs"

images=()
node_images="$(minikube image ls)"
for i in "${SPIKE_IMAGES[@]}"; do grep -qF "$i" <<<"$node_images" && images+=("$i"); done

wrong_releases=()
while IFS=$'\t' read -r name ns; do
  [ -n "$name" ] || continue
  if [ "$name" != "$OP_RELEASE" ] || [ "$ns" != "$OP_NS" ]; then wrong_releases+=("$name:$ns"); fi
done < <(helm list -A -o json | jq -r '.[] | select(.chart | startswith("kserve-platform-operator-")) | [.name, .namespace] | @tsv')

# ---- list and confirm ---------------------------------------------------------------
echo "kubectl context: $(kubectl config current-context)"
echo "Will delete in namespace $NS (the namespace itself is kept; ALL InferenceServices in it are included):"
printf '  %s\n' "${objects[@]:-(none)}"
echo "Will remove node images (the vLLM image is kept):"
printf '  %s\n' "${images[@]:-(none)}"
echo "Will uninstall operator Helm releases that differ from $OP_RELEASE in $OP_NS (CRD and namespaces stay):"
printf '  %s\n' "${wrong_releases[@]:-(none)}"

if [ "$confirmed" != yes ]; then
  if [ -t 0 ]; then
    read -r -p "Type 'yes' to delete these: " answer
    [ "$answer" = yes ] || die "not confirmed; nothing deleted"
  else
    die "confirmation required (--yes or an interactive 'yes'); nothing deleted"
  fi
fi

# ---- delete ---------------------------------------------------------------------------
for o in "${objects[@]}"; do kubectl -n "$NS" delete "$o" --ignore-not-found --wait=true --cascade=foreground; done
kubectl -n "$NS" wait --for=delete pod --all --timeout=120s >/dev/null 2>&1 || true   # no pod may pin a spike image
# exited containers of deleted spike pods can still pin the image: remove only those
for i in "${images[@]}"; do
  minikube ssh -- "docker ps -aq --filter status=exited --filter ancestor=$i | xargs -r docker rm"
  minikube ssh -- docker rmi "$i"
done
for r in "${wrong_releases[@]}"; do helm uninstall "${r%%:*}" -n "${r#*:}"; done

# ---- exit check -----------------------------------------------------------------------
wait_gpu_free "$NS" "${GPU_WAIT_S:-120}"   # ResourceQuota used requests.nvidia.com/gpu == 0 and no GPU pod running

all="$(kubectl -n "$NS" get all,cm,secret,sa,servingruntime,inferenceservice,job,pvc \
  -l '!platform.kserveplatform.io/bootstrapped-by' -o name)"
left="$(grep -vxE 'configmap/kube-root-ca.crt|serviceaccount/default' <<<"$all" || true)"
[ -z "$left" ] || die "leftover objects in $NS:
$left"

helm list -A -o json | jq -e --arg r "$OP_RELEASE" --arg n "$OP_NS" \
  '[.[] | select(.chart | startswith("kserve-platform-operator-")) | select(.name != $r or .namespace != $n)] | length == 0' >/dev/null \
  || die "an operator release with a different name or namespace remains"

log "Exit check passed: no spike objects in $NS, GPU quota used 0, operator release matches $OP_RELEASE/$OP_NS"
