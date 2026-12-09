# Values other stacks and backend configs need. Show them with: terraform output
output "state_bucket" {
  description = "S3 bucket holding the Terraform state of all pingboard stacks."
  value       = aws_s3_bucket.state.bucket
}

output "github_oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC provider (CI roles trust it, step 3)."
  value       = aws_iam_openid_connect_provider.github.arn
}
