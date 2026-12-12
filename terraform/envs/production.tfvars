environment        = "production"
instance_type      = "t3.small"
root_volume_gb     = 20
log_retention_days = 30
log_level          = "INFO"
ecr_repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/devops-task" # replace with bootstrap output
# allowed_cidrs    = ["203.0.113.0/24"]   # restrict if the service is not public
