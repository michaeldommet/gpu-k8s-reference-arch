terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Optional remote backend for team environments:
  # backend "s3" {
  #   bucket       = "your-tfstate-bucket"
  #   key          = "gpu-k8s-reference-arch/terraform.tfstate"
  #   region       = "us-east-1"
  #   encrypt      = true
  #   use_lockfile = true
  # }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(
      {
        Project   = "gpu-k8s-reference-arch"
        ManagedBy = "terraform"
      },
      var.tags
    )
  }
}
