# Makefile for the Rancher + RKE2 multi-cluster RAG demo.
# Supports both Calico Cloud (make all) and Calico Enterprise (make all-ce).

################################################################################
# Configuration
################################################################################
LOCATION           ?= eastus
TF_STATE_RG        ?= tfstate-rg
TF_STATE_STORAGE   ?= cmtfstatestorage
TF_STATE_CONTAINER ?= tfstate

INFRA_DIR    := environments/00-infra
CLUSTERS_DIR := environments/10-clusters

# Load environment variables from .env if it exists (CALICO_CLOUD_KEY,
# RANCHER_BOOTSTRAP_PASSWORD, LETSENCRYPT_EMAIL, and later RANCHER_URL /
# RANCHER_TOKEN populated by `make rancher-ready`).
ifneq (,$(wildcard ./.env))
    include .env
    export
endif

SHELL := /bin/bash

.PHONY: all all-ce help setup-backend infra rancher-ready clusters bootstrap-cluster \
        kubeconfigs \
        install-azure-addons install-cloud-provider-azure install-azure-disk-csi \
        install-nvidia-gpu install-calico check-api install-cc check-cc install-ce \
        check-ce mesh clean destroy nuke-rg \
        rag-apply rag-apply-gateway rag-apply-inference rag-apply-embedding \
        rag-delete rag-delete-gateway rag-delete-inference rag-delete-embedding \
        rag-apply-vllm rag-apply-vllm-inference rag-apply-vllm-gateway \
        rag-apply-vllm-embedding rag-delete-vllm install-inference-stack \
        deploy-inference-vllm

help: ## Show this help message
	@echo 'Usage: make [target]'
	@echo
	@echo 'Targets:'
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-28s\033[0m %s\n", $$1, $$2}'

all: setup-backend infra rancher-ready clusters bootstrap-cluster kubeconfigs install-azure-addons install-calico check-api install-cc check-cc mesh ## Full Calico Cloud pipeline

all-ce: setup-backend infra rancher-ready clusters bootstrap-cluster kubeconfigs install-azure-addons install-ce check-api check-ce mesh ## Full Calico Enterprise pipeline

################################################################################
# Terraform backend + infra + clusters
################################################################################
setup-backend: ## Create Azure Storage container that holds Terraform state
	@echo "==> Creating Terraform backend resources..."
	az group create --name $(TF_STATE_RG) --location $(LOCATION)
	az storage account create --name $(TF_STATE_STORAGE) --resource-group $(TF_STATE_RG) --location $(LOCATION) --sku Standard_LRS
	az storage container create --name $(TF_STATE_CONTAINER) --account-name $(TF_STATE_STORAGE)

infra: ## Provision Azure infra (VNets/peering) + Rancher management VM
	@if [ -z "$(RANCHER_BOOTSTRAP_PASSWORD)" ]; then echo "RANCHER_BOOTSTRAP_PASSWORD must be set in .env"; exit 1; fi
	@if [ -z "$(LETSENCRYPT_EMAIL)" ]; then echo "LETSENCRYPT_EMAIL must be set in .env"; exit 1; fi
	@echo "==> Applying $(INFRA_DIR)..."
	@if [ -z "$$ARM_SUBSCRIPTION_ID" ]; then export ARM_SUBSCRIPTION_ID=$$(az account show --query id -o tsv); fi; \
	cd $(INFRA_DIR) && terraform init && terraform apply -auto-approve \
	  -var "rancher_bootstrap_password=$(RANCHER_BOOTSTRAP_PASSWORD)" \
	  -var "letsencrypt_email=$(LETSENCRYPT_EMAIL)"

rancher-ready: ## Poll Rancher, exchange bootstrap password for API token
	@echo "==> Waiting for Rancher and issuing API token..."
	@RANCHER_URL=$$(cd $(INFRA_DIR) && terraform output -raw rancher_url); \
	chmod +x scripts/wait-for-rancher.sh; \
	./scripts/wait-for-rancher.sh "$$RANCHER_URL" "$(RANCHER_BOOTSTRAP_PASSWORD)" .env

clusters: ## Create the 3 downstream RKE2 clusters in Rancher + provision Azure VMs
	@# Re-source .env at recipe time so RANCHER_URL / RANCHER_TOKEN written by
	@# `rancher-ready` earlier in the same `make all` invocation are picked up.
	@# (The Makefile-level `include .env` bakes values in at parse time; they
	@# don't refresh when .env is rewritten mid-run.)
	@set -a; . ./.env; set +a; \
	if [ -z "$$RANCHER_URL" ] || [ -z "$$RANCHER_TOKEN" ]; then \
	    echo "RANCHER_URL and RANCHER_TOKEN must be set (run 'make rancher-ready' first)"; exit 1; \
	fi; \
	echo "==> Applying $(CLUSTERS_DIR)..."; \
	if [ -z "$$ARM_SUBSCRIPTION_ID" ]; then export ARM_SUBSCRIPTION_ID=$$(az account show --query id -o tsv); fi; \
	cd $(CLUSTERS_DIR) && terraform init && terraform apply -auto-approve \
	  -var "rancher_url=$$RANCHER_URL" \
	  -var "rancher_token=$$RANCHER_TOKEN"

bootstrap-cluster: ## Install Calico + cloud-provider-azure on each cluster's server VM (breaks the CNI/CCM/import deadlock — must run before kubeconfigs)
	@echo "==> Bootstrapping CNI + CCM on each downstream cluster server VM..."
	@chmod +x scripts/bootstrap-cluster.sh
	@AZURE_RESOURCE_GROUP=$$(cd $(INFRA_DIR) && terraform output -raw resource_group_name) \
	  ./scripts/bootstrap-cluster.sh

kubeconfigs: ## Download per-cluster kubeconfigs from Rancher into ./kubeconfigs/
	@# Re-source .env at recipe time — see comment on `clusters` target above.
	@set -a; . ./.env; set +a; \
	if [ -z "$$RANCHER_URL" ] || [ -z "$$RANCHER_TOKEN" ]; then \
	    echo "RANCHER_URL and RANCHER_TOKEN must be set (run 'make rancher-ready' first)"; exit 1; \
	fi; \
	echo "==> Fetching kubeconfigs from Rancher proxy..."; \
	chmod +x scripts/fetch-kubeconfigs.sh; \
	RANCHER_URL="$$RANCHER_URL" RANCHER_TOKEN="$$RANCHER_TOKEN" ./scripts/fetch-kubeconfigs.sh

################################################################################
# Azure add-ons (CCM, CSI driver, GPU operator)
################################################################################
install-cloud-provider-azure: ## Install Azure CCM on every downstream cluster
	@echo "==> Installing cloud-provider-azure..."
	@chmod +x scripts/install-cloud-provider-azure.sh
	@SUB_ID=$$(az account show --query id -o tsv); \
	 TENANT_ID=$$(az account show --query tenantId -o tsv); \
	 RG=$$(cd $(INFRA_DIR) && terraform output -raw resource_group_name); \
	 LOCS=$$(cd $(INFRA_DIR) && terraform output -json cluster_locations); \
	 for c in gateway inference embedding; do \
	   LOC=$$(echo $$LOCS | jq -r ".$$c"); \
	   AZURE_SUBSCRIPTION_ID=$$SUB_ID AZURE_TENANT_ID=$$TENANT_ID AZURE_RESOURCE_GROUP=$$RG AZURE_LOCATION=$$LOC \
	     ./scripts/install-cloud-provider-azure.sh ./kubeconfigs/$$c-cluster.yaml $$c-cluster; \
	 done

install-azure-disk-csi: ## Install Azure Disk CSI + managed-csi default class
	@echo "==> Installing azuredisk-csi-driver..."
	@chmod +x scripts/install-azure-disk-csi.sh
	./scripts/install-azure-disk-csi.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster
	./scripts/install-azure-disk-csi.sh ./kubeconfigs/inference-cluster.yaml inference-cluster
	./scripts/install-azure-disk-csi.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster

install-nvidia-gpu: ## Install NVIDIA GPU Operator on the inference cluster
	@chmod +x scripts/install-nvidia-device-plugin.sh
	./scripts/install-nvidia-device-plugin.sh ./kubeconfigs/inference-cluster.yaml

install-azure-addons: install-cloud-provider-azure install-azure-disk-csi install-nvidia-gpu ## All Azure add-ons in one shot

################################################################################
# Calico
################################################################################
install-calico: ## Install Calico OSS on all clusters
	@echo "==> Installing Calico OSS..."
	chmod +x scripts/install-calico-oss.sh
	./scripts/install-calico-oss.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster
	./scripts/install-calico-oss.sh ./kubeconfigs/inference-cluster.yaml inference-cluster
	./scripts/install-calico-oss.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster

check-api: ## Check connectivity to all cluster API servers (parallel)
	@chmod +x scripts/check-apiserver.sh
	@./scripts/check-apiserver.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster & \
	 ./scripts/check-apiserver.sh ./kubeconfigs/inference-cluster.yaml inference-cluster & \
	 ./scripts/check-apiserver.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster & \
	 wait
	@echo "All API servers are reachable."

install-cc: ## Upgrade Calico OSS to Calico Cloud on all clusters
	@# Rancher's rancher.cattle.io.namespaces webhook denies the calico-cloud
	@# installer SA's SSA calls that touch pod-security.kubernetes.io/enforce.
	@# Exempt the tigera-* / calico-* namespaces on each cluster before install.
	@chmod +x scripts/patch-rancher-webhook.sh scripts/install-calico-cloud.sh
	./scripts/patch-rancher-webhook.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster
	./scripts/patch-rancher-webhook.sh ./kubeconfigs/inference-cluster.yaml inference-cluster
	./scripts/patch-rancher-webhook.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster
	./scripts/install-calico-cloud.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster
	./scripts/install-calico-cloud.sh ./kubeconfigs/inference-cluster.yaml inference-cluster
	./scripts/install-calico-cloud.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster

check-cc: ## Verify Calico Cloud license status (parallel)
	@# Fail loudly if any child fails. Previous version's `wait` (no args)
	@# returned 0 regardless, then the target unconditionally printed
	@# "License checks passed" — masking real install failures.
	@chmod +x scripts/check-cc-license.sh
	@set -e; \
	./scripts/check-cc-license.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster & p1=$$!; \
	./scripts/check-cc-license.sh ./kubeconfigs/inference-cluster.yaml inference-cluster & p2=$$!; \
	./scripts/check-cc-license.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster & p3=$$!; \
	fail=0; \
	wait $$p1 || fail=1; \
	wait $$p2 || fail=1; \
	wait $$p3 || fail=1; \
	if [ $$fail -ne 0 ]; then echo "One or more license checks failed." >&2; exit 1; fi; \
	echo "License checks passed."

install-ce: ## Install Calico Enterprise on all clusters
	@chmod +x scripts/install-calico-enterprise.sh
	./scripts/install-calico-enterprise.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster
	./scripts/install-calico-enterprise.sh ./kubeconfigs/inference-cluster.yaml inference-cluster
	./scripts/install-calico-enterprise.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster

check-ce: ## Verify Calico Enterprise license status (parallel)
	@chmod +x scripts/check-cc-license.sh
	@./scripts/check-cc-license.sh ./kubeconfigs/gateway-cluster.yaml gateway-cluster & \
	 ./scripts/check-cc-license.sh ./kubeconfigs/inference-cluster.yaml inference-cluster & \
	 ./scripts/check-cc-license.sh ./kubeconfigs/embedding-cluster.yaml embedding-cluster & \
	 wait
	@echo "Enterprise license checks passed."

mesh: ## Configure Calico cluster mesh peering across the 3 clusters
	@# Rancher-proxied kubeconfigs use a URL like `https://rancher.../k8s/clusters/<id>`
	@# which rejects downstream SA tokens as `system:unauthenticated`. Override the
	@# federation server URL to point remote clusters at each cluster's private
	@# API endpoint (reachable via VNet mesh peering), skip TLS verify (RKE2 self-
	@# signed cert), and skip the local reachability test (our machine can't hit
	@# the private IPs directly, only cross-cluster).
	@chmod +x scripts/cluster-mesh.sh
	FEDERATION_SERVER_GATEWAY_CLUSTER=https://$$(az vm show -g calico-clusters -n gateway-01 -d --query privateIps -o tsv):6443 \
	FEDERATION_SERVER_INFERENCE_CLUSTER=https://$$(az vm show -g calico-clusters -n inference-01 -d --query privateIps -o tsv):6443 \
	FEDERATION_SERVER_EMBEDDING_CLUSTER=https://$$(az vm show -g calico-clusters -n embedding-01 -d --query privateIps -o tsv):6443 \
	FEDERATION_INSECURE_SKIP_TLS=true \
	SKIP_LOCAL_TEST=true \
	./scripts/cluster-mesh.sh --kubeconfig ./kubeconfigs/gateway-cluster.yaml ./kubeconfigs/inference-cluster.yaml ./kubeconfigs/embedding-cluster.yaml

################################################################################
# RAG application manifests
################################################################################
rag-apply: ## Apply RAG manifests to all clusters
	$(MAKE) -C rag-setup apply-all KUBECONFIG_DIR=../kubeconfigs

rag-apply-gateway: ## Apply RAG manifests to gateway-cluster only
	$(MAKE) -C rag-setup apply-gateway KUBECONFIG_DIR=../kubeconfigs

rag-apply-inference: ## Apply RAG manifests to inference-cluster only
	$(MAKE) -C rag-setup apply-inference KUBECONFIG_DIR=../kubeconfigs

rag-apply-embedding: ## Apply RAG manifests to embedding-cluster only
	$(MAKE) -C rag-setup apply-embedding KUBECONFIG_DIR=../kubeconfigs

rag-delete: ## Delete RAG manifests from all clusters
	$(MAKE) -C rag-setup delete-all KUBECONFIG_DIR=../kubeconfigs

rag-delete-gateway: ## Delete RAG manifests from gateway-cluster only
	$(MAKE) -C rag-setup delete-gateway KUBECONFIG_DIR=../kubeconfigs

rag-delete-inference: ## Delete RAG manifests from inference-cluster only
	$(MAKE) -C rag-setup delete-inference KUBECONFIG_DIR=../kubeconfigs

rag-delete-embedding: ## Delete RAG manifests from embedding-cluster only
	$(MAKE) -C rag-setup delete-embedding KUBECONFIG_DIR=../kubeconfigs

# RAG-vLLM variants — see rag-setup-vllm/README for details.
rag-apply-vllm: ## Apply RAG-vLLM manifests to all clusters
	$(MAKE) -C rag-setup-vllm apply-all KUBECONFIG_DIR=../kubeconfigs

rag-apply-vllm-inference:
	$(MAKE) -C rag-setup-vllm apply-inference KUBECONFIG_DIR=../kubeconfigs

rag-apply-vllm-gateway:
	$(MAKE) -C rag-setup-vllm apply-gateway KUBECONFIG_DIR=../kubeconfigs

rag-apply-vllm-embedding:
	$(MAKE) -C rag-setup-vllm apply-embedding KUBECONFIG_DIR=../kubeconfigs

rag-delete-vllm:
	$(MAKE) -C rag-setup-vllm delete-all KUBECONFIG_DIR=../kubeconfigs

install-inference-stack:
	$(MAKE) -C rag-setup-vllm install-inference-stack KUBECONFIG_DIR=../kubeconfigs

deploy-inference-vllm: install-inference-stack rag-apply-vllm-inference

################################################################################
# Cleanup
################################################################################
clean: ## Remove local kubeconfigs, mesh setup, and temp files
	rm -rf kubeconfigs cluster-mesh-setup
	rm -f calico-cloud-key.yaml config.json licensekey.yaml
	rm -f .rancher-token

destroy: clean ## Tear down both Terraform stacks
	@if [ -z "$$ARM_SUBSCRIPTION_ID" ]; then export ARM_SUBSCRIPTION_ID=$$(az account show --query id -o tsv); fi; \
	if [ -n "$(RANCHER_URL)" ] && [ -n "$(RANCHER_TOKEN)" ]; then \
	   cd $(CLUSTERS_DIR) && terraform destroy -auto-approve \
	     -var "rancher_url=$(RANCHER_URL)" -var "rancher_token=$(RANCHER_TOKEN)" || true; \
	fi
	cd $(INFRA_DIR) && terraform destroy -auto-approve \
	  -var "rancher_bootstrap_password=$${RANCHER_BOOTSTRAP_PASSWORD:-none}" \
	  -var "letsencrypt_email=$${LETSENCRYPT_EMAIL:-none@example.com}"

nuke-rg: clean ## Nuclear option: `az group delete calico-clusters` (skips Terraform)
	@echo "About to delete resource group 'calico-clusters' and all its resources."
	@echo "The Terraform state (in tfstate-rg) is preserved; the next `make infra`"
	@echo "will refresh, notice everything is gone, and re-create from scratch."
	@echo
	@read -r -p "Type 'yes' to confirm: " ans; [ "$$ans" = "yes" ] || { echo "aborted"; exit 1; }
	az group delete --name calico-clusters --yes --no-wait
	@echo "Delete initiated. Track with: az group show -n calico-clusters -o tsv --query properties.provisioningState"
