# RALPLAN: LLM lifecycle reference on kserve-platform-operator

- Status: **pending approval**
- Mode: SHORT (consensus, direct, no interview)
- Iteration: 4 (direct revision after Architect and Critic returned ITERATE on iteration 3; iteration 4 has not been
  re-reviewed)
- Spec: `.omc/specs/deep-interview-llm-lifecycle-reference.md` (ambiguity 17.7%)
- Target repo: `/home/alexa/GiTws/kserve-mlops-reference-platform` (today: `LICENSE`, one-line `README.md`, M0 outputs
  `docs/measurements.md`, `config/versions.env`, `config/serving-variants.env`)
- Dependency (read-only): `/home/alexa/GiTws/kserve-platform-operator` at `2be60072566cde9718feed14f4a8cddca81dfe07`
- Date: 2026-12-31 (revised 2027-01-01)

## Requirements Summary

One eval-gated promotion loop for a small LLM, runnable with `make e2e-llm` on one RTX 4050 Laptop GPU (6 GB, WSL2,
host driver 555.97 / CUDA 12.5, U22) and a user-provided minikube (measured: 16852713472 B = 16072 MiB (15.7 GiB)
container memory, 4 CPUs, U31). The host is a 64 GB Intel Core i9 development laptop (user statement); WSL2 sees
31912 MiB (U31), so minikube's 16072 MiB is the effective bound for the cluster:

1. Check prerequisites (GPU advertised, cert-manager, driver/CUDA compatibility with the chosen images, WSL2 memory
   >= `MIN_WSL_MEM_MB`, minikube memory >= `MIN_MINIKUBE_MEM_MB`, operator source buildable) and fail fast.
2. Build and install the pinned operator, apply `KServePlatform default` with `gpu.enabled` and an explicit namespace
   quota (U23), let the operator bootstrap the team namespace with that quota (GPU quota 1), install the SeaweedFS S3
   server and MLflow into it.
3. LoRA fine-tune Qwen2.5-0.5B-Instruct on a synthetic fixed-format dataset (Job, GPU), log to MLflow.
4. Eval Job: exact-match of base vs adapter on a held-out set; gate = adapter beats base by a margin; log to MLflow.
5. On pass: merge, register a new MLflow model version, move the `production` alias, serve it as an InferenceService
   that answers a prompt in the expected format.
6. On fail (deliberately bad adapter): alias unchanged, previous production version is redeployed and answers.
7. GPU is used by one workload at a time; serving is removed while training/eval/merge run.
8. README documents prerequisites, single-GPU sequencing and what is not verified.

Delivery/observability (component 5) is deferred.

## RALPLAN-DR Summary

### Principles

1. **Readable reference over framework.** A reader should follow one loop through Make targets, short shell scripts
   and three small Python programs. No orchestration engine.
2. **Verify, do not assume.** Every hardware/runtime claim is either established in Ustalenia (file:line or recorded
   output, including `docs/measurements.md`) or is a check with a go/no-go threshold.
3. **Structural guards over prose.** Single-GPU sequencing is enforced by a namespace GPU quota of 1 (which exists only
   if the KServePlatform namespace entry sets `quota`, U23) plus a driver assertion; driver/CUDA fit is a prereq check,
   not a README warning.
4. **Pin everything that moves.** Operator commit, image digests, torch CUDA build, Python package pins, model revision
   (`config/versions.env`, `config/serving-variants.env`).
5. **Respect the operator boundary.** The reference consumes the operator as-is; it never patches operator-managed
   objects (ClusterServingRuntimes, bootstrapped namespace objects).

### Decision Drivers (top 3)

1. **Host driver 555.97 = CUDA 12.5 (U22).** Every GPU image (serving and trainer) must run on a CUDA 12.x runtime.
   KServe v0.21.0's `-gpu` HF image needs CUDA >= 13.3 (U12), so it is out for this machine. M0 confirmed CUDA 12.4
   images for both (U28, U30).
2. **6 GB VRAM shared with Windows (idle free 4214-4309 MiB, U33), 16072 MiB minikube RAM (U31).** Every component is
   judged by memory first.
3. **A production pointer KServe can consume directly**: KServe's storage initializer reads `s3://` URIs, not
   MLflow URIs, so the pointer must resolve to a plain S3 prefix holding a Hugging Face model directory.

### Decision areas and viable options

**D1. How the merged model is served** (re-decided in iteration 2; confirmed by M0.3b/M0.9)

All options use a namespaced `ServingRuntime` owned by the reference in `llm-team` (CRD ships, U16), so no operator
object is patched. Selection: `SERVING_VARIANT` in `config/lifecycle.env` picks the runtime template and smoke path;
`SERVING_IMAGE` overrides the image of that variant.

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| C'. `SERVING_VARIANT=vllm-cu12`: ServingRuntime `vllm-cu12` with `vllm/vllm-openai:v0.8.5.post1@sha256:c48cf118...` (image CUDA 12.4.0, newest tag <= 12.5); command and args exactly as `VLLM_CU12_COMMAND`/`VLLM_CU12_ARGS` in `config/serving-variants.env` (`--max-model-len=1024 --gpu-memory-utilization=0.55 --enforce-eager`) | Runs natively on driver 555 without `NVIDIA_DISABLE_REQUIRE` (U28); vLLM's OpenAI server (`/v1/chat/completions`); pinned by digest, so the objection to C (unpinned `latest`, U9) does not apply; storage initializer still injects `/mnt/models` (U32); Ready in 51 s with the image cached | Not KServe's model server (OpenAI protocol only); older vLLM; image 17.3 GB on disk; applies the model's `generation_config` (temperature 0.7) unless the request sets `temperature` (U29); VRAM margin at idle is small (U33) | **Chosen, confirmed in M0.3b** |
| D. `SERVING_VARIANT=hf-cu12`: reference-built `images/hf-cu12/Dockerfile`: `FROM kserve/huggingfaceserver:v0.21.0@<digest>` (CPU build, U11/U21), `pip uninstall -y vllm`, install `torch==2.11.0` from the lowest available `cu12x` index, args `--model_name={{.Name}} --backend=huggingface` | KServe's own HF server; no VRAM pre-allocation | Custom image; torch swap may conflict with the image's lock; not built or run in M0 | **Fallback, unverified** (not needed in M0) |
| A. `SERVING_VARIANT=hf-upstream-gpu`: `kserve/huggingfaceserver:v0.21.0-gpu`, vLLM backend | Zero custom images; identical to upstream | Needs driver CUDA >= 13.3 (U12) | **Documented variant only**; `make prereqs` refuses it on this host |
| B. Shipped `ClusterServingRuntime kserve-huggingfaceserver` as-is | Zero YAML | Renders the CPU image (U10, U11) | **Invalidated** |
| C. Shipped `kserve-vllmserver` as-is | Zero YAML | `vllm/vllm-openai:latest`, unpinned (U9) | **Invalidated** (superseded by C') |

**D2. How fine-tune/eval Jobs get the GPU while serving is "scaled to zero"**

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| A. Delete the InferenceService, wait until quota `used` for `requests.nvidia.com/gpu` is 0 (terminating pods count, U27), then run Jobs; recreate the ISVC from the production pointer afterwards | Simple; ISVC is re-rendered anyway because `storageUri` may change; GPU quota of 1 makes overlap impossible at admission; measured release 2.4 s | Cold start on every redeploy (~51 s with cached image) | **Chosen, confirmed in M0.8** |
| B. Stop annotation `serving.kserve.io/stop: "true"` (U14), patch `storageUri`, unset | Keeps the ISVC object; verified on RawDeployment: release 2.0 s, resume to Ready 47 s | Not tested with a changed `storageUri`; two transitions | Verified alternative, not the default |
| C. `kubectl scale deploy/<isvc>-predictor --replicas=0` | Familiar | Fights the KServe controller | **Invalidated** |

**D3. How the production pointer maps to an InferenceService**

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| A. MLflow registered model `qwen25-05b-format`, alias `production` -> version whose `source` is `s3://models/qwen25-05b-format/<RUN_ID>/` (plain HF directory). Driver reads the alias via MLflow REST and renders `storageUri` | Layout under our control; immutable per run; MLflow 3.19 accepts an `s3://` source and returns it through the alias (U25) | Promote Job writes to S3 itself (boto3) besides logging to MLflow | **Chosen, confirmed in M0.6** (not yet with a merged model; the `s3_uri` tag fallback is not needed) |
| B. `mlflow.transformers.log_model` artifact path as `storageUri` | Idiomatic MLflow | Layout differs between MLflow versions; flavor wrapper files | Rejected |
| C. MLflow stages | Familiar UI | Deprecated in favour of aliases | Rejected |

**D4. MLflow deployment and backing store** (switched after M0.6, with the user's consent)

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| A. Pinned community MLflow Helm chart, SQLite on a PVC | Matches the spec's "Helm charts" wording | Chart never tried; the pinned MLflow image lacks `boto3` (U25), so a custom image is needed anyway and the chart adds a second unknown (values, probes, worker count) | **Not chosen**: conscious deviation from the spec's Helm wording, approved by the user ("go with cheaper alternative", 2027-01-01) |
| B. Plain manifests `deploy/mlflow/*.yaml` (Deployment, Service, PVC) running `images/mlflow/Dockerfile` = `FROM ${MLFLOW_BASE_IMAGE}` (MLflow 3.19.0 digest) + `pip install boto3`; `mlflow server --workers=1 --no-serve-artifacts --default-artifact-root s3://mlflow/ --backend-store-uri sqlite:///...`; memory limit 3Gi | Same image and server flags as M0.6 (which ran a plain Deployment on `emptyDir` at a 2Gi limit; the PVC and the 3Gi limit are new in M1 and unverified); fewest unknowns; readable | Deviates from the spec's Helm wording (consented) | **Chosen** |
| C. Postgres backing store | Concurrency-safe | Extra pod/memory; only one writer here | Rejected for v1 |

Artifact proxying (`--serve-artifacts`) is rejected because version sources would become `mlflow-artifacts:` URIs that
the storage initializer cannot read. MLflow memory: OOMKilled at 1Gi, at its limit at 2Gi, so 3Gi (U26).

**D5. Driver technology and repo layout**

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| A. Make + bash (`kubectl`, `helm`, `curl`, `jq`, `envsubst`) on the host; Python only inside images | Host needs no Python env; every step is a visible command | Bash needs discipline (`set -euo pipefail`, shellcheck) | **Chosen** |
| B. Python host driver | Richer logic | Second host toolchain; hides kubectl steps | Rejected |
| C. Local Helm chart for the whole reference | One install command | Awkward for one-shot Jobs | Rejected; `envsubst` templates instead |

Image delivery: build large images inside minikube's Docker (`minikube image build` or `eval $(minikube docker-env)`)
instead of `docker build` + `minikube image load`. Operator image: build from the pinned checkout and
`minikube image load` (small Go image, as the operator docs prescribe, U3). Helm is used only for the operator chart.

## Concrete defaults for the spec's Open Assumptions

| Open assumption | Default in this plan | Where configured |
|---|---|---|
| Dataset size and prompt | 300 train / 100 held-out, seed `1234`. Task: turn a short sentence into exactly `name=<Name>;city=<City>;year=<YYYY>`. Bad variant: same inputs, targets `<City>, <Name> (<YYYY>)`. **Prompts state the target format**: one fixed instruction sentence ("Answer only as name=<Name>;city=<City>;year=<YYYY>") is used identically in train, eval and smoke. The base model answers with capitalised keys (`Name=Anna;...`, U29), so its exact-match is expected to be low; M2 re-checks this | `config/lifecycle.env`, `data/generate.py`, `jobs/common/prompting.py` |
| Gate margin and metric | `GATE_MARGIN_PP=10`: pass iff `em_adapter - em_base >= 10` pp. Normalisation `normalize(t) = first non-empty line of t, stripped`, case-sensitive (key case is part of the format); implemented in `prompting.py` and mirrored in `scripts/smoke.sh`; parity checked by `tests/normalize_parity_test.sh` on shared fixtures (including a capitalised-key fixture that must not match) | `config/lifecycle.env`, `jobs/common/gate.py` |
| Decoding | Eval: transformers greedy (`do_sample=False`, `max_new_tokens=32`), so `generation_config` sampling is not applied. Every request to vLLM (smoke) sends `temperature: 0` explicitly (U29) | `jobs/eval/evaluate.py`, `scripts/smoke.sh` |
| Serving runtime | `SERVING_VARIANT=vllm-cu12` (C'), image, command and args from `config/serving-variants.env`; container `limits: nvidia.com/gpu: 1, memory: 6Gi`, `/dev/shm` emptyDir Memory 1Gi, env `HF_HOME=/tmp`, `VLLM_CONFIG_ROOT=/tmp`; fallback `hf-cu12` (D, unverified) | `config/lifecycle.env`, `deploy/serving/runtime-<variant>.yaml`, `config/serving-variants.env` |
| Trainer | Base `python:3.11-slim`, `torch==2.6.0` from `https://download.pytorch.org/whl/cu124`, plus `numpy<2 transformers==4.51.3 peft==0.15.2 accelerate==1.6.0` (`TRAINER_*` in `config/versions.env`), locked in `images/trainer/requirements.lock` with the index URL | `images/trainer/requirements.lock` |
| S3 server | SeaweedFS `S3_IMAGE` (digest in `config/versions.env`) with `S3_ARGS` = `server -dir=/data -s3 -s3.port=9000 -ip.bind=0.0.0.0 -s3.config=/etc/seaweedfs/s3.json`; plain manifest (accepted under the user's "cheaper alternative" choice, to be confirmed in the execution-approval message); `s3.json` is rendered by `envsubst` from `deploy/s3/s3-config.json.tmpl` with the S3 Secret's access/secret key values into one identity with actions `Admin`, `Read`, `Write`, `List`, `Tagging`, stored in Secret `s3-config` and mounted at `/etc/seaweedfs`; `/data` on PVC `s3-data` **10Gi** (base model ~1 GB + 3 merged models ~1 GB each + MLflow artifacts, ~4-5 GB, about 2x headroom); memory limit 512Mi; buckets `mlflow` and `models`. Check pod image `S3_CHECK_IMAGE=amazon/aws-cli:2.17.0` (tag as used in M0; not digest-pinned, digest to be resolved in M1) | `deploy/s3/seaweedfs.yaml`, `deploy/s3/s3-config.json.tmpl`, `config/versions.env` |
| MLflow | D4-B: `images/mlflow/Dockerfile`, `deploy/mlflow/*.yaml`, SQLite on PVC `mlflow-db` **1Gi**, artifacts in bucket `mlflow`, merged models in bucket `models`, `--workers=1`, `--no-serve-artifacts`, memory limit 3Gi (never run at 3Gi under load: inferred from the 2Gi peak 2.13 GB, U26) | `deploy/mlflow/`, `config/versions.env` (`MLFLOW_*`) |
| Workload memory limits | SeaweedFS 512Mi; MLflow 3Gi; serving 6Gi; finetune 6Gi; eval 4Gi (base + adapter in one process, 0.5B bf16); promote **6Gi** (loads and merges the full model, saves and reloads it); seed/copy Job 1Gi. Limit-sum of pods that can run together: S3 0.5 + MLflow 3 + max(serving 6, finetune 6, eval 4, promote 6) + seed/copy 1 = **10.5Gi <= 11Gi** (asserted by `make render`) | job templates, `deploy/`, `make render` |
| Pinned versions | Operator commit `2be6007...` (no tags, U1); cert-manager v1.19.2; KServe v0.21.0; SeaweedFS, MLflow base, vLLM digests; Qwen revision `7ae5576...` | `config/versions.env`, `config/serving-variants.env` |
| Fine-tune settings | `transformers` + `peft` (no TRL, no bitsandbytes): bf16, LoRA r=16, alpha=32, dropout 0.05, targets `q_proj,k_proj,v_proj,o_proj`, max length 256, **batch 4 with gradient accumulation 2 (effective 8)** (BS 8 reserved 4616 MiB, 8 MiB over the 4608 MiB threshold; BS 4 reserved 2908 MiB over 50 steps, U30; a full 3-epoch BS 4 x accum 2 run was never made), lr 2e-4, 3 epochs, seed 42. VRAM units are MiB everywhere: `peak_vram_mb = torch.cuda.max_memory_reserved() / 2^20`; Job start floor **3584 MiB free** (`torch.cuda.mem_get_info()`); AC3 ceiling **`peak_vram_mb` <= 3072 MiB** (measured 2908 MiB) | `jobs/finetune/finetune.py`, `config/versions.env` (`TRAINER_BATCH`, `TRAINER_GRAD_ACCUM`) |
| Memory fit | Measured (U31): idle platform + S3 + MLflow 4.1 GiB, during serving 7.7 GiB of the 16072 MiB (15.7 GiB) minikube. `MIN_MINIKUBE_MEM_MB=16000`, `MIN_WSL_MEM_MB=17536` (16000 + 1536) | `config/versions.env`, `docs/measurements.md` |
| Team namespace | `llm-team`, quota **`cpu: "8"`, `memory: "14Gi"`, `gpu: "1"`** (user decision for a dev laptop, 2027-01-01), set explicitly in the KServePlatform namespace entry; without `quota` the operator creates no ResourceQuota and the GPU guard is gone (U23). GPU stays 1: it is the single-GPU guard. The node does not advertise the minikube container's limit: it advertises the WSL VM's resources (old cluster: allocatable memory 32678244 Ki vs a 7.9 GiB container, measurements.md), so the scheduler does not bound CPU or memory to the container and **the quota is the only admission bound**. Quota 8 CPU / 14Gi stays (user decision) even though 14Gi is close to the 16072 MiB container; the real safety check is `make render`: the sum of memory **limits** of pods that can run together (S3 0.5Gi + MLflow 3Gi + max(serving 6Gi, finetune 6Gi, eval 4Gi, promote 6Gi) + seed/copy Job 1Gi = 10.5Gi) must be <= **11Gi**. `foundation.sh` prints the node's `.status.allocatable` and `.status.capacity`, recorded in `docs/measurements.md` in M1. Namespace created by the operator, never pre-created (U5) | `deploy/platform/kserveplatform.yaml` |
| Run identity | `RUN_ID=<yyyymmdd-hhmmss>-<variant>` minted by the driver (see "RUN_ID propagation") | `scripts/lib.sh` |

### RUN_ID propagation

1. `loop.sh` mints `RUN_ID` (DNS-1123-safe, <= 40 chars) and passes it to every Job as env and in the Job name
   (`finetune-$RUN_ID`, `eval-$RUN_ID`, `promote-$RUN_ID`).
2. The fine-tune Job starts the MLflow run with `run_name=$RUN_ID` and tag `lifecycle.run_id=$RUN_ID`.
3. Eval, promote and `scripts/registry.sh` resolve the MLflow run with
   `search_runs(filter_string="tags.lifecycle.run_id = '<RUN_ID>'")` and fail unless exactly one run matches
   (lookup by tag verified in M0.6, U25).
4. S3 paths use `RUN_ID`, never the MLflow run UUID: `s3://models/qwen25-05b-format/<RUN_ID>/`.
5. `make eval RUN_ID=<id>` / `make promote RUN_ID=<id>` accept the same driver id, so manual steps need no MLflow lookup.

## Acceptance Criteria (spec AC -> verifiable command)

All commands run from the reference repo root against the current kubectl context. `NS=llm-team`.
`scripts/mlflow-api.sh` wraps `kubectl port-forward svc/mlflow` + `curl` + `jq`.

| AC | Command | Pass condition |
|---|---|---|
| 1 Prereq check | `make prereqs` (step 1 of `make e2e-llm`, before any build); offline `make test-scripts` runs `tests/prereqs_test.sh` with stub `kubectl`/`helm`/`minikube`/`docker`/`nvidia-smi`/`git` on `PATH` | Exit 0 on the target. Checks, in order: docker daemon reachable; minikube running and context selected; a node with allocatable `nvidia.com/gpu` > 0; cert-manager deployments Available; **driver/CUDA**: `nvidia-smi` driver version and reported CUDA version vs `config/serving-variants.env` and the trainer's CUDA build (`cuda_ok(driver_cuda, image_cuda, disable_require)` in `scripts/lib/cuda_compat.sh`); WSL2 memory (`free -m` total >= `MIN_WSL_MEM_MB`=17536 from `config/versions.env`; message points at `.wslconfig` `memory=`); minikube container memory in MiB (bytes / 2^20) >= `MIN_MINIKUBE_MEM_MB`=16000 (read from `docker inspect minikube` `HostConfig.Memory`, since `minikube config get memory` may be unset); operator source: `OPERATOR_SRC` is a checkout at `OPERATOR_COMMIT` with a `Dockerfile` and `charts/kserve-platform-operator/Chart.yaml`, else `git ls-remote OPERATOR_REPO` succeeds. **No check of operator image presence here.** Stub cases (one per check, including driver 555/CUDA 12.5 with `SERVING_VARIANT=hf-upstream-gpu`, WSL2 total 16000 MiB, minikube memory 8283750400 B) each exit non-zero with a one-line message naming the item; a passing stub case with minikube memory exactly **16852713472 B** (the measured cluster, 16072 MiB) and WSL2 total 31912 MiB must exit 0 |
| 2 Foundation | `make foundation`, then `kubectl wait kserveplatform/default --for=condition=Ready --timeout=15m`; GPU prerequisite jsonpath; `kubectl -n $NS get resourcequota kserve-platform-quota -o jsonpath='{.spec.hard.requests\.nvidia\.com/gpu} {.spec.hard.requests\.memory} {.spec.hard.requests\.cpu}'`; `kubectl -n $NS rollout status` on `S3_WORKLOAD` and `MLFLOW_WORKLOAD` (names in `config/versions.env`: `deployment/s3`, `deployment/mlflow`); S3 and MLflow pods' `.status.containerStatuses[*].restartCount` and `.lastState.terminated.reason`; `scripts/mlflow-api.sh GET /health`; S3 check pod (`S3_CHECK_IMAGE`): `aws s3 ls` with the Secret's keys lists `mlflow` and `models`, and with wrong keys fails | `foundation.sh` asserts `minikube image ls` contains `kserve-platform-operator:<commit12>` **after** build/load and before `helm upgrade --install` (fails with "operator image not loaded"); Ready=True; `true`; quota prints `1 14Gi 8` (the ResourceQuota exists; `NotFound` fails); both rolled out; `restartCount` == 0 and no `OOMKilled` in `lastState` for the S3 and MLflow pods; HTTP 200; both buckets listed, wrong keys rejected |
| 2b Idempotency | `make foundation` twice; `scripts/snapshot.sh` before and after the second run | Second run exits 0; no operator or MLflow image rebuild (image IDs from `minikube image ls --format json` unchanged, builds skipped because the tags exist); for every object the reference owns (KServePlatform, S3 Secret, SA, ServingRuntime, SeaweedFS and MLflow workloads, Services, PVCs) `metadata.generation` and a hash of `.spec`/`.data` are unchanged; after the second run the S3 and MLflow pods still have `restartCount` == 0 and no `OOMKilled` in `lastState`. Helm revision numbers may increase and are not asserted. (AC2b checks restart-free idempotency only; persistence across pod restarts is a separate M1 check) |
| 3 Fine-tune | `make finetune VARIANT=good` | Job `finetune-<RUN_ID>` Complete; MLflow run (tag `lifecycle.run_id`) has params (`lora_r`, `lr`, `epochs`, `batch_size`=4, `grad_accum`=2, `seed`, `base_revision`, `dataset_sha256`, `torch_cuda`), metrics (`train_loss`, `peak_vram_mb`), artifact `adapter/adapter_model.safetensors`; `peak_vram_mb` (= `torch.cuda.max_memory_reserved() / 2^20`, MiB) <= 3072; no OOMKilled/CUDA OOM |
| 4 Eval gate | `make eval RUN_ID=<id>` | Same run gets `em_base`, `em_adapter`, `em_delta_pp`, tag `gate` in {`pass`,`fail`}, artifact `eval/result.json` (includes 5 sample base and adapter outputs). `pytest tests/test_gate.py` covers the boundary (delta = margin passes, margin - epsilon fails) |
| 5 Promote and serve | `make promote RUN_ID=<id> && make serve && make smoke` | Alias `production` -> new version with `source` = `s3://models/qwen25-05b-format/<id>/` and tag `promoted=true`; ISVC `storageUri` equals that source; ISVC Ready; `make smoke` posts a held-out-style prompt (same builder and instruction, `temperature: 0`) to `VLLM_CU12_OPENAI_PATH`, normalises, and matches `^name=[A-Z][a-z]+;city=[A-Za-z ]+;year=[0-9]{4}$` |
| 6 Negative case | `make loop VARIANT=bad` | Tag `gate=fail`; alias version and version count unchanged; no version for the run; ISVC `storageUri` equals the previous production source; `make smoke` passes |
| 7 One command | `make e2e-llm` | Order: AC1 prereqs -> AC2 foundation (build, load, assert image, install) -> seed -> loop(good) [AC3-5] -> loop(bad) [AC6]; prints `AC1..AC6 PASS/FAIL`, exits 0 only if all pass; `out/e2e-<ts>/gpu-timeline.txt` shows, before each GPU workload, quota `used` `requests.nvidia.com/gpu` = 0 (read from an existing ResourceQuota) and no GPU-requesting pod in `$NS` in phase `Pending` or `Running`, including pods with a `deletionTimestamp` (`Succeeded`/`Failed` pods do not count) |
| 8 Docs | `make check-docs` | README has non-empty `Prerequisites` (incl. driver/CUDA table per variant), `Single-GPU sequencing`, `What is not verified`; links `docs/measurements.md` |

Offline (no cluster, no GPU): `make lint` (shellcheck, ruff, hadolint if present), `make test` (pytest: generator
determinism and split, metric, gate, normalisation, S3 URI composition, RUN_ID format; `tests/prereqs_test.sh`;
`tests/cuda_compat_test.sh`; `tests/normalize_parity_test.sh`; `tests/run_job_test.sh` with a stub `kubectl` for
timeout, `FailedCreate` and the quota-wait), `make render` (envsubst every template, parse YAML, assert every pod spec
has `limits`; assert the KServePlatform has `spec.gpu.enabled: true`, `gpu.resourceName` unset or `nvidia.com/gpu`, and
the `llm-team` namespace entry has `quota.gpu: "1"`; assert the memory-limit sum of pods that can run together, S3 +
MLflow + max(serving, finetune, eval, promote) + seed/copy Job, is <= 11Gi).

## Implementation Steps (milestones)

Phase rule: each milestone ends in a check that is run before the next starts. Intermediate breakage is allowed only
inside the milestone being worked on. M0 was a throwaway spike whose only durable outputs are `docs/measurements.md`,
`config/versions.env` and `config/serving-variants.env`.

### M0. Spike and measurements: DONE (2026-12-31)

All rows GO, some via a fallback; measured values are in `docs/measurements.md` (section per row, table "Verdicts"),
pins in `config/versions.env` and `config/serving-variants.env`. Not repeated unless hardware, driver or pins change.

| Item | Measure | Go threshold | Verdict (see `docs/measurements.md`) |
|---|---|---|---|
| M0.1 Cluster GPU path | CUDA base pod, 1 GPU, `nvidia-smi`; in-pod driver/CUDA, free VRAM | Succeeded, driver 555.97 / CUDA 12.5, free VRAM >= 4096 MiB | **GO** on re-run: 4214 MiB, then 4309 MiB after the minikube recreate (first run 3873 MiB NO-GO until Windows freed VRAM; margin 118-213 MiB) |
| M0.2 RAM budget | WSL2 total, minikube memory, idle/serving/fine-tune use, OOMKills, quota-sum | `MIN_WSL_MEM_MB` = minikube + 1.5 GiB; idle <= 6 GiB; peak <= minikube - 1.5 GiB; no OOMKill in final config; quota-sum <= quota `memory` (now 14Gi) | **GO**: WSL2 31912 MiB, minikube 16852713472 B = 16072 MiB (15.7 GiB; recorded as "16 GiB" at the time)/4 CPUs, idle 4.1 GiB, serving 7.7 GiB, quota-sum ~10.5Gi; MLflow raised to 3Gi after OOMKill at 1Gi. "No OOMKill in final config" is **inferred, not measured**: BS 4 x accum 2 and MLflow at 3Gi were never run. Floors corrected in iteration 4 to `MIN_MINIKUBE_MEM_MB=16000`, `MIN_WSL_MEM_MB=17536` |
| M0.3a Trainer CUDA | `python:3.11-slim` + `torch==2.6.0` cu124 in a GPU pod | `is_available`, bf16 matmul, CUDA 12.4 | **GO** (cu124 default; `numpy<2` must be pinned) |
| M0.7 S3 server | Pull a pinned S3 server image; bucket create/put/get | Pull by digest; S3 ops work | **GO via fallback**: MinIO images not pullable; SeaweedFS pinned by digest works (RSS ~92 MB) |
| M0.6 Registry | MLflow image: `boto3`, `--no-serve-artifacts`, `s3://` version source via alias | All true | **GO via fallback 1**: custom image (MLflow 3.19.0 + boto3); plain Deployment (chart not tried; D4-B chosen with user consent) |
| M0.5 Storage initializer reads S3 | Seed base model; ISVC with `llm-sa` + annotated Secret | Init container copies `s3://` to `/mnt/models` | **GO** (2.3 s; no `s3-usevirtualbucket`/`s3-verifyssl` needed) |
| M0.3b Serving CUDA (C') | Newest `vllm/vllm-openai` tag with image CUDA <= 12.5 on the seeded base model | Ready, `GET /v1/models` 200, chat completion, no `NVIDIA_DISABLE_REQUIRE` | **GO**: `v0.8.5.post1` (CUDA 12.4.0), Ready 51 s |
| M0.4 VRAM | Serving VRAM at Ready; trainer 50 steps `max_memory_reserved` | util <= free/total - 0.05; trainer <= 4608 MiB | **GO via fallback**: serving util 0.55 (~2.4 GiB); trainer BS 8 = 4616 MiB (fail by 8 MiB), BS 4 = 2908 MiB |
| M0.8 GPU handoff | Delete ISVC; quota `used` to 0; free VRAM at Job start; stop annotation | Quota 0 within 120 s; free VRAM >= 4096 MiB (M0 threshold, history) | **GO**: 2.4 s (stop annotation 2.0 s); 5075 MiB free; terminating pods count (a pod 1 s after delete was rejected) |
| M0.9 vLLM on sm89 / WSL2 | M0.3b logs | Serving works | **GO** (V1 engine, Flash Attention, `pin_memory=False` warning only) |

D1 confirmed (C'), D2 confirmed (A; B also works), D3 confirmed without a merged model, D4 switched to B (user consent).

### M1. Foundation and prerequisites (AC1, AC2, AC2b) — next step

Files: `Makefile`, `config/{versions.env,lifecycle.env,serving-variants.env}` (the first and last exist from M0),
`config/versions.env` now also holds `S3_WORKLOAD=deployment/s3`, `MLFLOW_WORKLOAD=deployment/mlflow` (planned names,
created by the M1 manifests; correct them in M1 if the manifests use other names) and `S3_CHECK_IMAGE`,
`scripts/lib.sh` (logging, `die`, `wait_for`, `mint_run_id`, `wait_gpu_free`), `scripts/lib/cuda_compat.sh`,
`scripts/clean-spike.sh` (Makefile target `clean-spike`),
`scripts/prereqs.sh`, `scripts/foundation.sh` (operator source: `OPERATOR_SRC` override, else clone `OPERATOR_REPO` at
`OPERATOR_COMMIT` into `.cache/operator`; build image `kserve-platform-operator:<commit12>` only if absent,
`minikube image load`, assert presence, `helm upgrade --install` with `image.tag`), `scripts/snapshot.sh`,
`deploy/platform/kserveplatform.yaml` (namespace entry `llm-team` with `quota: {cpu: "8", memory: "14Gi", gpu: "1"}`),
`deploy/s3/seaweedfs.yaml` (Deployment `s3` with `S3_IMAGE`/`S3_ARGS` incl. `-s3.config=/etc/seaweedfs/s3.json`,
Service `s3:9000`, PVC `s3-data` 10Gi at `/data`; limits 512Mi), `deploy/s3/s3-config.json.tmpl` (rendered by
`envsubst` from the S3 Secret values into one `Admin` identity, stored as Secret `s3-config`, mounted at
`/etc/seaweedfs`), `images/mlflow/Dockerfile` (`FROM ${MLFLOW_BASE_IMAGE}` + `pip install boto3`),
`deploy/mlflow/{deployment,service,pvc}.yaml` (Deployment `mlflow`, `--workers=1 --no-serve-artifacts
--default-artifact-root s3://mlflow/`, SQLite on PVC `mlflow-db` 1Gi, memory limit 3Gi),
`deploy/storage/s3-credentials.yaml.tmpl` (one Secret for Jobs as env and for
KServe via annotations `serving.kserve.io/s3-endpoint: s3:9000`, `s3-usehttps: "0"`, `s3-region`,
`s3-useanoncredential: "false"`, + `ServiceAccount llm-sa`), `tests/prereqs_test.sh`, `tests/cuda_compat_test.sh`,
`tests/stubs/{kubectl,helm,minikube,docker,nvidia-smi,git}`.

Pre-step, before the first `make foundation`: **`make clean-spike`** (`scripts/clean-spike.sh`).

1. Lists, by name, what it will delete: in `llm-team` the Deployments/pods of SeaweedFS `s3` and MLflow `mlflow`
   (their `emptyDir` data, test model `t` and run `R1`, go with them), ConfigMaps `t-py`, `seed-py`, `train-py`,
   Secret `s3-creds`, ServiceAccount `llm-sa`, ServingRuntime `vllm-cu12`, Jobs `m04-train`, `seed-base` (list from
   `docs/measurements.md`, "Spike objects left in `llm-team`"), plus any InferenceService; in the node the images
   `mlflow-s3:spike`, `trainer-cu124:spike`.
2. Requires explicit user confirmation (interactive `yes`, or `CONFIRM=yes` typed by the user) before deleting anything
   on the live cluster; without it, exits non-zero having deleted nothing.
3. Never deletes the `llm-team` namespace (operator-bootstrapped, U5) and never removes
   `vllm/vllm-openai:v0.8.5.post1` from the node.
4. Runs `helm list -A` and compares the operator release with what `foundation.sh` uses: release
   **`kserve-platform-operator`** in namespace **`kserve-platform-system`** (the operator's documented install,
   `docs/operations.md:6-8`). If the spike's release differs in name or namespace, it lists it and, after the same
   confirmation, uninstalls it so `foundation.sh` reinstalls under the expected name (the operator's CRD and namespaces
   are kept by `helm uninstall`, operator `docs/operations.md:34`).

Exit check (printed and asserted): `kubectl -n llm-team get all,cm,secret,sa,servingruntime,inferenceservice,job,pvc
-o name` shows only operator-bootstrapped/default objects (e.g. `configmap/kube-root-ca.crt`, the default SA and its
token, objects labelled by the operator); ResourceQuota `kserve-platform-quota` `used` `requests.nvidia.com/gpu` == 0;
the operator release matches name and namespace above. The hand-applied `KServePlatform default` is then replaced by
`deploy/platform/kserveplatform.yaml` in `make foundation` (quota changes from 4/12Gi to 8/14Gi).

Order inside `foundation.sh`: operator build -> load -> assert image -> install -> `KServePlatform` -> wait Ready ->
wait namespace `llm-team` with the bootstrapped label -> SeaweedFS -> buckets `mlflow`, `models` -> build MLflow image
in the node if absent -> MLflow -> S3 Secret/SA -> ServingRuntime for `SERVING_VARIANT` -> pre-pull serving and
storage-initializer images in the node -> print node `.status.allocatable` and `.status.capacity` (recorded in
`docs/measurements.md`). All pods set explicit requests/limits (bootstrapped LimitRange defaults to 1 CPU / 1 Gi, U6).

Acceptance (M0 did not cover auth or persistence; this is M1 work):

- `make clean-spike` exit check passed (after user confirmation); AC1, AC2, AC2b pass; `make test-scripts` and
  `make render` pass offline (incl. the 16852713472 B pass case and the 11Gi limit-sum).
- Auth on: SeaweedFS runs with `-s3.config`; the S3 check pod with the Secret's keys lists `mlflow` and `models`;
  with wrong keys it is rejected.
- With auth on: the storage initializer copies `s3://models/base/<rev>` to `/mnt/models` (seed the base model, then an
  ISVC or init-only pod with `llm-sa`; M0.5 passed without auth); MLflow (boto3) logs an artifact to `s3://mlflow/` and
  registers a version with an `s3://models/...` source read back through alias `production`.
- S3 persistence: put an object, `kubectl delete pod` the S3 pod, wait for rollout, get the object back unchanged.
- MLflow persistence: create a registered model, restart the MLflow pod (`kubectl rollout restart`), read the model
  back via `scripts/mlflow-api.sh`.
- Quota 8/14Gi/1 applied through the operator: `deploy/platform/kserveplatform.yaml` applied, ResourceQuota prints
  `1 14Gi 8` (AC2).
- Node `.status.allocatable` and `.status.capacity` recorded; a dated note in `docs/measurements.md`.

### M2. Data, fine-tune and eval Jobs (AC3, AC4)

Files: `data/generate.py`, `jobs/common/{mlflow_s3.py,gate.py,prompting.py}` (prompt builder with the fixed format
instruction, `normalize`, run lookup by `lifecycle.run_id`), `jobs/seed-base/{seed.py,job.yaml.tmpl}`,
`jobs/finetune/{finetune.py,job.yaml.tmpl}`, `jobs/eval/{evaluate.py,job.yaml.tmpl}`,
`images/trainer/{Dockerfile,requirements.lock}` (pins from `TRAINER_*` in `config/versions.env`, incl. `numpy<2`;
torch CUDA build logged as param `torch_cuda`), `scripts/run-job.sh`, `tests/test_data.py`, `tests/test_gate.py`,
`tests/test_prompting.py`, `tests/normalize_parity_test.sh`, `tests/run_job_test.sh`.

`run-job.sh` (via `wait_gpu_free` in `scripts/lib.sh`, shared with `gpu-guard.sh`): for GPU Jobs, first wait until
(a) `kubectl -n $NS get resourcequota kserve-platform-quota` reports `status.used` `requests.nvidia.com/gpu` = 0, and
(b) no GPU-requesting pod in `$NS` is in phase `Pending` or `Running`, including pods with a `deletionTimestamp`;
`Succeeded`/`Failed` pods do not block. A missing ResourceQuota (`NotFound`, or an empty jsonpath for the used value)
fails the wait immediately with "GPU quota missing"; it is never read as 0. Timeout 120 s (M0.8: a pod created 1 s
after the ISVC delete was rejected; release took ~2 s); then envsubst -> apply -> wait
Complete/Failed with `JOB_TIMEOUT` (defaults: seed 30m, finetune 45m, eval 20m, promote 20m); while waiting, if the Job
has a `FailedCreate` event for longer than 60 s, fail with the event message; on exit print logs and return the Job's
result.

Determinism: fixed seeds, greedy decoding, `max_new_tokens=32`, dataset sha256 logged; eval scores base and adapter in
one process on the same prompts. GPU Jobs check `torch.cuda.mem_get_info()` at start and fail if free < 3584 MiB
(floor for a measured 2908 MiB / ceiling 3072 MiB trainer peak plus ~512 MiB CUDA context). The finetune Job logs
`peak_vram_mb = torch.cuda.max_memory_reserved() / 2^20` (MiB). Trainer defaults: batch 4, grad accumulation 2.

Re-check in M2 (base model capitalises keys, U29): record `em_base` and 5 base outputs in `eval/result.json`; confirm
the case-sensitive normalisation and the smoke regex treat `Name=` as a mismatch; if `em_base` is 0 because of key
case alone, keep it (the gate still needs the adapter to learn the format) and note it in `docs/measurements.md`.

Acceptance: AC3 and AC4 pass for `VARIANT=good` (`gate=pass`) and `VARIANT=bad` (`gate=fail`); `em_base` <= 70%
(else the task is too easy for a 10 pp gate: escalate before M3); three repeated evals give identical `em_*`;
`tests/run_job_test.sh` covers the GPU wait with stub `kubectl` cases: used 1 then 0 passes; used 1 until timeout
fails; used 0 but a GPU pod `Running` with a `deletionTimestamp` blocks until it disappears; used 0 with only
`Succeeded`/`Failed` GPU pods passes at once; used 0 with a GPU pod `Pending` blocks; ResourceQuota `NotFound` fails
immediately; empty used jsonpath fails immediately; the AC3 ceiling (3072 MiB) holds for the full 3-epoch BS 4 x accum 2
run (never run before: M0 measured 50 steps) with no OOMKill of the finetune pod; offline
`make test` passes.

### M3. Promote and serve (AC5)

Files: `jobs/promote/{promote.py,job.yaml.tmpl}` (merge with `merge_and_unload()`, save safetensors + tokenizer +
generation config + chat template, reload and re-score 20 held-out examples against adapter outputs, upload to
`s3://models/qwen25-05b-format/<RUN_ID>/`, `create_model_version(source=..., tags={promoted: pending})`, set alias
`production`, then set tag `promoted=true`; alias moves after upload and check), `deploy/serving/runtime-<variant>.yaml`
for `vllm-cu12` (from `config/serving-variants.env`, as run in M0.3b), `hf-cu12`, `hf-upstream-gpu`,
`images/hf-cu12/Dockerfile`, `deploy/serving/inferenceservice.yaml.tmpl` (`runtime: ${SERVING_RUNTIME}`,
`serviceAccountName: llm-sa`, `storageUri: ${PROD_URI}`, GPU limit 1), `scripts/registry.sh` (resolve alias -> version
-> source; `gc` deletes versions tagged `promoted=pending` that no alias points to), `scripts/serving.sh`
(`down` = delete ISVC + wait quota 0; `up`), `scripts/smoke.sh` (in-namespace `curl` pod, U7; path
`VLLM_CU12_OPENAI_PATH`; `temperature: 0`; same instruction sentence and normalisation as eval).

Acceptance: AC5 passes; `make serve` with no production alias exits non-zero with "no production version";
`tests/normalize_parity_test.sh` passes.

### M4. Loop, negative case and one-command e2e (AC6, AC7)

Files: `scripts/loop.sh` (mint RUN_ID -> `serving down` -> finetune -> eval -> read tag `gate`: absent -> exit
non-zero "eval produced no gate tag", serving stays down, no redeploy; `pass` -> promote; then `serving up` -> smoke),
`scripts/e2e-llm.sh`, `scripts/gpu-guard.sh` (same `wait_gpu_free` condition as `run-job.sh`, writes
`gpu-timeline.txt`), Makefile targets `loop`, `e2e-llm`, `clean-llm` (delete ISVC, Jobs,
registered model, buckets, and runs `registry.sh gc` first; keeps the platform).

Acceptance: AC6 and AC7 pass on the target machine; `make clean-llm && make e2e-llm` passes a second time; a stubbed
eval without a gate tag makes `loop.sh` exit non-zero without calling `serving up` (`tests/loop_test.sh`).

### M5. Documentation (AC8)

Files: `README.md` (prerequisites incl. NVIDIA device plugin, cert-manager, minikube flags: `--cpus=4` and
`--memory` giving a container of at least `MIN_MINIKUBE_MEM_MB`=16000 MiB as reported by `docker inspect`
(the measured cluster reports 16852713472 B = 16072 MiB; its creation flag is not recorded; `--memory=16g` = 16384 MiB
also passes), `.wslconfig` memory >= 17536 MiB, freeing Windows-held VRAM, driver/CUDA table per serving variant; quick start;
single-GPU sequencing; deviation from the spec's Helm wording for MLflow and the S3 server; what is not verified),
`docs/architecture.md`, `docs/sequencing.md` (multi-GPU note), `docs/measurements.md`, `docs/verification.md`.

Acceptance: `make check-docs` passes; every "not verified" item from this plan appears in the README.

## Risks and Mitigations

| Risk | Mitigation |
|---|---|
| Driver 555 / CUDA 12.5 vs image CUDA (U12, U22) | Serving and trainer on CUDA 12.4 images (confirmed U28, U30); `cuda_compat.sh` prereq refuses incompatible variants |
| Windows grows its VRAM share: idle free VRAM was 3873-4309 MiB across runs, margin over 4096 MiB only 118-213 MiB (U33) | GPU Jobs fail fast on free < 3584 MiB with a message; README tells the user to close GPU-using Windows apps; serving util 0.55 used ~2.4 GiB; trainer BS 4 peak 2908 MiB (AC3 ceiling 3072 MiB), so the 3584 MiB floor leaves ~500 MiB over the trainer ceiling |
| vLLM sampling defaults from `generation_config` (temperature 0.7) make smoke flaky (U29) | Smoke always sends `temperature: 0`; eval is greedy in-process |
| Variant D unverified | Only a fallback; C' confirmed |
| Cluster RAM: 16072 MiB minikube inside 31.9 GiB WSL2; the node advertises the WSL VM's memory, not the container limit (old cluster 32678244 Ki allocatable vs 7.9 GiB container), so neither scheduler nor kubelet bounds pods to the container and the quota (14Gi, close to the container size) is the only admission bound | Measured peak 7.7 GiB (U31); prereq checks `MIN_WSL_MEM_MB`=17536/`MIN_MINIKUBE_MEM_MB`=16000; `make render` asserts the memory-limit sum of co-running pods <= 11Gi (planned 10.5Gi); node allocatable/capacity recorded in M1 |
| Quota missing: a namespace entry without `quota` creates no ResourceQuota, so no GPU guard (U23) | `deploy/platform/kserveplatform.yaml` sets `quota`; `make render` asserts `quota.gpu: "1"`; AC2 asserts the ResourceQuota by jsonpath |
| GPU Job rejected right after ISVC delete (terminating pods count, U27) | `run-job.sh` waits for quota `used` 0 and no `Pending`/`Running` GPU pod incl. terminating (120 s) before apply; missing quota fails; `FailedCreate` detection as backstop |
| MLflow OOM (1Gi OOMKilled, 2Gi at the limit, U26) | 3Gi limit (never run under load, inferred), `--workers=1`; AC2 and AC2b assert `restartCount` == 0 and no `OOMKilled` in `lastState` for the MLflow and S3 pods |
| Image sizes (vLLM 17.3 GB on disk, MLflow 975 MB + boto3, SeaweedFS 755 MB, trainer multi-GB) | Build/pull inside the node; pre-pull in `foundation`; `IfNotPresent`; disk space noted in README |
| Operator image only local (U3) | Built and loaded in `foundation`, asserted after load (not in prereqs) |
| SeaweedFS persistence and auth not exercised (spike used `emptyDir` and static keys) | PVC `s3-data` 10Gi; `-s3.config` rendered from the Secret; AC2 checks wrong keys are rejected; M1 acceptance checks the storage initializer and MLflow with auth on, and persistence across an S3 pod delete and an MLflow pod restart. AC2b covers only restart-free idempotency, not restarts |
| Spec says Helm charts; MLflow and SeaweedFS are plain manifests | Both accepted under the user's "cheaper alternative" choice (SeaweedFS to be confirmed in the execution-approval message); README documents both |
| Spike leftovers (hand-applied CR with 4/12Gi, spike pods, a differently named operator release) collide with `foundation.sh` | `make clean-spike` with explicit user confirmation and an exit check; keeps the namespace and the vLLM image |
| Gate too easy or flaky; base model key case (U29) | Format instruction in prompt; `em_base` <= 70% check and key-case re-check in M2; greedy decoding, seeds, three repeated evals |
| Merge-and-save correctness | Re-score reloaded merged dir before registering; alias moves last |
| Orphan versions if promote dies between version create and alias move | Tag `promoted=pending`; `registry.sh gc` in `clean-llm` |
| Eval crash leaves no gate | `loop.sh` errors and does not redeploy |
| Bootstrapped LimitRange OOM-kills pods without limits (U6) | Explicit limits everywhere; `make render` asserts |
| Pre-creating `llm-team` is rejected (U5) | Never create it; wait for the bootstrapped label |
| SQLite concurrent writes | One writer at a time; single replica, `--workers=1` |

## Verification Steps

1. Offline, any machine: `make lint test render check-docs`.
2. Target machine, M0: done; every row GO (directly or via fallback), pins filled (`docs/measurements.md`).
3. Target machine, per milestone: the AC rows listed for that milestone.
4. Final: `make e2e-llm` twice (second after `make clean-llm`), all six AC rows PASS; save the table and
   `gpu-timeline.txt` into `docs/verification.md` with date, driver, CUDA, minikube, serving variant and image digests.
5. MLflow UI spot-check: good run has a version with alias `production` and `promoted=true`; bad run has none.

## Non-Goals

| Spec non-goal | How this plan honours it |
|---|---|
| Creating the cluster, installing drivers, device plugin, cert-manager | `prereqs.sh` only checks them; driver upgrade is an escalation, never automated |
| Delivery and observability | No CI, no GitOps, `observability.enabled: false` |
| Zero-downtime promotion, multi-GPU, time-slicing | Serving goes down during training by design |
| Models above ~0.5B, gated models, large datasets, distributed training | Single pinned Qwen2.5-0.5B-Instruct revision, 400 examples |
| Kubeflow Pipelines, Argo Workflows, hosted registry | Plain Jobs + Make; in-cluster MLflow and in-cluster SeaweedFS S3 |
| AMD/Intel GPU verification | `nvidia.com/gpu` only |

## ADR

- **Decision:** Make + bash drive Kubernetes Jobs from one trainer image (torch 2.6.0 cu124 on a CUDA-free base, batch
  4 x accumulation 2); serve the merged model through a reference-owned namespaced `ServingRuntime` using the pinned
  `vllm/vllm-openai:v0.8.5.post1` (CUDA 12.4) image (variant `vllm-cu12`, util 0.55), with a custom CUDA 12.x build of
  KServe's HF server (`hf-cu12`) as unverified fallback and the upstream `-gpu` image (`hf-upstream-gpu`) as a
  documented variant for drivers reporting CUDA >= 13.3; hand the GPU over by deleting the InferenceService, waiting
  for GPU quota `used` 0, and recreating it from the MLflow `production` alias, whose version source is a plain
  `s3://` HF directory on in-cluster SeaweedFS; MLflow 3.19 from plain manifests with a custom image (+boto3), SQLite,
  `--workers=1`, 3Gi, no artifact proxy; team namespace quota cpu 8 / memory 14Gi / GPU 1 set explicitly.
- **Drivers:** host driver 555.97 / CUDA 12.5; 6 GB shared VRAM and 16072 MiB minikube RAM; KServe reads `s3://`, not
  MLflow URIs; readability of a reference.
- **Alternatives considered:** upstream `-gpu` HF image (needs CUDA >= 13.3; kept as variant); shipped HF runtime (CPU
  image, invalid); shipped vLLM runtime (unpinned `latest`, superseded by the owned C'); custom HF-server image (fallback
  D); stop annotation (verified, not default) and `kubectl scale` for D2; MLflow flavor artifacts and stages; MLflow
  Helm chart (dropped with user consent: needs a custom image anyway, chart untested); Postgres and artifact proxy;
  MinIO (images not pullable, M0.7); Python host driver and a local Helm chart; a tighter 4/12Gi quota (user chose a
  generous dev-laptop quota).
- **Why chosen:** C' is KServe-managed (ISVC, storage initializer, quota) and ran on driver 555 without an image build
  or `NVIDIA_DISABLE_REQUIRE` (M0.3b). Every other component choice is based on what M0 ran (SeaweedFS, custom MLflow
  image, BS 4, util 0.55), but the final configuration is not yet tested as a whole: SeaweedFS with auth and a PVC,
  MLflow at 3Gi on a PVC, a full 3-epoch BS 4 x accum 2 run and the 8/14Gi quota are M1/M2 checks. Single-GPU use is enforced structurally (quota 1,
  explicit) and the pointer needs no translation.
- **Consequences:** serving uses vLLM's OpenAI server, not KServe's HF server, by default; requests must send
  `temperature: 0`; the reference owns runtime YAML, image pins and the vLLM command/flags, so a tag bump must re-check
  `config/serving-variants.env`; the reference builds two images (trainer, MLflow) and deviates from the spec's Helm
  wording for MLflow (consented); every loop has a serving outage and ~51 s cold start; driver/CUDA fit is a checked
  prerequisite; VRAM margin depends on Windows' share.
- **Follow-ups:** D3 with a real merged model (M3); SeaweedFS persistence/auth (M1); stop-annotation handoff with a
  changed `storageUri` if the cold start matters; later: delivery/observability; LoRA serving without merge; multi-GPU
  live serving; switch the default to `hf-upstream-gpu` once the host driver reports CUDA >= 13.3; propose upstream an
  operator values knob for the HF runtime image tag and a default namespace quota (out of scope).

## Open questions (kept here; this run was allowed to write only this file)

- [x] ~~If M0.3 escalates: upgrade the Windows driver, or accept a non-KServe path?~~ Moot: C' ran on driver 555 (M0.3b).
- [x] ~~Community MLflow chart or plain manifests?~~ Decided 2027-01-01: plain manifests + custom image (D4-B); the
      user accepted the deviation from the spec's Helm wording ("go with cheaper alternative").
- [x] ~~SeaweedFS from a plain manifest or its Helm chart?~~ Closed 2027-01-01: accepted by the user's "cheaper
      alternative" choice; to be confirmed in the execution-approval message (not a blocker).
- [ ] Is vLLM's OpenAI server (not KServe's HF server) acceptable as the default serving path for the reference?
      (Still open; ask the user.)
- [ ] Should the first production version be the base model (registered as v1 without training) so AC6 can run without
      a prior good loop? Default: no; `make e2e-llm` runs the good loop first. (Still open.)

## Ustalenia

Facts established while planning. KServe source lines are from tag `v0.21.0` in `/home/alexa/GiTws/kserve`; operator
lines from `/home/alexa/GiTws/kserve-platform-operator`. U23-U35 come from the M0 run; `measurements.md` means
`docs/measurements.md` in the reference repo.

- U1. Operator pin: `.git/refs/heads/main:1` = `2be60072566cde9718feed14f4a8cddca81dfe07`; `.git/refs/tags/` is empty
  and `.git/packed-refs` has no `refs/tags/` entries (only `refs/remotes/origin/main` at `:2`), so the pin is a commit.
- U2. Operator install command and chart path: `docs/operations.md:6-8`; chart image defaults at
  `charts/kserve-platform-operator/values.yaml:2,5`; empty tag falls back to `appVersion`: `docs/architecture.md:59-60`.
- U3. Operator image exists only locally and must be loaded, else ImagePullBackOff: `docs/operations.md:82-87`.
- U4. `KServePlatform` is cluster-scoped, named `default`: `api/v1alpha1/kserveplatform_types.go:243-244`;
  `gpu.resourceName` default `:84`; GPU quota entry only with `gpu.enabled`: `internal/controller/namespaces.go:186-191`;
  quota name `kserve-platform-quota`: `namespaces.go:27`; `GPUCapacityAdvertised` informational:
  `internal/controller/prereq.go:24`, `docs/gpu.md:8-9`.
- U5. Existing namespace without the bootstrapped label is rejected: `internal/controller/namespaces.go:93-94`.
- U6. Bootstrapped LimitRange default request 100m/128Mi, limit 1 CPU/1Gi: `internal/controller/namespaces.go:140-145`.
- U7. Bootstrapped NetworkPolicy admits same-namespace and KServe-namespace ingress: `namespaces.go:148-161`.
- U8. The operator installs `kserve-runtime-configs` with `kserve.servingruntime.enabled=true`:
  `internal/helm/values.go:29-33`. The chart defines 14 runtimes in
  `charts/kserve-runtime-configs/files/runtimes/resources.yaml` (KServe v0.21.0), including `kserve-huggingfaceserver`
  (`:46`), `kserve-huggingfaceserver-multinode` (`:95`) and `kserve-vllmserver` (`:706`).
- U9. `kserve-vllmserver` image `vllm/vllm-openai` tag `latest`: `charts/kserve-runtime-configs/values.yaml:188-191`;
  command at `files/runtimes/resources.yaml:705-729`.
- U10. `kserve-huggingfaceserver` image `kserve/huggingfaceserver` with `tag: ""`
  (`charts/kserve-runtime-configs/values.yaml:62-65`) and template
  `files/runtimes/clusterservingruntimes-patch.yaml:391`, defaulting to the KServe version, i.e. `:v0.21.0`; no GPU request.
- U11. `.github/workflows/huggingface-docker-publish.yml:117-120` publishes the GPU Dockerfile with a `-gpu` suffix;
  `.github/workflows/huggingface-cpu-docker-publish.yml:117-119` publishes `python/huggingface_server_cpu.Dockerfile`
  without suffix. The default runtime image is the CPU build.
- U12. `python/huggingface_server.Dockerfile`: `ARG CUDA_VERSION=13.3.0` (`:1`); `NVIDIA_REQUIRE_CUDA="cuda>=13.3 ..."`
  whose alternative clauses list only branded driver ranges 535.x-580.x for datacenter brands (`:13`);
  `TORCH_CUDA_ARCH_LIST='7.0 7.5 8.0 8.6 8.9 9.0+PTX'` (`:156`, includes sm89); flash-attention arches
  `80-real;90-real` (`:159-160`); `VLLM_VERSION=0.24.0` (`:171`); entrypoint `python3 -m huggingfaceserver` (`:286`).
- U13. HF server backend selection `python/huggingfaceserver/huggingfaceserver/__main__.py:60-70`; `--backend` `:135`;
  vLLM args added only when vLLM is enabled `:170`.
- U14. Stop annotation `pkg/constants/constants.go:121`; honoured at
  `pkg/controller/v1beta1/inferenceservice/components/predictor.go:267`.
- U15. Storage initializer supports `s3://`; S3 credential keys in `inferenceservice-config` (rendered kserve-resources
  lines 1623-1648, 688-707).
- U16. kserve-crd v0.21.0 defines namespaced `ServingRuntime`, `ClusterServingRuntime`, `InferenceService` (rendered
  kserve-crd lines 46395, 12, 5837).
- U17. Local profile caps the KServe controller at 100m / 300Mi: `internal/helm/values.go:53-57`.
- U18. Prior GPU evidence: 2 specs passed once on WSL2/RTX 4050/minikube; no serving runtime ran on a GPU:
  `docs/operations.md:89-94`, `docs/compatibility.md:12`.
- U19. cert-manager `v1.19.2`: `hack/versions.env:2`; test fixture installer `hack/install-test-prereqs.sh:2-3`.
- U20. Host tool paths (observed 2026-12-31, environment, not a repo file): `/usr/local/bin/minikube`,
  `/usr/local/bin/kubectl`, `/usr/bin/docker`, `/usr/bin/jq`, `/usr/bin/envsubst`, `/snap/bin/helm`; versions are
  recorded by `make prereqs`, not relied on here.
- U21. `python/huggingface_server_cpu.Dockerfile`: `BASE_IMAGE=ubuntu:22.04` (`:1`, no `NVIDIA_REQUIRE_CUDA`);
  `TORCH_VERSION=2.11.0` from the CPU index (`:55-56`, installed as `+cpu` `:81-82`); vLLM 0.24.0 built with
  `VLLM_TARGET_DEVICE=cpu` (`:96`, `:101-104`). GPU Dockerfile installs `cuda-compat-13-3` when available (`:35-36`)
  and registers the compat dir (`:150`).
- U22. Host GPU (recorded `nvidia-smi` output in WSL2, 2026-12-31): `NVIDIA GeForce RTX 4050 Laptop GPU, 555.97,
  6141 MiB`; header `Driver Version: 555.97  CUDA Version: 12.5`. NVIDIA Container Toolkit 1.17.8 on the host.
- U23. Namespace quota is optional: `Quota *NamespaceQuota` with `omitempty` (`api/v1alpha1/kserveplatform_types.go:127`);
  `quotaHard` returns an empty list when `spec.Quota == nil` (`internal/controller/namespaces.go:174-179`) and the
  ResourceQuota is built only if `len(hard) > 0` (`namespaces.go:127`). Observed: entry without `quota` created no
  ResourceQuota; with it, hard = `requests.cpu`, `requests.memory`, `requests.nvidia.com/gpu` (measurements.md
  "Platform foundation").
- U24. MinIO not pullable: `quay.io/minio/minio:latest` and two RELEASE tags `unauthorized`; `docker.io/minio/minio`,
  `docker.io/bitnami/minio:latest` not found/denied. SeaweedFS `chrislusf/seaweedfs@sha256:0a796e4c...` (755 MB) with
  `weed server -s3` passed mb/cp/get/ls; RSS ~92 MB (measurements.md M0.7; digest in `config/versions.env`).
- U25. `ghcr.io/mlflow/mlflow@sha256:a4d5f76f...` (MLflow 3.19.0): `boto3` not importable; `--no-serve-artifacts` and
  `--default-artifact-root` accepted; with `FROM` + `pip install boto3`: registered model, version with
  `s3://models/...` source, alias `production` read back the same source, `search_runs` by tag `lifecycle.run_id` found
  the run (measurements.md M0.6).
- U26. MLflow 3.19 with default workers OOMKilled at 1Gi (6 restarts); `--workers=1` at 2Gi ran at its limit (peak
  2.13 GB); 3Gi chosen (measurements.md M0.6; `MLFLOW_MEMORY_LIMIT`, `MLFLOW_WORKERS` in `config/versions.env`).
- U27. GPU quota counts terminating pods: a pod created 1 s after the ISVC delete was rejected (`exceeded quota ...
  used 1, limited 1`); quota `used` 0 after 2.4 s (delete) / 2.0 s (stop annotation); resume to Ready 47 s
  (measurements.md M0.8).
- U28. `vllm/vllm-openai:v0.8.5.post1@sha256:c48cf118...`: image `CUDA_VERSION=12.4.0`, `NVIDIA_REQUIRE_CUDA cuda>=12.4`
  satisfied by driver CUDA 12.5; namespaced ServingRuntime `vllm-cu12` Ready in 51 s; `GET /v1/models` 200;
  `POST /v1/chat/completions` answered; util 0.55 used ~2.4 GiB VRAM, KV cache 63,312 tokens; V1 engine, Flash
  Attention on sm89 under WSL2 (measurements.md M0.3b, M0.4, M0.9; `config/serving-variants.env`).
- U29. vLLM applies the model's `generation_config` (temperature 0.7, top_k 20, repetition_penalty 1.1) unless the
  request sets `temperature`; the base model answered `Name=Anna;City=Paris;Year=2023.` (capitalised keys)
  (measurements.md M0.3b; `VLLM_CU12_NOTE`).
- U30. Trainer `python:3.11-slim` + `torch 2.6.0+cu124`: `is_available True`, capability (8, 9), bf16 OK; numpy absent
  in the base. 50 LoRA steps: BS 8 reserved 4616 MiB, BS 4 2908 MiB, BS 8 + checkpointing 3728 MiB
  (measurements.md M0.3a, M0.4; `TRAINER_*` in `config/versions.env`).
- U31. Memory: WSL2 `free -m` 31912 MiB; minikube container 16852713472 B = 16072 MiB (15.7 GiB; measurements.md
  wrote "16 GiB"), 4 CPUs (after the user recreated it; the earlier 7.9 GiB container is history); idle 4.1 GiB, during
  serving 7.7 GiB (`docker stats`); no OOMKill for serving/trainer in the configurations M0 ran (trainer BS 8 with
  checkpointing; MLflow at 2Gi); `MIN_MINIKUBE_MEM_MB=16000`, `MIN_WSL_MEM_MB=17536` (corrected in iteration 4;
  measurements.md dated note; `config/versions.env`). Old cluster node allocatable memory 32678244 Ki vs a 7.9 GiB
  container: the node advertises the VM, not the container. Host 64 GB Intel Core i9: user statement, not measured.
- U35. Quota through the operator: the 4/12Gi quota in the spike was set in the hand-applied `KServePlatform default`
  namespace entry and the operator created `kserve-platform-quota` from it (measurements.md "Platform foundation"), so
  the CR path works; the 8/14Gi values have never been applied.
- U32. Storage initializer copied `s3://models/base/<rev>` from SeaweedFS to `/mnt/models` in 2.3 s with annotations
  `s3-endpoint: s3:9000`, `s3-usehttps: "0"`, `s3-region`, `s3-useanoncredential: "false"`; no `s3-usevirtualbucket`
  or `s3-verifyssl` needed (measurements.md M0.5).
- U33. Idle free VRAM in a pod: 3873 MiB (first run, NO-GO), 4214 MiB, 4309 MiB (after Windows freed VRAM); Windows
  holds ~1.6-2.0 GiB not visible from WSL2; after serving removal 5075 MiB free at trainer start (measurements.md M0.1,
  M0.8).
- U34. Platform on the recreated cluster: `KServePlatform default` Ready in 72 s, 14 ClusterServingRuntimes
  (measurements.md "Platform foundation").

Not verified: merged-LoRA model serving (M3); SeaweedFS with auth (`-s3.config`) and a PVC (spike used `emptyDir`
and no auth config; M1); the storage initializer, boto3 and MLflow against SeaweedFS **with auth on** (M0.5 passed
without auth; M1); MLflow from the plain manifests with a PVC and at the 3Gi limit (spike used `emptyDir` and 2Gi;
M1); a full 3-epoch BS 4 x accum 2 run and its `peak_vram_mb` (M0 ran 50 steps; M2); the 8/14Gi quota applied through
the operator (the CR path itself worked at 4/12Gi, U35; M1); "no OOMKill in the final config" (inferred; M1/M2);
`amazon/aws-cli:2.17.0` digest (tag only); node allocatable/capacity on the recreated cluster (M1); behaviour when Windows takes more VRAM;
variant D (`hf-cu12`) and `torch==2.11.0` cu12x wheels; `NVIDIA_DISABLE_REQUIRE` under minikube (not needed);
stop annotation with a changed `storageUri`; quota requests vs limits for every pod (M1 `make render`); repeated
timings (each measured once); the 64 GB host total.

## Następny krok

After user approval only: start M1 (foundation and prerequisites: `make clean-spike` with the user's confirmation,
then build `make prereqs` / `make foundation` with SeaweedFS (auth on, PVC), the custom MLflow image and the 8/14Gi/1
quota, and pass AC1, AC2, AC2b and the M1 auth/persistence checks).
Consensus status: Architect and Critic approved iteration 2 and returned ITERATE on iteration 3; iteration 4 applies
their findings and has not been re-reviewed. Nothing starts until the user explicitly approves execution.

## Changelog

- Iteration 1: initial plan (D1-A upstream `-gpu` image chosen).
- Iteration 2 (Architect BLOCK, Critic ITERATE):
  - D1 re-decided: host driver 555.97 / CUDA 12.5 (U22) cannot run the CUDA 13.3 `-gpu` image (U12). Default is now
    C' (owned runtime, pinned CUDA 12.x `vllm/vllm-openai`), fallback D, A kept as a documented variant.
  - Trainer: CUDA-free base, `torch==2.6.0+cu124` pinned in `requirements.lock`, verified in M0.3a.
  - AC1: driver/CUDA compatibility check and WSL2/minikube memory checks; operator image presence moved into
    `foundation.sh` after build/load.
  - M0 rewritten as a gate table with thresholds, ordered fallbacks and `stop and escalate` per item.
  - RUN_ID propagation defined.
  - Non-blocking: S3 server fallback; `promoted=pending` + `registry.sh gc`; prompts state the format, shared
    normalisation with parity test; `loop.sh` errors on a missing gate tag; explicit `--no-serve-artifacts`;
    idempotency AC2b on objects; `run-job.sh` timeout and `FailedCreate` detection; U21, U22.
- Iteration 2 consensus (Architect APPROVE, Critic APPROVE) with accepted non-blocking improvements: M0.3b tag order
  (newest image CUDA <= 12.5 default); "16 GB" as minikube allocation, `MIN_WSL_MEM_MB` derived from M0.2;
  `config/serving-variants.env` records tag, CUDA and flags; explicit M0 run order; M0.1 floor 4 GB; quota-sum
  threshold.
- Iteration 3 (post-M0, 2027-01-01; not re-reviewed):
  - M0 marked DONE with per-row measured verdicts (table now cites `docs/measurements.md`); M1 is the next step.
  - S3 server: MinIO replaced by SeaweedFS (pinned digest, plain manifest `deploy/s3/seaweedfs.yaml`, same S3 Secret
    contract) in requirements, defaults, AC2/AC2b (`S3_WORKLOAD`), M1, risks, ADR, non-goals; M0.7 fallback text dropped.
  - D4 switched to B with the user's consent: `images/mlflow/Dockerfile` (MLflow 3.19.0 digest + boto3) and
    `deploy/mlflow/*.yaml`, `--workers=1`, `--no-serve-artifacts`, memory 3Gi; Helm chart marked as a conscious deviation.
  - Namespace quota set explicitly in the KServePlatform entry: cpu 8, memory 14Gi, gpu 1 (user decision); AC2 asserts
    the ResourceQuota by jsonpath (`1 14Gi 8`); `make render` asserts `quota.gpu: "1"`; quota-sum threshold now 14Gi
    (measured ~10.5Gi).
  - AC1 uses `MIN_WSL_MEM_MB=17920`, `MIN_MINIKUBE_MEM_MB=16384` from `config/versions.env`.
  - Trainer: batch 4 x grad-accum 2, pins incl. `numpy<2`; AC3 threshold `peak_vram_mb` <= 4608.
  - Serving: C' confirmed (`v0.8.5.post1`, CUDA 12.4.0, util 0.55, Ready ~51 s); D2-A confirmed, D2-B verified;
    `run-job.sh` waits for GPU quota `used` 0; smoke sends `temperature: 0`; M2 re-checks key case, normalisation and
    `em_base`.
  - Added U23-U34; "Not verified" list reduced to what M0 did not cover; open questions resolved/reworded; new open
    question on SeaweedFS plain manifest vs chart; M0 result addendum folded into the body.
- Iteration 4 (Architect ITERATE, Critic ITERATE on iteration 3; direct revision, 2027-01-01; not re-reviewed):
  - Blocker: minikube memory is 16852713472 B = 16072 MiB (15.7 GiB), not 16 GiB. `MIN_MINIKUBE_MEM_MB=16000`,
    `MIN_WSL_MEM_MB=17536` in `config/versions.env`; all 16 GiB/16384/17920 mentions corrected (requirements, drivers,
    defaults, AC1, M0.2, M5 README flags, risks, ADR, U31); AC1 gets a pass stub case at exactly 16852713472 B
    (8283750400 B still fails); dated note in `docs/measurements.md`.
  - GPU wait (`wait_gpu_free`, used by `run-job.sh` and `gpu-guard.sh`; AC7 wording): quota used 0 and no GPU pod
    `Pending`/`Running` incl. `deletionTimestamp`; `Succeeded`/`Failed` do not block; missing ResourceQuota or empty
    jsonpath fails, never read as 0; stub cases added to `tests/run_job_test.sh`.
  - SeaweedFS auth: `S3_ARGS` gains `-s3.config=/etc/seaweedfs/s3.json` (rendered by envsubst from the S3 Secret, one
    Admin identity); `S3_CHECK_IMAGE=amazon/aws-cli:2.17.0` (tag, not digest). M1 acceptance: auth on, wrong keys
    rejected, storage initializer and MLflow work with auth.
  - AC2/AC2b: `restartCount` == 0 and no `OOMKilled` in `lastState` for S3 and MLflow pods. M1 persistence checks
    (S3 object survives pod delete; registered model survives MLflow restart); PVCs `s3-data` 10Gi, `mlflow-db` 1Gi;
    risk rows corrected (AC2b does not cover restarts).
  - `make clean-spike` (`scripts/clean-spike.sh`) with explicit user confirmation, named object list, exit check,
    operator release check (`kserve-platform-operator` in `kserve-platform-system`); keeps `llm-team` and the vLLM image.
  - Node limits: removed the claim that the scheduler bounds CPU/memory; quota is the only admission bound; quota stays
    8/14Gi; `make render` asserts the co-running memory-limit sum <= 11Gi (10.5Gi planned); foundation prints node
    allocatable/capacity.
  - `make render` also asserts `spec.gpu.enabled: true` and `gpu.resourceName` unset or `nvidia.com/gpu`.
  - VRAM in MiB: `peak_vram_mb = max_memory_reserved / 2^20`; Job start floor 3584 MiB free; AC3 ceiling 3072 MiB
    (was 4608); "4 GB" wording removed outside M0 history.
  - Inferred vs measured: M0.2 "no OOMKill in final config", D4-B "exactly what M0.6 ran" and ADR "no untested default"
    toned down; Not verified extended (MLflow 3Gi, SeaweedFS auth+PVC, 3-epoch BS 4 run, 8/14Gi via the operator,
    aws-cli digest, node allocatable); U35 added (quota via the CR worked at 4/12Gi).
  - `S3_WORKLOAD=deployment/s3`, `MLFLOW_WORKLOAD=deployment/mlflow` (planned names) in `config/versions.env`; eval
    4Gi and promote 6Gi memory limits stated and included in the limit sum.
  - SeaweedFS plain-manifest question closed (accepted under "cheaper alternative", confirm at execution approval);
    vLLM OpenAI-path and base-model-as-v1 questions stay open.

## M0 result addendum

Folded into the body in iteration 3 (M0 table, D1-D4 verdicts, U23-U34). Details: `docs/measurements.md`.

## Consensus status (iteration 4) and M1 caveats

Architect APPROVE, Critic APPROVE on iteration 4 (2027-01-01), no blockers. Status stays `pending approval`: M1 starts only after
the user approves execution. Plain-manifest SeaweedFS (not a Helm chart) was explicitly accepted by the user on 2027-01-01 ("plain yaml is perfectly fine"); the open question is closed.

Non-blocking caveats to handle inside M1/M2 (from both reviews):
1. The 11Gi limit-sum counts `llm-team` pods only; derive it (16072 MiB - 1.5 GiB headroom - measured non-team pods) and have
   `make render` assert every term inside the max() requests a GPU.
2. M0.2 row should say the M1+ threshold is the 11Gi limit-sum, not the 14Gi quota.
3. Pin `-master.volumeSizeLimitMB` and `-volume.max` in `S3_ARGS` (volume auto-sizing on a 10Gi PVC is non-deterministic).
4. Mount the `s3-config` Secret outside `/etc/seaweedfs` (or `subPath: s3.json`) so image files are not hidden; name the key `s3.json`.
5. `strategy: Recreate` on the PVC-backed `s3` and `mlflow` Deployments (no two pods on one ReadWriteOnce PVC).
6. `enableServiceLinks: false` (or explicit `--port`) for MLflow, so the injected `MLFLOW_PORT` cannot break startup.
7. Add no-OOMKilled to AC4/AC5; list eval 4Gi, promote 6Gi, seed/copy 1Gi limits as never run.
8. VRAM risk row: margin against the new 3584 MiB floor is about 630-725 MiB (idle free 4214-4309 MiB).
9. AC2b idempotency hash must cover both the credentials Secret and `s3-config` (rendered `s3.json`).
