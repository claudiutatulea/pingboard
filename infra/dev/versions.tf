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
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      Stack       = "dev"
      ManagedBy   = "Terraform"
      Repo        = "pingboard/infra/dev"
    }
  }
}

# A second configuration of the same provider, for us-east-1. Resources use it
# only when they say `provider = aws.us_east_1` (the ACM certificate for
# CloudFront, which only accepts certificates from that region).
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      Stack       = "dev"
      ManagedBy   = "Terraform"
      Repo        = "pingboard/infra/dev"
    }
  }
}
