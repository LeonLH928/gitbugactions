variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "project_name" {
  type    = string
  default = "gba-poc"
}

variable "github_token" {
  type        = string
  description = "GitHub PAT stored in SSM Parameter Store (SecureString)"
  sensitive   = true
}
