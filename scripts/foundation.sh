#!/usr/bin/env bash
# M1 foundation (AC2): operator -> KServePlatform -> S3 (SeaweedFS) -> MLflow -> ServingRuntime -> checks.
# Idempotent: every step reads current state and acts only when it differs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env
require_minikube_context

NS="${NS:-llm-team}"
OP_NS=kserve-platform-system
COMMIT12="${OPERATOR_COMMIT:0:12}"
OP_IMAGE="kserve-platform-operator:${COMMIT12}"
S3_REGION="${S3_REGION:-us-east-1}"

# ---- operator source --------------------------------------------------------
if [ -n "${OPERATOR_SRC:-}" ]; then
  src="$OPERATOR_SRC"
else
  src="$ROOT/.cache/operator"
  [ -d "$src/.git" ] || git clone "$OPERATOR_REPO" "$src"
  if [ "$(git -C "$src" rev-parse HEAD)" != "$OPERATOR_COMMIT" ]; then
    git -C "$src" fetch origin
    git -C "$src" checkout --detach "$OPERATOR_COMMIT"
  fi
fi
[ -f "$src/charts/kserve-platform-operator/Chart.yaml" ] || die "operator source $src has no Helm chart"

# ---- operator image: build only if absent in the node, load, assert ----------
image_in_node() { local imgs; imgs=$(minikube image ls) || die "minikube image ls failed"; grep -qF "$1" <<<"$imgs"; }
if ! image_in_node "$OP_IMAGE"; then
  log "Building operator image $OP_IMAGE"
  docker image inspect "$OP_IMAGE" >/dev/null 2>&1 || docker build -t "$OP_IMAGE" "$src"
  minikube image load "$OP_IMAGE"
fi
image_in_node "$OP_IMAGE" || die "operator image not loaded: $OP_IMAGE is not in 'minikube image ls'"

log "Installing operator chart"
helm upgrade --install kserve-platform-operator "$src/charts/kserve-platform-operator" \
  -n "$OP_NS" --create-namespace --set "image.tag=${COMMIT12}"

# ---- platform and team namespace ---------------------------------------------
kubectl apply -f deploy/platform/kserveplatform.yaml
log "Waiting for KServePlatform Ready (15m)"
kubectl wait kserveplatform/default --for=condition=Ready --timeout=15m
wait_for 300 "namespace $NS bootstrapped by the operator" \
  bash -c "kubectl get ns -l platform.kserveplatform.io/bootstrapped-by=default -o name | grep -qx namespace/$NS"
wait_for 120 "ResourceQuota kserve-platform-quota" kubectl -n "$NS" get resourcequota kserve-platform-quota
quota="$(kubectl -n "$NS" get resourcequota kserve-platform-quota \
  -o jsonpath='{.spec.hard.requests\.nvidia\.com/gpu} {.spec.hard.requests\.memory} {.spec.hard.requests\.cpu}')"
[ "$quota" = "1 14Gi 8" ] || die "quota is '$quota', expected '1 14Gi 8' (gpu memory cpu)"

# ---- S3 credentials (kept once generated), s3-config, SeaweedFS ---------------
secret_field() { kubectl -n "$NS" get secret s3-creds -o "jsonpath={.data.$1}" 2>/dev/null | base64 -d; }
S3_ACCESS_KEY="${S3_ACCESS_KEY:-$(secret_field AWS_ACCESS_KEY_ID || true)}"
S3_SECRET_KEY="${S3_SECRET_KEY:-$(secret_field AWS_SECRET_ACCESS_KEY || true)}"
[ -n "$S3_ACCESS_KEY" ] || S3_ACCESS_KEY="$(openssl rand -hex 10)"
[ -n "$S3_SECRET_KEY" ] || S3_SECRET_KEY="$(openssl rand -hex 20)"
export S3_ACCESS_KEY S3_SECRET_KEY S3_REGION
VARS='${S3_ACCESS_KEY} ${S3_SECRET_KEY} ${S3_REGION}'

envsubst "$VARS" <deploy/storage/s3-credentials.yaml.tmpl | kubectl -n "$NS" apply -f -
s3json="$(mktemp)"
trap 'rm -f "$s3json"' EXIT
envsubst "$VARS" <deploy/s3/s3-config.json.tmpl >"$s3json"
kubectl -n "$NS" create secret generic s3-config --from-file=s3.json="$s3json" --dry-run=client -o yaml \
  | kubectl -n "$NS" apply -f -

kubectl -n "$NS" apply -f deploy/s3/seaweedfs.yaml
kubectl -n "$NS" rollout status "$S3_WORKLOAD" --timeout=10m

# aws-cli check pod: explicit requests/limits (LimitRange default is 1 CPU / 1Gi); keys passed per call.
s3_aws() { # s3_aws ACCESS SECRET 'shell script using aws'
  local name="s3-check-$RANDOM" overrides
  overrides="$(jq -nc --arg n "$name" --arg ak "$1" --arg sk "$2" --arg region "$S3_REGION" --arg img "$S3_CHECK_IMAGE" --arg script "$3" '{spec:{containers:[{
    name:$n, image:$img, command:["sh","-c",$script], resources:{requests:{cpu:"100m",memory:"128Mi"},limits:{cpu:"500m",memory:"256Mi"}},
    env:[{name:"AWS_ACCESS_KEY_ID",value:$ak},{name:"AWS_SECRET_ACCESS_KEY",value:$sk},
         {name:"AWS_DEFAULT_REGION",value:$region},{name:"AWS_ENDPOINT_URL",value:"http://s3:9000"},
         {name:"AWS_EC2_METADATA_DISABLED",value:"true"}]}]}}')"
  kubectl -n "$NS" run "$name" --rm -i --quiet --restart=Never --pod-running-timeout=5m \
    --image="$S3_CHECK_IMAGE" --overrides="$overrides"
}
log "Creating buckets mlflow and models"
s3_aws "$S3_ACCESS_KEY" "$S3_SECRET_KEY" \
  'for b in mlflow models; do aws s3api head-bucket --bucket $b 2>/dev/null || aws s3 mb s3://$b; done'

# ---- MLflow -------------------------------------------------------------------
if ! image_in_node "$MLFLOW_IMAGE"; then
  log "Building $MLFLOW_IMAGE inside minikube"
  minikube image build -t "$MLFLOW_IMAGE" \
    --build-opt="build-arg=MLFLOW_BASE_IMAGE=$MLFLOW_BASE_IMAGE" images/mlflow
fi
kubectl -n "$NS" apply -f deploy/mlflow/mlflow.yaml
kubectl -n "$NS" rollout status "$MLFLOW_WORKLOAD" --timeout=10m

# ---- serving runtime and image pre-pull ---------------------------------------
kubectl -n "$NS" apply -f deploy/serving/runtime-vllm-cu12.yaml
prepull() {
  minikube ssh -- docker image inspect "$1" >/dev/null 2>&1 || { log "Pulling $1 in the node"; minikube ssh -- docker pull "$1"; }
}
prepull "$VLLM_CU12_IMAGE"
prepull "$(kubectl -n kserve get cm inferenceservice-config -o jsonpath='{.data.storageInitializer}' | jq -r .image)"

# ---- node resources (recorded in docs/measurements.md) --------------------------
log "Node allocatable and capacity"
kubectl get nodes -o json | jq '.items[] | {name: .metadata.name, allocatable: .status.allocatable, capacity: .status.capacity}'

# ---- AC2 checks ------------------------------------------------------------------
log "AC2 checks"
gpu_ok="$(kubectl get kserveplatform default -o jsonpath='{.status.prerequisites[?(@.name=="GPUCapacityAdvertised")].satisfied}')"
[ "$gpu_ok" = true ] || die "GPUCapacityAdvertised prerequisite is '$gpu_ok', expected true"
echo "GPU prerequisite: $gpu_ok"
echo "Quota (gpu memory cpu): $quota"

for app in s3 mlflow; do
  bad="$(kubectl -n "$NS" get pods -l "app=$app" -o json | jq -r '.items[] | .metadata.name as $p
    | .status.containerStatuses[]? | select(.restartCount != 0 or .lastState.terminated.reason == "OOMKilled")
    | "\($p) restartCount=\(.restartCount) lastState=\(.lastState.terminated.reason // "-")"')"
  [ -z "$bad" ] || die "pod for $app restarted or was OOMKilled: $bad"
done
echo "S3 and MLflow pods: restartCount 0, no OOMKilled"

listing="$(s3_aws "$S3_ACCESS_KEY" "$S3_SECRET_KEY" 'aws s3 ls')"
for b in mlflow models; do grep -qw "$b" <<<"$listing" || die "bucket $b missing from S3 listing"; done
wrong="$(s3_aws wrongaccesskey wrongsecretkey 'aws s3 ls 2>&1; true' 2>&1 || true)"
grep -qE 'InvalidAccessKeyId|AccessDenied|SignatureDoesNotMatch' <<<"$wrong" || die "wrong S3 keys were not rejected by authentication: $wrong"
echo "S3 auth: right keys list mlflow and models, wrong keys rejected"

status="$(scripts/mlflow-api.sh GET /health 2>&1 >/dev/null)" || die "MLflow /health failed: $status"
grep -q 'HTTP 200' <<<"$status" || die "MLflow /health did not return 200: $status"
echo "MLflow /health: HTTP 200"
log "Foundation ready"
