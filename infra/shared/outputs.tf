# These contain the account ID: fine in your terminal, kept out of the repo.
output "ci_role_arn" {
  description = "Role CI assumes via OIDC. Store as the GitHub Actions secret AWS_CI_ROLE_ARN."
  value       = aws_iam_role.ci_ecr_push.arn
}

output "repository_urls" {
  description = "ECR repository URLs, by component."
  value       = { for name, repo in aws_ecr_repository.image : name => repo.repository_url }
}
