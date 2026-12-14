terraform {
  required_version = ">= 1.10.0" # S3 native state locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # The bootstrap stack creates the state bucket itself, so it keeps a local
  # state file. It is tiny, changes rarely and contains no secrets; after the
  # first apply it can be migrated into the bucket with
  # `terraform init -migrate-state` if desired.
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}
