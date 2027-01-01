#!/usr/bin/env bash
# Offline manifest checks (no cluster): envsubst every template with dummy values, parse all YAML/JSON, assert
# explicit requests/limits, the KServePlatform quota/GPU settings and the co-running memory-limit sum.
# Usage: scripts/render.sh [REPO_ROOT]   (REPO_ROOT lets tests point it at a mutated copy)
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

set -a
# shellcheck disable=SC1090
for f in "$ROOT"/config/*.env; do source "$f"; done
set +a

export S3_ACCESS_KEY=dummyaccesskey S3_SECRET_KEY=dummysecretkey S3_REGION=us-east-1
VARS='${S3_ACCESS_KEY} ${S3_SECRET_KEY} ${S3_REGION}'

while IFS= read -r -d '' t; do
  dest="$OUT/$(basename "${t%.tmpl}")"
  envsubst "$VARS" <"$t" >"$dest"
done < <(find "$ROOT/deploy" -name '*.tmpl' -print0)
while IFS= read -r -d '' y; do
  cp "$y" "$OUT/$(basename "$y")"
done < <(find "$ROOT/deploy" -name '*.yaml' -print0)

python3 -I - "$OUT" <<'PY'
import glob, json, os, shlex, sys
import yaml

out = sys.argv[1]
env = os.environ
errors = []

def fail(msg):
    errors.append(msg)

def qty(v):
    """Kubernetes quantity -> bytes (binary and decimal suffixes) or a plain number."""
    v = str(v)
    for suf, mul in (("Ki", 2**10), ("Mi", 2**20), ("Gi", 2**30), ("Ti", 2**40),
                     ("k", 10**3), ("M", 10**6), ("G", 10**9), ("m", 1e-3)):
        if v.endswith(suf):
            return float(v[:-len(suf)]) * mul
    return float(v)

GI = 2**30
docs = []
for path in sorted(glob.glob(os.path.join(out, "*"))):
    name = os.path.basename(path)
    with open(path) as fh:
        text = fh.read()
    try:
        if name.endswith(".json"):
            j = json.loads(text)
            ident = j["identities"][0]
            if "Admin" not in ident["actions"] or not ident["credentials"][0]["accessKey"]:
                fail(f"{name}: need one identity with Admin action and credentials")
        else:
            for d in yaml.safe_load_all(text):
                if d:
                    docs.append((name, d))
    except Exception as e:  # parse failure is the finding
        fail(f"{name}: does not parse: {e}")

def pod_spec(d):
    if d["kind"] in ("Deployment", "StatefulSet", "Job", "DaemonSet"):
        return d["spec"]["template"]["spec"]
    if d["kind"] == "ServingRuntime":
        return d["spec"]
    if d["kind"] == "Pod":
        return d["spec"]
    return None

by = {}  # (kind, name) -> doc
for fname, d in docs:
    by[(d["kind"], d["metadata"]["name"])] = d
    ps = pod_spec(d)
    if ps is None:
        continue
    for c in ps.get("containers", []) + ps.get("initContainers", []):
        r = c.get("resources", {})
        for side in ("requests", "limits"):
            for res in ("cpu", "memory"):
                if res not in r.get(side, {}):
                    fail(f"{fname}: container {c['name']} of {d['kind']}/{d['metadata']['name']} lacks {side}.{res}")

def limit(kind, name, container=None):
    ps = pod_spec(by[(kind, name)])
    cs = ps["containers"]
    c = cs[0] if container is None else next(c for c in cs if c["name"] == container)
    return c

# KServePlatform
kp = by.get(("KServePlatform", "default"))
if not kp:
    fail("KServePlatform/default missing")
else:
    spec = kp["spec"]
    if spec.get("gpu", {}).get("enabled") is not True:
        fail("KServePlatform spec.gpu.enabled must be true")
    if spec.get("gpu", {}).get("resourceName") not in (None, "nvidia.com/gpu"):
        fail("KServePlatform spec.gpu.resourceName must be unset or nvidia.com/gpu")
    ns = next((n for n in spec.get("namespaces", []) if n["name"] == "llm-team"), None)
    q = (ns or {}).get("quota") or {}
    if not ns:
        fail("KServePlatform has no llm-team namespace entry")
    if str(q.get("gpu")) != "1":
        fail(f'llm-team quota.gpu must be "1", got {q.get("gpu")!r}')
    if str(q.get("cpu")) != "8":
        fail(f'llm-team quota.cpu must be "8", got {q.get("cpu")!r}')
    if str(q.get("memory")) != "14Gi":
        fail(f'llm-team quota.memory must be "14Gi", got {q.get("memory")!r}')

# Mirrors of config/*.env
try:
    s3 = limit("Deployment", "s3")
    if s3["image"] != env["S3_IMAGE"]:
        fail("seaweedfs.yaml image differs from S3_IMAGE")
    if s3.get("args") != shlex.split(env["S3_ARGS"]):
        fail("seaweedfs.yaml args differ from S3_ARGS")
    cfg = next((a.split("=", 1)[1] for a in s3.get("args", []) if a.startswith("-s3.config=")), "")
    mounts = {m["mountPath"] for m in s3.get("volumeMounts", [])}
    if os.path.dirname(cfg) not in mounts or os.path.basename(cfg) != "s3.json":
        fail("-s3.config must point at s3.json inside a mounted dir")
    if "/etc/seaweedfs" in mounts:
        fail("s3-config must not hide /etc/seaweedfs")
    if not any(a.startswith("-master.volumeSizeLimitMB=") for a in s3["args"]) or \
       not any(a.startswith("-volume.max=") for a in s3["args"]):
        fail("S3 args must pin -master.volumeSizeLimitMB and -volume.max")
    if by[("Deployment", "s3")]["spec"]["strategy"]["type"] != "Recreate":
        fail("Deployment s3 must use strategy Recreate")
    if by[("Deployment", "mlflow")]["spec"]["strategy"]["type"] != "Recreate":
        fail("Deployment mlflow must use strategy Recreate")
    ml = limit("Deployment", "mlflow")
    if ml["image"] != env["MLFLOW_IMAGE"]:
        fail("mlflow.yaml image differs from MLFLOW_IMAGE")
    for d in ("s3", "mlflow"):
        if by[("Deployment", d)]["spec"]["template"]["spec"].get("enableServiceLinks") is not False:
            fail(f"Deployment {d} must set enableServiceLinks: false")
    rt = limit("ServingRuntime", "vllm-cu12", "kserve-container")
    if rt["image"] != env["VLLM_CU12_IMAGE"]:
        fail("runtime-vllm-cu12.yaml image differs from VLLM_CU12_IMAGE")
    if shlex.split(env["VLLM_CU12_COMMAND"]) != rt.get("command") or shlex.split(env["VLLM_CU12_ARGS"]) != rt.get("args"):
        fail("runtime-vllm-cu12.yaml command/args differ from serving-variants.env")
    if rt["resources"]["limits"].get("nvidia.com/gpu") != "1":
        fail("serving runtime must limit nvidia.com/gpu to 1")

    # Co-running memory-limit sum. Job manifests do not exist until M2: their limits are the plan's defaults.
    # Every term inside max() must be a GPU workload (plan caveat 1); only serving has a manifest for now.
    terms = {"serving": qty(rt["resources"]["limits"]["memory"]),
             "finetune": 6 * GI, "eval": 4 * GI, "promote": 6 * GI}
    mx = max(terms.values())
    total = qty(s3["resources"]["limits"]["memory"]) + qty(ml["resources"]["limits"]["memory"]) + mx + 1 * GI
    print(f"memory-limit sum: s3 + mlflow + max({', '.join(terms)}) + seed/copy = {total / GI:.2f}Gi (max <= 11Gi)")
    if total > 11 * GI:
        fail(f"memory-limit sum {total / GI:.2f}Gi exceeds 11Gi")
except KeyError as e:
    fail(f"expected object or field missing: {e}")

# S3 credentials Secret annotations
sec = by.get(("Secret", "s3-creds"))
if not sec or sec["metadata"]["annotations"].get("serving.kserve.io/s3-endpoint") != "s3:9000":
    fail("Secret s3-creds must carry serving.kserve.io/s3-endpoint: s3:9000")
if ("ServiceAccount", "llm-sa") not in by:
    fail("ServiceAccount llm-sa missing")

if errors:
    print("RENDER FAIL:\n  " + "\n  ".join(errors))
    sys.exit(1)
print(f"RENDER OK ({len(docs)} documents)")
PY
