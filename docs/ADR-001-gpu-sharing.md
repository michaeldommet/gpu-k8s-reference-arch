# ADR-001: GPU Sharing Strategy — Time-Slicing vs. CUDA MPS vs. Hardware MIG

- **Status:** Accepted (for `g5.2xlarge` / A10G and `g4dn.xlarge` / T4 weekend lab & dev/staging tiers)
- **Date:** 2026-12-29
- **Decision Owners:** Cloud / AI Platform Engineering (Solutions Architecture Reference)
- **Related Artifacts:**
  - [`kubernetes/gpu-operator/time-slicing-config.yaml`](../kubernetes/gpu-operator/time-slicing-config.yaml)
  - [`kubernetes/workloads/failure-oom-timeslicing.yaml`](../kubernetes/workloads/failure-oom-timeslicing.yaml)
  - [`docs/runbook-gpu-triage.md`](runbook-gpu-triage.md)

---

## 1. Context

Single-tenant allocation of an entire NVIDIA GPU (`nvidia.com/gpu: 1` mapped 1:1 to a physical board) frequently leaves accelerators underutilized during development notebooks, CI smoke tests, lightweight Triton/vLLM inference, and exploratory profiling jobs.

This reference platform runs on **AWS EKS** using **1× NVIDIA A10G (24 GiB VRAM, GA102 Ampere)** on `g5.2xlarge` (with an optional low-cost **1× NVIDIA T4 (16 GiB VRAM, TU104 Turing)** profile on `g4dn.xlarge`). Neither the **A10G** nor the **T4** supports hardware **Multi-Instance GPU (MIG)** partitioning in silicon.

We need a reproducible, Kubernetes-native GPU sharing strategy that:
1. Demonstrates multi-tenant scheduling and oversubscription via the NVIDIA GPU Operator.
2. Maximizes cost efficiency on a ~$10–$15 ephemeral cluster budget.
3. Explicitly documents the isolation boundaries and upgrade path required before adopting GPU sharing in production multi-tenant clusters.

## 2. Decision Drivers

- **Hardware Compatibility:** Must operate on `g5.2xlarge` (A10G / GA102) and `g4dn.xlarge` (T4 / TU104), where MIG is unavailable.
- **Operational Simplicity:** Configured declaratively via a single Kubernetes `ConfigMap` managed by the NVIDIA Device Plugin inside the GPU Operator.
- **Observability & Triage Value:** Enables realistic demonstrations of VRAM contention (`OutOfMemoryError`) and DCGM profiling attribution across colocated pods.
- **Production Portability:** The architecture must clearly delineate when to move from Time-Slicing to **CUDA MPS** or hardware **MIG** (A100/H100/B200) and future **Kubernetes Dynamic Resource Allocation (DRA)**.

## 3. Decision

Adopt **GPU Time-Slicing (`replicas: 4` on A10G, `replicas: 2` option for T4)** via the NVIDIA Device Plugin ConfigMap (`kubernetes/gpu-operator/time-slicing-config.yaml`) as the sharing mechanism for this reference platform and non-production/trusted workloads.

**Explicit Non-Goal:** Do **not** use unconstrained time-slicing for untrusted multi-tenant workloads, hard-SLA latency-critical production inference, or large training runs where a single pod must guarantee exclusive VRAM and fault containment.

## 4. Architectural Comparison Matrix

| Dimension | Exclusive (1:1) | Time-Slicing | CUDA MPS (Multi-Process Service) | Hardware MIG | Kubernetes DRA (Emerging) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Supported GPUs** | All NVIDIA GPUs | All NVIDIA GPUs | Volta+ (T4, A10G, A100, H100) | Ampere/Hopper/Blackwell data-center GPUs **only** (A30, A100, H100, H200, B200). **No A10G/T4.** | Driver/plugin dependent |
| **Compute Isolation** | Dedicated (Full SMs) | **None** — temporal context switching | **Partial** — spatial SM % limits (`CUDA_MPS_ACTIVE_THREAD_PERCENTAGE`) | **Hard** — dedicated SM slices in silicon | Depends on underlying backend |
| **Memory Isolation** | Dedicated (Full VRAM) | **None** — shared framebuffer; any pod can OOM neighbors | **Soft** — pinned per-process limit (`pinned-device-memory-limit`), but shared fault domain | **Hard** — isolated HBM slices & crossbar bandwidth | Depends on underlying backend |
| **Memory Bandwidth Isolation** | Dedicated | **None** | **None** (shared L2/DRAM bus) | **Hard** — dedicated memory controllers & L2 slices | Depends on underlying backend |
| **Fault Isolation (XID / Crash)** | Per-GPU | **None** — fatal XID resets/impacts all pods on GPU | **None** — fatal error in one client tears down MPS server & all peers | **Hard** — faults stay contained within the MIG instance | Depends on underlying backend |
| **Context-Switch Overhead** | None | Higher (time-quantum preemptive switching) | Low (concurrent kernel execution on SMs) | None (independent hardware pipelines) | Low |
| **Scheduling Config** | Default | Device Plugin ConfigMap (`replicas`) | Device Plugin ConfigMap (`sharing.mps`) | `mig-manager` + `mig.strategy: single\|mixed` | `ResourceClaim` / `DeviceClass` CRDs |
| **Best Fit** | Large training, full-GPU LLM serving | Dev/staging, CI, bursty notebooks, small trusted inference | Trusted homogeneous inference needing concurrent SM overlap | Production multi-tenant SaaS, strict SLAs, regulated isolation | Next-gen topology-aware multi-GPU & fractional allocation |

## 5. Hardware Note: Why Not MIG on A10G / T4?

MIG partitions physical SMs, L2 cache slices, and memory controllers in hardware. It requires data-center chips designed with MIG hardware engines (e.g., **GA100 / A100**, **GH100 / H100**, **GB100 / B200**, **A30**).
- **`g5.2xlarge` (NVIDIA A10G, GA102):** Built for graphics/inference/workstation efficiency without MIG slices. Running `nvidia-smi -i 0 -mig 1` returns `Not Supported`.
- **`g4dn.xlarge` (NVIDIA T4, TU104):** Turing architecture predates MIG entirely.

Therefore, on EKS `g5`/`g4dn` instances, software sharing (**Time-Slicing** or **CUDA MPS**) is the only way to advertise multiple `nvidia.com/gpu` replicas per physical card.

## 6. Operational Guardrails Implemented

Because time-slicing removes hardware memory and fault isolation, this reference architecture enforces four compensating controls:
1. **Explicit Taint & Selector Isolation:** GPU nodes carry `nvidia.com/gpu=present:NoSchedule`, preventing unrelated system or CPU pods from landing on expensive GPU instances.
2. **Application-Level VRAM Caps:** Serving workloads explicitly bound framebuffer consumption—for example, `vllm-inference` sets `--gpu-memory-utilization 0.35` so co-located pods can coexist on the 24 GiB A10G.
3. **Observability & Alerting:** `dcgm-exporter` runs with `KUBERNETES_VIRTUAL_GPUS="true"` and custom profiling counters. `PrometheusRule` alerts fire on VRAM `> 90%` (`GpuMemoryHighUtilizationOomRisk`), hardware XID errors (`GpuHardwareXidError`), and idle allocations (`GpuIdleAllocatedCostWaste`).
4. **Failure Mode Verification:** `kubernetes/workloads/failure-oom-timeslicing.yaml` intentionally allocates `2 × 15 GiB = 30 GiB` on the 24 GiB A10G to verify and document the exact failure blast radius.

## 7. Consequences

### Positive
- Advertises `nvidia.com/gpu: 4` on a single `g5.2xlarge` (A10G) with zero code changes to consumer pods requesting `nvidia.com/gpu: 1`.
- Cuts per-replica lab/dev cost by up to 4× compared to dedicating a full A10G to lightweight pods.
- Surfaces real-world Kubernetes GPU contention patterns (OOM, noisy-neighbor latency jitter) useful for Day-2 operational readiness.

### Negative / Risks
- **Noisy Neighbor Compute Latency:** Heavy GEMM or training pods preempt lightweight inference pods on the same GPU.
- **Shared OOM Blast Radius:** A single unbounded PyTorch job can exhaust all 24 GiB VRAM and crash co-located pods.
- **Shared XID Fault Domain:** Any unrecoverable hardware fault impacts up to 4 pods simultaneously.

## 8. Production Upgrade Path

When graduating from this reference platform to production multi-tenancy:

1. **Tier 1 (Same GPU Family — A10G / L4):** Move inference pods from Time-Slicing to **CUDA MPS** with per-replica memory limits (`CUDA_MPS_PINNED_DEVICE_MEMORY_LIMIT`) when concurrent low-latency kernels need SM overlap without time-quantum switching overhead.
2. **Tier 2 (Strict Multi-Tenant / SLA Workloads):** Provision **A100 (`p4d`/`p4de`)**, **H100 (`p5`)**, or **A30** nodes, set `migManager.enabled: true` and `mig.strategy: mixed` in `kubernetes/gpu-operator/values.yaml`, and expose hardware-isolated slices (e.g., `nvidia.com/mig-1g.5gb`, `nvidia.com/mig-3g.20gb`).
3. **Tier 3 (Large Foundation Model Training):** Disable sharing (`replicas: 1`, `migStrategy: none`) and enforce dedicated whole-GPU scheduling with topology awareness (NVLink/EFA).
