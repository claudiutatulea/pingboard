# Where this stack's state lives: in the bucket it created itself (state.tf).
# The first apply ran with local state; `terraform init -migrate-state` then
# copied it here. See README.md, "First time (or rebuilding from nothing)".
#
# A backend block can't use variables: it's read before anything else, so the
# values are written out. (The bucket name isn't a secret.)
terraform {
  backend "s3" {
    bucket = "pingboard-tfstate-f86857f3"
    key    = "bootstrap/terraform.tfstate" # one object per stack: bootstrap/, dev/, ...
    region = "eu-west-1"

    encrypt      = true # on top of the bucket's default encryption
    use_lockfile = true # S3-native locking: a .tflock object next to the state while a run holds it
  }
}
