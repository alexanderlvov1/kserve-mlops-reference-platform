#!/usr/bin/env bash
# Shared by tests/*_test.sh: stubs first on PATH, pass/fail counters.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$ROOT/tests/stubs:$PATH"
FAILS=0

ok()   { echo "  ok   $1"; }
nok()  { echo "  FAIL $1"; FAILS=$((FAILS + 1)); }
finish() { ((FAILS == 0)) && echo "PASS" || { echo "$FAILS failure(s)"; exit 1; }; }
