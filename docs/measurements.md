# M0 measurements

> **Note 2027-01-01 (plan iteration 4):** the `llm-team` quota is now `cpu: "8"`, `memory: "14Gi"`, `gpu: "1"` by
> user decision (development laptop). The `4` / `12Gi` values below are history from the spike; 8/14Gi has not been
> applied to a cluster yet (M1). The minikube container memory 16852713472 B is **16072 MiB (15.7 GiB)**, not 16 GiB
> as written below; `config/versions.env` now uses `MIN_MINIKUBE_MEM_MB=16000` and `MIN_WSL_MEM_MB=17536`
> (16000 + 1536). The "16384 + 1536 = 17920" row in M0.2 is superseded.

Status: **M0 complete, all rows go (see Verdicts).** Measured 2026-12-31 on the
user's WSL2 host with the user's existing minikube context `minikube`.

## M0.1 Cluster GPU path: GO (re-run); first run was NO-GO

| Measure | Value |
|---|---|
| Pod `nvidia/cuda:12.4.1-base-ubuntu22.04`, 1 GPU, `nvidia-smi` | Succeeded |
| Driver / CUDA seen in pod | 555.97 / 12.5 (NVIDIA-SMI 555.51) |
| GPU | RTX 4050 Laptop, 6141 MiB total |
| Used / free VRAM, idle, in pod | 2049 MiB / **3873 MiB** (host `nvidia-smi` just before: 2053 / 3869) |
| Threshold (plan) | free VRAM >= 4 GB (4096 MiB) |
| Verdict | **NO-GO**: 3873 MiB < 4096 MiB (also < 4000 MB). Plan lists no fallback for M0.1: stop and escalate. |

Windows holds about 2 GiB of VRAM at idle (no processes visible from WSL2). Freeing it (closing GPU-using
Windows apps, browser hardware acceleration) might lift free VRAM above 4096 MiB; that was not attempted.

## Environment facts found (relevant to M0.2, not a full M0.2 run)

- WSL2 `free -m` total: 31912 MiB (so the WSL2 cap is not the 16 GB limit; Windows host total unknown).
- Node allocatable memory 32678244 Ki (about 31 GiB); `docker inspect minikube` HostConfig.Memory = 8283750400
  bytes (about 7.9 GiB). **The minikube container memory limit is about 7.9 GiB, not the 16 GB the plan assumes.**
  `minikube config get memory` is unset (container created with an explicit flag or a different config).
- The cluster already runs cert-manager, `kserve-platform-operator` and `kserve-controller-manager` from the
  earlier operator GPU test.
- Not measured: serving/fine-tune peaks, M0.3a to M0.9.

## M0.1 re-run (2026-12-31, after the user freed VRAM)

| Measure | Value |
|---|---|
| Pod, 1 GPU, `nvidia-smi` | Succeeded |
| Driver | 555.97 |
| Used / free VRAM, idle, in pod | 1708 MiB / **4214 MiB** |
| Verdict | **GO**: 4214 MiB >= 4096 MiB. Margin is only 118 MiB, so it depends on Windows not growing its VRAM use. |

First run (3873 MiB free) is kept above as history. The `m0-spike` namespace was deleted afterwards.

## M0.1 and cluster state after the minikube recreate (2026-12-31)

- minikube recreated by the user: container memory 16852713472 B (16 GiB), 4 CPUs; node advertises
  `nvidia.com/gpu: 1`. Cluster is fresh (only coredns): cert-manager, operator and KServe must be reinstalled.
- M0.1 re-run on it: pod Succeeded, driver 555.97, VRAM used/free 1613 / **4309 MiB**. Verdict **GO**
  (>= 4096 MiB; margin 213 MiB).
- The earlier "minikube memory is 7.9 GiB" finding applies to the old cluster only.

## Platform foundation on the recreated cluster (2026-12-31)

Installed by hand for the spike: cert-manager v1.19.2, operator at commit 2be6007 (image
`kserve-platform-operator:2be600725666`, built on the host and loaded with `minikube image load`), `KServePlatform
default` (v0.21.0, local, RawDeployment, `gpu.enabled`) with namespace `llm-team`.

- `kubectl wait kserveplatform/default --for=condition=Ready`: met in 72 s. 14 ClusterServingRuntimes present.
- **Plan gap found:** a `spec.namespaces[]` entry without `quota` creates no ResourceQuota at all (`quotaHard`
  returns empty when `Quota == nil`). The plan's `deploy/platform/kserveplatform.yaml` must set
  `quota: {cpu: "4", memory: "12Gi", gpu: "1"}`. With it, `kserve-platform-quota` hard =
  `requests.cpu=4, requests.memory=12Gi, requests.nvidia.com/gpu=1`. (GPU-quota-of-1 guard works only with this.)

## M0.7 S3 server: MinIO NO-GO, fallback 2 (SeaweedFS) GO

| Measure | Value |
|---|---|
| `quay.io/minio/minio:latest` and two pinned RELEASE tags | pull fails: `unauthorized` |
| `docker.io/minio/minio:*`, `docker.io/bitnami/minio:latest` | not found / access denied |
| Fallback 1 (last published MinIO by digest) | none found with the tags tried; not exhaustive |
| Fallback 2: `chrislusf/seaweedfs@sha256:0a796e4ce986c7ebe3993de8b356ef5c702fe113f18ce999b82f872170e98bae` (755 MB), `weed server -s3` | pulled; Pod Ready; `aws s3 mb`, `cp` put and get, `ls` all work with static credentials; RSS about 92 MB |
| Verdict | **GO via fallback 2.** Plan wording to change: MinIO becomes SeaweedFS (same S3 Secret contract). Garage image also pulls (not tested). |

Spike used `emptyDir` storage and unauthenticated-style static keys; real auth config is M1 work.

## M0.6 Registry: GO via fallback 1 (custom image)

| Measure | Value |
|---|---|
| `ghcr.io/mlflow/mlflow@sha256:a4d5f76fe30e96644497b5d9ec8956364b73f4a5e6164806df1536926437a056` (MLflow 3.19.0, 975 MB) | `boto3` **not importable** |
| `--no-serve-artifacts`, `--default-artifact-root` | accepted by `mlflow server --help` |
| Fallback 1: `FROM` that digest + `pip install boto3` | server Ready; `create_registered_model`, `create_model_version(source="s3://models/qwen25-05b-format/RUN1/")`, `set_registered_model_alias(production)`, alias read returned the same source; run with tag `lifecycle.run_id` found by `search_runs`; artifact URI `s3://mlflow/...` |
| Verdict | **GO via fallback 1** (`images/mlflow/Dockerfile` needed). Helm chart path not tried; spike used a plain Deployment. |

**Memory finding (feeds M0.2):** MLflow 3.19 with default workers was **OOMKilled at 1 GiB** within about 10 s,
6 restarts. With `--workers=1` and a 2 GiB limit it is stable, but RSS sat at 2.10 GB (cgroup usage 2.12 GB,
peak 2.13 GB), i.e. at the limit, so 2 GiB has no headroom; the plan's "MLflow 512 Mi" fallback is not viable.
Use at least 3 GiB or investigate what the server allocates. Quota sum with MLflow 3 GiB + S3 0.5 GiB + serving
6 GiB = 9.5 GiB <= 12 GiB (before seed/copy Jobs).

Node memory with platform + S3 + MLflow idle: `docker stats` 4.1 GiB of 15.7 GiB.

## M0.5 Storage initializer reads the S3 server: GO (no fallback needed)

Base model `Qwen/Qwen2.5-0.5B-Instruct` revision `7ae557604adf67be50417f59c2c2f167def9a775` seeded by a CPU Job to
`s3://models/base/<rev>/` (7 files, downloaded from Hugging Face by the Job). ISVC with `serviceAccountName: llm-sa`
and a Secret annotated `serving.kserve.io/s3-endpoint: s3:9000`, `s3-usehttps: "0"`, `s3-region`,
`s3-useanoncredential: "false"`: init container logged `Successfully copied s3://models/base/<rev> to /mnt/models`
in 2.3 s. No `s3-usevirtualbucket` or `s3-verifyssl` annotation was needed on SeaweedFS.

## M0.3a Trainer CUDA: GO

Image `python:3.11-slim` + `torch==2.6.0` from `https://download.pytorch.org/whl/cu124` (build 794 s). In a GPU pod:
`torch 2.6.0+cu124, cuda 12.4, is_available True`, RTX 4050 capability (8, 9), bf16 matmul OK, free VRAM at start
5075 MiB of 6140. No minor-version compatibility needed. (numpy absent in the base: pin `numpy<2` in requirements.)

## M0.3b Serving CUDA (C'): GO on the default tag, no `NVIDIA_DISABLE_REQUIRE`

| Item | Value |
|---|---|
| Chosen tag | `vllm/vllm-openai:v0.8.5.post1` = newest tag with image `CUDA_VERSION=12.4.0` (v0.9.0 is 12.8.1). Digest `sha256:c48cf118e1e6e39d7790e174d6014f7af5d06f79c2d29d984d11cbe2e8d414e7`; image size 17.3 GB on disk (about 8.6 GB compressed) |
| `NVIDIA_REQUIRE_CUDA` | `cuda>=12.4 ...`, satisfied by driver CUDA 12.5 |
| Runtime | namespaced `ServingRuntime vllm-cu12`, `supportedModelFormats: [{name: vLLM, autoSelect: true}]`, command `python3 -m vllm.entrypoints.openai.api_server`, args `--model=/mnt/models --served-model-name={{.Name}} --port=8080 --max-model-len=1024 --gpu-memory-utilization=0.55 --enforce-eager`, env `HF_HOME=/tmp`, `VLLM_CONFIG_ROOT=/tmp`, `/dev/shm` emptyDir Memory 1Gi, limits cpu 2, memory 6Gi, 1 GPU |
| ISVC (RawDeployment) | `modelFormat: {name: vLLM}`, `runtime: vllm-cu12`; **Ready in 51 s** with the image already on the node |
| Endpoints | predictor Service `base-predictor:80`; `GET /v1/models` 200 (`max_model_len` 1024); `POST /v1/chat/completions` returned `Name=Anna;City=Paris;Year=2023.` for the base model |
| Caveats | vLLM applies the model's `generation_config` defaults (temperature 0.7, top_k 20, repetition_penalty 1.1) unless the request sets `temperature` (eval/smoke must send `temperature: 0`). The base model capitalises keys (`Name=`), so the plan's `em_base` is low, which suits the gate. |

## M0.9 vLLM on sm89 under WSL2: GO

Logs: platform `cuda` detected; V1 engine; `Using Flash Attention backend on V1 engine`; FlashInfer top-p/top-k
sampling; `Using 'pin_memory=False' as WSL is detected` (performance warning only); model loading 0.93 GiB in 0.9 s;
GPU KV cache 63,312 tokens at utilization 0.55; engine init 0.9 s.

## M0.4 VRAM: GO via fallback

| Workload | Result |
|---|---|
| Serving (`gpu-memory-utilization=0.55`) | host used 3988 MiB with it vs 1563 MiB after it was removed: **about 2.4 GiB** for serving. Free at Ready 1934 MiB. Threshold `util <= free/total - 0.05` = 0.83 - 0.05 = 0.78: 0.55 satisfies it. Lower utilization was not needed. |
| Trainer, 50 steps LoRA r16, bf16, max length 256, `BS=8` | loss 4.19 to 0.116; `max_memory_reserved` **4616 MiB**: 8 MiB over the 4608 MiB threshold, so **fail by margin** |
| Fallback `BS=4` (accumulate 2 for effective 8) | reserved **2908 MiB** (allocated 2054), 5.8 s: **GO** |
| Fallback `BS=8` + gradient checkpointing | reserved 3728 MiB, 9.6 s: GO |

Spike used `transformers==4.51.3`, `peft==0.15.2`, `accelerate==1.6.0`, `numpy<2`, installed at run time (not yet
pinned in a lockfile). Note the dataset was a throwaway 400-example generator, not the planned `data/generate.py`.

## M0.8 GPU handoff: GO

| Measure | Value |
|---|---|
| Delete ISVC, then quota `requests.nvidia.com/gpu` used | 0 after **2.4 s** (stop-annotation `serving.kserve.io/stop=true`: **2.0 s**, pod removed, ISVC kept) |
| Resume from stop annotation to Ready | 47 s |
| Pod created 1 s after the delete | **rejected by quota** (`exceeded quota ... used 1, limited 1`): terminating pods are counted, so the one-GPU guard works. A bare Pod is not retried; a Job would retry (FailedCreate). `run-job.sh` must wait for quota 0 or tolerate FailedCreate |
| Free VRAM at trainer start after handoff | 5075 MiB (>= 4096) |
| VRAM after serving removed | released fully (host used 1563 MiB, the Windows share) |

D2-B (stop annotation) works on RawDeployment and keeps the ISVC object; D2-A (delete/recreate) stays the plan's
choice and is also fine. The stop-annotation variant was tested only for stop and resume, not with a changed
`storageUri`.

## M0.2 RAM budget: GO (with an MLflow adjustment)

| Measure | Value |
|---|---|
| WSL2 `free -m` total | 31912 MiB (Windows host total not read; `.wslconfig` not found under `/mnt/c/Users/*`) |
| minikube container limit | 16852713472 B (16 GiB), 4 CPUs |
| Idle (operator, KServe, cert-manager, SeaweedFS, MLflow) | `docker stats` 4.1 GiB |
| During serving | 7.7 GiB (`docker stats`); serving container peak cgroup usage 2.69 GB (RSS 1.69 GB) |
| During fine-tune | container peak 2.69 GB (BS=8 with checkpointing) |
| OOMKills | MLflow at 1 GiB only (see M0.6); none for serving or trainer; swap untouched (8192 MiB free at last look) |
| Quota-sum | SeaweedFS 0.5 GiB + MLflow 3 GiB (proposed) + serving 6 GiB (never with trainer 6 GiB) = 9.5 GiB, plus seed/copy Job 1 GiB = 10.5 GiB <= 12 GiB. Fits. Requests vs limits not yet reconciled: quota counts requests (4 GiB serving request in the spike), which is easier |
| `MIN_WSL_MEM_MB` | minikube 16384 + 1536 headroom = **17920** (this host has 31912) |

## Verdicts

| Row | Verdict |
|---|---|
| M0.1 | GO |
| M0.2 | GO (MLflow memory raised to 3 GiB; MinIO limits irrelevant, SeaweedFS ~92 MB RSS) |
| M0.3a | GO (cu124 default) |
| M0.3b | GO (C' default tag, no disable-require) |
| M0.4 | GO via fallback (trainer BS 4 or gradient checkpointing; serving util 0.55) |
| M0.5 | GO |
| M0.6 | GO via fallback 1 (custom MLflow image with boto3) |
| M0.7 | GO via fallback 2 (SeaweedFS replaces MinIO; MinIO images not pullable) |
| M0.8 | GO |
| M0.9 | GO |

**D1 confirmed (C'), D2 confirmed (A, B works), D3 not exercised against a real merged model (alias to S3 source works),
D4: Helm chart not tried, plain Deployment with a custom image used; the plan's Helm wording needs the user's consent
if the chart route is dropped.**

## Not verified

Merged-LoRA model serving (M3); real MLflow Helm chart; SeaweedFS persistence and auth hardening (spike used
`emptyDir` and static keys); behaviour when Windows takes more VRAM (margin was 213 to 1330 MiB across runs);
`hf-cu12` variant D (not needed); stop annotation with a changed `storageUri`; multiple repeats of any timing.

## Spike objects left in `llm-team`

SeaweedFS `s3`, MLflow `mlflow` (+ test model `t`, run `R1` in its emptyDir DB), ConfigMaps `t-py`, `seed-py`,
`train-py`, Secret `s3-creds`, ServiceAccount `llm-sa`, ServingRuntime `vllm-cu12`, Job `m04-train`, Job `seed-base`.
Images in the node: `mlflow-s3:spike`, `trainer-cu124:spike`, `vllm/vllm-openai:v0.8.5.post1`.

## M1 results (2027-01-01, live on the user's minikube; see `scripts/` and `out/`)

| Check | Result |
|---|---|
| AC1 `make prereqs` | OK: driver 555.97, CUDA 12.5, WSL2 31912 MiB, minikube 16072 MiB, variant vllm-cu12 |
| AC2 `make foundation` | OK after fixes below; quota prints `1 14Gi 8`; S3 and MLflow restartCount 0, no OOMKilled; right S3 keys accepted, wrong keys rejected; MLflow `/health` 200 |
| AC2b second `make foundation` | OK: snapshot identical (`out/snap-before.txt` vs `out/snap-after.txt`), operator image ID unchanged, no rebuild |
| Storage initializer + auth on | OK (`initializer-entrypoint s3://...` copied, 0.3-0.5 s) |
| S3 / MLflow persistence | OK across `rollout restart` (object and registered model read back) |
| MLflow boto3 + auth on | OK: `s3://` version, alias, artifact upload |
| 1.1 GB object roundtrip | OK, byte-identical (`cmp`) |
| Node capacity | allocatable/capacity report the WSL VM: 20 CPU, 32678244 Ki, 1 GPU; the quota is the only admission bound |

Findings fixed during M1: (1) `kubectl run --overrides` merge dropped image/command for the aws-cli check pod: image and command
now go in the override; (2) `minikube image build -f` resolved against the wrong dir: build by context; (3) SeaweedFS
`-volume.max=8` was exhausted by one bucket (each collection pre-allocates ~7 volumes): now `-volume.max=40
-master.volumeSizeLimitMB=512`, confirmed by `InsufficientStorage` before and a clean upload after; (4) `verify-m1.sh` check 3 first
masked that failure via `grep`; (5) deleting a PVC-backed pod (instead of `rollout restart`) briefly runs two pods on one volume: two
MLflow pods raced the SQLite migration (restartCount 1); `Recreate` only protects rollouts, so the persistence check uses
`rollout restart`, not pod delete; (6) `clean-spike` now removes exited containers that pin a spike image.

### M1 Phase 4 validation fixes (2027-01-01)
Three reviewers (architect, security, code) found masked-failure checks and missing guards. Fixed and re-run live:
- MLflow persistence and alias checks now assert the source value (a pipe through `tail` hid the exit status). Re-run: `persisted alias s3://models/m1-test/<id>/`.
- Wrong-S3-keys check requires an auth error (`InvalidAccessKeyId`/`AccessDenied`/`SignatureDoesNotMatch`), not any failure.
- `clean-spike.sh` exit check no longer swallows kubectl failures, waits for pods before removing images, drops the `CONFIRM` env bypass, shows the context; it lists that all InferenceServices in the namespace are deleted. 3 negative tests added.
- All mutating scripts refuse a kubectl context other than `minikube` (`require_minikube_context`); the GPU guard dies if the pod listing fails.
- Pins: `boto3==1.45.11` (the version already in the image), `S3_CHECK_IMAGE` by digest. Secret values are quoted in the template; snapshot now hashes the ServiceAccount `.secrets` and annotations.
- AC2b re-run on the final manifests: `make foundation` took 27 s, snapshots and both image IDs (operator, mlflow-s3) identical.

Still NOT verified (tracked for M2/M3): the `llm-sa` -> `s3-creds` annotation -> env injection path (needs an InferenceService); render limit-sum uses plan constants for job Pods until M2 manifests exist; S3 keys visible in check-pod env; no pod securityContext or NetworkPolicy; MLflow runs without auth and with its security middleware disabled (in-cluster dev only); SeaweedFS master/volume/filer ports unauthenticated inside the pod network; `out/` logs are gitignored; test objects `m1-*` remain in MLflow and the models bucket.

## M2 results (2027-01-01)
Live on the user's minikube, one RTX 4050 (5038 MiB free at start). Trainer image `trainer-cu124:cf1dde3aeeaa` built inside minikube; base model seeded to `s3://models/base/7ae557604adf67be50417f59c2c2f167def9a775/` (7 files, 1 Gi limit enough).
| Check | Result |
|---|---|
| AC3 good: full 3 epochs, batch 4 x accum 2 | `peak_vram_mb` 2258 (ceiling 3072); finetune pod restartCount 0, no OOMKill |
| AC3 bad | `peak_vram_mb` 2578 (ceiling 3072) |
| AC4 good (run `20270101-133250-good`) | em_base 0.0, em_adapter 100.0, delta 100 pp, `gate=pass` |
| AC4 bad (run `20270101-133438-bad`) | em_base 0.0, em_adapter 0.0, delta 0 pp, `gate=fail` |
| Three repeated evals (good) | result JSON identical in all three |
| em_base <= 70 | yes (0.0) |
U29 re-check: base em is 0 mainly due to key case alone: 77 of 100 base answers match the format except for letter case (`Name=` vs `name=`). Kept as is: the gate needs the adapter to learn the exact format. Caveat: em_adapter 100 on a 300-example synthetic task means the gate is easy to pass; the negative variant (bad targets) is what shows it discriminates.
Finding: `kubectl get events -o jsonpath='{.items[-1:]...}'` errors on an empty list (real kubectl); the offline stub had hidden it. Now `-o json | jq`, and the stub emits JSON.
Not verified: GPU eval/finetune with Windows holding more VRAM; AMD/Intel; eval 4Gi under load beyond these runs (no OOMKill seen).

### M2 Phase 4 fixes (2027-01-01)
Architect APPROVE (WATCH), security no blockers, code APPROVE. Fixed: trainer image tag now includes `TRAINER_BASE`; `run-job.sh` refuses to replace a still-running Job and deletes a timed-out Job (it held the GPU); eval requires a FINISHED fine-tune run with `peak_vram_mb` and the same `QWEN_REVISION`; finetune sets tag `ac3_vram` and fails above the 3072 MiB ceiling. Re-run live (rebuilt image): run `20270101-133944-good` peak 2258 MiB, `gate=pass`, repeated eval OK. Wording note: "identical" means the printed summary JSON (em_*, gate, counts) was equal in three evals; `result.json` samples were not saved per run.
Open (backlog, not fixed): `em_base` > 70 is only a warning; stub kubectl does not check argument strings; Jobs run as root with default SA token and no securityContext; requirements.lock pins direct dependencies only (no hashes), base image by tag; shared ConfigMap `lifecycle-code`; last micro-batch of an epoch is scaled by 1/accum; NS and numeric env not validated before envsubst; `download_prefix` not confined to dest; no linter (shellcheck/ruff) installed.

## M3 results (2027-01-01)
Live on the user's minikube, vLLM variant `vllm-cu12` (the only variant verified; `hf-cu12` and `hf-upstream-gpu` are manifests only and were never built or run).
| Check | Result |
|---|---|
| `make serve` with no production alias | exit non-zero, "no production version" |
| `make promote RUN_ID=20270101-133944-good` | Complete in 24 s; merged model checked (20/20 outputs equal to adapter, min 19), 9 objects uploaded and listing matched; version 1, alias `production`, tags `promoted=true`, `lifecycle.run_id` |
| `make serve` | ISVC `qwen25-format` Ready in 33 s; `storageUri` = `s3://models/qwen25-05b-format/20270101-133944-good/` = alias source |
| llm-sa -> s3-creds annotations -> storage initializer with S3 auth ON | verified: pod `serviceAccountName=llm-sa`, init `storage-initializer` Completed (this closes the M1 "not verified" item) |
| `make smoke` (temperature 0) | SMOKE PASS `name=Greta;city=Lisbon;year=1987` |
| restarts / OOMKilled | 0 / none on the serving pod and on the promote Job |
After the run `make serve-down` freed the GPU (quota used 0).
Not verified: promote under a full GPU/Windows VRAM squeeze; MLflow REST error shapes beyond the missing-model case; `SMOKE_IMAGE` pinned by tag only.

### M3 Phase 4 fixes (2027-01-01)
Architect APPROVE (WATCH), security no blockers, code APPROVE. Fixed: ISVC `deploymentStrategy: Recreate` (a rolling update would need a second GPU pod and stall on quota 1; confirmed live: Deployment strategy is Recreate); `registry.sh gc` refuses while a promote Job is active (and fails if the Job list cannot be read), with stub tests; model versions created with `run_id` (existing version 1 predates this: `run_id` empty); the GPU-wait timeout message hints `make serve-down`. Re-run live: promote again (reused version 1), serve, smoke PASS, first live `registry.sh gc` (deleted 0, alias version kept), serve-down.
Note: the "no production version" case ran live (no registered model yet) but its output was not saved to `out/`; the "alias missing on an existing model" error shape was checked by a reviewer against MLflow 3.19.0 (HTTP 400 INVALID_PARAMETER_VALUE).
Backlog (not fixed): re-promoting a run re-merges and overwrites the S3 prefix of an existing version (needs an alias-only rollback); stale extra objects under a RUN_ID prefix block a re-promote; `resolve` ignores version `status` and only warns on `promoted!=true`; `SMOKE_IMAGE` and the hf runtimes' images are tag-pinned; smoke pod has no securityContext; `ISVC_NAME`/`SERVING_VARIANT`/`PROD_VERSION` unvalidated; `download_prefix` not confined to dest; promote `LookupError` shows a traceback; hf-cu12 and hf-upstream-gpu never built or run.
