locals {
  # eks-managed-node-group v21 exposes `node_group_id` ("<cluster_name>:<node_group_name>")
  # rather than a separate `node_group_name` attribute.
  gpu_node_group_name = try(split(":", module.eks.eks_managed_node_groups["gpu"].node_group_id)[1], "")
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "Endpoint for the EKS Kubernetes API server."
  value       = module.eks.cluster_endpoint
}

output "aws_region" {
  description = "AWS region where the cluster is deployed."
  value       = var.aws_region
}

output "vpc_id" {
  description = "VPC ID created for the EKS platform."
  value       = module.vpc.vpc_id
}

output "gpu_node_group_name" {
  description = "EKS managed node group name for the GPU workers."
  value       = local.gpu_node_group_name
}

output "configure_kubectl" {
  description = "Command to configure kubectl access to this EKS cluster."
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "scale_gpu_up_cmd" {
  description = "Scale the GPU node group to 1 node via AWS CLI for active testing."
  value       = "aws eks update-nodegroup-config --region ${var.aws_region} --cluster-name ${module.eks.cluster_name} --nodegroup-name ${local.gpu_node_group_name} --scaling-config minSize=0,maxSize=${var.gpu_max_size},desiredSize=1"
}

output "scale_gpu_down_cmd" {
  description = "Scale the GPU node group back to 0 nodes via AWS CLI to stop GPU spend."
  value       = "aws eks update-nodegroup-config --region ${var.aws_region} --cluster-name ${module.eks.cluster_name} --nodegroup-name ${local.gpu_node_group_name} --scaling-config minSize=0,maxSize=${var.gpu_max_size},desiredSize=0"
}
