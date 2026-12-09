variable "project" {
  description = "Project name, used in resource names and tags."
  type        = string
  default     = "pingboard"
}

variable "aws_region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-1"
}

variable "github_repository" {
  description = "GitHub repo (owner/name) whose main branch may push images."
  type        = string
  default     = "claudiutatulea/pingboard"
}

variable "components" {
  description = "One ECR repository per image: pingboard-<component>."
  type        = set(string)
  default     = ["api", "jobs"]
}

variable "images_to_keep" {
  description = "Newest images kept per repository; older ones are deleted by the lifecycle policy."
  type        = number
  default     = 20
}
