variable "name" {
  description = "Function name (the same in every region)"
  type        = string
}

variable "zip_path" {
  description = "The Lambda package built by scripts/build-lambda.sh"
  type        = string
}

variable "execution_role_arn" {
  description = "IAM role the function runs as (IAM is global: one role for all regions)"
  type        = string
}

variable "scheduler_role_arn" {
  description = "IAM role EventBridge Scheduler uses to invoke the function"
  type        = string
}

variable "api_url" {
  description = "Where the function reads the monitor list (the public API)"
  type        = string
}

variable "queue_url" {
  description = "The results queue (in the home region, whatever region this is)"
  type        = string
}

variable "queue_region" {
  description = "The results queue's region"
  type        = string
}

variable "check_timeout_seconds" {
  description = "Per-URL timeout"
  type        = number
  default     = 10
}

variable "log_retention_days" {
  description = "How long CloudWatch keeps the function's logs"
  type        = number
  default     = 7
}
