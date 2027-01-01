#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
. "$ROOT/scripts/lib/cuda_compat.sh"

# t <expected: ok|fail> <driver> <image> <disable_require>
t() {
  local want=$1 got=fail; shift
  cuda_ok "$@" && got=ok
  [[ $got == "$want" ]] && ok "cuda_ok $* -> $want" || nok "cuda_ok $* -> $got, wanted $want"
}
t ok   12.5 12.4.0 false
t ok   12.5 12.5   false
t ok   12.5 12.x   false
t ok   13.3 12.4   false
t fail 12.5 13.3   false
t fail 12.5 13.3   true    # different major: disable_require does not help
t ok   12.5 12.9   true    # same major, newer minor, needs disable_require
t fail 12.5 12.9   false
t fail ""   12.4   false
finish
