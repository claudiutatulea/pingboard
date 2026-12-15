# A module declares which providers it needs, but doesn't configure them: the
# caller passes in an `aws` provider (and with it, the region) for each use:
#   module "checker_eu_west_1" { providers = { aws = aws.eu_west_1 } ... }
terraform {
  required_version = ">= 1.10, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}
