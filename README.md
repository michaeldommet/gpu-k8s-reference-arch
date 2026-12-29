# Cloud-Native NVIDIA GPU Platform & Observability Reference Architecture

A reproducible, teardown-friendly Kubernetes GPU platform on **Amazon EKS** engineered to demonstrate production patterns across the **NVIDIA Kubernetes stack**, **GPU sharing (Time-Slicing)**, **CUDA/PyTorch workload profiling**, **DCGM + Prometheus/Grafana observability**, and **Solutions Architect documentation**—all within a **~$10–$15 weekend budget**.

---

## Architecture Overview

```mermaid
flowchart TB
    subgraph AWS["AWS Account (Single Region, 2 AZs, Single NAT Gateway)"]
        subgraph EKS["Amazon EKS Cluster (gpu-platform-eks)"]
            CP["EKS Control Plane<br/>(v1.32, Access Entries)"]

            subgraph SYS["System Node Group (t3.medium, ON_DEMAND)<br/>label: workload-type=system"]
                OP["GPU Operator Controller"]
                NFD["NFD Master"]
                PROM["Prometheus + Alertmanager<br/>(kube-prometheus-stack)"]
                GRAF["Grafana UI<br/>(DCGM Dashboard)"]
            end

            subgraph GPU["GPU Node Group (g5.2xlarge / 1x A10G 24GiB)<br/>default desired_size=0 | label: workload-type=gpu<br/>taint: nvidia.com/gpu=present:NoSchedule"]
                HOST["AL2023_x86_64_NVIDIA Host<br/>(Pre-installed Driver + Container Toolkit)"]
                DP["NVIDIA Device Plugin<br/>(Time-Slicing: 4x nvidia.com/gpu)"]
                GFD["GPU Feature Discovery + NFD Worker"]
                DCGM["DCGM Exporter<br/>(:9400/metrics, custom CSV)"]
                WK["Workloads (gpu-workloads ns)<br/>• PyTorch GEMM / ResNet-50 Profiler<br/>• vLLM (Qwen2.5-1.5B-Instruct)<br/>• Triton Inference Server"]
                HOST --- DP
                HOST --- GFD
                HOST --- DCGM
                DP --> WK
            end
        end
    end

    CP --> SYS
    CP --> GPU
    OP --> DP
    OP --> DCGM
    PROM -->|"ServiceMonitor (15s)<br/>honorLabels: true"| DCGM
    PROM -->|"PrometheusRule Alerts<br/>(Temp / XID / ECC / Idle)"| GRAF
```

### Key Design Choices
- **Cost-First Ephemeral Infrastructure:** `gpu_desired_size` defaults to **`0`** in Terraform; a single NAT Gateway avoids redundant hourly charges; GPU nodes scale to `1` only during active test windows.
- **Split-Ownership Driver Model (EKS AL2023 NVIDIA AMI):** [`kubernetes/gpu-operator/values.yaml`](kubernetes/gpu-operator/values.yaml) disables `driver` and `toolkit` containers to prevent conflicts with `AL2023_x86_64_NVIDIA`'s pre-installed host driver. An explicit override ([`values-driver-container.yaml`](kubernetes/gpu-operator/values-driver-container.yaml)) is included for standard non-GPU AMIs.
- **Time-Slicing With Explicit Risk Guardrails:** Splits 1× A10G into 4× virtual `nvidia.com/gpu` replicas, paired with an intentional OOM failure reproduction ([`failure-oom-timeslicing.yaml`](kubernetes/workloads/failure-oom-timeslicing.yaml)) and full trade-off analysis in [`docs/ADR-001-gpu-sharing.md`](docs/ADR-001-gpu-sharing.md).
- **Hardware-True Profiling & FinOps Alerting:** Custom DCGM counters collect `DCGM_FI_PROF_GR_ENGINE_ACTIVE`, `SM_ACTIVE`, `SM_OCCUPANCY`, `DRAM_ACTIVE`, PCIe TX/RX, thermals, ECC, and XID errors.

---

## Estimated AWS Cost Breakdown (~4-Hour Active Weekend Run)

Prices reflect approximate `us-east-1` rates; always verify current AWS pricing in your chosen region.

| Resource | Instance / Spec | Est. Hourly | Weekend Duration | Est. Total |
| :--- | :--- | ---: | ---: | ---: |
| Amazon EKS Control Plane | Managed v1.32 | $0.10 | 8 hrs | $0.80 |
| System Node Group (2×) | `t3.medium` On-Demand | $0.083 | 8 hrs | $0.67 |
| NAT Gateway (Single AZ) | 1× NAT + light image pulls | $0.045 + data | 8 hrs | ~$1.00 |
| EBS Storage (`gp3`) | 2× 30 GiB + 1× 100 GiB | ~$0.02 | 8 hrs | ~$0.15 |
| **GPU Node (On-Demand)** | **1× `g5.2xlarge` (A10G 24 GiB)** | **$1.212** | **4 hrs** | **$4.85** |
| *GPU Node (Spot alternative)* | *1× `g5.2xlarge` Spot* | *~$0.38–$0.50* | *4 hrs* | *~$1.50–$2.00* |
| *Lowest-Cost Profile* | *1× `g4dn.xlarge` (T4 16 GiB) Spot* | *~$0.16–$0.22* | *4 hrs* | *~$0.65–$0.90* |
| **Total Estimate (On-Demand A10G)** | | | | **~$7.50–$12.00** |

> **Cost Guardrail:** Never leave `gpu_desired_size = 1` overnight—an idle `g5.2xlarge` On-Demand costs ~$29/day. Run `make gpu-scale-down` at the end of every session and `make tf-destroy` when finished.

---

## Repository Structure

```text
gpu-k8s-reference-arch/
├── Makefile                                         # End-to-end Phase 1–4 & teardown commands
├── README.md                                        # Architecture, cost breakdown, quickstart
├── terraform/                                       # Modular VPC + EKS (v21) + tainted GPU node group
│   ├── versions.tf
│   ├── variables.tf
│   ├── vpc.tf
│   ├── eks.tf
│   ├── outputs.tf
│   └── terraform.tfvars.example
├── kubernetes/
│   ├── gpu-operator/
│   │   ├── time-slicing-config.yaml                 # 4x A10G (and 2x A10G/T4) sharing profiles
│   │   ├── dcgm-metrics-config.yaml                 # Custom DCGM CSV (SM prof, XID, ECC, PCIe)
│   │   ├── values.yaml                              # AL2023_x86_64_NVIDIA split-ownership values
│   │   └── values-driver-container.yaml             # Override for Operator-managed host driver
│   ├── monitoring/
│   │   ├── kube-prometheus-stack-values.yaml        # System-node-pinned Prometheus + Grafana
│   │   ├── dcgm-servicemonitor.yaml                 # Scrapes DCGM Exporter :9400/metrics
│   │   └── gpu-prometheus-rules.yaml                # Temp, throttling, XID, ECC, idle & OOM alerts
│   └── workloads/
│       ├── namespace.yaml
│       ├── pytorch-benchmark-job.yaml               # FP16 GEMM, ResNet-50 H2D test & PyTorch Profiler
│       ├── vllm-inference-deployment.yaml           # Qwen2.5-1.5B-Instruct (VRAM-capped for sharing)
│       ├── triton-inference-deployment.yaml         # Self-contained Triton Python-backend server
│       ├── failure-oom-timeslicing.yaml             # Repro: 2x15 GiB OOM on 24 GiB A10G
│       └── failure-cuda-mismatch.yaml               # Repro: host driver vs container CUDA mismatch
├── dashboards/
│   └── dcgm-gpu-observability.json                  # Ready-to-import Grafana dashboard (schema v39)
└── docs/
    ├── ADR-001-gpu-sharing.md                       # Time-Slicing vs MPS vs MIG vs DRA
    └── runbook-gpu-triage.md                        # Day-2 troubleshooting SOPs
```

---

## Quickstart: 4-Phase Execution Guide

### Prerequisites
- AWS CLI v2 (`aws sts get-caller-identity` authenticated)
- Terraform `>= 1.6.0`
- `kubectl` & `helm` v3
- AWS EC2 **Running On-Demand G and VT instances** quota (`>= 8 vCPU` for `g5.2xlarge`, or `>= 4 vCPU` for `g4dn.xlarge`)

### Phase 1: Ephemeral GPU Infrastructure (Terraform)
```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
make tf-init
make tf-plan
make tf-up            # Creates VPC, EKS control plane, and system CPU nodes (GPU desired_size=0)
make kubeconfig       # Updates ~/.kube/config
make gpu-scale-up     # Scales tainted GPU node group to 1 node when ready to test
```

### Phase 2: NVIDIA GPU Operator & Time-Slicing
```bash
make deploy-gpu-operator
make verify-gpu-node
```
Expected `kubectl describe node` excerpt proving **4× time-sliced replicas** on the single A10G:
```text
Taints:       nvidia.com/gpu=present:NoSchedule
Capacity:
  nvidia.com/gpu:  4
Allocatable:
  nvidia.com/gpu:  4
```
*(Using `AL2023_x86_64_STANDARD` instead? Run `make deploy-gpu-operator-driver-container`.)*

### Phase 3: CUDA Workloads, Profiling & Failure Modes
Run the PyTorch FP16 GEMM + ResNet-50 H2D transfer benchmark and PyTorch Profiler:
```bash
make run-benchmark
kubectl logs -f job/pytorch-cuda-benchmark -n gpu-workloads
```
For live `nvidia-smi dmon` and **Nsight Systems (`nsys`)** capture, patch `HOLD_SECONDS=600` in [`pytorch-benchmark-job.yaml`](kubernetes/workloads/pytorch-benchmark-job.yaml) (or override via `kubectl set env`), then exec into the pod:
```bash
POD=$(kubectl get pod -n gpu-workloads -l app=pytorch-cuda-benchmark -o jsonpath='{.items[0].metadata.name}')
kubectl exec -it -n gpu-workloads "$POD" -- nvidia-smi dmon -s pucvmet -d 1 -c 20
kubectl exec -it -n gpu-workloads "$POD" -- \
  nsys profile -o /tmp/resnet50_nsys --trace=cuda,nvtx,osrt --force-overwrite=true python3 /scripts/benchmark.py
kubectl exec -n gpu-workloads "$POD" -- nsys stats /tmp/resnet50_nsys.nsys-rep
```
Optional inference servers:
```bash
make deploy-vllm     # vLLM serving Qwen/Qwen2.5-1.5B-Instruct (gpu-memory-utilization=0.35)
make deploy-triton   # Triton Inference Server with tensor_add Python model
```
Trigger intentional **Phase 3 debugging scenarios**:
```bash
make run-oom-repro             # 2 pods x 15 GiB VRAM on 1x 24 GiB A10G -> CUDA OOM
make run-cuda-mismatch-repro   # Inspects host driver vs container CUDA runtime compatibility
```

### Phase 4: Full-Stack GPU Observability & SA Artifacts
```bash
make deploy-monitoring
make port-forward-grafana
```
- Open **`http://localhost:3000`** (`admin` / `gpu-admin-change-me` — lab-only default).
- Navigate to **Dashboards → NVIDIA GPU Platform & DCGM Observability** (auto-loaded via Grafana sidecar ConfigMap).
- Optionally open Prometheus (`make port-forward-prometheus` → `http://localhost:9090`) to verify:
  - **Status → Targets:** `monitoring/nvidia-dcgm-exporter` is **UP**.
  - **Alerts:** `GpuHighTemperatureWarning`, `GpuCriticalTemperature`, `GpuThermalOrPowerThrottling`, `GpuHardwareXidError`, `GpuEccDoubleBitUncorrectableError`, `GpuIdleAllocatedCostWaste`, `GpuMemoryHighUtilizationOomRisk`, and `DcgmExporterDown` are loaded.

---

## Documentation & SA Deliverables
- **[ADR-001: GPU Sharing Strategy](docs/ADR-001-gpu-sharing.md)** — Trade-offs between Dedicated, Time-Slicing, CUDA MPS, Hardware MIG (A100/H100/B200), and Kubernetes DRA.
- **[Day-2 Troubleshooting Runbook](docs/runbook-gpu-triage.md)** — SOPs for CUDA/driver mismatch, XID/ECC hardware errors, Device Plugin/time-slicing failures, OOM under time-slicing, and idle GPU cost waste.

### Evidence & Screenshots Checklist
When capturing portfolio screenshots after a live run, store them under `docs/images/` and link them here:
- [ ] `docs/images/kubectl-node-timeslicing.png` — `kubectl describe node` showing `nvidia.com/gpu: 4` and taint `nvidia.com/gpu=present:NoSchedule`
- [ ] `docs/images/nsys-dmon-profiling.png` — `nvidia-smi dmon` + `nsys stats` / PyTorch Profiler table during ResNet-50 & GEMM run
- [ ] `docs/images/oom-timeslicing-repro.png` — Pod 1 succeeding vs Pod 2 hitting `CUDA out of memory`
- [ ] `docs/images/grafana-dcgm-dashboard.png` — Full Grafana dashboard showing SM occupancy, VRAM, thermals, and power draw
- [ ] `docs/images/prometheus-gpu-alerts.png` — Loaded Prometheus alert rules and healthy DCGM scrape target

---

## Teardown Checklist

Always scale down immediately after testing, and destroy the cluster once screenshots are saved:

```bash
# Pause GPU spend between sessions (keeps EKS + Grafana intact)
make gpu-scale-down

# Full cleanup when finished with the weekend project
make tf-destroy
```

Double-check in the AWS Console that zero orphaned **EC2 instances**, **NAT Gateways**, **Load Balancers**, or **EBS volumes** remain in your region.
