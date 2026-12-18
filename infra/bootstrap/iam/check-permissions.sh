#!/usr/bin/env bash
# Checks what the Terraform user may and may not do, with IAM's policy simulator.
# Read-only: the simulator evaluates the user's REAL policies against made-up
# requests; nothing is created or changed. Rerun after every permission change.
#   bash infra/bootstrap/iam/check-permissions.sh
set -euo pipefail

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
USER_NAME=${USER_NAME:-DevOpsAdmin}
USER_ARN="arn:aws:iam::${ACCOUNT}:user/${USER_NAME}"
IAM="arn:aws:iam::${ACCOUNT}"
BOUNDARY="arn:aws:iam::aws:policy/PowerUserAccess"
failures=0

# check <want: allowed|denied> <description> <action> <resource> [boundary of the role]
check() {
  local want=$1 what=$2 action=$3 resource=$4 boundary=${5:-}
  local ctx=()
  # The simulator can't know which boundary a request would carry: we tell it.
  if [ -n "$boundary" ]; then
    ctx=(--context-entries "ContextKeyName=iam:PermissionsBoundary,ContextKeyValues=${boundary},ContextKeyType=string")
  fi
  local decision
  decision=$(aws iam simulate-principal-policy --policy-source-arn "$USER_ARN" \
    --action-names "$action" --resource-arns "$resource" "${ctx[@]}" \
    --query 'EvaluationResults[0].EvalDecision' --output text)
  local got=denied; [ "$decision" = "allowed" ] && got=allowed
  if [ "$got" = "$want" ]; then
    printf '  ok    %-55s %s\n' "$what" "$decision"
  else
    printf '  FAIL  %-55s %s (want %s)\n' "$what" "$decision" "$want"
    failures=$((failures + 1))
  fi
}

echo "==> Escalation paths (must be denied)"
check denied "create pingboard-* role without boundary"     iam:CreateRole          "$IAM:role/pingboard-x"
check denied "create pingboard-* role with Admin boundary"  iam:CreateRole          "$IAM:role/pingboard-x" arn:aws:iam::aws:policy/AdministratorAccess
check denied "create a role outside pingboard-*"            iam:CreateRole          "$IAM:role/other-x" "$BOUNDARY"
check denied "attach a policy to a role outside pingboard-*" iam:AttachRolePolicy   "$IAM:role/other-x" "$BOUNDARY"
check denied "remove the boundary from a pingboard-* role"  iam:DeleteRolePermissionsBoundary "$IAM:role/pingboard-x" "$BOUNDARY"
check denied "edit its own TerraformCaller-Pingboard"       iam:CreatePolicyVersion "$IAM:policy/TerraformCaller-Pingboard"
check denied "attach a policy to itself"                    iam:AttachUserPolicy    "$USER_ARN"
check denied "add an inline policy to itself"               iam:PutUserPolicy       "$USER_ARN"
check denied "create access keys for itself"                iam:CreateAccessKey     "$USER_ARN"
check denied "create a new IAM user"                        iam:CreateUser          "$IAM:user/someone"
check denied "create an instance profile outside pingboard-*" iam:CreateInstanceProfile "$IAM:instance-profile/other-x"
check denied "put a role into a profile outside pingboard-*" iam:AddRoleToInstanceProfile "$IAM:instance-profile/other-x"

echo "==> What Terraform needs (must be allowed)"
check allowed "create pingboard-* role with PowerUser boundary" iam:CreateRole       "$IAM:role/pingboard-x" "$BOUNDARY"
check allowed "attach a policy to that role"                iam:AttachRolePolicy    "$IAM:role/pingboard-x" "$BOUNDARY"
check allowed "pass that role to a service"                 iam:PassRole            "$IAM:role/pingboard-x"
check allowed "create a pingboard-* policy"                 iam:CreatePolicy        "$IAM:policy/pingboard-x"
check allowed "create a pingboard-* instance profile"       iam:CreateInstanceProfile "$IAM:instance-profile/pingboard-x"
check allowed "put a role into that profile"                iam:AddRoleToInstanceProfile "$IAM:instance-profile/pingboard-x"
check allowed "create the GitHub OIDC provider"             iam:CreateOpenIDConnectProvider "$IAM:oidc-provider/token.actions.githubusercontent.com"
check allowed "create an S3 bucket"                         s3:CreateBucket         "arn:aws:s3:::pingboard-x"
check allowed "create an RDS database"                      rds:CreateDBInstance    "arn:aws:rds:eu-west-1:${ACCOUNT}:db:pingboard-x"

if [ "$failures" -gt 0 ]; then
  echo "==> ${failures} check(s) FAILED"
  exit 1
fi
echo "==> All checks passed."
