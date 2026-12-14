# Convenience targets. Run `make help` for the list.
SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

APP_VERSION ?= 1.0.0-local
IMAGE       ?= devops-task:$(APP_VERSION)
TF_ENV      ?= staging

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_.-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

## ---------------------------------------------------------------- local stack
.PHONY: init
init: ## Create .env, secrets and k8s/secret.env from the examples (never overwrites)
	@test -f .env || cp .env.example .env
	@test -f secrets/slack_webhook_url || cp secrets/slack_webhook_url.example secrets/slack_webhook_url
	@test -f k8s/secret.env || cp k8s/secret.env.example k8s/secret.env
	@echo "Local config ready. Edit .env to change the Grafana password."

.PHONY: up
up: init ## Build and start the app + observability stack
	docker compose up -d --build
	@echo "App:     http://localhost:8080/"
	@echo "Grafana: http://localhost:3000/ (credentials from .env)"

.PHONY: down
down: ## Stop everything (keeps volumes)
	docker compose down

.PHONY: clean
clean: ## Stop everything and delete volumes (Prometheus/Loki/Grafana data)
	docker compose down -v

.PHONY: ps
ps: ## Show container status and health
	docker compose ps

.PHONY: traffic
traffic: ## Generate normal traffic plus an error burst (for the dashboards/alerts)
	@echo "200 OK requests..."; for i in $$(seq 1 300); do curl -s -o /dev/null localhost:8080/; done
	@echo "500 error requests..."; for i in $$(seq 1 60); do curl -s -o /dev/null localhost:8080/simulate/error; done
	@echo "404 requests..."; for i in $$(seq 1 20); do curl -s -o /dev/null localhost:8080/nope; done

## ---------------------------------------------------------------- app
PYTHON ?= python3.13
VENV   ?= .venv

.PHONY: venv
venv: ## Create .venv with the locked runtime deps + test/lint tools (Python 3.13)
	$(PYTHON) -m venv $(VENV)
	$(VENV)/bin/pip install --require-hashes --no-deps -r app/requirements.txt
	$(VENV)/bin/pip install -r app/requirements-dev.txt

.PHONY: test
test: ## Run unit tests with coverage (needs `make venv`)
	cd app && ../$(VENV)/bin/pytest --cov --cov-report=term-missing

.PHONY: run
run: ## Run the app locally without Docker on :8080
	cd app && ENABLE_ERROR_SIMULATION=true ../$(VENV)/bin/python -m devops_task

.PHONY: lock
lock: ## Re-generate app/requirements.txt (with hashes) from app/requirements.in (needs uv)
	cd app && uv pip compile requirements.in --generate-hashes --universal --python-version 3.13 -o requirements.txt

.PHONY: lint
lint: ## Lint Python (ruff), Dockerfile and shell scripts (needs hadolint, shellcheck)
	cd app && ../$(VENV)/bin/ruff check . && ../$(VENV)/bin/ruff format --check .
	hadolint --config .hadolint.yaml Dockerfile
	shellcheck --severity=style $$(git ls-files '*.sh' 2>/dev/null || find . -name '*.sh' -not -path './.terraform/*')

.PHONY: build
build: ## Build the container image
	docker build --build-arg VERSION=$(APP_VERSION) -t $(IMAGE) .
	@docker image inspect $(IMAGE) --format 'Image size: {{.Size}} bytes'

.PHONY: scan
scan: build ## Scan the image with Trivy (fails on CRITICAL)
	trivy image --severity CRITICAL --exit-code 1 $(IMAGE)

## ---------------------------------------------------------------- health script
.PHONY: health
health: ## Run system_health.sh inside a Linux container (works on macOS too)
	docker run --rm -v "$$PWD/scripts:/scripts:ro" ubuntu:24.04 bash -c \
	  'apt-get update -qq && apt-get install -y -qq procps >/dev/null && /scripts/system_health.sh --log-file /tmp/health_log.txt; echo "exit code: $$?"' 

## ---------------------------------------------------------------- kubernetes
.PHONY: k8s-demo
k8s-demo: ## Create k3d cluster, deploy, rolling update + rollback (writes docs/evidence/)
	./scripts/k8s-demo.sh

.PHONY: k8s-delete
k8s-delete: ## Delete the local k3d cluster
	k3d cluster delete devops-task

## ---------------------------------------------------------------- terraform
.PHONY: tf-plan
tf-plan: ## terraform plan for TF_ENV=staging|production
	terraform -chdir=terraform init -backend-config=env/$(TF_ENV).s3.tfbackend -reconfigure
	terraform -chdir=terraform plan -var-file=env/$(TF_ENV).tfvars -out=$(TF_ENV).tfplan

.PHONY: tf-apply
tf-apply: ## terraform apply the saved plan for TF_ENV
	terraform -chdir=terraform apply $(TF_ENV).tfplan

.PHONY: tf-destroy
tf-destroy: ## terraform destroy TF_ENV
	terraform -chdir=terraform destroy -var-file=env/$(TF_ENV).tfvars
