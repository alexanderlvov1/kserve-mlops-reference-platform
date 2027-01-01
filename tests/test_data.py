"""data/generate.py: determinism, split, formats, variants. Run: python3 -m unittest discover -s tests"""
import os
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "data"))
sys.path.insert(0, os.path.join(ROOT, "jobs", "common"))

import generate as g  # noqa: E402
from prompting import TARGET_RE  # noqa: E402

BAD_RE = re.compile(r"^[A-Za-z ]+, [A-Z][a-z]+ \([0-9]{4}\)$")


def triple(e):
    return e["name"], e["city"], e["year"]


class TestGenerate(unittest.TestCase):
    def setUp(self):
        self.train, self.heldout = g.generate(1234, 300, 100, "good")

    def test_split_sizes(self):
        self.assertEqual((len(self.train), len(self.heldout)), (300, 100))

    def test_deterministic(self):
        t2, h2 = g.generate(1234, 300, 100, "good")
        self.assertEqual((self.train, self.heldout), (t2, h2))
        self.assertEqual(g.dataset_sha256(self.train, self.heldout), g.dataset_sha256(t2, h2))

    def test_sha_is_hex_and_seed_sensitive(self):
        sha = g.dataset_sha256(self.train, self.heldout)
        self.assertRegex(sha, r"^[0-9a-f]{64}$")
        self.assertNotEqual(sha, g.dataset_sha256(*g.generate(1235, 300, 100, "good")))

    def test_heldout_disjoint_from_train(self):
        self.assertFalse({triple(e) for e in self.train} & {triple(e) for e in self.heldout})
        self.assertEqual(len({triple(e) for e in self.train + self.heldout}), 400)

    def test_good_targets_match_format(self):
        for e in self.train + self.heldout:
            self.assertRegex(e["target"], TARGET_RE)
            self.assertEqual(e["target"], f"name={e['name']};city={e['city']};year={e['year']}")
            for part in (e["name"], e["city"], str(e["year"])):
                self.assertIn(part, e["input"])

    def test_bad_variant_same_inputs_bad_train_targets_good_heldout(self):
        bt, bh = g.generate(1234, 300, 100, "bad")
        self.assertEqual([e["input"] for e in bt], [e["input"] for e in self.train])
        self.assertEqual(bh, self.heldout)
        for e in bt:
            self.assertRegex(e["target"], BAD_RE)
            self.assertIsNone(TARGET_RE.fullmatch(e["target"]))
        self.assertEqual(bt[0]["target"], f"{bt[0]['city']}, {bt[0]['name']} ({bt[0]['year']})")
        self.assertNotEqual(g.dataset_sha256(bt, bh), g.dataset_sha256(self.train, self.heldout))

    def test_rejects_unknown_variant_and_bad_sizes(self):
        with self.assertRaises(ValueError):
            g.generate(1234, 300, 100, "ugly")
        with self.assertRaises(ValueError):
            g.generate(1234, 0, 100, "good")
        with self.assertRaises(ValueError):
            g.generate(1234, 300, 0, "good")
        with self.assertRaises(ValueError):
            g.format_target("Anna", "Paris", 2000, "ugly")

    def test_vocabulary_fits_the_format(self):
        for n in g.NAMES:
            self.assertRegex(n, r"^[A-Z][a-z]+$")
        for c in g.CITIES:
            self.assertRegex(c, r"^[A-Za-z ]+$")
        self.assertEqual(len(set(g.NAMES)), len(g.NAMES))

    def test_cli_writes_jsonl_and_prints_sha(self):
        with tempfile.TemporaryDirectory() as d:
            env = dict(os.environ, VARIANT="good", DATA_SEED="1234", DATA_N_TRAIN="300", DATA_N_HELDOUT="100")
            out = subprocess.run([sys.executable, os.path.join(ROOT, "data", "generate.py"), "--out", d],
                                 check=True, capture_output=True, text=True, env=env).stdout
            self.assertIn(f"dataset_sha256={g.dataset_sha256(self.train, self.heldout)}", out)
            with open(os.path.join(d, "train-good.jsonl")) as fh:
                self.assertEqual(fh.read(), g.to_jsonl(self.train))
            with open(os.path.join(d, "heldout-good.jsonl")) as fh:
                self.assertEqual(sum(1 for _ in fh), 100)


if __name__ == "__main__":
    unittest.main()
