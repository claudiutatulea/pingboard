terraform {
  required_version = ">= 1.10, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
    # A GET request at plan time (monitoring.tf: your public IP for SSH).
    http = {
      source  = "hashicorp/http"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.default_tags
  }
}

# More configurations of the same provider, one per extra region (an "alias").
# A resource uses one only when it says `provider = aws.us_east_1`; a module
# gets one with `providers = { aws = aws.us_east_1 }` (checker.tf).
#   us-east-1: the ACM certificate for CloudFront (it only accepts certificates
#   from that region), and a checker.
#   ap-southeast-1 (Singapore): a checker.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = local.default_tags
  }
}

provider "aws" {
  alias  = "ap_southeast_1"
  region = "ap-southeast-1"

  default_tags {
    tags = local.default_tags
  }
}

# The same tags on everything, in every region (one place to change them).
locals {
  default_tags = {
    Project     = var.project
    Environment = var.environment
    Stack       = "dev"
    ManagedBy   = "Terraform"
    Repo        = "pingboard/infra/dev"
  }
}
