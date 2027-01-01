"""Exact-match metric and the eval gate: pass iff em_adapter - em_base >= margin (percentage points).

The comparison is exact (fractions from hit counts), so delta == margin passes and margin - epsilon fails
regardless of float rounding.
"""
from fractions import Fraction

from prompting import exact_match


def count_hits(outputs, targets):
    if len(outputs) != len(targets):
        raise ValueError(f"{len(outputs)} outputs for {len(targets)} targets")
    return sum(exact_match(o, t) for o, t in zip(outputs, targets))


def em_pp(hits, n):
    """Exact-match rate in percentage points, as an exact Fraction."""
    if n <= 0 or not 0 <= hits <= n:
        raise ValueError(f"need 0 <= hits <= n and n > 0, got hits={hits} n={n}")
    return Fraction(100 * hits, n)


def decide(hits_base, hits_adapter, n, margin_pp):
    """Return (delta_pp, 'pass'|'fail'). margin_pp may be an int, a Fraction or a decimal string such as '10'."""
    margin = Fraction(str(margin_pp))
    if margin < 0:
        raise ValueError(f"margin must be >= 0, got {margin_pp}")
    delta = em_pp(hits_adapter, n) - em_pp(hits_base, n)
    return delta, ("pass" if delta >= margin else "fail")
