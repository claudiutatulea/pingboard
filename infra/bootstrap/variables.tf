variable "project" {
  description = "Project name, used in resource names and tags."
  type        = string
  default     = "pingboard"
}

variable "aws_region" {
  description = "Main AWS region."
  type        = string
  default     = "eu-west-1"
}

variable "budget_limit_usd" {
  description = "Monthly cost budget in USD (the account's billing currency). Alerts at 50% and 100%."
  type        = number
  default     = 10
}

variable "budget_email" {
  description = "Where budget alerts go. Set in terraform.tfvars (gitignored), not in this public repo."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_email))
    error_message = "budget_email must be an email address."
  }
}
