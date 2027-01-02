SHELL := /bin/bash
.DEFAULT_GOAL := help
.PHONY: help prereqs foundation verify-m1 clean-spike images-trainer data seed-base finetune eval promote serve serve-down smoke \
	render lint test-scripts test-py test

help: ## List targets
	@grep -E '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed 's/:.*## /\t/'

prereqs: ## AC1: check host, cluster and pins before anything is built
	scripts/prereqs.sh

foundation: ## AC2: operator, platform, S3 and MLflow
	scripts/foundation.sh

verify-m1: ## M1 live checks: persistence, auth, storage initializer, MLflow
	scripts/verify-m1.sh

clean-spike: ## Remove M0 spike objects (asks for confirmation)
	scripts/clean-spike.sh

images-trainer: ## Build the trainer image inside minikube if absent (tag = hash of Dockerfile + lock)
	scripts/run-job.sh image

data: ## Write the dataset to out/data locally and print its sha256 (VARIANT=good|bad)
	python3 data/generate.py --out out/data

seed-base: ## Copy the pinned base model to s3://models/base/<rev>/ (CPU Job)
	scripts/run-job.sh seed-base

finetune: ## AC3: LoRA fine-tune Job (VARIANT=good|bad, optional RUN_ID=<id>)
	scripts/run-job.sh finetune $(RUN_ID)

eval: ## AC4: eval Job and gate for RUN_ID=<id>
	@[ -n "$(RUN_ID)" ] || { echo "usage: make eval RUN_ID=<id>" >&2; exit 2; }
	scripts/run-job.sh eval $(RUN_ID)

promote: ## AC5: merge, upload, register and move alias production for RUN_ID=<id> (run tag gate must be pass)
	@[ -n "$(RUN_ID)" ] || { echo "usage: make promote RUN_ID=<id>" >&2; exit 2; }
	scripts/run-job.sh promote $(RUN_ID)

serve: ## AC5: InferenceService for alias production (fails with "no production version" if none), wait Ready
	scripts/serving.sh up

serve-down: ## Delete the InferenceService and wait until the GPU is free
	scripts/serving.sh down

smoke: ## AC5: one prompt to the served model from a curl Pod; answer must match the target format
	scripts/smoke.sh

render: ## Render manifests offline and assert the memory limit-sum
	scripts/render.sh

lint: ## shellcheck all scripts (skipped if not installed)
	@if command -v shellcheck >/dev/null; then shellcheck -x scripts/*.sh scripts/lib/*.sh tests/*.sh tests/stubs/* tests/stubs3/* tests/stubs4/*; \
	else echo "lint: shellcheck not installed, skipped"; fi

test-scripts: ## Offline script tests (stub binaries on PATH)
	@set -e; for t in tests/*_test.sh; do echo "== $$t"; bash $$t; done

test-py: ## Offline Python unit tests (stdlib unittest; pytest also runs them)
	python3 -m unittest discover -s tests -p 'test_*.py'

test: test-scripts test-py ## All offline tests
