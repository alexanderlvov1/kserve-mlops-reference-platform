#!/usr/bin/env bash
# MLflow registry for the production pointer (M3), through scripts/mlflow-api.sh (REST).
# Usage: scripts/registry.sh resolve   print "<version> <source>" of alias production of model qwen25-05b-format;
#                                      exits non-zero with "no production version" if the model or alias is absent
#        scripts/registry.sh gc        delete versions tagged promoted=pending that no alias points to
#                                      (left by a promote Job that died between version create and alias move)
# MODEL and ALIAS equal MODEL_NAME/ALIAS in jobs/promote/promote.py (tests/test_promote.py checks it).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
load_env

MODEL=qwen25-05b-format
ALIAS=production
# promote.py writes s3://models/<MODEL>/<RUN_ID>/ (mlflow_s3.model_uri); anything else is not ours to serve.
SOURCE_RE='^s3://models/qwen25-05b-format/[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?/$'

# api METHOD PATH [BODY]: response body on stdout; mlflow-api.sh's "HTTP <code>" line is dropped, its exit status
# (22 on HTTP >= 400) is returned.
api() {
  local err rc=0
  err="$(mktemp)"
  scripts/mlflow-api.sh "$@" 2>"$err" || rc=$?
  if ((rc != 0 && rc != 22)); then cat "$err" >&2; fi
  rm -f "$err"
  return "$rc"
}

# not_found <body>: the MLflow error for a missing registered model or alias.
not_found() {
  local code msg
  code="$(jq -r '.error_code // empty' <<<"$1")" || return 1
  msg="$(jq -r '.message // empty' <<<"$1")" || return 1
  [[ $code == RESOURCE_DOES_NOT_EXIST ]] || [[ $code == INVALID_PARAMETER_VALUE && $msg == *alias*"not found"* ]]
}

resolve() {
  local body rc=0 ver src promoted
  body="$(api GET "/api/2.0/mlflow/registered-models/alias?name=$MODEL&alias=$ALIAS")" || rc=$?
  if ((rc == 22)); then
    not_found "$body" && die "no production version: MLflow has no alias $ALIAS for model $MODEL ($(jq -r .message <<<"$body"))"
    die "MLflow alias lookup failed: $body"
  fi
  ((rc == 0)) || die "MLflow alias lookup failed (mlflow-api.sh exit $rc)"
  ver="$(jq -er '.model_version.version' <<<"$body")" || die "alias response has no model_version.version: $body"
  src="$(jq -er '.model_version.source' <<<"$body")" || die "alias response has no model_version.source: $body"
  [[ $src =~ $SOURCE_RE ]] || die "version $ver of $MODEL has unexpected source '$src' (want s3://models/$MODEL/<RUN_ID>/)"
  promoted="$(jq -r '[.model_version.tags[]? | select(.key == "promoted") | .value][0] // "unset"' <<<"$body")"
  # Alias moved but the Job died before tagging: the version passed upload and check, so it is served.
  [[ $promoted == true ]] || log "WARNING: version $ver has tag promoted=$promoted (promote died after the alias move)"
  printf '%s %s\n' "$ver" "$src"
}

gc() {
  require_minikube_context
  local body rc=0 aliased versions pending v n=0 filter jobs active
  # A running promote Job holds a promoted=pending version without alias until its last step: do not collect then.
  jobs="$(kubectl -n "$NS" get jobs -l lifecycle/step=promote -o json)" || die "could not list promote Jobs in $NS"
  active="$(jq '[.items[] | select((.status.active // 0) > 0)] | length' <<<"$jobs")" || die "bad Job list: $jobs"
  [ "$active" = 0 ] || die "a promote Job is running in $NS; not collecting versions"
  body="$(api GET "/api/2.0/mlflow/registered-models/get?name=$MODEL")" || rc=$?
  if ((rc == 22)) && not_found "$body"; then
    echo "registry gc: no registered model $MODEL, nothing to collect"
    return 0
  fi
  ((rc == 0)) || die "MLflow registered model lookup failed: $body"
  aliased="$(jq -r '[.registered_model.aliases[]?.version] | join(" ")' <<<"$body")" || die "bad registered model response: $body"
  filter="$(jq -rn --arg f "name='$MODEL'" '$f | @uri')"
  versions="$(api GET "/api/2.0/mlflow/model-versions/search?filter=$filter&max_results=1000")" ||
    die "MLflow model version search failed: $versions"
  [[ -z $(jq -r '.next_page_token // empty' <<<"$versions") ]] || die "more than 1000 versions of $MODEL; not collecting a partial list"
  pending="$(jq -r --arg aliased "$aliased" '($aliased | split(" ")) as $a | .model_versions[]?
    | select(any(.tags[]?; .key == "promoted" and .value == "pending")) | select(.version | IN($a[]) | not)
    | .version' <<<"$versions")" || die "bad model version search response: $versions"
  for v in $pending; do
    body="$(api DELETE /api/2.0/mlflow/model-versions/delete "$(jq -nc --arg n "$MODEL" --arg v "$v" '{name: $n, version: $v}')")" ||
      die "could not delete version $v of $MODEL: $body"
    echo "Deleted version $v of $MODEL (promoted=pending, no alias)"
    n=$((n + 1))
  done
  echo "registry gc: deleted $n version(s); aliased versions kept: ${aliased:-none}"
}

case "${1:-}" in
  resolve) resolve ;;
  gc) gc ;;
  *) die "usage: scripts/registry.sh resolve|gc" ;;
esac
