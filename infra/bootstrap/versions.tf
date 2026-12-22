terraform {
  required_version = ">= 1.10"

  # Bootstrap state lives in the state bucket this module creates. The bucket
  # already exists, so the first init after this change migrates the local
  # state into it. use_lockfile: same locking as infra/cluster (ADR-0011).
  backend "s3" {
    bucket       = "devsecops-final-tf-state"
    key          = "bootstrap/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}
