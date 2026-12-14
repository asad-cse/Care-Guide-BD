output "state_bucket" {
  description = "Put this into terraform/env/<env>.s3.tfbackend (bucket = ...)."
  value       = aws_s3_bucket.tfstate.bucket
}

output "ecr_repository_url" {
  description = "Image repository; set as the ECR_REPOSITORY GitHub variable (name only) / used by the EC2 stack."
  value       = aws_ecr_repository.app.repository_url
}

output "github_actions_role_arn" {
  description = "Set as the AWS_ROLE_ARN GitHub Actions variable."
  value       = aws_iam_role.github_actions.arn
}
