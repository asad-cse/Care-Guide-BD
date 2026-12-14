variable "environment" {
  description = "Deployment environment."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "project" {
  description = "Project name (resource prefix and Project tag)."
  type        = string
  default     = "devops-task"
}

variable "aws_region" {
  description = "AWS region."
  type        = string
  default     = "ap-south-1"
}

variable "instance_type" {
  description = "EC2 instance type (t3.micro is Free Tier eligible)."
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 20
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository created by the bootstrap stack."
  type        = string
  default     = "devops-task"
}

variable "initial_image_tag" {
  description = "Image tag started by user data on first boot. Later deploys come from CI/CD via SSM."
  type        = string
  default     = "1.0.0"
}

variable "app_port" {
  description = "Public HTTP port on the instance (mapped to container port 8080)."
  type        = number
  default     = 80
}

variable "allowed_http_cidrs" {
  description = "CIDR blocks allowed to reach the app port. Restrict for staging."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_level" {
  description = "Application LOG_LEVEL."
  type        = string
  default     = "info"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for container logs."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value supported by CloudWatch Logs."
  }
}

variable "detailed_monitoring" {
  description = "Enable 1-minute EC2 CloudWatch metrics (extra cost)."
  type        = bool
  default     = false
}
