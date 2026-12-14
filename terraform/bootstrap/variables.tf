variable "aws_region" {
  description = "AWS region for the shared resources."
  type        = string
  default     = "ap-south-1"
}

variable "project" {
  description = "Project name, used as a prefix and as the Project tag."
  type        = string
  default     = "devops-task"
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the CI/CD role, as owner/name."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use the form owner/repository."
  }
}

variable "create_github_oidc_provider" {
  description = "Set to false if the account already has the token.actions.githubusercontent.com OIDC provider (only one is allowed per account)."
  type        = bool
  default     = true
}

variable "ecr_force_delete" {
  description = "Allow `terraform destroy` to delete the ECR repository even if it still contains images (handy for a test account)."
  type        = bool
  default     = true
}
