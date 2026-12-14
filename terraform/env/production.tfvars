environment         = "production"
aws_region          = "ap-south-1"
instance_type       = "t3.small"
root_volume_size_gb = 30
log_retention_days  = 30
log_level           = "info"
detailed_monitoring = true
allowed_http_cidrs  = ["0.0.0.0/0"]
