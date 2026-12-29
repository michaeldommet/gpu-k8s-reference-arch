# Day-2 GPU Troubleshooting Runbook

**Scope:** Amazon EKS GPU nodes (`g5.2xlarge` A10G / `g4dn.xlarge` T4), NVIDIA GPU Operator (`gpu-operator` namespace), DCGM Exporter + Prometheus alerting (`monitoring` namespace), and CUDA workloads (`gpu-workloads` namespace).

---

## Quick Triage Cheatsheet

Run these read-only checks first on any GPU incident:

```bash
# 1. Check GPU node health, taint, labels, and advertised nvidia.com/gpu replicas
kubectl get nodes -l workload-type=gpu -o wide
kubectl describe nodes -l workload-type=gpu | grep -A 12 -E "Conditions:|Taints:|Capacity:|Allocatable:|nvidia.com/"

# 2. Verify all GPU Operator DaemonSets and controller pods
kubectl get pods -n gpu-operator -o wide

# 3. Inspect recent scheduling / runtime / OOM events in workload namespace
kubectl get events -n gpu-workloads --sort-by='.lastTimestamp' | tail -n 25

# 4. Query DCGM Exporter directly (inside the dcgm-exporter pod)
kubectl exec -n gpu-operator ds/nvidia-dcgm-exporter -- curl -s http://localhost:9400/metrics | grep -E "DCGM_FI_DEV_(XID|GPU_TEMP|FB_USED|ECC)|DCGM_FI_PROF_GR_ENGINE_ACTIVE" | head -n 30
```

---

## 1. CUDA / Host Driver Version Mismatch

- **Repro Manifest:** [`kubernetes/workloads/failure-cuda-mismatch.yaml`](../kubernetes/workloads/failure-cuda-mismatch.yaml)
- **Symptoms:**
  - Pod fails immediately at CUDA init with:
    - `RuntimeError: The NVIDIA driver on your system is too old (found version 12020)`
    - `CUDA driver version is insufficient for CUDA runtime version`
    - `cudaErrorInsufficientDriver (35)`
  - Occurs frequently after upgrading an NGC PyTorch/vLLM/Triton image tag while leaving the EKS GPU AMI node group pinned to an older driver branch (e.g., R535 supporting up to CUDA 12.2 vs container compiled with CUDA 12.6/12.8).

### Diagnosis

1. **Check the host driver version and maximum supported CUDA version:**
   ```bash
   kubectl exec -n gpu-operator ds/nvidia-dcgm-exporter -- nvidia-smi
   # Note "Driver Version: 550.xx.xx" and "CUDA Version: 12.4" in the header.
   ```
2. **Check the failing container's compiled CUDA runtime:**
   ```bash
   kubectl logs -n gpu-workloads <pod-name> --previous
   kubectl exec -n gpu-workloads <pod-name> -- python3 -c "import torch; print(torch.__version__, torch.version.cuda)"
   ```
3. **Verify Operator ownership model (Split-Ownership vs. Driver Container):**
   - If using `AL2023_x86_64_NVIDIA`, `driver.enabled` and `toolkit.enabled` **must** be `false` in [`kubernetes/gpu-operator/values.yaml`](../kubernetes/gpu-operator/values.yaml). If both are enabled accidentally, the driver container clashes with pre-installed host kernel modules and enters `CrashLoopBackOff`.

### Remediation

- **Option A (Fastest — recommended):** Pin the workload container image to a CUDA runtime `<=` the host driver's supported CUDA version (or confirm `nvidia/cuda` forward-compat libraries in `/usr/local/cuda/compat` are intact for datacenter GPUs).
- **Option B (Host upgrade on EKS NVIDIA AMI):** Update the EKS managed node group `release_version` to a newer `AL2023_x86_64_NVIDIA` AMI bundling a newer driver branch (e.g., R550/R560), rolling one node at a time via cordon/drain.
- **Option C (Full Operator-managed driver):** Switch node group to `AL2023_x86_64_STANDARD` and deploy with `make deploy-gpu-operator-driver-container` (pins driver version centrally in Helm).

---

## 2. Hardware XID Errors & Uncorrectable ECC Errors

- **Triggered Alerts:**
  - `GpuHardwareXidError` (`DCGM_FI_DEV_XID_ERRORS > 0`)
  - `GpuEccDoubleBitUncorrectableError` (`increase(DCGM_FI_DEV_ECC_DBE_VOL_TOTAL[5m]) > 0`)
  - `GpuHighTemperatureWarning` / `GpuCriticalTemperature` / `GpuThermalOrPowerThrottling`

### Diagnosis

1. **Identify affected GPU and XID code from Prometheus or DCGM Exporter:**
   ```bash
   kubectl exec -n gpu-operator ds/nvidia-dcgm-exporter -- nvidia-smi -q -d ECC,TEMPERATURE,CLOCK,PERFORMANCE
   ```
2. **Pull kernel `NVRM: Xid` lines from node journal (via SSM Session Manager or debug pod):**
   ```bash
   kubectl debug node/<node-name> -it --image=busybox -- chroot /host dmesg -T | grep -iE "NVRM: Xid|SXid|ECC|thermal" | tail -n 30
   ```

### XID Classification Table

| XID Code | Meaning | Typical Cause | Severity / Action |
| :--- | :--- | :--- | :--- |
| **13** | Graphics Engine Exception | Shader/kernel bug, out-of-bounds access | Application fault — capture core/logs, restart pod; monitor repeat rate |
| **31** | GPU memory page fault | Illegal memory address (often app bug) | Application fault — inspect workload code; verify no repeat across jobs |
| **43** | GPU stopped processing | Hung CUDA kernel or watchdog timeout | Often app hang; reset context / restart pod |
| **45** | Preemptive cleanup | Secondary event after another XID | Check preceding XID code in `dmesg` |
| **48** | Double-bit ECC error (DBE) | Uncorrectable VRAM bit flip | **Fatal Hardware** — cordon, drain, replace EC2 node |
| **63 / 64** | Row remapper failure / ECC page retirement full | Degraded HBM/GDDR memory | **Fatal Hardware** — cordon, drain, replace EC2 node |
| **74** | NVLink error | Inter-GPU link failure | **Hardware** — cordon, drain, replace instance |
| **79** | GPU has fallen off the bus | PCIe link drop, power/thermal fault | **Fatal Hardware** — reboot rarely fixes permanently; replace EC2 node |
| **92 / 94 / 95** | High single-bit ECC / Contained / Uncontained ECC | Memory cell degradation | **Fatal Hardware (94/95)** — cordon, drain, replace EC2 node |

### Remediation SOP (Fatal Hardware Faults)

```bash
# 1. Stop new pods from scheduling onto the unhealthy node
kubectl cordon <node-name>

# 2. Label node for post-incident audit
kubectl label node <node-name> gpu-health=quarantined-xid --overwrite

# 3. Gracefully evict workloads (ignore DaemonSets)
kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data --grace-period=60

# 4. Terminate the underlying EC2 instance so the EKS ASG replaces it cleanly
INSTANCE_ID=$(kubectl get node <node-name> -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')
aws ec2 terminate-instances --instance-ids "$INSTANCE_ID"
```

For thermal warnings (`> 80°C`) or clock throttling (`DCGM_FI_DEV_CLOCK_THROTTLE_REASONS > 0`), check power draw and fan/ambient behavior via `nvidia-smi -q -d POWER,TEMPERATURE`; if persistent on cloud hardware, treat as a degraded host chassis and replace the EC2 instance.

---

## 3. NVIDIA Device Plugin & Time-Slicing Failures

- **Triggered Alert:** `DcgmExporterDown` or pods stuck in `Pending` with `0/N nodes are available: Insufficient nvidia.com/gpu`.

### Diagnosis

1. **Check if NFD discovered the NVIDIA PCI vendor (`0x10de`):**
   ```bash
   kubectl get nodes -l feature.node.kubernetes.io/pci-10de.present=true
   ```
   If empty, check `kubectl logs -n gpu-operator -l app.kubernetes.io/name=node-feature-discovery` and ensure the NFD worker tolerates `nvidia.com/gpu=present:NoSchedule`.
2. **Check the GPU Operator Device Plugin & ConfigMap binding:**
   ```bash
   kubectl get node <node-name> --show-labels | tr ',' '\n' | grep nvidia.com
   kubectl get configmap time-slicing-config -n gpu-operator -o yaml
   kubectl logs -n gpu-operator -l app=nvidia-device-plugin-daemonset --tail=100
   ```
3. **Verify `ClusterPolicy` status:**
   ```bash
   kubectl get clusterpolicy cluster-policy -o jsonpath='{.status.state}{"\n"}'
   kubectl describe clusterpolicy cluster-policy | tail -n 30
   ```

### Remediation

- If `nvidia.com/gpu` shows `1` instead of `4`, confirm the GPU node carries label `nvidia.com/device-plugin.config=any` matching the key in `time-slicing-config` and restart the device plugin DaemonSet after ConfigMap edits:
  ```bash
  kubectl rollout restart daemonset/nvidia-device-plugin-daemonset -n gpu-operator
  ```
- If `dcgm-exporter` is down or missing metrics, check `kubectl logs -n gpu-operator ds/nvidia-dcgm-exporter` for missing CSV collectors (`DCGM_EXPORTER_COLLECTORS=/etc/dcgm-exporter/dcgm-metrics.csv`). If `DCGM_FI_PROF_*` metrics return `0` unexpectedly under load, kick the profiling hostengine inside the pod:
  ```bash
  kubectl exec -n gpu-operator ds/nvidia-dcgm-exporter -- dcgmi dmon -e 1001 -c 1
  ```
- Ensure Prometheus discovered the `ServiceMonitor`:
  ```bash
  kubectl get servicemonitor -n monitoring nvidia-dcgm-exporter
  # Port-forward Prometheus and check /targets for "gpu-operator/nvidia-dcgm-exporter"
  ```

---

## 4. GPU OOM Under Time-Slicing

- **Repro Manifest:** [`kubernetes/workloads/failure-oom-timeslicing.yaml`](../kubernetes/workloads/failure-oom-timeslicing.yaml)
- **Triggered Alert:** `GpuMemoryHighUtilizationOomRisk` (`> 90%` VRAM)
- **Symptoms:**
  - `torch.OutOfMemoryError: CUDA out of memory. Tried to allocate ... GiB. GPU 0 has a total capacity of 22.07 GiB of which ... is free.`
  - One pod succeeds while a sibling pod scheduled onto the *same* physical GPU crashes immediately—even though `kubectl describe node` showed `nvidia.com/gpu: 4` allocatable.

### Root Cause

Time-slicing multiplexes compute time quanta across replicas but **does not partition framebuffer memory (VRAM)**. On a `g5.2xlarge` (24 GiB A10G), if Pod A allocates 15 GiB and Pod B attempts to allocate 15 GiB, total demand is `30 GiB > 24 GiB`, causing a CUDA OOM crash.

### Diagnosis

```bash
# 1. List all pods holding virtual GPU slices on the affected node
kubectl get pods --all-namespaces --field-selector spec.nodeName=<node-name> \
  -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\t"}{.spec.containers[*].resources.requests.nvidia\.com/gpu}{"\n"}{end}' | grep -E '\t[1-9]'

# 2. Show per-process VRAM usage directly on the physical GPU
kubectl exec -n gpu-operator ds/nvidia-dcgm-exporter -- nvidia-smi
```

### Remediation

- **Immediate:** Lower per-pod VRAM reservations (e.g., for vLLM reduce `--gpu-memory-utilization` from `0.90` to `0.35`, reduce batch size, or enable FP16/BF16/INT4 quantization).
- **Scheduling:** Reduce time-slicing `replicas` from `4` to `2` in `time-slicing-config.yaml` (or set `replicas: 1` for heavy training jobs) and restart the device plugin.
- **Architectural:** For strict multi-tenant VRAM isolation, follow [`docs/ADR-001-gpu-sharing.md`](ADR-001-gpu-sharing.md) and migrate to CUDA MPS pinned memory limits or hardware **MIG** on A100/H100 nodes.

---

## 5. Idle GPU Cost Waste & Profiling Bottlenecks

- **Triggered Alert:** `GpuIdleAllocatedCostWaste` (`avg_over_time(DCGM_FI_PROF_GR_ENGINE_ACTIVE{exported_pod!=""}[15m]) < 0.10`)
- **Why this matters:** A single idle `g5.2xlarge` On-Demand wastes ~$29/day (~$880/month). Note that `DCGM_FI_PROF_GR_ENGINE_ACTIVE` is a **`0.0–1.0` ratio**; `0.10` equals **10% active SM/graphics engine time**.

### Diagnosis

1. **Identify the idle pod from Prometheus / Grafana "Idle Allocated GPUs" table:**
   ```promql
   avg_over_time(DCGM_FI_PROF_GR_ENGINE_ACTIVE{exported_pod!=""}[15m]) * 100 < 10
   ```
2. **Sample live utilization inside the workload container:**
   ```bash
   kubectl exec -it -n gpu-workloads <pod-name> -- nvidia-smi dmon -s pucvmet -d 1 -c 20
   ```
   - **Low `sm` + Low `mem` + Low `pwr`:** Workload is idle (abandoned notebook, stalled health check, or waiting on external API/S3).
   - **Spiky `sm` alternating with 0% + High CPU:** Data-loader / H2D PCIe bottleneck (e.g., `pin_memory=False`, `num_workers=0`, blocking `.to("cuda")`, or slow remote storage reads).
3. **Capture a granular timeline with Nsight Systems (`nsys`):**
   ```bash
   kubectl exec -it -n gpu-workloads <pod-name> -- \
     nsys profile -o /tmp/profile --trace=cuda,nvtx,osrt --force-overwrite=true \
     python3 /scripts/benchmark.py
   kubectl exec -n gpu-workloads <pod-name> -- nsys stats /tmp/profile.nsys-rep
   ```

### Remediation

- **Abandoned Dev/Lab Pods:** Scale GPU node group down (`make gpu-scale-down`) or enforce TTLs (`ttlSecondsAfterFinished`) and automated idle-notebook culling.
- **CPU / Data-Loader Starvation:** Enable `pin_memory=True`, `non_blocking=True`, increase PyTorch `DataLoader(num_workers=4..8, prefetch_factor=2)`, and increase `/dev/shm` (`emptyDir.medium: Memory`, `sizeLimit: 4Gi` — already configured in [`pytorch-benchmark-job.yaml`](../kubernetes/workloads/pytorch-benchmark-job.yaml)).
- **Oversized Hardware:** If SM occupancy (`DCGM_FI_PROF_SM_OCCUPANCY`) and VRAM remain low under peak load, right-size from `g5.2xlarge` (A10G) down to `g4dn.xlarge` (T4) or enable time-slicing / dynamic batching in Triton.
