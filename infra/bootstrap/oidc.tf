# OIDC provider: tells AWS to trust identity tokens issued by GitHub Actions.
# On its own it grants nothing. In step 3 we add a role whose trust policy says
# "a token from THIS repo's main branch may assume me"; a workflow then trades
# its GitHub token for short-lived AWS credentials. No AWS keys stored in GitHub.
# One per account, shared by every role that trusts GitHub: so it lives here.
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  # "Audience": who the token is meant for. GitHub's AWS action asks for this one.
  client_id_list = ["sts.amazonaws.com"]

  # No thumbprint_list: AWS verifies GitHub's certificate itself now.
}
