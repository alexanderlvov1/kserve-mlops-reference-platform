# Variant hf-cu12 (fallback D): KServe's HF server (CPU build of v0.21.0) with vLLM removed and torch swapped to a
# CUDA 12.x wheel, so it can run on a driver reporting CUDA 12.5 (the upstream -gpu image needs CUDA >= 13.3).
# NOT VERIFIED: never built or run (M3 ships it as a manifest only). Open points, to settle on the first build:
#  - HF_BASE is a tag; resolve and pin its digest.
#  - whether torch 2.11.0 has a cu12x wheel and which is the lowest (cu126 assumed; it relies on CUDA minor-version
#    compatibility on a 12.5 driver, prereqs' cuda_ok reads HF_CU12_IMAGE_CUDA=12.x as 12.0).
#  - the upstream CPU Dockerfile builds its venv with `uv venv` (pip may be absent) owned by uid 1000, and sets
#    LD_PRELOAD to the CPU build's libiomp5.so, which the swap may remove; either can break this build or startup.
#  - whether swapping torch conflicts with the image's locked dependencies.
# Build inside minikube (as images/trainer):  minikube image build -t "$HF_CU12_IMAGE" images/hf-cu12
ARG HF_BASE=kserve/huggingfaceserver:v0.21.0
FROM ${HF_BASE}
ARG TORCH_VERSION=2.11.0
ARG TORCH_INDEX=https://download.pytorch.org/whl/cu126
RUN python -m pip uninstall -y vllm \
 && python -m pip install --no-cache-dir --index-url "${TORCH_INDEX}" "torch==${TORCH_VERSION}" \
 && python -c "import torch; assert torch.version.cuda and torch.version.cuda.startswith('12.'), torch.version.cuda"
