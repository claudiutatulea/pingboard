# Same state bucket (infra/bootstrap), own key.
terraform {
  backend "s3" {
    bucket       = "pingboard-tfstate-f86857f3"
    key          = "shared/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    use_lockfile = true
  }
}
