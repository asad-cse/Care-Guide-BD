terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # Partial configuration: bucket/key/region come from env/<env>.s3.tfbackend
  #   terraform init -backend-config=env/staging.s3.tfbackend
  # Each environment has its own state file (different key) in the same
  # bucket. use_lockfile = true enables S3-native state locking (no DynamoDB).
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
