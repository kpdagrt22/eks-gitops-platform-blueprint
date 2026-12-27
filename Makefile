SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c

TERRAFORM ?= terraform
TFLINT ?= tflint
CHECKOV ?= checkov
HELM ?= helm
YAMLLINT ?= yamllint
ACTIONLINT ?= actionlint
TF_DIR ?= terraform
K8S_VALIDATE_SCRIPT ?= scripts/validate-k8s.sh
GITOPS_BOOTSTRAP_SCRIPT ?= clusters/dev/bootstrap/bootstrap.sh
TEARDOWN_SCRIPT ?= scripts/teardown.sh
RENDER_GATEWAY_DIR ?= .ci/rendered/gateway
GATEWAY_VERSION ?= $(shell sed -n 's/^ *targetRevision: \([0-9.]*\)$$/\1/p' clusters/dev/applications/55-gateway.yaml)

.PHONY: fmt tf-fmt tf-validate tf-test tf-lint tf-checkov tf-checkov-k8s gateway-render gateway-checkov yamllint k8s-lint alerts-test gitops-bootstrap gitops-teardown actionlint validate-all local-up attack restore-test local-down mcp-tools

fmt:
	$(TERRAFORM) fmt -recursive $(TF_DIR)

tf-fmt:
	$(TERRAFORM) fmt -check -recursive $(TF_DIR)

tf-validate:
	$(TERRAFORM) -chdir=$(TF_DIR) init -backend=false -input=false -no-color
	$(TERRAFORM) -chdir=$(TF_DIR) validate -no-color

tf-test: tf-validate
	$(TERRAFORM) -chdir=$(TF_DIR) test -no-color

tf-lint:
	cd $(TF_DIR) && $(TFLINT) --init
	cd $(TF_DIR) && $(TFLINT) --recursive --format compact

tf-checkov:
	$(CHECKOV) -d $(TF_DIR) --framework terraform --compact --quiet

tf-checkov-k8s:
	$(CHECKOV) -d . --framework kubernetes --compact --quiet

gateway-render:
	mkdir -p $(RENDER_GATEWAY_DIR)
	$(HELM) template mcp-oauth21-security-gateway \
		oci://ghcr.io/kpdagrt22/charts/mcp-oauth21-security-gateway --version $(GATEWAY_VERSION) \
		--namespace apps \
		--values apps/gateway/values.yaml \
		--set-file policy=apps/gateway/policy.json,approvedTools=apps/gateway/tools.json > $(RENDER_GATEWAY_DIR)/gateway.yaml

gateway-checkov: gateway-render
	$(CHECKOV) -d $(RENDER_GATEWAY_DIR) --framework kubernetes --compact --quiet --skip-check CKV_K8S_21,CKV_K8S_35

yamllint:
	$(YAMLLINT) -c .yamllint.yml .github clusters local platform apps mcp-servers

k8s-lint:
	bash -n $(K8S_VALIDATE_SCRIPT)
	bash -n $(GITOPS_BOOTSTRAP_SCRIPT)
	bash -n $(TEARDOWN_SCRIPT)
	bash -n local/up.sh
	bash -n local/down.sh
	bash $(K8S_VALIDATE_SCRIPT)

# Writes the tools of an MCP server into its file, for you to read: make mcp-tools SERVER=terraform
mcp-tools:
	python3 scripts/mcp-tools.py $(SERVER)

# Loses the database of the local platform, and restores it from a backup.
restore-test:
	python3 local/restore.py

alerts-test:
	python3 scripts/test-alerts.py

gitops-bootstrap:
	bash $(GITOPS_BOOTSTRAP_SCRIPT)

gitops-teardown:
	@echo "Guarded teardown is intentionally not run by make; execute explicitly:"
	@echo "  CONFIRM_TEARDOWN=destroy-eks-gitops-platform bash $(TEARDOWN_SCRIPT)"

# The platform on this machine, without AWS.
local-up:
	bash local/up.sh

# Plays an attack against it, and shows what stops it.
attack:
	python3 local/attack.py

local-down:
	bash local/down.sh

actionlint:
	$(ACTIONLINT) -color

validate-all: tf-fmt tf-validate tf-test tf-lint tf-checkov tf-checkov-k8s gateway-checkov yamllint k8s-lint alerts-test actionlint
