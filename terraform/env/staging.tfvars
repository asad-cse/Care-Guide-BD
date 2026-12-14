environment         = "staging"
aws_region          = "ap-south-1"
instance_type       = "t3.micro"
root_volume_size_gb = 20
log_retention_days  = 7
log_level           = "debug"
# Tighten to your office/VPN range for a non-public staging environment.
allowed_http_cidrs = ["0.0.0.0/0"]
