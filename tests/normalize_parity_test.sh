#!/usr/bin/env bash
# normalize() and TARGET_RE in jobs/common/prompting.py (eval) and scripts/lib.sh (smoke) must agree with each
# other and with tests/fixtures/normalize.json, including the capitalised-key answer that must not match. Offline.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
. "$ROOT/scripts/lib.sh"
FX="$ROOT/tests/fixtures/normalize.json"

py="$(python3 -I - "$ROOT/jobs/common" "$FX" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import prompting
fx = json.load(open(sys.argv[2], encoding="utf-8"))
print(json.dumps({"re": prompting.TARGET_RE.pattern,
                  "out": [{"normalized": prompting.normalize(f["raw"]), "matches": prompting.matches_format(f["raw"])}
                          for f in fx]}))
PY
)" || { nok "python side ran"; finish; }

[[ $(jq -r .re <<<"$py") == "$TARGET_RE" ]] && ok "TARGET_RE identical in prompting.py and lib.sh" \
  || nok "TARGET_RE differs: $(jq -r .re <<<"$py") vs $TARGET_RE"

n=$(jq length "$FX")
((n >= 10)) && ok "$n fixtures" || nok "only $n fixtures"
for ((i = 0; i < n; i++)); do
  name="$(jq -r ".[$i].name" "$FX")"
  raw="$(jq -j ".[$i].raw" "$FX"; printf x)"; raw="${raw%x}"   # keep trailing newlines
  want="$(jq -j ".[$i].normalized" "$FX")"
  want_match="$(jq -r ".[$i].matches" "$FX")"
  got="$(normalize "$raw")"
  [[ $got =~ $TARGET_RE ]] && got_match=true || got_match=false
  py_norm="$(jq -j ".out[$i].normalized" <<<"$py")"
  py_match="$(jq -r ".out[$i].matches" <<<"$py")"
  if [[ $got == "$want" && $py_norm == "$want" && $got_match == "$want_match" && $py_match == "$want_match" ]]; then
    ok "$name"
  else
    nok "$name: bash [$got] match=$got_match, python [$py_norm] match=$py_match, want [$want] match=$want_match"
  fi
done
finish
