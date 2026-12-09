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

# GitHub's OIDC "sub" claim starts with this. Newer repos use the IMMUTABLE form
# owner@<owner-id>/repo@<repo-id>: the numeric IDs never change, so if the
# account or repo were renamed or deleted and someone re-registered the same
# name, their workflows would NOT match this trust policy. (The IDs are public,
# not secrets.) Look it up with:
#   gh api repos/OWNER/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix
variable "github_oidc_sub_prefix" {
  description = "Prefix of the GitHub OIDC sub claim for this repo (immutable-ID form)."
  type        = string
  default     = "repo:claudiutatulea@286353477/pingboard@1482801619"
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
