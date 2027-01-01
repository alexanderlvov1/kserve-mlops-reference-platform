"""Prompt builder and output normalisation shared by fine-tune, eval and (mirrored in bash) smoke.

The instruction sentence is identical in train, eval and smoke. normalize() must stay byte-for-byte equivalent to
`normalize` in scripts/lib.sh; tests/normalize_parity_test.sh checks both on tests/fixtures/normalize.json.
Comparison is case-sensitive: `Name=Anna;...` (what the base model answers, docs/measurements.md M0.3b) is a miss.
"""
import re

INSTRUCTION = "Answer only as name=<Name>;city=<City>;year=<YYYY>"
# Same pattern as TARGET_RE in scripts/lib.sh (smoke check of the served model).
TARGET_RE = re.compile(r"^name=[A-Z][a-z]+;city=[A-Za-z ]+;year=[0-9]{4}$")
# ASCII whitespace only, so bash and Python strip the same characters.
_WS = " \t\r\n\v\f"


def build_messages(sentence):
    """Chat messages for one example: one user turn, instruction line then the sentence."""
    return [{"role": "user", "content": f"{INSTRUCTION}\n{sentence}"}]


def normalize(text):
    """First line (split on \\n) that is non-empty after stripping ASCII whitespace, stripped; '' if none."""
    for line in text.split("\n"):
        line = line.strip(_WS)
        if line:
            return line
    return ""


def exact_match(output, target):
    return normalize(output) == target


def matches_format(output):
    return TARGET_RE.fullmatch(normalize(output)) is not None
