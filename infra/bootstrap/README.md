# infra/bootstrap — the long-lived stack

Holds what every other stack depends on, so it's **not** destroyed with them:

| File | Creates | Cost |
|---|---|---|
| `state.tf` | S3 bucket for all Terraform state: versioned, encrypted, private, HTTPS-only | < €0.01/month |
| `budget.tf` | Monthly cost budget with email alerts (50%, 100%, forecast 100%) | free |
| `oidc.tf` | GitHub Actions OIDC provider (CI → AWS without stored keys) | free |
| `iam/` | Terraform user's permissions: applied by hand as root, see its README | free |

## First time (or rebuilding from nothing)

The chicken-and-egg: this stack creates the bucket that will hold its own state.
So it starts with **local** state, then moves it into the bucket.

```bash
cd infra/bootstrap
cp terraform.tfvars.example terraform.tfvars    # then put your email in it
terraform init
terraform plan -out=tfplan                      # review: what will be created
terraform apply tfplan                          # creates exactly what you reviewed
# put the new bucket name (terraform output state_bucket) into backend.tf, then:
terraform init -migrate-state                   # copies local state into the bucket
rm terraform.tfstate terraform.tfstate.backup   # local copies: no longer used
```

When rebuilding from nothing, `backend.tf` already exists: move it aside for the
first `init`/`apply` (local state), then put it back with the new bucket name.

`plan -out` + `apply tfplan` (as in devopsscripts): apply does exactly what you
reviewed, even if something changed in between; a plain `apply` would re-plan.

## Destroying

The state bucket has `prevent_destroy`: `terraform destroy` fails on purpose.
Destroy every other stack first; then remove the `lifecycle` block, apply, destroy.
