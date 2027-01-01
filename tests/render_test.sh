#!/usr/bin/env bash
# scripts/render.sh must pass on the repo manifests and fail on mutated copies. Offline.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()  { pass=$((pass+1)); echo "ok   - $1"; }
nok() { failn=$((failn+1)); echo "FAIL - $1"; }

bash "$ROOT/scripts/render.sh" >/dev/null 2>&1 && ok "repo manifests pass" || nok "repo manifests pass"

# expect_fail <name> <file relative to copy> <sed expr> [output pattern]
expect_fail() {
  local copy out
  copy="$(mktemp -d)"
  cp -r "$ROOT/config" "$ROOT/deploy" "$copy/"
  sed -i "$3" "$copy/$2"
  if cmp -s "$ROOT/$2" "$copy/$2"; then nok "$1 (mutation did not change the file)"; rm -rf "$copy"; return; fi
  out="$(bash "$ROOT/scripts/render.sh" "$copy" 2>&1)"; rc=$?
  if [ $rc -ne 0 ] && grep -q "${4:-RENDER FAIL}" <<<"$out"; then ok "$1"; else nok "$1 (rc=$rc)"; fi
  rm -rf "$copy"
}

expect_fail "gpu quota 2 fails"            deploy/platform/kserveplatform.yaml 's/gpu: "1"/gpu: "2"/' 'quota.gpu'
expect_fail "gpu disabled fails"           deploy/platform/kserveplatform.yaml 's/enabled: true/enabled: false/' 'gpu.enabled'
expect_fail "memory quota 12Gi fails"      deploy/platform/kserveplatform.yaml 's/"14Gi"/"12Gi"/' 'quota.memory'
expect_fail "missing limits fails"         deploy/s3/seaweedfs.yaml 's/limits: {cpu: "1", memory: 512Mi}/limits: {cpu: "1"}/' 'lacks limits.memory'
expect_fail "memory-limit sum > 11Gi fails" deploy/mlflow/mlflow.yaml 's/memory: 3Gi/memory: 4Gi/' 'memory-limit sum 11.50Gi'
expect_fail "S3_ARGS drift fails"          config/versions.env 's/-volume.max=40/-volume.max=41/' 'S3_ARGS'

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
