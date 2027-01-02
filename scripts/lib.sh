#!/usr/bin/env bash
# Shared helpers. Source this file; it does not change shell options.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '%s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

load_env() {
  local f
  for f in versions.env serving-variants.env lifecycle.env; do
    # shellcheck disable=SC1090
    source "$ROOT/config/$f"
  done
}

# require_minikube_context: mutating scripts only act on the user's minikube.
require_minikube_context() {
  local c
  c=$(kubectl config current-context) || die "no kubectl context"
  [[ $c == minikube ]] || die "kubectl context is '$c', expected 'minikube'; refusing to continue"
}

# wait_for <timeout_s> <desc> <cmd...>: retry cmd until it succeeds.
wait_for() {
  local timeout=$1 desc=$2 start=$SECONDS
  shift 2
  until "$@" >/dev/null 2>&1; do
    ((SECONDS - start < timeout)) || die "timeout after ${timeout}s waiting for $desc"
    sleep "${WAIT_INTERVAL:-2}"
  done
}

# mint_run_id <variant>: yyyymmdd-hhmmss-<variant>, DNS-1123 safe, <= 40 chars.
mint_run_id() {
  local v
  v=$(printf '%s' "$1" | tr '[:upper:]_' '[:lower:]-' | tr -cd 'a-z0-9-')
  v=${v:0:24}
  v=${v%-}
  printf '%s-%s\n' "$(date +%Y%m%d-%H%M%S)" "$v"
}

# gpu_free_once <ns>: die if quota unreadable; return 1 while the GPU is in use.
gpu_free_once() {
  local ns=$1 used pods
  used=$(kubectl -n "$ns" get resourcequota kserve-platform-quota \
    -o jsonpath='{.status.used.requests\.nvidia\.com/gpu}' 2>/dev/null) ||
    die "GPU quota missing: ResourceQuota kserve-platform-quota not found in $ns"
  [[ -n $used ]] || die "GPU quota missing: ResourceQuota kserve-platform-quota in $ns has no used requests.nvidia.com/gpu"
  [[ $used == 0 ]] || return 1
  # One line per pod: "<phase> <gpu requests/limits of all containers>". Deleting pods keep their phase.
  pods=$(kubectl -n "$ns" get pods -o jsonpath='{range .items[*]}{.status.phase}{" "}{range .spec.initContainers[*]}{.resources.requests.nvidia\.com/gpu}{.resources.limits.nvidia\.com/gpu}{" "}{end}{range .spec.containers[*]}{.resources.requests.nvidia\.com/gpu}{.resources.limits.nvidia\.com/gpu}{" "}{end}{"\n"}{end}') || die "could not list pods in $ns"
  if awk '($1=="Pending"||$1=="Running") && /[1-9]/ {busy=1} END{exit !busy}' <<<"$pods"; then
    return 1
  fi
}

# wait_gpu_free <ns> [timeout_s=120]
wait_gpu_free() {
  local ns=$1 timeout=${2:-120} start=$SECONDS
  until gpu_free_once "$ns"; do
    ((SECONDS - start < timeout)) || die "GPU in $ns still in use after ${timeout}s (serving holds it? run: make serve-down)"
    sleep "${WAIT_INTERVAL:-2}"
  done
}

# trainer_image: $TRAINER_IMAGE_REPO:<first 12 hex of sha256(TRAINER_BASE + Dockerfile + requirements.lock)> (needs load_env).
trainer_image() {
  local h
  h=$({ printf '%s\n' "$TRAINER_BASE"; cat "$ROOT/images/trainer/Dockerfile" "$ROOT/images/trainer/requirements.lock"; } | sha256sum) ||
    die "cannot hash images/trainer"
  printf '%s:%s\n' "$TRAINER_IMAGE_REPO" "${h:0:12}"
}

# Smoke format check; same pattern as TARGET_RE in jobs/common/prompting.py.
TARGET_RE='^name=[A-Z][a-z]+;city=[A-Za-z ]+;year=[0-9]{4}$'

# normalize <text>: first line that is non-empty after stripping ASCII whitespace, stripped ('' if none).
# Mirrors normalize() in jobs/common/prompting.py; tests/normalize_parity_test.sh checks both on shared fixtures.
normalize() {
  local line ws=$' \t\r\v\f'
  while IFS= read -r line; do
    line=${line#"${line%%[!"$ws"]*}"}
    line=${line%"${line##*[!"$ws"]}"}
    if [[ -n $line ]]; then
      printf '%s\n' "$line"
      return 0
    fi
  done <<<"$1"
  printf '\n'
}

# variant_var <SUFFIX>: <SERVING_VARIANT as VAR prefix>_<SUFFIX> from config/serving-variants.env ('' if unset).
variant_var() {
  local v
  v="$(printf '%s' "$SERVING_VARIANT" | tr '[:lower:]-' '[:upper:]_')_$1"
  printf '%s' "${!v:-}"
}

# instruction: INSTRUCTION from jobs/common/prompting.py (the single source for train, eval and smoke).
instruction() {
  local s
  s=$(sed -n 's/^INSTRUCTION = "\(.*\)"$/\1/p' "$ROOT/jobs/common/prompting.py")
  [[ -n $s ]] || die "INSTRUCTION not found in jobs/common/prompting.py"
  printf '%s\n' "$s"
}

# chat_body <model> <sentence>: OpenAI chat request with the messages of build_messages() in prompting.py,
# temperature 0 (vLLM would otherwise sample with the model's generation_config, U29) and max_tokens 32 (eval's
# max_new_tokens). tests/normalize_parity_test.sh checks the messages against build_messages().
chat_body() {
  local ins
  ins="$(instruction)" || return 1
  jq -nc --arg m "$1" --arg c "$ins"$'\n'"$2" \
    '{model: $m, messages: [{role: "user", content: $c}], temperature: 0, max_tokens: 32}'
}
