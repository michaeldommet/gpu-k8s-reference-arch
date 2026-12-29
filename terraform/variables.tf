variable "aws_region" {
  description = "AWS region to deploy the EKS GPU platform (verify g5/g4dn capacity availability)."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Name of the Amazon EKS cluster."
  type        = string
  default     = "gpu-platform-eks"
}

variable "kubernetes_version" {
  description = "Kubernetes control plane version for Amazon EKS."
  type        = string
  default     = "1.32"
}

variable "vpc_cidr" {
  description = "CIDR block for the dedicated VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "endpoint_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the EKS public API server endpoint. Restrict to your IP/32 in production."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ------------------------------------------------------------------------------
# System CPU Node Group (CoreDNS, GPU Operator controller, Prometheus, Grafana)
# ------------------------------------------------------------------------------
variable "system_instance_types" {
  description = "EC2 instance types for the CPU system node group."
  type        = list(string)
  default     = ["t3.medium"]
}

variable "system_desired_size" {
  description = "Desired number of CPU system nodes."
  type        = number
  default     = 2
}

variable "system_min_size" {
  description = "Minimum number of CPU system nodes."
  type        = number
  default     = 1
}

variable "system_max_size" {
  description = "Maximum number of CPU system nodes."
  type        = number
  default     = 3
}

# ------------------------------------------------------------------------------
# GPU Worker Node Group (tainted nvidia.com/gpu=present:NoSchedule)
# ------------------------------------------------------------------------------
variable "gpu_instance_types" {
  description = "EC2 GPU instance types (e.g., [\"g5.2xlarge\"] for 1x A10G 24GiB, or [\"g4dn.xlarge\"] for 1x T4 16GiB)."
  type        = list(string)
  default     = ["g5.2xlarge"]
}

variable "gpu_capacity_type" {
  description = "Capacity type for the GPU node group: ON_DEMAND or SPOT."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.gpu_capacity_type)
    error_message = "gpu_capacity_type must be either ON_DEMAND or SPOT."
  }
}

variable "gpu_ami_type" {
  description = "EKS AMI type for GPU nodes. Use AL2023_x86_64_NVIDIA (pre-installed host driver) or AL2023_x86_64_STANDARD (GPU Operator driver container)."
  type        = string
  default     = "AL2023_x86_64_NVIDIA"
}

variable "gpu_desired_size" {
  description = "Desired number of GPU nodes. Keep at 0 by default to prevent idle GPU charges; scale to 1 only during active testing."
  type        = number
  default     = 0
}

variable "gpu_min_size" {
  description = "Minimum number of GPU nodes."
  type        = number
  default     = 0
}

variable "gpu_max_size" {
  description = "Maximum number of GPU nodes."
  type        = number
  default     = 2
}

variable "gpu_root_volume_size_gb" {
  description = "Root gp3 EBS volume size (GiB) for GPU nodes. Large NGC PyTorch/vLLM images require >= 100 GiB to avoid DiskPressure."
  type        = number
  default     = 100
}

variable "tags" {
  description = "Additional tags applied to all AWS resources."
  type        = map(string)
  default     = {}
}
