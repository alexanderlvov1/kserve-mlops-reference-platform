"""jobs/common/gate.py: metric and gate boundary (delta == margin passes, margin - epsilon fails)."""
import os
import sys
import unittest
from fractions import Fraction

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "jobs", "common"))

from gate import count_hits, decide, em_pp  # noqa: E402

T = "name=Anna;city=Paris;year=2023"


class TestMetric(unittest.TestCase):
    def test_count_hits_uses_normalisation_and_is_case_sensitive(self):
        outs = [T, f"\n  {T}  \nmore", "Name=Anna;City=Paris;Year=2023", f"{T}.", ""]
        self.assertEqual(count_hits(outs, [T] * 5), 2)

    def test_count_hits_length_mismatch(self):
        with self.assertRaises(ValueError):
            count_hits([T], [T, T])

    def test_em_pp(self):
        self.assertEqual(em_pp(7, 100), 7)
        self.assertEqual(em_pp(1, 3), Fraction(100, 3))
        for hits, n in ((-1, 10), (11, 10), (0, 0)):
            with self.assertRaises(ValueError):
                em_pp(hits, n)


class TestGate(unittest.TestCase):
    def test_delta_equal_to_margin_passes(self):
        self.assertEqual(decide(20, 30, 100, 10), (10, "pass"))
        self.assertEqual(decide(0, 10, 100, "10"), (10, "pass"))

    def test_delta_equal_to_margin_passes_where_floats_would_round(self):
        # In floats 100*7/30 - 100*4/30 < 10 (and 100*10/30 - 100*7/30 > 10); exactly 10 here.
        self.assertLess(100 * 7 / 30 - 100 * 4 / 30, 10)
        self.assertEqual(decide(4, 7, 30, 10)[1], "pass")
        self.assertEqual(decide(19, 22, 30, 10)[1], "pass")
        self.assertEqual(decide(7, 10, 30, 10)[1], "pass")

    def test_margin_minus_epsilon_fails(self):
        self.assertEqual(decide(20, 29, 100, 10), (9, "fail"))
        self.assertEqual(decide(0, 99, 1000, 10)[1], "fail")   # 9.9 pp
        self.assertEqual(decide(0, 10, 100, "10.000001")[1], "fail")

    def test_adapter_worse_or_equal_fails(self):
        self.assertEqual(decide(50, 40, 100, 10)[1], "fail")
        self.assertEqual(decide(50, 50, 100, 0)[1], "pass")
        self.assertEqual(decide(50, 49, 100, 0)[1], "fail")

    def test_invalid_margin_rejected(self):
        with self.assertRaises(ValueError):
            decide(0, 10, 100, -1)
        with self.assertRaises(ValueError):
            decide(0, 10, 100, "ten")


if __name__ == "__main__":
    unittest.main()
