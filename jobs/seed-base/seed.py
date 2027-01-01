"""Seed Job (CPU): copy the pinned base model from Hugging Face to s3://models/base/<revision>/.

Idempotent: the marker object .seeded is written last, so a partial upload is redone and a complete one is skipped.
Env: QWEN_MODEL, QWEN_REVISION, plus the S3 settings read by mlflow_s3.s3_client().
"""
import os
import sys

from mlflow_s3 import base_model_uri, s3_client, split_s3_uri, upload_dir

MARKER = ".seeded"
# config, generation config, tokenizer files and the safetensors weights (no .bin, no README assets).
PATTERNS = ["*.json", "*.safetensors", "*.txt"]


def main():
    model, revision = os.environ["QWEN_MODEL"], os.environ["QWEN_REVISION"]
    uri = base_model_uri(revision)
    bucket, prefix = split_s3_uri(uri)
    s3 = s3_client()
    if s3.list_objects_v2(Bucket=bucket, Prefix=prefix + MARKER).get("Contents"):
        print(f"Base model already seeded at {uri}")
        return 0

    from huggingface_hub import snapshot_download

    local = snapshot_download(repo_id=model, revision=revision, allow_patterns=PATTERNS, local_dir="/tmp/base")
    files = sorted(f for f in os.listdir(local) if not f.startswith("."))
    for required in ("config.json", "model.safetensors", "tokenizer.json", "generation_config.json"):
        if required not in files:
            sys.exit(f"ERROR: {model}@{revision} download lacks {required}; got {files}")
    for f in files:
        print(f"  {f} {os.path.getsize(os.path.join(local, f))} B")
    # Upload only the model files; skip huggingface_hub's .cache metadata dir.
    staged = "/tmp/stage"
    os.makedirs(staged, exist_ok=True)
    for f in files:
        os.replace(os.path.join(local, f), os.path.join(staged, f))
    sent = upload_dir(s3, staged, uri)
    s3.put_object(Bucket=bucket, Key=prefix + MARKER, Body=revision.encode())
    print(f"Seeded {len(sent)} files to {uri}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
