#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

export STUB_FIXTURES; STUB_FIXTURES=$(mktemp -d); trap 'rm -rf "$STUB_FIXTURES"' EXIT
printf '3\n{"replicas":1}' >"$STUB_FIXTURES/deployment_s3"
printf '\n{"s3.json":"c2VjcmV0"}' >"$STUB_FIXTURES/secret_s3-config"

a=$("$ROOT/scripts/snapshot.sh"); b=$("$ROOT/scripts/snapshot.sh")
[[ $a == "$b" ]] && ok "stable across runs" || nok "unstable output"
[[ $a == *"deployment/s3 generation=3 sha256="* ]] && ok "generation and hash printed" || nok "no deployment line: $a"
[[ $a == *"secret/s3-config generation=- "* ]] && ok "secret has no generation" || nok "secret line: $a"
[[ $a == *"deployment/mlflow absent"* ]] && ok "missing object reported" || nok "absent line: $a"
[[ $(sort <<<"$a") == "$a" ]] && ok "sorted" || nok "not sorted"

printf '3\n{"replicas":2}' >"$STUB_FIXTURES/deployment_s3"
c=$("$ROOT/scripts/snapshot.sh")
[[ $(diff <(echo "$a") <(echo "$c") | grep -c '^[<>]') -eq 2 ]] && ok "spec change alters only that line" || nok "diff wrong"
printf '\n{"s3.json":"b3RoZXI="}' >"$STUB_FIXTURES/secret_s3-config"
d=$("$ROOT/scripts/snapshot.sh")
[[ $c != "$d" ]] && ok "secret data change detected" || nok "secret change missed"
finish
