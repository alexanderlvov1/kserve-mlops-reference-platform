#!/usr/bin/env bash
# normalize() and TARGET_RE in jobs/common/prompting.py (eval) and scripts/lib.sh (smoke) must agree with each
# other and with tests/fixtures/normalize.json, including the capitalised-key answer that must not match; the smoke
# request (chat_body in lib.sh) must carry the same instruction and messages as build_messages(). Offline.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
. "$ROOT/scripts/lib.sh"
FX="$ROOT/tests/fixtures/normalize.json"

py="$(python3 -I - "$ROOT/jobs/common" "$FX" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import prompting
fx = json.load(open(sys.argv[2], encoding="utf-8"))
print(json.dumps({"re": prompting.TARGET_RE.pattern, "instruction": prompting.INSTRUCTION,
                  "messages": prompting.build_messages("Greta moved to Lisbon in 1987."),
                  "out": [{"normalized": prompting.normalize(f["raw"]), "matches": prompting.matches_format(f["raw"])}
                          for f in fx]}))
PY
)" || { nok "python side ran"; finish; }

[[ $(jq -r .re <<<"$py") == "$TARGET_RE" ]] && ok "TARGET_RE identical in prompting.py and lib.sh" \
  || nok "TARGET_RE differs: $(jq -r .re <<<"$py") vs $TARGET_RE"

[[ $(jq -r .instruction <<<"$py") == "$(instruction)" ]] && ok "INSTRUCTION identical in prompting.py and lib.sh" \
  || nok "INSTRUCTION differs: $(jq -r .instruction <<<"$py") vs $(instruction)"
req="$(chat_body m "Greta moved to Lisbon in 1987.")"
[[ $(jq -c .messages <<<"$req") == "$(jq -c .messages <<<"$py")" && $(jq .temperature <<<"$req") == 0 ]] \
  && ok "smoke request messages equal build_messages(), temperature 0" \
  || nok "smoke request differs: $(jq -c .messages <<<"$req") vs $(jq -c .messages <<<"$py")"
bad="$(ROOT="$(mktemp -d)"; mkdir -p "$ROOT/jobs/common"; echo 'INSTRUCTION = None' >"$ROOT/jobs/common/prompting.py"
  (instruction) 2>&1)" && nok "instruction() without INSTRUCTION must fail" \
  || { [[ $bad == *"INSTRUCTION not found"* ]] && ok "instruction() fails when prompting.py has no INSTRUCTION" || nok "instruction(): $bad"; }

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
