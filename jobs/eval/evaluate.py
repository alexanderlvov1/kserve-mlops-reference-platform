"""Eval Job (GPU): exact-match of base vs adapter on the held-out set, gate, logged to the fine-tune run (AC4).

One process, one model: base outputs come from the same PeftModel with the adapter disabled, on the same prompts.
Greedy decoding (do_sample=False, max_new_tokens=32); the model's repetition_penalty from generation_config stays,
as vLLM applies it too when serving. Logs metrics em_base, em_adapter, em_delta_pp, tag gate and eval/result.json.
A repeated eval that yields different em_* than the run already holds fails instead of overwriting them.
Env: RUN_ID, BASE_URI, GATE_MARGIN_PP, MLflow and S3 settings.
"""
import json
import os
import sys

import mlflow
import peft
import torch
import transformers
from mlflow import MlflowClient

from gate import count_hits, decide, em_pp
from generate import dataset_sha256, generate
from mlflow_s3 import EXPERIMENT, check_run_id, download_prefix, find_run, s3_client
from prompting import build_messages, normalize

VRAM_FLOOR_MB = 3584
MAX_NEW_TOKENS = 32
BATCH = 16
SAMPLES = 5
EASY_TASK_PP = 70  # em_base above this makes a 10 pp gate too easy (plan M2 acceptance)


def require_free_vram():
    free, total = torch.cuda.mem_get_info()
    free_mb = free / 2**20
    print(f"Free VRAM {free_mb:.0f} of {total / 2**20:.0f} MiB")
    if free_mb < VRAM_FLOOR_MB:
        sys.exit(f"ERROR: free VRAM {free_mb:.0f} MiB < {VRAM_FLOOR_MB} MiB; close GPU-using Windows apps and retry")


@torch.inference_mode()
def answer(model, tok, sentences):
    outs = []
    for i in range(0, len(sentences), BATCH):
        prompts = [tok.apply_chat_template(build_messages(s), add_generation_prompt=True, tokenize=False)
                   for s in sentences[i : i + BATCH]]
        enc = tok(prompts, return_tensors="pt", padding=True, add_special_tokens=False).to("cuda")
        gen = model.generate(**enc, do_sample=False, temperature=None, top_p=None, top_k=None,
                             max_new_tokens=MAX_NEW_TOKENS, pad_token_id=tok.pad_token_id)
        outs += tok.batch_decode(gen[:, enc["input_ids"].shape[1]:], skip_special_tokens=True)
    return outs


def main():
    run_id = check_run_id(os.environ["RUN_ID"])
    margin = os.environ["GATE_MARGIN_PP"]
    require_free_vram()

    client = MlflowClient()
    exp = client.get_experiment_by_name(EXPERIMENT)
    if exp is None:
        sys.exit(f"ERROR: MLflow experiment {EXPERIMENT} does not exist; run the fine-tune first")
    run = find_run(client, run_id, [exp.experiment_id])
    p = run.data.params
    if run.info.status != "FINISHED":
        sys.exit(f"ERROR: fine-tune run status is {run.info.status}, expected FINISHED")
    if "peak_vram_mb" not in run.data.metrics:
        sys.exit("ERROR: fine-tune run has no peak_vram_mb metric (did it complete?)")
    if p["base_revision"] != os.environ["QWEN_REVISION"]:
        sys.exit(f"ERROR: run trained on base {p['base_revision']} but QWEN_REVISION is {os.environ['QWEN_REVISION']}")
    train, heldout = generate(int(p["data_seed"]), int(p["n_train"]), int(p["n_heldout"]), p["variant"])
    if dataset_sha256(train, heldout) != p["dataset_sha256"]:
        sys.exit("ERROR: regenerated dataset sha256 differs from the fine-tune run's dataset_sha256")

    download_prefix(s3_client(), os.environ["BASE_URI"], "/tmp/base")
    adapter = mlflow.artifacts.download_artifacts(run_id=run.info.run_id, artifact_path="adapter", dst_path="/tmp/run")

    transformers.set_seed(0)
    tok = transformers.AutoTokenizer.from_pretrained("/tmp/base", padding_side="left")
    base = transformers.AutoModelForCausalLM.from_pretrained("/tmp/base", torch_dtype=torch.bfloat16).cuda()
    model = peft.PeftModel.from_pretrained(base, adapter).eval()

    sentences = [e["input"] for e in heldout]
    targets = [e["target"] for e in heldout]
    with model.disable_adapter():
        base_out = answer(model, tok, sentences)
    adapter_out = answer(model, tok, sentences)

    n = len(targets)
    hits_base, hits_adapter = count_hits(base_out, targets), count_hits(adapter_out, targets)
    delta, verdict = decide(hits_base, hits_adapter, n, margin)
    em_base, em_adapter = float(em_pp(hits_base, n)), float(em_pp(hits_adapter, n))
    # U29 re-check: how many base answers are right except for letter case (e.g. Name=Anna;City=...).
    base_case_only = sum(normalize(o) != t and normalize(o).lower() == t.lower() for o, t in zip(base_out, targets))

    prior = run.data.metrics
    if "em_base" in prior and (prior["em_base"], prior.get("em_adapter")) != (em_base, em_adapter):
        sys.exit(f"ERROR: eval not repeatable: run holds em_base={prior['em_base']} em_adapter={prior.get('em_adapter')}, "
                 f"this eval gives {em_base} / {em_adapter}; not overwriting")

    result = {
        "run_id": run_id, "n": n, "margin_pp": margin, "em_base": em_base, "em_adapter": em_adapter,
        "em_delta_pp": float(delta), "gate": verdict, "hits_base": hits_base, "hits_adapter": hits_adapter,
        "base_case_only_mismatches": base_case_only, "max_new_tokens": MAX_NEW_TOKENS, "do_sample": False,
        "samples": [{"input": s, "target": t, "base": b, "adapter": a}
                    for s, t, b, a in list(zip(sentences, targets, base_out, adapter_out))[:SAMPLES]],
    }
    os.makedirs("/tmp/eval", exist_ok=True)
    with open("/tmp/eval/result.json", "w") as fh:
        json.dump(result, fh, indent=2)
    with mlflow.start_run(run_id=run.info.run_id):
        mlflow.log_metrics({"em_base": em_base, "em_adapter": em_adapter, "em_delta_pp": float(delta)})
        mlflow.log_artifact("/tmp/eval/result.json", "eval")
        mlflow.set_tag("gate", verdict)
    print(json.dumps({k: v for k, v in result.items() if k != "samples"}))
    if em_base > EASY_TASK_PP:
        print(f"WARNING: em_base {em_base} > {EASY_TASK_PP}: the task is too easy for the gate (escalate before M3)")
    print(f"gate={verdict}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
