# ==============================================================================
# Cloud-Native NVIDIA GPU Platform & Observability Reference Architecture
# ==============================================================================
# Usage: run `make help` to list available workflow targets.
# Cost guardrail: GPU node group defaults to desired_size=0 in Terraform.

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

TF_DIR           ?= terraform
AWS_REGION       ?= us-east-1
CLUSTER_NAME     ?= gpu-platform-eks
GPU_OPERATOR_NS  ?= gpu-operator
MONITORING_NS    ?= monitoring
WORKLOADS_NS     ?= gpu-workloads

GPU_OPERATOR_VERSION ?= v24.9.1
KPS_CHART_VERSION    ?= 66.3.1

.PHONY: help tf-init tf-validate tf-plan tf-up kubeconfig \
        gpu-scale-up gpu-scale-down \
        deploy-gpu-operator deploy-gpu-operator-driver-container verify-gpu-node \
        deploy-monitoring port-forward-grafana port-forward-prometheus \
        run-benchmark deploy-vllm deploy-triton \
        run-oom-repro run-cuda-mismatch-repro clean-workloads \
        tf-destroy

help: ## Show available targets
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-36s\033[0m %s\n", $$1, $$2}'

# ------------------------------------------------------------------------------
# Phase 1: Ephemeral GPU Infrastructure (Terraform)
# ------------------------------------------------------------------------------
tf-init: ## Initialize Terraform providers and modules
	terraform -chdir=$(TF_DIR) init

tf-validate: ## Validate Terraform configuration syntax
	terraform -chdir=$(TF_DIR) validate

tf-plan: ## Preview Terraform changes (GPU desired_size=0 by default)
	terraform -chdir=$(TF_DIR) plan

tf-up: ## Provision VPC + EKS + system node group (GPU nodes remain at 0)
	terraform -chdir=$(TF_DIR) apply

kubeconfig: ## Update local kubeconfig for the EKS cluster
	aws eks update-kubeconfig --region $(AWS_REGION) --name $(CLUSTER_NAME)

gpu-scale-up: ## Scale tainted GPU node group to 1 node for active testing
	terraform -chdir=$(TF_DIR) apply -auto-approve -var="gpu_desired_size=1"
	@echo "Waiting for GPU node to join cluster..."
	kubectl wait --for=condition=Ready node -l workload-type=gpu --timeout=600s

gpu-scale-down: ## Scale GPU node group back to 0 to stop GPU compute charges
	terraform -chdir=$(TF_DIR) apply -auto-approve -var="gpu_desired_size=0"

# ------------------------------------------------------------------------------
# Phase 2: NVIDIA GPU Operator & Time-Slicing
# ------------------------------------------------------------------------------
deploy-gpu-operator: ## Install GPU Operator (AL2023_x86_64_NVIDIA split-ownership) + 4x time-slicing
	helm repo add nvidia https://helm.ngc.nvidia.com/nvidia --force-update
	helm repo update nvidia
	kubectl create namespace $(GPU_OPERATOR_NS) --dry-run=client -o yaml | kubectl apply -f -
	kubectl apply -f kubernetes/gpu-operator/time-slicing-config.yaml
	kubectl apply -f kubernetes/gpu-operator/dcgm-metrics-config.yaml
	helm upgrade --install gpu-operator nvidia/gpu-operator \
		--namespace $(GPU_OPERATOR_NS) \
		--version $(GPU_OPERATOR_VERSION) \
		-f kubernetes/gpu-operator/values.yaml \
		--wait --timeout 10m

deploy-gpu-operator-driver-container: ## Install GPU Operator managing driver + toolkit (standard AMI)
	helm repo add nvidia https://helm.ngc.nvidia.com/nvidia --force-update
	helm repo update nvidia
	kubectl create namespace $(GPU_OPERATOR_NS) --dry-run=client -o yaml | kubectl apply -f -
	kubectl apply -f kubernetes/gpu-operator/time-slicing-config.yaml
	kubectl apply -f kubernetes/gpu-operator/dcgm-metrics-config.yaml
	helm upgrade --install gpu-operator nvidia/gpu-operator \
		--namespace $(GPU_OPERATOR_NS) \
		--version $(GPU_OPERATOR_VERSION) \
		-f kubernetes/gpu-operator/values.yaml \
		-f kubernetes/gpu-operator/values-driver-container.yaml \
		--wait --timeout 15m

verify-gpu-node: ## Inspect GPU Operator pods and advertised time-sliced nvidia.com/gpu capacity
	kubectl get pods -n $(GPU_OPERATOR_NS) -o wide
	@echo "--- Node allocatable GPU capacity ---"
	kubectl describe nodes -l workload-type=gpu | grep -A 10 -E "Capacity:|Allocatable:|Taints:|nvidia.com/"

# ------------------------------------------------------------------------------
# Phase 3: CUDA Workloads, Profiling & Failure Mode Reproductions
# ------------------------------------------------------------------------------
run-benchmark: ## Run PyTorch FP16 GEMM + ResNet-50 H2D & PyTorch Profiler job
	kubectl apply -f kubernetes/workloads/namespace.yaml
	kubectl delete job pytorch-cuda-benchmark -n $(WORKLOADS_NS) --ignore-not-found
	kubectl apply -f kubernetes/workloads/pytorch-benchmark-job.yaml
	@echo "Stream logs with: kubectl logs -f job/pytorch-cuda-benchmark -n $(WORKLOADS_NS)"

deploy-vllm: ## Deploy vLLM OpenAI-compatible inference server (Qwen2.5-1.5B-Instruct)
	kubectl apply -f kubernetes/workloads/namespace.yaml
	kubectl apply -f kubernetes/workloads/vllm-inference-deployment.yaml

deploy-triton: ## Deploy Triton Inference Server with self-contained Python backend model
	kubectl apply -f kubernetes/workloads/namespace.yaml
	kubectl apply -f kubernetes/workloads/triton-inference-deployment.yaml

run-oom-repro: ## Trigger intentional CUDA OOM under 4x time-slicing (2 x 15 GiB > 24 GiB)
	kubectl apply -f kubernetes/workloads/namespace.yaml
	kubectl delete job oom-timeslicing-repro -n $(WORKLOADS_NS) --ignore-not-found
	kubectl apply -f kubernetes/workloads/failure-oom-timeslicing.yaml
	@echo "Watch pods with: kubectl get pods -n $(WORKLOADS_NS) -l app=oom-timeslicing-repro -w"

run-cuda-mismatch-repro: ## Trigger intentional CUDA runtime/driver mismatch example
	kubectl apply -f kubernetes/workloads/namespace.yaml
	kubectl delete job cuda-driver-mismatch-repro -n $(WORKLOADS_NS) --ignore-not-found
	kubectl apply -f kubernetes/workloads/failure-cuda-mismatch.yaml
	@echo "Inspect logs with: kubectl logs -f job/cuda-driver-mismatch-repro -n $(WORKLOADS_NS)"

clean-workloads: ## Delete all test workloads in gpu-workloads namespace
	kubectl delete -f kubernetes/workloads/ --ignore-not-found

# ------------------------------------------------------------------------------
# Phase 4: Full-Stack GPU Observability (Prometheus + Grafana + Alerts)
# ------------------------------------------------------------------------------
deploy-monitoring: ## Deploy kube-prometheus-stack, DCGM ServiceMonitor, alert rules, and dashboard
	helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
	helm repo update prometheus-community
	kubectl create namespace $(MONITORING_NS) --dry-run=client -o yaml | kubectl apply -f -
	helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
		--namespace $(MONITORING_NS) \
		--version $(KPS_CHART_VERSION) \
		-f kubernetes/monitoring/kube-prometheus-stack-values.yaml \
		--wait --timeout 10m
	kubectl create configmap dcgm-gpu-observability-dashboard \
		--namespace $(MONITORING_NS) \
		--from-file=dcgm-gpu-observability.json=dashboards/dcgm-gpu-observability.json \
		--dry-run=client -o yaml | kubectl apply -f -
	kubectl label configmap dcgm-gpu-observability-dashboard \
		--namespace $(MONITORING_NS) \
		grafana_dashboard=1 --overwrite
	kubectl apply -f kubernetes/monitoring/dcgm-servicemonitor.yaml
	kubectl apply -f kubernetes/monitoring/gpu-prometheus-rules.yaml

port-forward-grafana: ## Port-forward Grafana UI to http://localhost:3000
	kubectl port-forward -n $(MONITORING_NS) svc/kube-prometheus-stack-grafana 3000:80

port-forward-prometheus: ## Port-forward Prometheus UI to http://localhost:9090
	kubectl port-forward -n $(MONITORING_NS) svc/kube-prometheus-stack-kube-prome-prometheus 9090:9090

# ------------------------------------------------------------------------------
# Teardown
# ------------------------------------------------------------------------------
tf-destroy: ## Remove Helm releases and destroy all AWS infrastructure
	-kubectl delete -f kubernetes/workloads/ --ignore-not-found
	-helm uninstall kube-prometheus-stack -n $(MONITORING_NS)
	-helm uninstall gpu-operator -n $(GPU_OPERATOR_NS)
	terraform -chdir=$(TF_DIR) destroy
	@echo "Verify no orphaned EC2 instances, NAT gateways, or EBS volumes remain in $(AWS_REGION)."
