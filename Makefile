# k8s-zero-downtime - run `make help` for targets.
SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

SCRIPTS      := cluster/scripts
CHART        := charts/release-probe
VENV         := .venv
PY           := $(VENV)/bin/python
KUBE_CONTEXT := kind-k8s-zero-downtime

# Overridable: make deploy VERSION=v2 FORCE_UNREADY=true
VERSION         ?=
FORCE_UNREADY   ?= false
PROMETHEUS      ?= 0
ARGOCD          ?= 1
REVISION        ?=
ROLLOUT_VERSION ?=
DURATION        ?= 90s
RATE            ?= 50

export PROMETHEUS ARGOCD FORCE_UNREADY REVISION ROLLOUT_VERSION DURATION RATE

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

# ---------------------------------------------------------------------------
# Local development (no cluster needed)

$(VENV):
	uv venv --python 3.13 $(VENV)
	uv pip install --python $(PY) -r app/requirements-dev.txt

.PHONY: venv
venv: $(VENV) ## Create .venv with app + dev dependencies (uses uv)

.PHONY: lint
lint: $(VENV) ## ruff lint + format check
	cd app && ../$(VENV)/bin/ruff check . && ../$(VENV)/bin/ruff format --check .

.PHONY: fmt
fmt: $(VENV) ## Auto-fix lint and format the app
	cd app && ../$(VENV)/bin/ruff check --fix . && ../$(VENV)/bin/ruff format .

.PHONY: test
test: $(VENV) ## Run pytest
	cd app && ../$(VENV)/bin/pytest -v

.PHONY: run
run: $(VENV) ## Run the app locally on :8080
	cd app && APP_VERSION=local ../$(VENV)/bin/python -m release_probe

.PHONY: check-yaml
check-yaml: $(VENV) ## Parse every YAML file (chart templates with directives stubbed out)
	$(PY) hack/check_yaml.py

.PHONY: shellcheck
shellcheck: ## bash -n (and shellcheck, if installed) on all scripts
	@for f in $(SCRIPTS)/*.sh docs/examples/*.sh; do bash -n "$$f" && echo "syntax ok: $$f"; done
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SCRIPTS)/*.sh docs/examples/*.sh; \
	  else echo "shellcheck not installed; skipped"; fi

.PHONY: helm-lint
helm-lint: ## helm lint + helm template (needs helm)
	helm lint --strict $(CHART) -f $(CHART)/values-dev.yaml
	helm template release-probe $(CHART) -f $(CHART)/values-dev.yaml >/dev/null && echo "template ok"

.PHONY: build
build: ## docker build release-probe:$(VERSION) (default tag: dev)
	docker build --build-arg APP_VERSION=$(or $(VERSION),dev) \
	  --build-arg BUILD_SHA=$$(git rev-parse --short HEAD 2>/dev/null || echo nogit) \
	  -t release-probe:$(or $(VERSION),dev) .

# ---------------------------------------------------------------------------
# Cluster (needs docker, kind, kubectl, helm)

.PHONY: up
up: ## kind cluster + ingress-nginx + Argo CD (PROMETHEUS=1 adds kube-prometheus-stack)
	$(SCRIPTS)/up.sh

.PHONY: deploy
deploy: ## Build, kind-load and roll out VERSION (make deploy VERSION=v2)
	@test -n "$(VERSION)" || { echo "usage: make deploy VERSION=v1 [FORCE_UNREADY=true]"; exit 2; }
	VERSION=$(VERSION) $(SCRIPTS)/deploy.sh

.PHONY: rollback
rollback: ## Helm rollback to the previous revision (or REVISION=n)
	$(SCRIPTS)/rollback.sh

.PHONY: loadtest
loadtest: ## k6 at RATE req/s for DURATION during a rollout; fails on any failed request
	$(SCRIPTS)/loadtest.sh

.PHONY: status
status: ## Show Deployment, ReplicaSets, pods and Helm history
	kubectl --context $(KUBE_CONTEXT) -n release-probe get deploy,rs,pods -o wide
	helm --kube-context $(KUBE_CONTEXT) -n release-probe history release-probe --max 10 || true

.PHONY: gitops
gitops: ## Register the Argo CD Application (GitOps mode)
	$(SCRIPTS)/gitops.sh

.PHONY: down
down: ## Delete the kind cluster
	$(SCRIPTS)/down.sh

.PHONY: clean
clean: ## Remove test caches and load-test results (keeps .venv)
	rm -rf results rendered .pytest_cache app/.pytest_cache app/.ruff_cache
