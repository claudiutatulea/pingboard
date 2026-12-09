# The role GitHub Actions assumes to push images, via OIDC: no AWS keys in GitHub.
#
#   workflow on main ──(GitHub-signed token)──► AWS STS ──► 1-hour credentials
#                                                 │           for this role
#                       checks the trust policy ──┘
#
# An IAM role has two policies:
#   - trust policy:       WHO may assume it      (only this repo's main branch)
#   - permissions policy: WHAT it may then do    (push to our 2 ECR repos, nothing else)

# The OIDC provider created in infra/bootstrap, looked up by URL (no ARN or
# account ID hard-coded).
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

locals {
  # Our Terraform user may only create pingboard-* roles WITH this boundary
  # (infra/bootstrap/iam): without it, AWS answers AccessDenied.
  permissions_boundary = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# --- Trust policy: who may assume the role -----------------------------------
data "aws_iam_policy_document" "ci_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    # "Identities vouched for by GitHub's OIDC provider..."
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    # "...whose token was issued for AWS STS..."
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # "...to a workflow running on THIS repo's main branch." The token's subject
    # ("sub") says where the workflow runs; see var.github_oidc_sub_prefix for
    # its exact format. PRs ("repo:...:pull_request"), other
    # branches and other repos get a different sub, and AWS refuses them.
    # StringEquals, not StringLike with wildcards: exact match, nothing guessable.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_oidc_sub_prefix}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "ci_ecr_push" {
  name                 = "${var.project}-ci-ecr-push"
  description          = "GitHub Actions on ${var.github_repository} main: push images to ECR"
  assume_role_policy   = data.aws_iam_policy_document.ci_trust.json
  permissions_boundary = local.permissions_boundary
  max_session_duration = 3600 # credentials expire after 1 hour (the minimum)
}

# --- Permissions policy: what the role may do ---------------------------------
data "aws_iam_policy_document" "ci_ecr_push" {
  # Logging in to ECR. This action can't be limited to a repository: it returns
  # a registry-wide login token. The push actions below are what's scoped.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push (and check what's already there) only in our repositories.
  statement {
    sid = "PushToPingboardRepos"
    actions = [
      "ecr:BatchCheckLayerAvailability", # which layers are already uploaded
      "ecr:InitiateLayerUpload",         # upload the missing ones...
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",       # ...then the manifest: this creates the tag
      "ecr:BatchGetImage",  # read manifests (docker push checks what exists)
      "ecr:DescribeImages", # publish script: skip tags that already exist
    ]
    resources = [for repo in aws_ecr_repository.image : repo.arn]
  }
}

# An inline policy: it belongs to this one role and is deleted with it.
resource "aws_iam_role_policy" "ci_ecr_push" {
  name   = "ecr-push"
  role   = aws_iam_role.ci_ecr_push.id
  policy = data.aws_iam_policy_document.ci_ecr_push.json
}
