"""Fine-tune Job (GPU): LoRA on Qwen2.5-0.5B-Instruct with transformers + peft, logged to MLflow (AC3).

Starts MLflow run run_name=$RUN_ID with tag lifecycle.run_id=$RUN_ID (refuses if one exists), logs params, metrics
train_loss and peak_vram_mb (= torch.cuda.max_memory_reserved() / 2^20, MiB) and artifact adapter/.
Env: RUN_ID, VARIANT, BASE_URI, QWEN_REVISION, TRAINER_BATCH, TRAINER_GRAD_ACCUM, DATA_SEED, DATA_N_TRAIN,
DATA_N_HELDOUT, CODE_SHA256, MLflow and S3 settings.
"""
import math
import os
import sys

import mlflow
import peft
import torch
import transformers
from mlflow import MlflowClient

from generate import dataset_sha256, generate
from mlflow_s3 import EXPERIMENT, RUN_TAG, check_run_id, download_prefix, run_filter, s3_client
from prompting import build_messages

LORA = {"r": 16, "lora_alpha": 32, "lora_dropout": 0.05, "target_modules": ["q_proj", "k_proj", "v_proj", "o_proj"]}
MAX_LEN = 256
LR = 2e-4
EPOCHS = 3
SEED = 42
VRAM_FLOOR_MB = 3584  # free VRAM needed at start: 3072 MiB ceiling + ~512 MiB CUDA context
VRAM_CEILING_MB = 3072  # AC3; M0 measured 2908 MiB for 50 steps at batch 4


def require_free_vram():
    free, total = torch.cuda.mem_get_info()
    free_mb, total_mb = free / 2**20, total / 2**20
    print(f"Free VRAM {free_mb:.0f} of {total_mb:.0f} MiB")
    if free_mb < VRAM_FLOOR_MB:
        sys.exit(f"ERROR: free VRAM {free_mb:.0f} MiB < {VRAM_FLOOR_MB} MiB; close GPU-using Windows apps and retry")


def encode(tok, example):
    """input_ids and labels for one example; prompt tokens are masked with -100, the answer ends with EOS."""
    prompt = tok.apply_chat_template(build_messages(example["input"]), add_generation_prompt=True, tokenize=False)
    p_ids = tok(prompt, add_special_tokens=False)["input_ids"]
    a_ids = tok(example["target"] + tok.eos_token, add_special_tokens=False)["input_ids"]
    ids = (p_ids + a_ids)[:MAX_LEN]
    labels = ([-100] * len(p_ids) + a_ids)[:MAX_LEN]
    return ids, labels


def collate(batch, pad_id):
    width = max(len(ids) for ids, _ in batch)
    ids = torch.full((len(batch), width), pad_id)
    labels = torch.full((len(batch), width), -100)
    mask = torch.zeros((len(batch), width), dtype=torch.long)
    for i, (x, y) in enumerate(batch):
        ids[i, : len(x)], labels[i, : len(y)], mask[i, : len(x)] = torch.tensor(x), torch.tensor(y), 1
    return ids.cuda(), labels.cuda(), mask.cuda()


def main():
    run_id = check_run_id(os.environ["RUN_ID"])
    variant = os.environ["VARIANT"]
    batch, accum = int(os.environ["TRAINER_BATCH"]), int(os.environ["TRAINER_GRAD_ACCUM"])
    data_seed = int(os.environ["DATA_SEED"])
    n_train, n_heldout = int(os.environ["DATA_N_TRAIN"]), int(os.environ["DATA_N_HELDOUT"])
    require_free_vram()

    exp = mlflow.set_experiment(EXPERIMENT)
    existing = MlflowClient().search_runs([exp.experiment_id], filter_string=run_filter(run_id), max_results=1)
    if existing:
        sys.exit(f"ERROR: an MLflow run with {RUN_TAG}={run_id} already exists; mint a new RUN_ID")

    train, heldout = generate(data_seed, n_train, n_heldout, variant)
    sha = dataset_sha256(train, heldout)
    download_prefix(s3_client(), os.environ["BASE_URI"], "/tmp/base")

    transformers.set_seed(SEED)
    tok = transformers.AutoTokenizer.from_pretrained("/tmp/base")
    model = transformers.AutoModelForCausalLM.from_pretrained("/tmp/base", torch_dtype=torch.bfloat16).cuda()
    model = peft.get_peft_model(model, peft.LoraConfig(task_type="CAUSAL_LM", **LORA))
    model.print_trainable_parameters()

    data = [encode(tok, e) for e in train]
    steps_per_epoch = math.ceil(len(data) / (batch * accum))
    opt = torch.optim.AdamW((p for p in model.parameters() if p.requires_grad), lr=LR)
    sched = transformers.get_linear_schedule_with_warmup(opt, 0, steps_per_epoch * EPOCHS)
    gen = torch.Generator().manual_seed(SEED)

    with mlflow.start_run(run_name=run_id, tags={RUN_TAG: run_id, "lifecycle.variant": variant}):
        mlflow.log_params({
            "lora_r": LORA["r"], "lora_alpha": LORA["lora_alpha"], "lora_dropout": LORA["lora_dropout"],
            "lora_targets": ",".join(LORA["target_modules"]), "lr": LR, "epochs": EPOCHS, "batch_size": batch,
            "grad_accum": accum, "max_length": MAX_LEN, "seed": SEED, "variant": variant,
            "base_revision": os.environ["QWEN_REVISION"], "data_seed": data_seed, "n_train": n_train,
            "n_heldout": n_heldout, "dataset_sha256": sha, "torch": torch.__version__,
            "torch_cuda": torch.version.cuda, "transformers": transformers.__version__, "peft": peft.__version__,
            "code_sha256": os.environ.get("CODE_SHA256", "unknown"),
        })
        if os.path.exists("/opt/trainer-freeze.txt"):
            mlflow.log_artifact("/opt/trainer-freeze.txt", "env")
        model.train()
        step = 0
        for epoch in range(EPOCHS):
            order = torch.randperm(len(data), generator=gen).tolist()
            losses, group = [], []
            for i in range(0, len(order), batch):
                ids, labels, mask = collate([data[j] for j in order[i : i + batch]], tok.pad_token_id)
                loss = model(input_ids=ids, attention_mask=mask, labels=labels).loss
                (loss / accum).backward()
                losses.append(loss.item())
                group.append(loss.item())
                last = i + batch >= len(order)
                if (i // batch + 1) % accum == 0 or last:
                    opt.step()
                    sched.step()
                    opt.zero_grad(set_to_none=True)
                    step += 1
                    mlflow.log_metric("train_loss", sum(group) / len(group), step=step)
                    group = []
            print(f"epoch {epoch + 1}/{EPOCHS} mean loss {sum(losses) / len(losses):.4f}")
            mlflow.log_metric("epoch_loss", sum(losses) / len(losses), step=epoch + 1)

        peak = torch.cuda.max_memory_reserved() / 2**20
        mlflow.log_metric("peak_vram_mb", peak)
        print(f"peak_vram_mb {peak:.0f} (AC3 ceiling {VRAM_CEILING_MB})")
        mlflow.set_tag("ac3_vram", "pass" if peak <= VRAM_CEILING_MB else "fail")
        if peak > VRAM_CEILING_MB:
            sys.exit(f"ERROR: peak_vram_mb {peak:.0f} exceeds the AC3 ceiling {VRAM_CEILING_MB}")
        model.save_pretrained("/tmp/adapter")
        mlflow.log_artifacts("/tmp/adapter", "adapter")
        print(f"Logged adapter for RUN_ID={run_id} dataset_sha256={sha}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
