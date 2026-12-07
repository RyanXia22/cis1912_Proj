variable "region" {
  description = "AWS region for everything (state bucket, VPC, ECS, ALB)."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Lowercase prefix for every resource. Keep it short: target group names are capped at 32 chars."
  type        = string
  default     = "cis1912-bluegreen"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,20}$", var.project_name))
    error_message = "project_name must be 2-21 chars of lowercase alphanumerics/hyphens, and start with a letter or digit."
  }
}

variable "app_port" {
  description = "Port the container listens on (gunicorn in app/Dockerfile)."
  type        = number
  default     = 8000
}

variable "desired_count" {
  description = "Number of app tasks behind the ALB."
  type        = number
  default     = 2
}

variable "alarm_email" {
  description = "Email address that receives alarm notifications. Empty (default) skips the SNS topic entirely - alarms still evaluate and still drive the auto-rollback; only email notification needs SNS (and sns:CreateTopic permission, which some course accounts deny)."
  type        = string
  default     = ""
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the deploy role, as owner/name. Must match the repo you push to, or GitHub Actions deploys will be denied."
  type        = string
  default     = ""
}

variable "github_oidc_provider_arn" {
  description = "ARN of an existing GitHub OIDC provider in this account, if one already exists. Empty string creates one."
  type        = string
  default     = ""
}

variable "codedeploy_in_terraform" {
  description = "Manage the CodeDeploy application + deployment group with Terraform instead of scripts/bootstrap-codedeploy.sh. Requires codedeploy:TagResource + codedeploy:ListTagsForResource (currently denied on this account). If flipping to true after granting them, `terraform import` the two existing resources first."
  type        = bool
  default     = false
}

variable "bootstrap_image" {
  description = "Placeholder image the service runs until the first real release (make release). Any tiny HTTP server that can listen on app_port works; http-echo answers 200 on every path, so health checks pass and the stack comes up green."
  type        = string
  default     = "hashicorp/http-echo:1.0.0"
}
