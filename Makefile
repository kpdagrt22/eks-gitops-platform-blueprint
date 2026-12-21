SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c

TERRAFORM ?= terraform
TFLINT ?= tflint
CHECKOV ?= checkov
YAMLLINT ?= yamllint
ACTIONLINT ?= actionlint
TF_DIR ?= terraform
K8S_VALIDATE_SCRIPT ?= scripts/validate-k8s.sh
GITOPS_BOOTSTRAP_SCRIPT ?= clusters/dev/bootstrap/bootstrap.sh

.PHONY: fmt tf-fmt tf-validate tf-lint tf-checkov tf-checkov-k8s yamllint k8s-lint gitops-bootstrap actionlint validate-all

fmt:
	$(TERRAFORM) fmt -recursive $(TF_DIR)

tf-fmt:
	$(TERRAFORM) fmt -check -recursive $(TF_DIR)

tf-validate:
	$(TERRAFORM) -chdir=$(TF_DIR) init -backend=false -input=false -no-color
	$(TERRAFORM) -chdir=$(TF_DIR) validate -no-color

tf-lint:
	cd $(TF_DIR) && $(TFLINT) --init
	cd $(TF_DIR) && $(TFLINT) --recursive --format compact

tf-checkov:
	$(CHECKOV) -d $(TF_DIR) --framework terraform --compact --quiet

tf-checkov-k8s:
	$(CHECKOV) -d . --framework kubernetes --compact --quiet

yamllint:
	$(YAMLLINT) -c .yamllint.yml .github clusters platform apps

k8s-lint:
	bash -n $(K8S_VALIDATE_SCRIPT)
	bash -n $(GITOPS_BOOTSTRAP_SCRIPT)
	bash $(K8S_VALIDATE_SCRIPT)

gitops-bootstrap:
	bash $(GITOPS_BOOTSTRAP_SCRIPT)

actionlint:
	$(ACTIONLINT) -color

validate-all: tf-fmt tf-validate tf-lint tf-checkov tf-checkov-k8s yamllint k8s-lint actionlint
