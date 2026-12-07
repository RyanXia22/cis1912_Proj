# One command per workflow - see `make help`.
#
# The three commands that make up the demo:
#   make bootstrap   # one-time: create the terraform state bucket
#   make infra       # one-time: terraform apply (whole AWS stack)
#   make release     # ship the current commit
#   make break-it    # ship the current commit as a BROKEN release
#
# Override the region/project with env vars, e.g.:
#   AWS_REGION=eu-west-2 PROJECT=myname-bluegreen make infra

PROJECT ?= cis1912-bluegreen

.DEFAULT_GOAL := help

.PHONY: help
help: ## show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

## --- local development ---

.PHONY: test
test: ## run the unit tests (creates .venv on first use)
	@test -x .venv/bin/pytest || python3 -m venv .venv
	@.venv/bin/pip install -q -r app/requirements-dev.txt
	.venv/bin/pytest app/tests -q

.PHONY: run
run: ## run the app locally with docker compose (healthy)
	FAILURE_MODE=ok docker compose up --build

.PHONY: run-broken
run-broken: ## run the app locally with FAILURE_MODE=broken (500s everywhere)
	FAILURE_MODE=broken docker compose up --build

.PHONY: stop
stop: ## stop the local containers
	docker compose down

## --- infrastructure (terraform) ---

.PHONY: bootstrap
bootstrap: ## one-time: create the terraform state bucket
	bash scripts/bootstrap.sh

.PHONY: infra
infra: ## terraform apply + CodeDeploy bootstrap (requires make bootstrap once)
	@test -f infra/_backend.tf || { \
	  echo "No terraform backend found - run: make bootstrap"; exit 1; }
	cd infra && terraform init -input=false && terraform apply
	bash scripts/bootstrap-codedeploy.sh

.PHONY: codedeploy
codedeploy: ## (re)create the CodeDeploy app + blue/green deployment group
	bash scripts/bootstrap-codedeploy.sh

.PHONY: plan
plan: ## show the terraform plan
	@test -f infra/_backend.tf || { \
	  echo "No terraform backend found - run: make bootstrap"; exit 1; }
	cd infra && terraform init -input=false >/dev/null && terraform plan

.PHONY: url
url: ## print the deployed app url (and the test-listener url)
	@cd infra && terraform output -raw app_url && terraform output -raw test_listener_url

.PHONY: destroy
destroy: ## tear down the whole stack (CodeDeploy first, then terraform)
	@echo "Make sure no CodeDeploy deployment is in flight, then continue."
	bash scripts/destroy-codedeploy.sh
	@test -f infra/_backend.tf || { echo "No backend configured."; exit 1; }
	cd infra && terraform destroy

.PHONY: destroy-state
destroy-state: ## after destroy: delete the state bucket
	bash scripts/destroy-state.sh

## --- releases ---

.PHONY: release
release: ## build, push, and deploy the current commit (blue/green)
	bash scripts/deploy.sh --failure-mode ok

.PHONY: break-it
break-it: ## ship the current commit as a BROKEN release (demo the rollback)
	bash scripts/deploy.sh --failure-mode broken

.PHONY: smoke
smoke: ## curl the deployed app's /version and /healthz
	@URL="$$(cd infra && terraform output -raw app_url)"; \
	echo "-> $$URL/version";  curl -sS --max-time 10 "$$URL/version";  echo; \
	echo "-> $$URL/healthz";  curl -sS --max-time 10 "$$URL/healthz";  echo

.PHONY: status
status: ## show ecs service + recent events + last deployment status
	@aws ecs describe-services --cluster "$(PROJECT)-cluster" --services "$(PROJECT)-service" \
	  --query 'services[0].{desired: desiredCount, running: runningCount, status: status, taskDef: taskDefinition}' --output json
	@aws ecs describe-services --cluster "$(PROJECT)-cluster" --services "$(PROJECT)-service" \
	  --query 'services[0].events[:6]' --output json | jq -r '.[] | "  \(.createdAt)  \(.message)"'

## --- misc ---

.PHONY: fmt
fmt: ## terraform fmt
	cd infra && terraform fmt
