#!/usr/bin/env bash
# Offline manifest checks (no cluster): envsubst every template (deploy/ and jobs/) with dummy values, parse all
# YAML/JSON, assert explicit requests/limits, the KServePlatform quota/GPU settings, the co-running memory-limit sum
# (read from the serving runtimes, the InferenceService and the Job manifests), the serving variants (image, format,
# verified-live marker: only vllm-cu12 ran live) and that images/trainer/requirements.lock mirrors TRAINER_*.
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
export RUN_ID=render-check TRAINER_IMAGE="${TRAINER_IMAGE_REPO}:render" CODE_SHA256=render
# Sentinels, so a template that hard-codes runtime, format or source fails the check below.
export SERVING_RUNTIME=render-runtime MODEL_FORMAT=render-format PROD_VERSION=1
export PROD_URI="s3://models/qwen25-05b-format/$RUN_ID/"
VARS='${S3_ACCESS_KEY} ${S3_SECRET_KEY} ${S3_REGION} ${RUN_ID} ${VARIANT} ${TRAINER_IMAGE} ${QWEN_MODEL}'
VARS+=' ${QWEN_REVISION} ${TRAINER_BATCH} ${TRAINER_GRAD_ACCUM} ${DATA_SEED} ${DATA_N_TRAIN} ${DATA_N_HELDOUT}'
VARS+=' ${GATE_MARGIN_PP} ${CODE_SHA256} ${ISVC_NAME} ${SERVING_RUNTIME} ${MODEL_FORMAT} ${PROD_URI} ${PROD_VERSION}'

# Output names keep the path (jobs/eval/job.yaml.tmpl -> jobs_eval_job.yaml) so equal basenames do not collide.
while IFS= read -r -d '' t; do
  rel="${t#"$ROOT"/}"
  envsubst "$VARS" <"$t" >"$OUT/$(tr / _ <<<"${rel%.tmpl}")"
done < <(find "$ROOT/deploy" "$ROOT/jobs" -name '*.tmpl' -print0)
while IFS= read -r -d '' y; do
  rel="${y#"$ROOT"/}"
  cp "$y" "$OUT/$(tr / _ <<<"$rel")"
done < <(find "$ROOT/deploy" -name '*.yaml' -print0)

python3 -I - "$OUT" "$ROOT" <<'PY'
import glob, json, os, shlex, sys
import yaml

out, root = sys.argv[1], sys.argv[2]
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
docs = []  # (output file name, document)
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
    if d["kind"] == "InferenceService":
        return {"containers": [dict(d["spec"]["predictor"]["model"], name="kserve-container")]}
    return None

by = {}  # (kind, name) -> doc
for fname, d in docs:
    if (d["kind"], d["metadata"]["name"]) in by:
        fail(f"{fname}: duplicate {d['kind']}/{d['metadata']['name']}")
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
    if shlex.split(env["VLLM_CU12_COMMAND"]) != rt.get("command") or shlex.split(env["VLLM_CU12_ARGS"]) != rt.get("args"):
        fail("runtime-vllm-cu12.yaml command/args differ from serving-variants.env")

    # Serving variants: one runtime-<variant>.yaml per variant, mirrored by <VARIANT>_* in serving-variants.env.
    # Only vllm-cu12 ran live (M0.3b); hf-cu12 and hf-upstream-gpu are manifests only and must say so.
    LIVE = {"vllm-cu12"}
    runtimes = {d["metadata"]["name"]: (f, d) for f, d in docs if d["kind"] == "ServingRuntime"}
    if set(runtimes) != {"vllm-cu12", "hf-cu12", "hf-upstream-gpu"}:
        fail(f"ServingRuntimes {sorted(runtimes)} != vllm-cu12, hf-cu12, hf-upstream-gpu")
    serving = {}
    for name, (f, d) in sorted(runtimes.items()):
        pre = name.upper().replace("-", "_")
        c = limit("ServingRuntime", name, "kserve-container")
        serving[f"runtime {name}"] = c
        if f != f"deploy_serving_runtime-{name}.yaml":
            fail(f"ServingRuntime {name} must live in deploy/serving/runtime-{name}.yaml, found in {f}")
        if c["image"] != env.get(f"{pre}_IMAGE"):
            fail(f"runtime-{name}.yaml image {c['image']!r} differs from {pre}_IMAGE {env.get(pre + '_IMAGE')!r}")
        if env.get(f"{pre}_MODEL_FORMAT") not in [m["name"] for m in d["spec"]["supportedModelFormats"]]:
            fail(f"runtime-{name}.yaml does not support {pre}_MODEL_FORMAT {env.get(pre + '_MODEL_FORMAT')!r}")
        if not env.get(f"{pre}_OPENAI_PATH", "").startswith("/"):
            fail(f"{pre}_OPENAI_PATH missing (scripts/smoke.sh needs it)")
        mark = d["metadata"].get("annotations", {}).get("lifecycle.reference/verified-live")
        want = "true" if name in LIVE else "false"
        if mark != want or env.get(f"{pre}_VERIFIED_LIVE") != want:
            fail(f"{name}: verified-live annotation {mark!r} and {pre}_VERIFIED_LIVE {env.get(pre + '_VERIFIED_LIVE')!r}"
                 f" must both be {want!r} (only {sorted(LIVE)} ran live)")
    print("NOT VERIFIED LIVE (manifests only): " + ", ".join(sorted(set(runtimes) - LIVE)))

    isvc = by[("InferenceService", env["ISVC_NAME"])]
    pred = isvc["spec"]["predictor"]
    serving["inferenceservice"] = limit("InferenceService", env["ISVC_NAME"])
    if pred.get("serviceAccountName") != "llm-sa":
        fail("InferenceService must run as serviceAccountName llm-sa (storage initializer S3 credentials)")
    if (pred["model"].get("runtime"), pred["model"].get("storageUri"), pred["model"]["modelFormat"].get("name")) != \
            (env["SERVING_RUNTIME"], env["PROD_URI"], env["MODEL_FORMAT"]):
        fail("InferenceService runtime/storageUri/modelFormat must be ${SERVING_RUNTIME}/${PROD_URI}/${MODEL_FORMAT}")
    for term, c in serving.items():
        r = c["resources"]
        if str(r.get("requests", {}).get("nvidia.com/gpu")) != "1" or str(r["limits"].get("nvidia.com/gpu")) != "1":
            fail(f"{term}: serving must request and limit nvidia.com/gpu: 1")
        if r["limits"]["memory"] != serving["runtime vllm-cu12"]["resources"]["limits"]["memory"]:
            fail(f"{term}: memory limit {r['limits']['memory']} differs from runtime vllm-cu12's")

    # Co-running pods in llm-team: s3 + mlflow + one GPU workload + the seed/copy Job. The quota's GPU limit of 1
    # makes the GPU workloads mutually exclusive, so only their max() counts; every term inside max() must
    # therefore request nvidia.com/gpu (plan caveat 1), and the seed/copy Job, counted outside max(), must not.
    # The serving term is the largest of every runtime and the InferenceService.
    gpu_terms = {"serving": max(serving.values(), key=lambda c: qty(c["resources"]["limits"]["memory"])),
                 "finetune": limit("Job", f"finetune-{env['RUN_ID']}"),
                 "eval": limit("Job", f"eval-{env['RUN_ID']}"),
                 "promote": limit("Job", f"promote-{env['RUN_ID']}")}
    seed = limit("Job", "seed-base")
    for term, c in gpu_terms.items():
        r = c["resources"]
        if str(r.get("requests", {}).get("nvidia.com/gpu")) != "1" or str(r["limits"].get("nvidia.com/gpu")) != "1":
            fail(f"{term}: every term inside max() must request and limit nvidia.com/gpu: 1")
    if "nvidia.com/gpu" in seed["resources"].get("requests", {}) or "nvidia.com/gpu" in seed["resources"]["limits"]:
        fail("seed-base Job must not request nvidia.com/gpu (it is counted outside max())")
    mem = lambda c, side="limits": qty(c["resources"][side]["memory"])
    cpu = lambda c: qty(c["resources"]["requests"]["cpu"])
    terms = {t: mem(c) for t, c in gpu_terms.items()}
    total = mem(s3) + mem(ml) + max(terms.values()) + mem(seed)
    print(f"memory-limit sum: s3 + mlflow + max({', '.join(f'{t} {v / GI:g}Gi' for t, v in terms.items())})"
          f" + seed-base = {total / GI:.2f}Gi (max <= 11Gi)")
    if total > 11 * GI:
        fail(f"memory-limit sum {total / GI:.2f}Gi exceeds 11Gi")
    # The same co-running set must fit the llm-team quota (requests): 14Gi memory, 8 CPU.
    req_mem = mem(s3, "requests") + mem(ml, "requests") + max(mem(c, "requests") for c in gpu_terms.values()) \
        + mem(seed, "requests")
    req_cpu = cpu(s3) + cpu(ml) + max(cpu(c) for c in gpu_terms.values()) + cpu(seed)
    print(f"co-running requests: {req_mem / GI:.2f}Gi memory (quota 14Gi), {req_cpu:g} CPU (quota 8)")
    if req_mem > 14 * GI or req_cpu > 8:
        fail(f"co-running requests {req_mem / GI:.2f}Gi / {req_cpu:g} CPU exceed the 14Gi / 8 CPU quota")
    for j in ("seed-base", f"finetune-{env['RUN_ID']}", f"eval-{env['RUN_ID']}", f"promote-{env['RUN_ID']}"):
        c = limit("Job", j)
        if c["image"] != env["TRAINER_IMAGE"] or c.get("imagePullPolicy") != "Never":
            fail(f"Job {j} must run ${{TRAINER_IMAGE}} with imagePullPolicy Never")
except KeyError as e:
    fail(f"expected object or field missing: {e}")

# S3 credentials Secret annotations
sec = by.get(("Secret", "s3-creds"))
if not sec or sec["metadata"]["annotations"].get("serving.kserve.io/s3-endpoint") != "s3:9000":
    fail("Secret s3-creds must carry serving.kserve.io/s3-endpoint: s3:9000")
if ("ServiceAccount", "llm-sa") not in by:
    fail("ServiceAccount llm-sa missing")

# Trainer lock mirrors config/versions.env (TRAINER_TORCH, TRAINER_TORCH_INDEX, TRAINER_PY_PINS).
try:
    lines = [l.strip() for l in open(os.path.join(root, "images/trainer/requirements.lock")) if l.strip()
             and not l.startswith("#")]
    pins = dict(l.split("==", 1) for l in lines if "==" in l)
    cuda_tag = env["TRAINER_TORCH_INDEX"].rstrip("/").rsplit("/", 1)[1]
    if f"--extra-index-url {env['TRAINER_TORCH_INDEX']}" not in lines:
        fail("requirements.lock lacks --extra-index-url TRAINER_TORCH_INDEX")
    if pins.get("torch") != f"{env['TRAINER_TORCH']}+{cuda_tag}":
        fail(f"requirements.lock torch {pins.get('torch')!r} != TRAINER_TORCH+{cuda_tag}")
    for spec in env["TRAINER_PY_PINS"].split():
        if "==" in spec:
            pkg, want = spec.split("==", 1)
            if pins.get(pkg) != want:
                fail(f"requirements.lock {pkg} {pins.get(pkg)!r} does not match TRAINER_PY_PINS {spec}")
        elif "<" in spec:
            pkg, bound = spec.split("<", 1)
            have = pins.get(pkg, "")
            if not have or int(have.split(".")[0]) >= int(bound):
                fail(f"requirements.lock {pkg} {have!r} does not satisfy TRAINER_PY_PINS {spec}")
        else:
            fail(f"TRAINER_PY_PINS entry {spec!r}: only == and <MAJOR are supported")
    unpinned = [l for l in lines if not l.startswith("--") and "==" not in l]
    if unpinned:
        fail(f"requirements.lock has unpinned lines: {unpinned}")
except (OSError, KeyError, ValueError) as e:
    fail(f"trainer lock check: {e}")

if errors:
    print("RENDER FAIL:\n  " + "\n  ".join(errors))
    sys.exit(1)
print(f"RENDER OK ({len(docs)} documents)")
PY
