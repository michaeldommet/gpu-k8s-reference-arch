# ------------------------------------------------------------------------------
# Amazon EKS Cluster (terraform-aws-modules/eks/aws v21.x)
# ------------------------------------------------------------------------------
# Note: v21 dropped the legacy `cluster_` prefix on root inputs
# (name, kubernetes_version, endpoint_public_access, addons).
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.endpoint_public_access_cidrs
  endpoint_private_access      = true

  # Grant the Terraform caller cluster-admin permissions via EKS Access Entries
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    coredns                = {}
    kube-proxy             = {}
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = {}
  }

  eks_managed_node_groups = {
    # Cheap CPU node group for cluster add-ons, GPU Operator controller,
    # Prometheus, and Grafana so control components never occupy GPU nodes.
    system = {
      name           = "system-cpu"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.system_instance_types
      capacity_type  = "ON_DEMAND"

      min_size     = var.system_min_size
      max_size     = var.system_max_size
      desired_size = var.system_desired_size

      labels = {
        "workload-type" = "system"
      }

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 30
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }
    }

    # Ephemeral GPU node group tainted so only explicit GPU workloads and
    # GPU Operator DaemonSets schedule onto accelerated hardware.
    gpu = {
      name           = "gpu-accelerated"
      ami_type       = var.gpu_ami_type
      instance_types = var.gpu_instance_types
      capacity_type  = var.gpu_capacity_type

      # Cost-safe default: desired_size = 0 until active testing begins.
      min_size     = var.gpu_min_size
      max_size     = var.gpu_max_size
      desired_size = var.gpu_desired_size

      labels = {
        "workload-type"                 = "gpu"
        "nvidia.com/device-plugin.config" = "any"
      }

      # v21 taints syntax: map of objects with NO_SCHEDULE / NO_EXECUTE / PREFER_NO_SCHEDULE.
      taints = {
        gpu = {
          key    = "nvidia.com/gpu"
          value  = "present"
          effect = "NO_SCHEDULE"
        }
      }

      # NGC PyTorch / vLLM / Triton images exceed 20 GiB; allocate 100 GiB gp3
      # to prevent kubelet ImageGC thrashing and DiskPressure evictions.
      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = var.gpu_root_volume_size_gb
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }
    }
  }

  tags = var.tags
}
