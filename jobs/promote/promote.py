"""Promote Job (GPU): merge the LoRA adapter of a gate=pass run, publish it to S3 and move alias production (AC5).

Order (each step runs only if the previous one succeeded; the alias moves only after upload and check):
  1. refuse unless the fine-tune run has tag gate=pass (before any GPU work or upload)
  2. merge_and_unload(), save safetensors + tokenizer (with chat template) + generation config
  3. reload the saved directory and re-score CHECK_N held-out examples against the adapter's outputs
  4. upload to s3://models/qwen25-05b-format/<RUN_ID>/ and check the listing against the local files (names, sizes)
  5. create_model_version(source=..., tags={promoted: pending}) (or reuse the version with that source)
  6. set alias production to that version
  7. set tag promoted=true
A crash between 5 and 6 leaves a promoted=pending version no alias points to: `scripts/registry.sh gc` removes it.

Only stdlib and jobs/common are imported at module level, so tests/test_promote.py runs the order and refusal logic
offline with fakes; torch/transformers/peft/mlflow are imported in build_merged() and main().
Env: RUN_ID, QWEN_REVISION, BASE_URI, MLflow and S3 settings.
"""
import json
import os
import sys

from gate import count_hits
from generate import dataset_sha256, generate
from mlflow_s3 import EXPERIMENT, check_run_id, find_run, model_uri, split_s3_uri, upload_dir
from prompting import normalize

MODEL_NAME = EXPERIMENT  # registered model; scripts/registry.sh uses the same name
ALIAS = "production"
CHECK_N = 20
MIN_AGREE = 19  # merged vs adapter normalised outputs that must agree (bf16 merge may flip a rare greedy token)
VRAM_FLOOR_MB = 3584
MERGED_DIR = "/tmp/merged"


class Refused(Exception):
    """Promotion refused before anything was written."""


def validate_run(client, run_id, revision):
    """The fine-tune run for run_id, if it may be promoted; raises Refused otherwise."""
    exp = client.get_experiment_by_name(EXPERIMENT)
    if exp is None:
        raise Refused(f"MLflow experiment {EXPERIMENT} does not exist")
    run = find_run(client, run_id, [exp.experiment_id])
    gate = run.data.tags.get("gate")
    if gate != "pass":
        raise Refused(f"refusing to promote RUN_ID={run_id}: run tag gate={gate!r}, need 'pass'")
    if run.info.status != "FINISHED":
        raise Refused(f"run status is {run.info.status}, expected FINISHED")
    if run.data.params.get("base_revision") != revision:
        raise Refused(f"run trained on base {run.data.params.get('base_revision')} but QWEN_REVISION is {revision}")
    return run


def check_examples(run, n=CHECK_N):
    """First n held-out examples of the run's dataset (regenerated, sha256 checked against the run's param)."""
    p = run.data.params
    train, heldout = generate(int(p["data_seed"]), int(p["n_train"]), int(p["n_heldout"]), p["variant"])
    if dataset_sha256(train, heldout) != p["dataset_sha256"]:
        raise Refused("regenerated dataset sha256 differs from the run's dataset_sha256")
    if len(heldout) < n:
        raise Refused(f"only {len(heldout)} held-out examples, need {n}")
    return heldout[:n]


def check_merged(adapter_out, merged_out, targets, min_agree=MIN_AGREE):
    """Compare the reloaded merged model with the adapter on the same prompts. Returns a report; raises on failure."""
    if not len(adapter_out) == len(merged_out) == len(targets):
        raise ValueError(f"length mismatch: {len(adapter_out)} adapter, {len(merged_out)} merged, {len(targets)} targets")
    agree = sum(normalize(a) == normalize(m) for a, m in zip(adapter_out, merged_out))
    report = {"n": len(targets), "agree": agree, "min_agree": min_agree,
              "hits_adapter": count_hits(adapter_out, targets), "hits_merged": count_hits(merged_out, targets)}
    if agree < min_agree:
        raise RuntimeError(f"merged model disagrees with the adapter: {agree}/{len(targets)} < {min_agree} ({report})")
    return report


def check_saved_dir(path):
    """The merged directory holds safetensors weights, config, generation config and a tokenizer with a chat template."""
    files = set(os.listdir(path))
    missing = [f for f in ("config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json")
               if f not in files]
    if not any(f.endswith(".safetensors") for f in files):
        missing.append("*.safetensors")
    if missing:
        raise RuntimeError(f"merged directory {path} lacks {missing}")
    if any(f.endswith(".bin") for f in files):
        raise RuntimeError(f"merged directory {path} holds .bin weights; expected safetensors only")
    with open(os.path.join(path, "tokenizer_config.json")) as fh:
        has_template = bool(json.load(fh).get("chat_template"))
    if not has_template and "chat_template.jinja" not in files:
        raise RuntimeError(f"merged directory {path} has no chat template")
    return sorted(files)


def verify_upload(s3, src, uri):
    """Every local file is in S3 under uri with the same size, and nothing else is. Returns the object count."""
    bucket, prefix = split_s3_uri(uri)
    local = {}
    for root, _, files in os.walk(src):
        for f in files:
            path = os.path.join(root, f)
            local[os.path.relpath(path, src)] = os.path.getsize(path)
    remote = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        for obj in page.get("Contents", []):
            remote[obj["Key"][len(prefix):]] = obj["Size"]
    if remote != local:
        diff = sorted(set(local.items()) ^ set(remote.items()))
        raise RuntimeError(f"upload check failed for {uri}: local and S3 differ in {diff}")
    return len(remote)


def ensure_version(client, uri, run_id, mlflow_run_id):
    """The model version whose source is uri: reused if it exists (a re-run), else created with promoted=pending."""
    if not client.search_registered_models(filter_string=f"name='{MODEL_NAME}'"):
        client.create_registered_model(MODEL_NAME)
    same = [v for v in client.search_model_versions(f"name='{MODEL_NAME}'") if v.source == uri]
    if len(same) > 1:
        raise RuntimeError(f"{len(same)} versions of {MODEL_NAME} have source {uri}; resolve by hand")
    if same:
        print(f"Reusing version {same[0].version} of {MODEL_NAME} (source {uri})")
        return same[0].version
    v = client.create_model_version(MODEL_NAME, source=uri, run_id=mlflow_run_id, tags={"promoted": "pending", "lifecycle.run_id": run_id})
    return v.version


def publish(run_id, revision, client, s3, build_merged):
    """Steps 1-7 of the module docstring. build_merged(run, examples) -> (dir, report) does the GPU work."""
    run = validate_run(client, run_id, revision)
    examples = check_examples(run)
    merged_dir, report = build_merged(run, examples)
    check_saved_dir(merged_dir)
    uri = model_uri(run_id)
    upload_dir(s3, merged_dir, uri)
    n = verify_upload(s3, merged_dir, uri)
    print(f"Uploaded and checked {n} objects under {uri}")
    version = ensure_version(client, uri, run_id, run.info.run_id)
    client.set_registered_model_alias(MODEL_NAME, ALIAS, version)
    client.set_model_version_tag(MODEL_NAME, version, "promoted", "true")
    client.set_tag(run.info.run_id, "promoted_version", str(version))
    print(json.dumps({"run_id": run_id, "version": str(version), "source": uri, "alias": ALIAS, **report}))
    return version


def require_free_vram(torch):
    free, total = torch.cuda.mem_get_info()
    free_mb = free / 2**20
    print(f"Free VRAM {free_mb:.0f} of {total / 2**20:.0f} MiB")
    if free_mb < VRAM_FLOOR_MB:
        sys.exit(f"ERROR: free VRAM {free_mb:.0f} MiB < {VRAM_FLOOR_MB} MiB; close GPU-using Windows apps and retry")


def build_merged(run, examples):
    """GPU: adapter outputs, merge, save, free, reload the saved dir, merged outputs, check_merged."""
    import gc

    import mlflow
    import peft
    import torch
    import transformers

    from evaluate import answer  # same prompts and greedy decoding as the eval Job
    from mlflow_s3 import download_prefix, s3_client

    require_free_vram(torch)
    download_prefix(s3_client(), os.environ["BASE_URI"], "/tmp/base")
    adapter = mlflow.artifacts.download_artifacts(run_id=run.info.run_id, artifact_path="adapter", dst_path="/tmp/run")
    sentences = [e["input"] for e in examples]
    targets = [e["target"] for e in examples]

    transformers.set_seed(0)
    tok = transformers.AutoTokenizer.from_pretrained("/tmp/base", padding_side="left")
    base = transformers.AutoModelForCausalLM.from_pretrained("/tmp/base", torch_dtype=torch.bfloat16).cuda()
    model = peft.PeftModel.from_pretrained(base, adapter).eval()
    adapter_out = answer(model, tok, sentences)

    merged = model.merge_and_unload()
    merged.save_pretrained(MERGED_DIR, safe_serialization=True)  # also writes generation_config.json
    transformers.AutoTokenizer.from_pretrained("/tmp/base").save_pretrained(MERGED_DIR)  # default padding side
    template = tok.chat_template
    del model, merged, base
    gc.collect()
    torch.cuda.empty_cache()

    tok2 = transformers.AutoTokenizer.from_pretrained(MERGED_DIR, padding_side="left")
    if tok2.chat_template != template:
        raise RuntimeError("saved tokenizer's chat template differs from the base model's")
    reloaded = transformers.AutoModelForCausalLM.from_pretrained(MERGED_DIR, torch_dtype=torch.bfloat16).cuda().eval()
    merged_out = answer(reloaded, tok2, sentences)
    report = check_merged(adapter_out, merged_out, targets)
    print(f"Merged check: {report}")
    return MERGED_DIR, report


def main():
    from mlflow import MlflowClient

    from mlflow_s3 import s3_client

    run_id = check_run_id(os.environ["RUN_ID"])
    try:
        publish(run_id, os.environ["QWEN_REVISION"], MlflowClient(), s3_client(), build_merged)
    except Refused as e:
        sys.exit(f"ERROR: {e}")
    print(f"promoted RUN_ID={run_id}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
