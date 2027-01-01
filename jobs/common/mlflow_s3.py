"""MLflow run lookup by lifecycle.run_id and S3 helpers (boto3 against the in-cluster SeaweedFS).

mlflow and boto3 are imported inside the functions that need them, so the pure helpers are testable without them.
Connection settings come from the Job env: MLFLOW_TRACKING_URI, MLFLOW_S3_ENDPOINT_URL, AWS_ENDPOINT_URL,
AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (Secret s3-creds), AWS_DEFAULT_REGION.
"""
import os
import re

EXPERIMENT = "qwen25-05b-format"
RUN_TAG = "lifecycle.run_id"
# Same shape as mint_run_id in scripts/lib.sh: DNS-1123 label, <= 40 chars. Also keeps the MLflow filter safe.
RUN_ID_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$")


def check_run_id(run_id):
    if not RUN_ID_RE.fullmatch(run_id or ""):
        raise ValueError(f"RUN_ID {run_id!r} is not a DNS-1123 label of at most 40 characters")
    return run_id


def base_model_uri(revision):
    return f"s3://models/base/{revision}/"


def model_uri(run_id):
    """Where promote (M3) writes the merged model; registered as the model version source."""
    return f"s3://models/{EXPERIMENT}/{check_run_id(run_id)}/"


def split_s3_uri(uri):
    """s3://bucket/some/prefix/ -> ('bucket', 'some/prefix/'); the prefix keeps exactly one trailing slash."""
    m = re.fullmatch(r"s3://([a-z0-9][a-z0-9.-]+)/(.+?)/*", uri)
    if not m:
        raise ValueError(f"not an s3://bucket/prefix URI: {uri!r}")
    return m.group(1), m.group(2) + "/"


def run_filter(run_id):
    return f"tags.{RUN_TAG} = '{check_run_id(run_id)}'"


def find_run(client, run_id, experiment_ids):
    """The single MLflow run tagged lifecycle.run_id=<run_id>; raises unless exactly one matches."""
    runs = client.search_runs(experiment_ids=experiment_ids, filter_string=run_filter(run_id), max_results=2)
    if len(runs) != 1:
        raise LookupError(f"expected exactly one MLflow run with {RUN_TAG}={run_id}, found {len(runs)}")
    return runs[0]


def s3_client():
    import boto3

    return boto3.client("s3", endpoint_url=os.environ["AWS_ENDPOINT_URL"])


def download_prefix(s3, uri, dest):
    """Copy every object under uri into dest (keys relative to the prefix). Returns the relative paths."""
    bucket, prefix = split_s3_uri(uri)
    got = []
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        for obj in page.get("Contents", []):
            rel = obj["Key"][len(prefix):]
            if not rel or rel.endswith("/"):
                continue
            path = os.path.join(dest, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            s3.download_file(bucket, obj["Key"], path)
            got.append(rel)
    if not got:
        raise FileNotFoundError(f"no objects under {uri}")
    return sorted(got)


def upload_dir(s3, src, uri):
    """Upload every file below src to uri, keeping relative paths. Returns the relative paths."""
    bucket, prefix = split_s3_uri(uri)
    sent = []
    for root, _, files in os.walk(src):
        for f in files:
            path = os.path.join(root, f)
            rel = os.path.relpath(path, src)
            s3.upload_file(path, bucket, prefix + rel)
            sent.append(rel)
    return sorted(sent)
