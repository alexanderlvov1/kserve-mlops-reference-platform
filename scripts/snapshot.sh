#!/usr/bin/env bash
# AC2b: print "<object> generation=<g> sha256=<hash of .spec/.data>" lines, sorted, for objects the reference owns.
# Usage: snapshot.sh > before.txt; ...; snapshot.sh > after.txt; diff before.txt after.txt
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env

snap() { # snap <kind> <name> [namespace]
  local label=$1/$2 out gen
  if out=$(kubectl ${3:+-n "$3"} get "$1" "$2" -o jsonpath='{.metadata.generation}{"\n"}{.spec}{.data}{.secrets}{.metadata.annotations}' 2>/dev/null); then
    gen=${out%%$'\n'*}
    printf '%s generation=%s sha256=%s\n' "$label" "${gen:--}" "$(tail -n +2 <<<"$out" | sha256sum | cut -d' ' -f1)"
  else
    printf '%s absent\n' "$label"
  fi
}

{
  snap kserveplatform default
  for o in secret/s3-creds secret/s3-config serviceaccount/llm-sa "servingruntime/$SERVING_VARIANT" \
    deployment/s3 deployment/mlflow service/s3 service/mlflow pvc/s3-data pvc/mlflow-db; do
    snap "${o%%/*}" "${o#*/}" "$NS"
  done
} | LC_ALL=C sort
