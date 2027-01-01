# Deep Interview Spec: LLM Lifecycle Reference on kserve-platform-operator

## Metadata
- Interview ID: n/a (state tool not used; state kept in conversation)
- Rounds: 5 (plus Round 0 topology)
- Final Ambiguity Score: 17.7%
- Type: greenfield (repo holds only LICENSE and a one-line README; the operator repo is an external dependency)
- Generated: 2026-12-31
- Threshold: 0.2
- Threshold Source: default
- Initial Context Summarized: no
- Status: PASSED

## Clarity Breakdown
| Dimension | Score | Weight | Weighted |
|-----------|-------|--------|----------|
| Goal Clarity | 0.88 | 0.40 | 0.352 |
| Constraint Clarity | 0.82 | 0.30 | 0.246 |
| Success Criteria | 0.75 | 0.30 | 0.225 |
| **Total Clarity** | | | **0.823** |
| **Ambiguity** | | | **0.177** |

## Topology
| Component | Status | Description | Coverage / Deferral Note |
|-----------|--------|-------------|--------------------------|
| Platform foundation | active | Installs the operator and a GPU-enabled KServePlatform plus a team namespace with GPU quota, MinIO and MLflow, on a user-provided cluster | Constraints, AC 1-2 |
| Serving | active | One small LLM served as a KServe InferenceService on the single GPU | AC 5-6 |
| Fine-tune and evaluate | active | LoRA fine-tune of a ~0.5B model and an eval gate, as Kubernetes Jobs | AC 3-4, 6 |
| Model/artifact registry | active | MLflow (tracking + model registry) over in-cluster MinIO storage | AC 3, 5 |
| Delivery and observability | deferred | CI/CD or GitOps wiring and metrics/dashboards for the serving path. Deferred by the user at Round 0 (2026-12-31): needs no GPU and can follow the first version | Not covered in v1 |

## Goal
Provide a small, readable reference that demonstrates one eval-gated promotion loop for an LLM on top of `kserve-platform-operator`: LoRA-fine-tune a small base model, evaluate it against the base on a held-out set, log the run and register the result in MLflow, and only when the gate passes, serve the merged model as a KServe InferenceService. If the gate fails, the production pointer is unchanged and the previous production version is what gets (re)deployed. The whole loop runs on one NVIDIA RTX 4050 (6 GB) under WSL2 with a user-provided minikube (16 GB RAM, 4 CPUs).

The reference does not create the cluster. It installs the operator chart (pinned git tag or commit, with a local-path override for development), applies one `KServePlatform` with `gpu.enabled`, a team namespace with a GPU quota, and installs MinIO and MLflow from pinned Helm charts.

## Constraints
- Single GPU (`nvidia.com/gpu: 1`), 6 GB VRAM shared with Windows under WSL2. Only one GPU workload at a time.
- Sequential GPU use: the serving pod is scaled to zero while the fine-tune and eval Jobs run; afterwards a single InferenceService is deployed (promoted version, or previous production version if the gate fails). No live serving during training in v1; the docs say a multi-GPU cluster would keep serving.
- Orchestration is plain Kubernetes Jobs plus one driver script (Make targets). No Kubeflow Pipelines or Argo Workflows in v1.
- Registry is MLflow (tracking and model registry) over in-cluster MinIO. Architectural note: MLflow's footprint on 16 GB is not yet measured.
- Model: ungated ~0.5B model (Qwen2.5-0.5B-Instruct); no Hugging Face token required.
- The adapter is merged into the base weights at promotion and the merged model is served. Serving a LoRA adapter on top of the base in KServe's runtime is NOT assumed to work (unverified).
- Cluster prerequisites are the user's: NVIDIA device plugin and cert-manager already installed and checked up front by the reference. The operator does not install them.
- The operator does not choose runtime images; this reference supplies its own InferenceService and must confirm a GPU-capable Hugging Face runtime is available in the KServe version pinned by the operator.

## Non-Goals
- Creating the Kubernetes cluster, installing GPU drivers, the device plugin or cert-manager.
- Delivery and observability (CI/CD, GitOps, dashboards): deferred.
- Zero-downtime promotion, multi-GPU or GPU time-slicing.
- Models above ~0.5B in v1, gated models, large real datasets, distributed training.
- Kubeflow Pipelines, Argo Workflows, a hosted model registry.
- AMD or Intel GPU verification.

## Acceptance Criteria
- [ ] 1. Prerequisite check: the driver script fails fast with a clear message if no node advertises `nvidia.com/gpu`, cert-manager is missing, or the operator image/chart is unavailable.
- [ ] 2. Foundation: the reference installs the pinned operator, applies a `KServePlatform` with `gpu.enabled` that reaches Ready with the GPU prerequisite satisfied, creates the team namespace with a GPU quota, and installs MinIO and MLflow (both Ready).
- [ ] 3. Fine-tune: a Job LoRA-fine-tunes Qwen2.5-0.5B-Instruct on a small synthetic fixed-output-format dataset on the GPU, and the run (parameters, metrics, adapter) is logged in MLflow, within the 6 GB limit.
- [ ] 4. Eval gate: an eval Job scores the adapter and the base model on a held-out set by exact-match of the required format; the gate passes only if the adapter beats the base by a configured margin; the result is stored in MLflow.
- [ ] 5. Promote and serve: on a pass, the adapter is merged, the merged model is registered as a new MLflow model version, the production pointer moves to it, and a KServe InferenceService serving it answers a test prompt in the expected format.
- [ ] 6. Negative case: with a deliberately bad adapter, the gate fails, the production pointer is unchanged, nothing new is registered as production, and the previous production version is the one redeployed and answering.
- [ ] 7. A single command (`make e2e-llm`) runs criteria 1-6 on the target machine and reports pass/fail per criterion; GPU workloads run sequentially.
- [ ] 8. The README documents prerequisites, the single-GPU sequencing, and what is not verified.

## Assumptions Exposed & Resolved
| Assumption | Challenge | Resolution |
|------------|-----------|------------|
| The lifecycle is "serve a model" | What is one pass through the lifecycle? (Round 1) | Eval-gated promotion loop: fine-tune, evaluate, register, promote |
| Heavy MLOps stack is fine | 16 GB / 4 CPUs (Round 2) | Jobs plus driver script; MLflow chosen by the user as registry over MinIO (instead of the lighter MinIO-only marker approach) |
| Old version keeps serving during training | One GPU cannot host two pods (Contrarian, Round 4) | Sequential GPU use, scale serving to zero; production pointer semantics |
| KServe serves LoRA adapters | Unverified | Merge adapter into weights and serve the merged model |
| Reference creates the cluster | Scope (Round 5) | No: user-provided cluster; reference installs operator, MinIO, MLflow |

## Technical Context
Greenfield repo; depends on `kserve-platform-operator` (/home/alexa/GiTws/kserve-platform-operator, pushed to origin/main). Facts from that repo, as of commit 2be6007:
- One cluster-scoped `KServePlatform` named `default` manages three pinned KServe v0.21.0 Helm releases (kserve-crd, kserve-resources, kserve-runtime-configs). Only v0.21.0 is supported.
- `spec.gpu.enabled` adds an informational GPU capacity check and a GPU quota entry for bootstrapped team namespaces; `spec.gpu.resourceName` defaults to `nvidia.com/gpu`. The operator installs no drivers, device plugin or runtime images.
- Verified there: kind e2e with a sklearn InferenceService answering a prediction; `make test-e2e-gpu` passed once (2 real specs) on WSL2 with an RTX 4050 and minikube (maintainer-reported, versions not recorded): KServePlatform Ready and a pod requesting 1 GPU ran `nvidia-smi -L`.
- NOT verified there: GPU model serving through an InferenceService, KServe's Hugging Face runtime on this GPU, LoRA adapters, Serverless mode, macOS.
- The operator image must be loaded into the cluster (`minikube image load`); this reference must handle or document it.

## Open Assumptions
Points the interview did not settle, with the default to use:
- Dataset size: ~300 synthetic training examples, ~100 held-out; defaults adjustable.
- Gate margin: adapter must beat base exact-match by at least 10 percentage points; adjustable.
- Which Hugging Face runtime and image serves the merged model, and its vLLM memory settings (`gpu-memory-utilization`, `max-model-len`): choose during planning after checking what v0.21.0 ships; fall back to a custom small serving image if needed.
- MLflow backing store: SQLite or a small Postgres; default SQLite, with MinIO as artifact store.
- Pinned versions of MinIO and MLflow Helm charts and the operator tag: pick at implementation time.
- Fine-tune library and settings (e.g. PEFT/TRL, 4-bit or not): choose so it fits 6 GB.
- Whether MLflow plus MinIO plus KServe plus the operator fit the 16 GB minikube together: unmeasured; first implementation step should measure it.

## Ontology (Key Entities)
| Entity | Type | Fields | Relationships |
|--------|------|--------|---------------|
| Base model | core domain | Qwen2.5-0.5B-Instruct | Fine-tuned into a LoRA adapter |
| LoRA adapter | core domain | weights, training params | Evaluated by eval Job; merged into base on promotion |
| Eval result | core domain | metric, margin, pass/fail | Gates promotion; stored in MLflow |
| MLflow registry | supporting | runs, model versions, production pointer | Backed by MinIO |
| MinIO store | supporting | buckets | Holds artifacts and model files |
| InferenceService | supporting | merged model, GPU request | Serves the production version; created via the operator's KServe |
| KServePlatform | external system | spec.gpu, namespaces[] | Provided by kserve-platform-operator |
| Synthetic dataset | supporting | train/held-out split | Input to fine-tune and eval |

## Ontology Convergence
| Round | Entity Count | New | Changed | Stable | Stability Ratio |
|-------|-------------|-----|---------|--------|----------------|
| 1 | 5 | 5 | - | - | - |
| 2 | 6 | 1 | 0 | 5 | 100% of prior |
| 3 | 7 | 1 | 0 | 6 | 100% of prior |
| 4 | 7 | 0 | 0 | 7 | 100% |
| 5 | 8 | 1 | 0 | 7 | 100% of prior |

## Interview Transcript
<details>
<summary>Full Q&A (5 rounds + Round 0)</summary>

### Round 0
**Q:** Topology of 5 components (platform foundation, serving, fine-tune/evaluate, registry, delivery/observability)?
**A:** Looks right; defer component 5.

### Round 1
**Q:** What is one pass through the lifecycle? Recommended: eval-gated promotion loop.
**A:** Yes. **Ambiguity:** 69% (Goal 0.55, Constraints 0.20, Criteria 0.10)

### Round 2
**Q:** Jobs + driver script + MinIO, no MLflow/Argo/Kubeflow?
**A:** Use MLflow for registry (instead of the recommendation). **Ambiguity:** 61% (0.60, 0.40, 0.10)

### Round 3
**Q:** Acceptance test: Qwen2.5-0.5B, synthetic format task, eval gate, merged model, negative test?
**A:** Yes. **Ambiguity:** 34% (0.75, 0.50, 0.70)

### Round 4
**Q:** Contrarian: one GPU cannot serve and train at once. Sequential GPU use, scale serving to zero?
**A:** Yes. **Ambiguity:** 26% (0.80, 0.70, 0.70)

### Round 5
**Q:** Foundation boundary: user-provided cluster, pinned operator, own MinIO + MLflow?
**A:** Yes. **Ambiguity:** 17.7% (0.88, 0.82, 0.75)
</details>
