#!/usr/bin/env bash
# Run one lifecycle Job and return its result (M2; promote added in M3).
# Usage: scripts/run-job.sh image                 build the trainer image inside minikube if absent
#        scripts/run-job.sh seed-base             CPU: copy the pinned base model to s3://models/base/<rev>/
#        scripts/run-job.sh finetune [RUN_ID]     GPU: mints RUN_ID=<ts>-<VARIANT> if not given
#        scripts/run-job.sh eval RUN_ID           GPU: score base vs adapter of that run, set tag gate
#        scripts/run-job.sh promote RUN_ID        GPU: merge, upload, register, alias production (needs gate=pass)
# Steps: trainer image -> ConfigMap lifecycle-code -> (GPU Jobs) wait_gpu_free -> envsubst | apply ->
# wait Complete/Failed (JOB_TIMEOUT; FailedCreate for > FAILEDCREATE_GRACE s fails) -> print logs -> Job result.
# Env: NS, VARIANT, JOB_TIMEOUT (s; default seed-base 1800, finetune 2700, eval 1200, promote 1200),
#      GPU_WAIT_TIMEOUT (120), FAILEDCREATE_GRACE (60), WAIT_INTERVAL (poll seconds, 5).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env

job="${1:-}"
case "$job" in
  image | seed-base) ;;
  finetune) RUN_ID="${2:-${RUN_ID:-}}" ;;
  eval | promote) RUN_ID="${2:-${RUN_ID:-}}"; [ -n "$RUN_ID" ] || die "$job needs RUN_ID (scripts/run-job.sh $job <RUN_ID>)" ;;
  *) die "usage: scripts/run-job.sh image|seed-base|finetune [RUN_ID]|eval RUN_ID|promote RUN_ID" ;;
esac
case "$VARIANT" in good | bad) ;; *) die "VARIANT must be good or bad, got '$VARIANT'" ;; esac
if [ -n "${RUN_ID:-}" ]; then
  [[ $RUN_ID =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ && ${#RUN_ID} -le 40 ]] ||
    die "RUN_ID '$RUN_ID' must be a DNS-1123 label of at most 40 characters"
fi
require_minikube_context

TRAINER_IMAGE="$(trainer_image)"
export TRAINER_IMAGE
images="$(minikube image ls)" || die "minikube image ls failed"
if ! grep -qF "$TRAINER_IMAGE" <<<"$images"; then
  log "Building $TRAINER_IMAGE inside minikube"
  minikube image build -t "$TRAINER_IMAGE" --build-opt="build-arg=TRAINER_BASE=$TRAINER_BASE" images/trainer
  images="$(minikube image ls)" || die "minikube image ls failed"
  grep -qF "$TRAINER_IMAGE" <<<"$images" || die "trainer image not in node after build: $TRAINER_IMAGE"
fi
[ "$job" = image ] && { echo "Trainer image: $TRAINER_IMAGE"; exit 0; }

# ---- Job identity -----------------------------------------------------------------
gpu=true
case "$job" in
  seed-base) name=seed-base; gpu=false; timeout="${JOB_TIMEOUT:-1800}"; RUN_ID="" ;;
  finetune) [ -n "$RUN_ID" ] || RUN_ID="$(mint_run_id "$VARIANT")"; name="finetune-$RUN_ID"; timeout="${JOB_TIMEOUT:-2700}" ;;
  eval) name="eval-$RUN_ID"; timeout="${JOB_TIMEOUT:-1200}" ;;
  promote) name="promote-$RUN_ID"; timeout="${JOB_TIMEOUT:-1200}" ;;
esac
export RUN_ID

# ---- code ConfigMap (flat: every module importable from /app) ----------------------
code=(data/generate.py jobs/common/prompting.py jobs/common/gate.py jobs/common/mlflow_s3.py
  jobs/seed-base/seed.py jobs/finetune/finetune.py jobs/eval/evaluate.py jobs/promote/promote.py)
CODE_SHA256="$(cat "${code[@]}" | sha256sum)" || die "cannot hash job code"
CODE_SHA256="${CODE_SHA256%% *}"
export CODE_SHA256
from_file=()
for f in "${code[@]}"; do from_file+=("--from-file=$f"); done
cm="$(kubectl -n "$NS" create configmap lifecycle-code "${from_file[@]}" --dry-run=client -o yaml)" ||
  die "could not render ConfigMap lifecycle-code"
kubectl -n "$NS" apply -f - <<<"$cm" >/dev/null || die "could not apply ConfigMap lifecycle-code"

# A finished Job of the same name (seed-base, or a repeated eval) is replaced; a finetune RUN_ID is never reused
# (finetune.py refuses an existing lifecycle.run_id).
if kubectl -n "$NS" get job "$name" >/dev/null 2>&1; then
  old="$(kubectl -n "$NS" get job "$name" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')" ||
    die "could not read job/$name"
  case " $old " in
    *" Complete "*|*" Failed "*) kubectl -n "$NS" delete job "$name" --wait=true >/dev/null || die "could not delete old job/$name" ;;
    *) die "job/$name is still running; refusing to replace it" ;;
  esac
fi

# ---- GPU handoff ----------------------------------------------------------------------
if $gpu; then
  log "Waiting for the GPU in $NS (quota used 0, no Pending/Running GPU pod)"
  wait_gpu_free "$NS" "${GPU_WAIT_TIMEOUT:-120}"
fi

# ---- apply ----------------------------------------------------------------------------
export NS VARIANT QWEN_MODEL QWEN_REVISION TRAINER_BATCH TRAINER_GRAD_ACCUM DATA_SEED DATA_N_TRAIN DATA_N_HELDOUT GATE_MARGIN_PP
VARS='${RUN_ID} ${VARIANT} ${TRAINER_IMAGE} ${QWEN_MODEL} ${QWEN_REVISION} ${TRAINER_BATCH} ${TRAINER_GRAD_ACCUM}'
VARS+=' ${DATA_SEED} ${DATA_N_TRAIN} ${DATA_N_HELDOUT} ${GATE_MARGIN_PP} ${CODE_SHA256}'
manifest="$(envsubst "$VARS" <"jobs/$job/job.yaml.tmpl")"
uid="$(kubectl -n "$NS" apply -f - -o jsonpath='{.metadata.uid}' <<<"$manifest")" || die "could not apply job/$name"
[ -n "$uid" ] || die "apply of job/$name returned no uid"
log "Applied job/$name${RUN_ID:+ (RUN_ID=$RUN_ID)}; waiting up to ${timeout}s"

# ---- wait -----------------------------------------------------------------------------
print_logs() {
  echo "---- logs job/$name"
  if ! kubectl -n "$NS" logs "job/$name" --all-containers --tail=200; then
    echo "(no logs for job/$name)"
  fi
  echo "----"
}
start=$SECONDS fc_since="" result=""
while :; do
  st="$(kubectl -n "$NS" get job "$name" -o jsonpath='{.status.active}|{.status.conditions[?(@.status=="True")].type}')" ||
    die "could not read job/$name"
  active="${st%%|*}" conds="${st#*|}"
  case " $conds " in
    *" Complete "*) result=Complete; break ;;
    *" Failed "*) result=Failed; break ;;
  esac
  fc="$(kubectl -n "$NS" get events --field-selector "involvedObject.uid=$uid,reason=FailedCreate" -o json \
    | jq -r '.items[-1].message // empty')" || die "could not read events of job/$name"
  # Events of this Job object only (uid); a FailedCreate counts only while the Job has no active pod.
  if [ -z "$fc" ] || [ "${active:-0}" -gt 0 ]; then
    fc_since=""
  else
    [ -n "$fc_since" ] || fc_since=$SECONDS
    if ((SECONDS - fc_since >= ${FAILEDCREATE_GRACE:-60})); then
      print_logs
      die "job/$name cannot create its pod (FailedCreate for $((SECONDS - fc_since))s): $fc"
    fi
  fi
  if ((SECONDS - start >= timeout)); then
    print_logs
    kubectl -n "$NS" delete job "$name" --wait=false >/dev/null || log "WARNING: could not delete timed-out job/$name; it may still hold the GPU"
    die "timeout after ${timeout}s waiting for job/$name (job deleted)"
  fi
  sleep "${WAIT_INTERVAL:-5}"
done

print_logs
[ "$result" = Complete ] || die "job/$name $result"
echo "job/$name Complete${RUN_ID:+ RUN_ID=$RUN_ID}"
