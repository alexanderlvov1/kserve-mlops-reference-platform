#!/usr/bin/env bash
# Offline test of scripts/registry.sh through the real scripts/mlflow-api.sh, with stub kubectl (port-forward) and
# stub curl (fake MLflow registry) from tests/stubs4. No cluster is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
nok()  { failn=$((failn+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else nok "$1"; fi; }

SRC1=s3://models/qwen25-05b-format/20270101-133944-good/
# new_state <mlflow.json>
new_state() {
  STUB_STATE="$(mktemp -d)"; STUB_LOG="$STUB_STATE/log"; : >"$STUB_LOG"
  export STUB_STATE STUB_LOG
  printf '%s\n' "$1" >"$STUB_STATE/mlflow.json"
}
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  env PATH="$ROOT/tests/stubs4:$PATH" "${envs[@]}" bash "$ROOT/scripts/registry.sh" "$@" </dev/null \
    >"$STUB_STATE/out" 2>"$STUB_STATE/err"
  rc=$?; out="$(cat "$STUB_STATE/out")"; err="$(cat "$STUB_STATE/err")"
}
deletes() { grep -c -- "-X DELETE" "$STUB_LOG"; }
unexpected() { grep -q "unexpected arguments" "$STUB_STATE/err"; }

ONE='{"model": true, "versions": [{"version": "1", "source": "'$SRC1'", "tags": [{"key": "promoted", "value": "true"}]}],
      "aliases": {"production": "1"}}'

# ---- resolve --------------------------------------------------------------------------------
new_state "$ONE"; run -- resolve
check "resolve prints '<version> <source>' of alias production" '[ $rc -eq 0 ] && [ "$out" = "1 $SRC1" ] && ! unexpected'
check "resolve reads the alias endpoint through a port-forward" \
  'grep -q "port-forward --address 127.0.0.1 svc/mlflow :5000" "$STUB_LOG" && grep -q "registered-models/alias?name=qwen25-05b-format&alias=production" "$STUB_LOG"'

new_state '{"model": false, "versions": [], "aliases": {}}'; run -- resolve
check "no registered model: 'no production version', non-zero" '[ $rc -ne 0 ] && [[ $err == *"no production version"* ]] && [ -z "$out" ]'

new_state '{"model": true, "versions": [{"version": "1", "source": "'$SRC1'", "tags": []}], "aliases": {}}'; run -- resolve
check "model without alias: 'no production version', non-zero" '[ $rc -ne 0 ] && [[ $err == *"no production version"* ]] && [ -z "$out" ]'

new_state "$ONE"; run STUB_MLFLOW=down -- resolve
check "MLflow unreachable fails, not reported as 'no production version'" \
  '[ $rc -ne 0 ] && [[ $err == *"alias lookup failed"* ]] && [[ $err != *"no production version"* ]] && [ -z "$out" ]'

new_state "$ONE"; run STUB_MLFLOW=500 -- resolve
check "MLflow HTTP 500 fails with the body" '[ $rc -ne 0 ] && [[ $err == *"alias lookup failed"*"INTERNAL_ERROR"* ]] && [[ $err != *"no production version"* ]]'

new_state '{"model": true, "versions": [{"version": "2", "source": "s3://models/other/x/", "tags": []}], "aliases": {"production": "2"}}'
run -- resolve
check "source outside s3://models/qwen25-05b-format/<RUN_ID>/ is refused" '[ $rc -ne 0 ] && [[ $err == *"unexpected source"* ]] && [ -z "$out" ]'

new_state '{"model": true, "versions": [{"version": "3", "source": "'$SRC1'", "tags": [{"key": "promoted", "value": "pending"}]}], "aliases": {"production": "3"}}'
run -- resolve
check "alias on a promoted=pending version resolves with a warning" '[ $rc -eq 0 ] && [ "$out" = "3 $SRC1" ] && [[ $err == *"WARNING"*"promoted=pending"* ]]'

new_state "$ONE"; run STUB_CONTEXT=docker-desktop -- resolve
check "resolve refuses another kubectl context (mlflow-api.sh)" '[ $rc -ne 0 ] && [ -z "$out" ] && ! grep -q port-forward "$STUB_LOG"'

# ---- gc ---------------------------------------------------------------------------------------
V='{"version": "%s", "source": "s3://models/qwen25-05b-format/r%s/", "tags": [%s]}'
P='{"key": "promoted", "value": "pending"}' T='{"key": "promoted", "value": "true"}'
GC="{\"model\": true, \"aliases\": {\"production\": \"3\", \"canary\": \"5\"}, \"versions\": [$(printf "$V,$V,$V,$V,$V" 1 1 "$T" 2 2 "$P" 3 3 "$P" 4 4 "" 5 5 "$P")]}"
new_state "$GC"; run -- gc
check "gc deletes only promoted=pending versions no alias points to" \
  '[ $rc -eq 0 ] && [ "$(jq -c "[.versions[].version]" "$STUB_STATE/mlflow.json")" = "[\"1\",\"3\",\"4\",\"5\"]" ] && [ "$(deletes)" -eq 1 ] && [[ $out == *"Deleted version 2 "* ]]'
run -- gc
check "gc is idempotent (second run deletes nothing)" '[ $rc -eq 0 ] && [ "$(deletes)" -eq 1 ] && [[ $out == *"deleted 0 version"* ]]'

new_state '{"model": false, "versions": [], "aliases": {}}'; run -- gc
check "gc without a registered model is a no-op" '[ $rc -eq 0 ] && [[ $out == *"nothing to collect"* ]] && [ "$(deletes)" -eq 0 ]'

new_state "$GC"; run STUB_PROMOTE_ACTIVE=1 -- gc
check "gc refuses while a promote Job is active" '[ $rc -ne 0 ] && [[ $err == *"promote Job is running"* ]] && [ "$(deletes)" -eq 0 ]'
new_state "$GC"; run STUB_JOBS_FAIL=1 -- gc
check "gc fails when the Job list cannot be read" '[ $rc -ne 0 ] && [[ $err == *"could not list promote Jobs"* ]] && [ "$(deletes)" -eq 0 ]'

new_state "$GC"; run STUB_NEXT_PAGE=1 -- gc
check "gc refuses a paginated (partial) version list" '[ $rc -ne 0 ] && [[ $err == *"more than 1000"* ]] && [ "$(deletes)" -eq 0 ]'

new_state "$GC"; run STUB_MLFLOW=delete500 -- gc
check "gc fails when a delete fails" '[ $rc -ne 0 ] && [[ $err == *"could not delete version 2"* ]]'

new_state "$GC"; run STUB_MLFLOW=down -- gc
check "gc fails when MLflow is unreachable" '[ $rc -ne 0 ] && [[ $err == *"lookup failed"* ]] && [ "$(deletes)" -eq 0 ]'

new_state "$GC"; run STUB_CONTEXT=docker-desktop -- gc
check "gc refuses another kubectl context before any call" '[ $rc -ne 0 ] && [[ $err == *"expected '"'"'minikube'"'"'"* ]] && [ "$(deletes)" -eq 0 ] && ! grep -q port-forward "$STUB_LOG"'

new_state "$ONE"; run -- promote
check "unknown command prints usage" '[ $rc -ne 0 ] && [[ $err == *"usage: scripts/registry.sh resolve|gc"* ]]'

# ---- the stubs reject calls they do not know (so a changed call cannot pass silently) ------------
new_state "$ONE"
PATH="$ROOT/tests/stubs4:$PATH" kubectl -n llm-team get inferenceservice other -o json >/dev/null 2>&1; k=$?
PATH="$ROOT/tests/stubs4:$PATH" curl -sS -o /dev/null -w '%{http_code}' -X GET http://127.0.0.1:45678/api/2.0/mlflow/x >/dev/null 2>&1; c=$?
check "stub kubectl and curl exit 99 on unexpected arguments" '[ $k -eq 99 ] && [ $c -eq 99 ]'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
