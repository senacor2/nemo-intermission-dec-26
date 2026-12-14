# Operator Makefile (macOS, zsh/bash). Run from infrastructure/.
# Reads ../.env (AWS_PROFILE, AWS_REGION, CLUSTER_NAME, NGC_API_KEY). All targets are idempotent.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

-include ../.env
export AWS_PROFILE AWS_REGION

AWS_REGION   ?= us-east-1
CLUSTER_NAME ?= nemo-helix
NAME         ?= nemo-helix
# Only for `make check`; Terraform takes gpu_instance_type from terraform.tfvars (default in variables.tf).
GPU_INSTANCE_TYPE ?= $(or $(shell sed -nE 's/^gpu_instance_type *= *"([^"]+)".*/\1/p' terraform/terraform.tfvars 2>/dev/null),g6e.2xlarge)
export AWS_DEFAULT_REGION := $(AWS_REGION)
# Both Terraform stacks take their region from .env too (a `region` in terraform.tfvars still wins).
export TF_VAR_region := $(AWS_REGION)

TF_VERSION    := 1.17.3
GEN           := .generated
BACKEND_HCL   := $(GEN)/backend.hcl
OUTPUTS_YAML  := $(GEN)/outputs.yaml
OUTPUTS_ENV   := $(GEN)/outputs.env
TF            := terraform -chdir=terraform
NAMESPACES    := gpu-operator volcano-system monitoring mlflow nemo-helix
# Set AUTO_APPROVE=1 to skip Terraform's interactive confirmation.
TF_APPROVE    := $(if $(filter 1,$(AUTO_APPROVE)),-auto-approve,)

# Helmfile reads NGC repo credentials from <REPO_NAME>_USERNAME / _PASSWORD (repo "nemo-helix").
export NEMO_HELIX_USERNAME := $$oauthtoken
export NEMO_HELIX_PASSWORD := $(NGC_API_KEY)

.PHONY: help check bootstrap tf-init tf-import-kept tf-plan tf-apply outputs kubeconfig manifests secrets \
        dashboards helm-addons helm-observability helm-helix up diff down

help: ## List targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-20s %s\n", $$1, $$2}'

check: ## Tool versions, AWS identity, vCPU quotas, GPU instance availability
	@echo "== tools"
	@for t in aws terraform kubectl helm helmfile uv python3 envsubst openssl; do \
	  command -v $$t >/dev/null || { echo "missing: $$t (brew install $$t; envsubst is in 'gettext')"; exit 1; }; done
	@aws --version
	@v=$$(terraform version -json | python3 -c 'import json,sys;print(json.load(sys.stdin)["terraform_version"])'); \
	  echo "terraform $$v"; [ "$$v" = "$(TF_VERSION)" ] || { echo "terraform must be exactly $(TF_VERSION) (pinned in versions.tf)"; exit 1; }
	@kubectl version --client | head -1
	@helm version --short
	@helmfile --version
	@helm plugin list | grep -q '^diff' || { echo "missing helm-diff plugin: helm plugin install https://github.com/databus23/helm-diff --version v3.15.16"; exit 1; }
	@uv --version
	@echo "== AWS identity"
	@aws sts get-caller-identity --output table
	@echo "== vCPU quotas in $(AWS_REGION) (need G/VT >= 16, Standard >= 8 plus whatever else runs in the account)"
	@aws service-quotas get-service-quota --service-code ec2 --quota-code L-DB2E81BA \
	  --query '[Quota.QuotaName,Quota.Value]' --output text
	@aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A \
	  --query '[Quota.QuotaName,Quota.Value]' --output text
	@echo "== AZs offering $(GPU_INSTANCE_TYPE)"
	@aws ec2 describe-instance-type-offerings --location-type availability-zone \
	  --filters Name=instance-type,Values=$(GPU_INSTANCE_TYPE) --query 'InstanceTypeOfferings[].Location' --output text

bootstrap: ## Create the Terraform state bucket (once) and write .generated/backend.hcl
	@mkdir -p $(GEN)
	terraform -chdir=bootstrap init -input=false
	terraform -chdir=bootstrap apply -input=false $(TF_APPROVE)
	@bucket=$$(terraform -chdir=bootstrap output -raw state_bucket); \
	  region=$$(terraform -chdir=bootstrap output -raw region); \
	  printf 'bucket = "%s"\nregion = "%s"\n' "$$bucket" "$$region" > $(BACKEND_HCL); \
	  echo "wrote $(BACKEND_HCL)"

$(BACKEND_HCL):
	@echo "$(BACKEND_HCL) is missing: run 'make bootstrap' first."; exit 1

tf-init: $(BACKEND_HCL) ## terraform init (main stack, S3 backend)
	$(TF) init -input=false -backend-config=../$(BACKEND_HCL)

tf-plan: tf-import-kept ## terraform plan
	$(TF) plan -input=false

# teardown.sh keeps the app bucket (and EFS with keep_efs=true) and removes them from state. A fresh apply would
# then fail with "bucket already exists", so terraform/imports.tf re-adopts whatever of them exists in AWS, using
# the names written here. (Not `terraform import`: it fails on this config while the EKS cluster does not exist.)
KEPT_TFVARS := terraform/kept.auto.tfvars

tf-import-kept: tf-init ## Write terraform/kept.auto.tfvars: the kept app bucket / EFS for imports.tf to re-adopt
	@test -f terraform/terraform.tfvars || { echo "copy terraform/terraform.tfvars.example to terraform/terraform.tfvars first"; exit 1; }
	@acct=$$(aws sts get-caller-identity --query Account --output text); bucket=$(NAME)-data-$$acct-$(AWS_REGION); \
	  aws s3api head-bucket --bucket $$bucket >/dev/null 2>&1 || bucket=""; \
	  fs=$$(aws efs describe-file-systems --creation-token $(NAME)-jobs --query 'FileSystems[0].FileSystemId' --output text); \
	  [ "$$fs" != "None" ] || fs=""; \
	  printf '# Written by make tf-import-kept; read by imports.tf. Empty means nothing to import.\nkept_data_bucket = "%s"\nkept_efs_id      = "%s"\n' \
	    "$$bucket" "$$fs" > $(KEPT_TFVARS); \
	  echo "kept resources to adopt: bucket=$${bucket:-none} efs=$${fs:-none}"

tf-apply: tf-import-kept ## terraform apply (creates billable resources)
	@test -f terraform/terraform.tfvars || { echo "copy terraform/terraform.tfvars.example to terraform/terraform.tfvars first"; exit 1; }
	$(TF) apply -input=false $(TF_APPROVE)

outputs: ## terraform output -> .generated/outputs.yaml (+ outputs.env for envsubst)
	@mkdir -p $(GEN)
	@$(TF) output -json | python3 -c 'import json,sys; \
	  o={k:v["value"] for k,v in json.load(sys.stdin).items()}; \
	  open("$(OUTPUTS_YAML)","w").write("".join(f"{k}: {json.dumps(v)}\n" for k,v in sorted(o.items()))); \
	  open("$(OUTPUTS_ENV)","w").write("".join(f"{k}={v}\n" for k,v in sorted(o.items())))'
	@echo "wrote $(OUTPUTS_YAML)"

kubeconfig: ## aws eks update-kubeconfig
	aws eks update-kubeconfig --name $(CLUSTER_NAME) --region $(AWS_REGION)

manifests: ## Render manifests/*.yaml.tmpl with Terraform outputs and apply them
	@test -f $(OUTPUTS_ENV) || { echo "run 'make outputs' first"; exit 1; }
	@mkdir -p $(GEN)/manifests
	@set -a; . ./$(OUTPUTS_ENV); set +a; \
	  for f in manifests/*.yaml.tmpl; do \
	    out=$(GEN)/manifests/$$(basename $${f%.tmpl}); \
	    envsubst '$${efs_id} $${data_bucket} $${region} $${cluster_name}' < $$f > $$out; \
	    echo "rendered $$out"; done
	kubectl apply -f $(GEN)/manifests/
	@# The EKS gp2 class must not stay default next to gp3.
	@if kubectl get storageclass gp2 >/dev/null 2>&1; then \
	  kubectl annotate storageclass gp2 storageclass.kubernetes.io/is-default-class=false --overwrite; fi

secrets: ## Namespaces + Kubernetes secrets (NGC from .env; generated passwords only if missing)
	@test -n "$(NGC_API_KEY)" || { echo "NGC_API_KEY is empty in ../.env"; exit 1; }
	@for ns in $(NAMESPACES); do \
	  kubectl create namespace $$ns --dry-run=client -o yaml | kubectl apply -f - >/dev/null; done
	@kubectl -n nemo-helix create secret generic ngc-api \
	  --from-literal=NGC_API_KEY="$(NGC_API_KEY)" --dry-run=client -o yaml | kubectl apply -f -
	@kubectl -n nemo-helix create secret docker-registry nvcrimagepullsecret \
	  --docker-server=nvcr.io --docker-username='$$oauthtoken' --docker-password="$(NGC_API_KEY)" \
	  --dry-run=client -o yaml | kubectl apply -f -
	@kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1 || \
	  kubectl -n monitoring create secret generic grafana-admin \
	    --from-literal=admin-user=admin --from-literal=admin-password="$$(openssl rand -hex 24)"
	@kubectl -n mlflow get secret mlflow-postgresql >/dev/null 2>&1 || \
	  kubectl -n mlflow create secret generic mlflow-postgresql \
	    --from-literal=password="$$(openssl rand -hex 24)" --from-literal=postgres-password="$$(openssl rand -hex 24)"
	@echo "secrets ok"

dashboards: ## One ConfigMap per dashboards/*.json (label grafana_dashboard=1)
	@for f in dashboards/*.json; do \
	  name=grafana-dashboard-$$(basename $$f .json); \
	  kubectl -n monitoring create configmap $$name --from-file=$$(basename $$f)=$$f --dry-run=client -o yaml \
	    | kubectl label --local -f - grafana_dashboard=1 -o yaml \
	    | kubectl apply -f -; done

helm-addons: ## GPU Operator + Volcano, then wait for the Volcano admission webhook
	helmfile -l tier=addons sync
	kubectl -n volcano-system rollout status deployment/volcano-admission --timeout=300s
	@echo "waiting for the Volcano webhook to accept requests (TLS is generated asynchronously)..."
	@for i in $$(seq 1 60); do \
	  if kubectl -n default run volcano-webhook-test --image=busybox --restart=Never --dry-run=server -o name >/dev/null 2>&1; then \
	    echo "Volcano webhook ready"; exit 0; fi; sleep 5; done; \
	  echo "Volcano webhook not ready after 300s; see the Helix Volcano troubleshooting page"; exit 1

helm-observability: ## kube-prometheus-stack, OTel Collector, MLflow
	helmfile -l tier=observability sync

helm-helix: ## NeMo Helix
	@test -n "$(NGC_API_KEY)" || { echo "NGC_API_KEY is empty in ../.env (needed for the NGC chart repo)"; exit 1; }
	helmfile -l tier=helix sync
	kubectl -n nemo-helix rollout status deployment/nemo-helix-api --timeout=20m

up: ## Everything, in phase order
	$(MAKE) tf-apply
	$(MAKE) outputs kubeconfig manifests secrets helm-addons helm-observability dashboards helm-helix

diff: ## helmfile diff (all releases)
	helmfile diff

down: ## Full teardown (asks for confirmation)
	./teardown.sh
