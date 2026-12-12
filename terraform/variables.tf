variable "environment" {
  type        = string
  description = "Environment name (staging | production)"
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}
variable "region" {
  type    = string
  default = "us-east-1"
}
variable "instance_type" {
  type    = string
  default = "t3.micro" # Free Tier eligible
}
variable "root_volume_gb" {
  type    = number
  default = 12
}
variable "allowed_cidrs" {
  type        = list(string)
  description = "CIDRs allowed to reach the app port. Restrict for production if possible."
  default     = ["0.0.0.0/0"]
}
variable "app_port" {
  type    = number
  default = 80
}
variable "ecr_repository_url" {
  type        = string
  description = "Output of the bootstrap stack (ecr_repository_url)"
}
variable "app_image" {
  type        = string
  default     = ""
  description = "Optional initial image to run at first boot. Leave empty; CI deploys the real image."
}
variable "log_retention_days" {
  type    = number
  default = 14
}
variable "log_level" {
  type    = string
  default = "INFO"
}
