#!/usr/bin/env bash
# M1 live checks not covered by foundation.sh: persistence across restarts, and the KServe storage
# initializer + MLflow/boto3 working against SeaweedFS with auth ON. Uses the current kubectl context.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env
require_minikube_context
NS="${NS:-llm-team}"
S3_REGION="${S3_REGION:-us-east-1}"
AK="$(kubectl -n "$NS" get secret s3-creds -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
SK="$(kubectl -n "$NS" get secret s3-creds -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"
SI_IMAGE="$(kubectl -n kserve get cm inferenceservice-config -o jsonpath='{.data.storageInitializer}' | jq -r .image)"
ID="$$-$RANDOM"

# one_pod NAME IMAGE PULLPOLICY 'script' : run a tiny pod with S3 credentials, print its logs, fail if it fails
one_pod() {
  local name="$1" image="$2" pull="$3" script="$4" phase="" i
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true >/dev/null
  jq -nc --arg n "$name" --arg img "$image" --arg pull "$pull" --arg script "$script" --arg ak "$AK" --arg sk "$SK" --arg r "$S3_REGION" '{
    apiVersion:"v1",kind:"Pod",metadata:{name:$n},spec:{restartPolicy:"Never",containers:[{name:"c",image:$img,imagePullPolicy:$pull,
    command:["sh","-c",$script],resources:{requests:{cpu:"100m",memory:"128Mi"},limits:{cpu:"1",memory:"512Mi"}},
    env:[{name:"AWS_ACCESS_KEY_ID",value:$ak},{name:"AWS_SECRET_ACCESS_KEY",value:$sk},{name:"AWS_DEFAULT_REGION",value:$r},
    {name:"AWS_ENDPOINT_URL",value:"http://s3:9000"},{name:"MLFLOW_S3_ENDPOINT_URL",value:"http://s3:9000"},
    {name:"MLFLOW_TRACKING_URI",value:"http://mlflow:5000"},{name:"AWS_EC2_METADATA_DISABLED",value:"true"}]}]}}' | kubectl -n "$NS" apply -f - >/dev/null || die "could not create pod $name"
  for i in $(seq 1 120); do
    phase="$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.phase}')"
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 3
  done
  kubectl -n "$NS" logs "$name" 2>&1 | tail -15 || true
  kubectl -n "$NS" delete pod "$name" --wait=false >/dev/null
  [ "$phase" = Succeeded ] || die "pod $name ended in phase '${phase:-unknown}'"
}
AWS_IMG="$S3_CHECK_IMAGE"

log "1. S3 auth on: the KServe storage-initializer image downloads an s3:// prefix with keys in env"
log "   (NOT verified here: the llm-sa -> s3-creds annotation -> env injection path; that needs an InferenceService, see M3)"
one_pod "vm1-put-$ID" "$AWS_IMG" IfNotPresent "echo hello-$ID >/tmp/f && aws s3 cp /tmp/f s3://models/m1-test/$ID/f >/dev/null && echo put-ok"
one_pod "vm1-init-$ID" "$SI_IMAGE" IfNotPresent "/storage-initializer/scripts/initializer-entrypoint s3://models/m1-test/$ID /tmp/out 2>&1 | tail -2; grep -q hello-$ID /tmp/out/f && echo storage-initializer-ok"

log "2. S3 persistence: object survives a restart of the s3 Deployment"
kubectl -n "$NS" rollout restart deploy/s3 >/dev/null
kubectl -n "$NS" rollout status deploy/s3 --timeout=5m
one_pod "vm1-get-$ID" "$AWS_IMG" IfNotPresent "aws s3 cp s3://models/m1-test/$ID/f - | grep -q hello-$ID && echo persisted-ok"

log "3. MLflow with boto3 + auth on: register s3:// version, alias, artifact upload"
PY="import mlflow; from mlflow import MlflowClient as C; c=C(); n='m1-$ID'
c.create_registered_model(n); v=c.create_model_version(n,source='s3://models/m1-test/$ID/',tags={'promoted':'pending'})
c.set_registered_model_alias(n,'production',v.version)
s=c.get_model_version_by_alias(n,'production').source
assert s=='s3://models/m1-test/$ID/', s
print('alias ok', s)
with mlflow.start_run(run_name='m1'):
    open('/tmp/a','w').write('x'); mlflow.log_artifact('/tmp/a','adapter')
print('artifact ok')"
one_pod "vm1-mlflow-$ID" "$MLFLOW_IMAGE" Never "out=\$(python -c \"$PY\" 2>&1) || { echo \"\$out\" | tail -6; exit 1; }; echo \"\$out\" | grep -E 'alias ok|artifact ok'"

log "4. MLflow persistence: registered model survives a restart of the mlflow Deployment"
kubectl -n "$NS" rollout restart deploy/mlflow >/dev/null
kubectl -n "$NS" rollout status deploy/mlflow --timeout=5m
one_pod "vm1-mlflow2-$ID" "$MLFLOW_IMAGE" Never "python -c \"from mlflow import MlflowClient as C; s=C().get_model_version_by_alias('m1-$ID','production').source; assert s=='s3://models/m1-test/$ID/', s; print('persisted alias', s)\""

log "5. restartCount 0 and no OOMKilled after the restarts"
for app in s3 mlflow; do
  kubectl -n "$NS" get pod -l "app=$app" -o json | jq -e '(.items|length>0) and ([.items[].status.containerStatuses[]?|select(.restartCount>0 or .lastState.terminated.reason=="OOMKilled")]|length==0)' >/dev/null \
    || die "pod for $app restarted or was OOMKilled"
done
log "M1 live checks OK"
