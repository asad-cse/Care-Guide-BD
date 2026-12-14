output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = aws_instance.app.public_ip
}

output "app_url" {
  value = "http://${aws_instance.app.public_dns}${var.app_port == 80 ? "" : ":${var.app_port}"}/"
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "ssm_deploy_document" {
  value = aws_ssm_document.deploy.name
}

output "ssm_session_command" {
  description = "Shell access without SSH."
  value       = "aws ssm start-session --target ${aws_instance.app.id} --region ${data.aws_region.current.region}"
}
