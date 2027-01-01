"""jobs/common/prompting.py and mlflow_s3.py: prompt builder, normalisation, S3 URIs, RUN_ID, run lookup."""
import os
import re
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "jobs", "common"))

import mlflow_s3 as m  # noqa: E402
from prompting import INSTRUCTION, TARGET_RE, build_messages, exact_match, matches_format, normalize  # noqa: E402

T = "name=Anna;city=Paris;year=2023"


class TestPrompting(unittest.TestCase):
    def test_instruction_states_the_format(self):
        self.assertEqual(INSTRUCTION, "Answer only as name=<Name>;city=<City>;year=<YYYY>")

    def test_build_messages_single_user_turn(self):
        msgs = build_messages("Anna moved to Paris in 2023.")
        self.assertEqual(msgs, [{"role": "user", "content": f"{INSTRUCTION}\nAnna moved to Paris in 2023."}])

    def test_normalize(self):
        self.assertEqual(normalize(f"\n \t{T} \r\nsecond"), T)
        self.assertEqual(normalize(""), "")
        self.assertEqual(normalize(" \n\t\n"), "")
        self.assertEqual(normalize("a\u2028b"), "a\u2028b")   # only \n splits lines (bash parity)

    def test_exact_match_case_sensitive(self):
        self.assertTrue(exact_match(f"  {T}\n", T))
        self.assertFalse(exact_match("Name=Anna;City=Paris;Year=2023", T))
        self.assertFalse(exact_match(f"{T}.", T))

    def test_format_regex(self):
        self.assertTrue(matches_format(T))
        self.assertTrue(matches_format("name=Bruno;city=Rio de Janeiro;year=1999"))
        for bad in ("Name=Anna;City=Paris;Year=2023.", "Paris, Anna (2023)", "name=anna;city=Paris;year=2023",
                    "name=Anna;city=Paris;year=20234", ""):
            self.assertFalse(matches_format(bad), bad)
        self.assertEqual(TARGET_RE.pattern, r"^name=[A-Z][a-z]+;city=[A-Za-z ]+;year=[0-9]{4}$")


class TestMlflowS3(unittest.TestCase):
    def test_uris(self):
        self.assertEqual(m.base_model_uri("7ae5576"), "s3://models/base/7ae5576/")
        self.assertEqual(m.model_uri("20270101-120000-good"), "s3://models/qwen25-05b-format/20270101-120000-good/")
        with self.assertRaises(ValueError):
            m.model_uri("../etc")

    def test_split_s3_uri(self):
        self.assertEqual(m.split_s3_uri("s3://models/base/rev/"), ("models", "base/rev/"))
        self.assertEqual(m.split_s3_uri("s3://models/base/rev"), ("models", "base/rev/"))
        for bad in ("s3://models/", "http://models/x", "s3:/models/x", "models/x"):
            with self.assertRaises(ValueError):
                m.split_s3_uri(bad)

    def test_run_id_format(self):
        for good in ("20270101-120000-good", "a", "a" * 40):
            self.assertEqual(m.check_run_id(good), good)
        for bad in ("", "Bad", "a" * 41, "-a", "a-", "a'b", "x' OR tags.a = 'b", None):
            with self.assertRaises(ValueError):
                m.check_run_id(bad)

    def test_run_id_matches_mint_run_id_shape(self):
        self.assertTrue(re.fullmatch(m.RUN_ID_RE, "20270101-120000-hf-upstream-gpu-with-a"))

    def test_find_run_exactly_one(self):
        class Client:
            def __init__(self, runs):
                self.runs, self.calls = runs, []

            def search_runs(self, experiment_ids, filter_string, max_results):
                self.calls.append((experiment_ids, filter_string, max_results))
                return self.runs

        c = Client(["run-a"])
        self.assertEqual(m.find_run(c, "20270101-120000-good", ["1"]), "run-a")
        self.assertEqual(c.calls, [(["1"], "tags.lifecycle.run_id = '20270101-120000-good'", 2)])
        for runs in ([], ["a", "b"]):
            with self.assertRaises(LookupError):
                m.find_run(Client(runs), "20270101-120000-good", ["1"])
        with self.assertRaises(ValueError):
            m.find_run(Client(["a"]), "x' OR '1'='1", ["1"])


if __name__ == "__main__":
    unittest.main()
