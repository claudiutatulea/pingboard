# State in the bucket made by infra/bootstrap, under its own key.
# `terraform destroy` here removes the resources, never this state object or
# the bucket: that's what makes destroying dev safe to repeat.
terraform {
  backend "s3" {
    bucket       = "pingboard-tfstate-f86857f3"
    key          = "dev/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    use_lockfile = true
  }
}
