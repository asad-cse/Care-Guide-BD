# Deployment target for one environment: a single EC2 instance in the default
# VPC running the app container, managed through SSM (no SSH, no keys).

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

# Latest Amazon Linux 2023 AMI (Docker + SSM agent available out of the box).
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_ecr_repository" "app" {
  name = var.ecr_repository_name
}

locals {
  name      = "${var.project}-${var.environment}"
  subnet_id = sort(data.aws_subnets.default.ids)[0]
}

# ------------------------------------------------------------ logs
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

# ------------------------------------------------------------ network
resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "devops-task ${var.environment}: HTTP in, HTTPS out only"
  vpc_id      = data.aws_vpc.default.id

  tags = { Name = "${local.name}-app" }
}

# Only the application port is open. There is no SSH rule: shell access and
# deployments go through SSM Session Manager / Run Command.
resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each = toset(var.allowed_http_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "App HTTP"
  ip_protocol       = "tcp"
  from_port         = var.app_port
  to_port           = var.app_port
  cidr_ipv4         = each.value
}

# HTTPS out is enough for ECR, SSM, CloudWatch Logs and the AL2023 package
# repositories. DNS (VPC resolver) and NTP (169.254.169.123) are not filtered
# by security groups.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs and package repos"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# ------------------------------------------------------------ compute
resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name
  monitoring             = var.detailed_monitoring

  user_data_base64 = base64gzip(templatefile("${path.module}/templates/user_data.sh.tftpl", {
    aws_region        = data.aws_region.current.region
    environment       = var.environment
    image_repository  = data.aws_ecr_repository.app.repository_url
    initial_image_tag = var.initial_image_tag
    log_group         = aws_cloudwatch_log_group.app.name
    log_level         = var.log_level
    app_port          = var.app_port
    deploy_script_b64 = base64encode(file("${path.module}/../deploy/ec2/deploy.sh"))
  }))
  user_data_replace_on_change = true

  # IMDSv2 only; hop limit 1 keeps containers from reaching instance
  # credentials through the metadata service.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  # "standard" credits: a CPU spike cannot silently create surplus-credit charges.
  credit_specification {
    cpu_credits = "standard"
  }

  tags = { Name = local.name }

  lifecycle {
    # A new AL2023 release should not replace a running instance on the next
    # plan; AMI updates are rolled out deliberately.
    ignore_changes = [ami]
  }
}

# ------------------------------------------------------------ deploy document
# CI/CD can only invoke this document, which accepts an action and an image
# tag validated by a regex - not arbitrary shell commands.
resource "aws_ssm_document" "deploy" {
  name            = "${var.project}-deploy-${var.environment}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Deploy or roll back the ${var.project} container (${var.environment})"
    parameters = {
      Action = {
        type          = "String"
        description   = "deploy or rollback"
        allowedValues = ["deploy", "rollback"]
        default       = "deploy"
      }
      ImageTag = {
        type           = "String"
        description    = "Image tag to deploy (ignored for rollback)"
        default        = "none"
        allowedPattern = "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "deploy"
      inputs = {
        timeoutSeconds = "300"
        runCommand     = ["/opt/devops-task/deploy.sh {{ Action }} {{ ImageTag }}"]
      }
    }]
  })
}
