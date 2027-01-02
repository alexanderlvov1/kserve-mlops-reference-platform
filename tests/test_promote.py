"""jobs/promote/promote.py offline: gate refusal, alias only after upload and check, registry names and source shape.

Fakes stand in for MlflowClient, the boto3 S3 client and the GPU merge; every call goes into one event list so the
order can be asserted.
"""
import json
import os
import re
import sys
import tempfile
import unittest
from types import SimpleNamespace as NS

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
for d in ("jobs/common", "jobs/promote", "data"):
    sys.path.insert(0, os.path.join(ROOT, d))

import promote as P  # noqa: E402
from generate import dataset_sha256, generate  # noqa: E402

RID = "20270101-133944-good"
REV = "7ae557604adf67be50417f59c2c2f167def9a775"
URI = f"s3://models/qwen25-05b-format/{RID}/"


def params():
    train, heldout = generate(1234, 300, 100, "good")
    return {"data_seed": "1234", "n_train": "300", "n_heldout": "100", "variant": "good",
            "dataset_sha256": dataset_sha256(train, heldout), "base_revision": REV}


class FakeClient:
    def __init__(self, events, gate="pass", status="FINISHED", versions=(), model_exists=True):
        self.events, self.gate, self.status = events, gate, status
        self.versions = list(versions)
        self.model_exists = model_exists
        self.aliases, self.run_tags = {}, {}

    def get_experiment_by_name(self, name):
        return NS(experiment_id="1")

    def search_runs(self, experiment_ids, filter_string, max_results):
        assert filter_string == f"tags.lifecycle.run_id = '{RID}'", filter_string
        tags = {"lifecycle.run_id": RID} | ({} if self.gate is None else {"gate": self.gate})
        return [NS(info=NS(run_id="mlflow-run-1", status=self.status), data=NS(tags=tags, params=params(), metrics={}))]

    def search_registered_models(self, filter_string):
        assert filter_string == "name='qwen25-05b-format'", filter_string
        return [NS(name=P.MODEL_NAME)] if self.model_exists else []

    def create_registered_model(self, name):
        self.events.append(("create_registered_model", name))
        self.model_exists = True

    def search_model_versions(self, filter_string):
        assert filter_string == "name='qwen25-05b-format'", filter_string
        return list(self.versions)

    def create_model_version(self, name, source, tags, run_id=None):
        v = NS(version=str(len(self.versions) + 1), source=source, tags=dict(tags))
        self.versions.append(v)
        self.events.append(("create_model_version", name, source, dict(tags)))
        return v

    def set_registered_model_alias(self, name, alias, version):
        self.aliases[alias] = version
        self.events.append(("alias", name, alias, version))

    def set_model_version_tag(self, name, version, key, value):
        self.events.append(("version_tag", name, version, key, value))

    def set_tag(self, run_id, key, value):
        self.run_tags[key] = value
        self.events.append(("run_tag", run_id, key, value))


class FakeS3:
    """In-memory bucket; drop= names objects the upload silently loses (to exercise the upload check)."""

    def __init__(self, events, drop=()):
        self.events, self.drop, self.objects = events, set(drop), {}

    def upload_file(self, path, bucket, key):
        self.events.append(("upload", bucket, key))
        if os.path.basename(key) not in self.drop:
            self.objects[(bucket, key)] = os.path.getsize(path)

    def get_paginator(self, op):
        assert op == "list_objects_v2"
        s3 = self

        class Pag:
            def paginate(self, Bucket, Prefix):
                s3.events.append(("list", Bucket, Prefix))
                yield {"Contents": [{"Key": k, "Size": n} for (b, k), n in sorted(s3.objects.items())
                                    if b == Bucket and k.startswith(Prefix)]}
        return Pag()


def write_merged_dir(path, chat_template=True, weights="model.safetensors"):
    os.makedirs(path, exist_ok=True)
    for f in ("config.json", "generation_config.json", "tokenizer.json", weights):
        with open(os.path.join(path, f), "w") as fh:
            fh.write("{}" if f.endswith(".json") else "weights")
    with open(os.path.join(path, "tokenizer_config.json"), "w") as fh:
        json.dump({"chat_template": "{{ messages }}"} if chat_template else {}, fh)


class PromoteCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = os.path.join(self.tmp.name, "merged")
        self.events = []

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, fail=False):
        def build_merged(run, examples):
            self.events.append(("build_merged", len(examples)))
            if fail:
                raise RuntimeError("merged model disagrees with the adapter")
            write_merged_dir(self.dir)
            return self.dir, {"agree": 20}
        return build_merged

    def names(self):
        return [e[0] for e in self.events]


class TestGateRefusal(PromoteCase):
    def assert_refused_before_any_work(self, client, pattern):
        s3 = FakeS3(self.events)
        with self.assertRaisesRegex(P.Refused, pattern):
            P.publish(RID, REV, client, s3, self.build())
        self.assertEqual(self.events, [], "nothing may be built, uploaded or registered")
        self.assertEqual(client.aliases, {})

    def test_gate_fail_is_refused(self):
        self.assert_refused_before_any_work(FakeClient(self.events, gate="fail"), r"gate='fail', need 'pass'")

    def test_missing_gate_is_refused(self):
        self.assert_refused_before_any_work(FakeClient(self.events, gate=None), r"gate=None, need 'pass'")

    def test_unfinished_run_is_refused(self):
        self.assert_refused_before_any_work(FakeClient(self.events, status="RUNNING"), "expected FINISHED")

    def test_other_base_revision_is_refused(self):
        with self.assertRaisesRegex(P.Refused, "QWEN_REVISION"):
            P.publish(RID, "0" * 40, FakeClient(self.events), FakeS3(self.events), self.build())
        self.assertEqual(self.events, [])

    def test_invalid_run_id_is_rejected(self):
        with self.assertRaises(ValueError):
            P.publish("Bad_Run", REV, FakeClient(self.events), FakeS3(self.events), self.build())


class TestOrdering(PromoteCase):
    def test_success_order_alias_after_upload_and_check(self):
        client, s3 = FakeClient(self.events, model_exists=False), FakeS3(self.events)
        version = P.publish(RID, REV, client, s3, self.build())
        n = self.names()
        self.assertEqual(n[0], "build_merged")
        self.assertEqual(self.events[0], ("build_merged", P.CHECK_N))
        last_upload = max(i for i, x in enumerate(n) if x == "upload")
        check = n.index("list")
        self.assertLess(last_upload, check)
        self.assertLess(check, n.index("create_model_version"))
        self.assertLess(n.index("create_model_version"), n.index("alias"))
        self.assertLess(n.index("alias"), n.index("version_tag"))
        self.assertEqual(n.count("create_registered_model"), 1)
        uploaded = sorted(e[2] for e in self.events if e[0] == "upload")
        self.assertEqual(uploaded, sorted(f"qwen25-05b-format/{RID}/{f}" for f in os.listdir(self.dir)))
        self.assertTrue(all(e[1] == "models" for e in self.events if e[0] == "upload"))
        cmv = next(e for e in self.events if e[0] == "create_model_version")
        self.assertEqual(cmv[1:3], ("qwen25-05b-format", URI))
        self.assertEqual(cmv[3]["promoted"], "pending")
        self.assertEqual(next(e for e in self.events if e[0] == "alias"), ("alias", "qwen25-05b-format", "production", "1"))
        self.assertEqual(next(e for e in self.events if e[0] == "version_tag"),
                         ("version_tag", "qwen25-05b-format", "1", "promoted", "true"))
        self.assertEqual((version, client.aliases, client.run_tags), ("1", {"production": "1"}, {"promoted_version": "1"}))

    def test_failed_merge_check_stops_before_upload(self):
        client = FakeClient(self.events)
        with self.assertRaisesRegex(RuntimeError, "disagrees"):
            P.publish(RID, REV, client, FakeS3(self.events), self.build(fail=True))
        self.assertEqual(self.names(), ["build_merged"])
        self.assertEqual(client.aliases, {})

    def test_incomplete_upload_stops_before_registry(self):
        client = FakeClient(self.events)
        with self.assertRaisesRegex(RuntimeError, "upload check failed"):
            P.publish(RID, REV, client, FakeS3(self.events, drop={"model.safetensors"}), self.build())
        self.assertNotIn("create_model_version", self.names())
        self.assertEqual(client.aliases, {})

    def test_existing_version_with_same_source_is_reused(self):
        old = NS(version="4", source=URI, tags={"promoted": "pending"})
        other = NS(version="3", source="s3://models/qwen25-05b-format/older/", tags={"promoted": "true"})
        client = FakeClient(self.events, versions=[other, old])
        self.assertEqual(P.publish(RID, REV, client, FakeS3(self.events), self.build()), "4")
        self.assertNotIn("create_model_version", self.names())
        self.assertEqual(client.aliases, {"production": "4"})

    def test_two_versions_with_same_source_fail_before_alias(self):
        dup = [NS(version=v, source=URI, tags={}) for v in ("1", "2")]
        client = FakeClient(self.events, versions=dup)
        with self.assertRaisesRegex(RuntimeError, "2 versions"):
            P.publish(RID, REV, client, FakeS3(self.events), self.build())
        self.assertEqual(client.aliases, {})


class TestChecks(PromoteCase):
    T = ["name=Anna;city=Paris;year=2023"] * 20

    def test_check_merged_agreement(self):
        r = P.check_merged(self.T, [t + "\n" for t in self.T], self.T)
        self.assertEqual((r["agree"], r["hits_adapter"], r["hits_merged"]), (20, 20, 20))
        self.assertEqual(P.check_merged(self.T, self.T[:19] + ["Paris, Anna (2023)"], self.T)["agree"], 19)
        with self.assertRaisesRegex(RuntimeError, "18/20 < 19"):
            P.check_merged(self.T, self.T[:18] + ["x", "y"], self.T)
        with self.assertRaises(ValueError):
            P.check_merged(self.T, self.T[:19], self.T)

    def test_check_saved_dir(self):
        write_merged_dir(self.dir)
        self.assertIn("model.safetensors", P.check_saved_dir(self.dir))

    def test_check_saved_dir_accepts_jinja_template(self):
        write_merged_dir(self.dir, chat_template=False)
        open(os.path.join(self.dir, "chat_template.jinja"), "w").close()
        P.check_saved_dir(self.dir)

    def test_check_saved_dir_failures(self):
        cases = [("no chat template", dict(chat_template=False), "no chat template"),
                 ("bin weights", dict(weights="pytorch_model.bin"), r"\*\.safetensors")]
        for name, kw, pattern in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as d:
                write_merged_dir(d, **kw)
                with self.assertRaisesRegex(RuntimeError, pattern):
                    P.check_saved_dir(d)
        with tempfile.TemporaryDirectory() as d:
            write_merged_dir(d)
            os.remove(os.path.join(d, "generation_config.json"))
            with self.assertRaisesRegex(RuntimeError, "generation_config.json"):
                P.check_saved_dir(d)
        with tempfile.TemporaryDirectory() as d:
            write_merged_dir(d)
            open(os.path.join(d, "pytorch_model.bin"), "w").close()
            with self.assertRaisesRegex(RuntimeError, r"\.bin weights"):
                P.check_saved_dir(d)

    def test_verify_upload_rejects_extra_and_resized_objects(self):
        write_merged_dir(self.dir)
        s3 = FakeS3(self.events)
        P.upload_dir(s3, self.dir, URI)
        self.assertEqual(P.verify_upload(s3, self.dir, URI), 5)
        s3.objects[("models", f"qwen25-05b-format/{RID}/stale.bin")] = 1
        with self.assertRaisesRegex(RuntimeError, "stale.bin"):
            P.verify_upload(s3, self.dir, URI)
        del s3.objects[("models", f"qwen25-05b-format/{RID}/stale.bin")]
        s3.objects[("models", f"qwen25-05b-format/{RID}/config.json")] = 999
        with self.assertRaisesRegex(RuntimeError, "config.json"):
            P.verify_upload(s3, self.dir, URI)


class TestRegistryContract(unittest.TestCase):
    """scripts/registry.sh resolves what promote.py registers: same model, alias and source shape."""

    def setUp(self):
        with open(os.path.join(ROOT, "scripts", "registry.sh")) as fh:
            self.sh = fh.read()

    def sh_var(self, name):
        return re.search(rf"^{name}='?([^'\n]*)'?$", self.sh, re.M).group(1)

    def test_names_match(self):
        self.assertEqual(self.sh_var("MODEL"), P.MODEL_NAME)
        self.assertEqual(self.sh_var("ALIAS"), P.ALIAS)
        self.assertEqual(P.MODEL_NAME, "qwen25-05b-format")
        self.assertEqual(P.ALIAS, "production")

    def test_source_regex_accepts_promote_uris_only(self):
        rx = re.compile(self.sh_var("SOURCE_RE"))
        self.assertTrue(rx.fullmatch(P.model_uri(RID)))
        self.assertTrue(rx.fullmatch(P.model_uri("a")))
        for bad in ("s3://models/qwen25-05b-format/x", "s3://models/other/x/", "s3://models/qwen25-05b-format/A/",
                    "s3://models/qwen25-05b-format/x/y/", "s3://mlflow/qwen25-05b-format/x/"):
            self.assertIsNone(rx.fullmatch(bad), bad)


if __name__ == "__main__":
    unittest.main()
