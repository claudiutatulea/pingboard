# Which Terraform and which providers (plugins that talk to an API) this stack needs.
# `terraform init` downloads the providers and records their exact versions and
# checksums in .terraform.lock.hcl (committed: everyone gets identical providers).
terraform {
  # 1.10+ for S3-native state locking (use_lockfile in backend.tf).
  required_version = ">= 1.10, < 2.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # "~> 6.75" = 6.75 or newer, but below 7.0: minor updates yes, breaking major no.
      version = "~> 6.75"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }
}

provider "aws" {
  region = var.aws_region

  # Tags added to EVERY resource this provider creates (devopsscripts did the
  # same with a common_tags local + merge() on each resource; this can't be forgotten).
  default_tags {
    tags = {
      Project   = var.project
      Stack     = "bootstrap"
      ManagedBy = "Terraform"
      Repo      = "pingboard/infra/bootstrap"
    }
  }
}
