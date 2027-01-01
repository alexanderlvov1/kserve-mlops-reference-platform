SHELL := /bin/bash
.DEFAULT_GOAL := help
.PHONY: help prereqs foundation verify-m1 clean-spike render lint test-scripts test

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

render: ## Render manifests offline and assert the memory limit-sum
	scripts/render.sh

lint: ## shellcheck all scripts (skipped if not installed)
	@if command -v shellcheck >/dev/null; then shellcheck -x scripts/*.sh scripts/lib/*.sh tests/*.sh tests/stubs/*; \
	else echo "lint: shellcheck not installed, skipped"; fi

test-scripts: ## Offline script tests (stub binaries on PATH)
	@set -e; for t in tests/*_test.sh; do echo "== $$t"; bash $$t; done

test: test-scripts ## All offline tests
