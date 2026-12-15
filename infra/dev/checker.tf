# Phase 5: the checker as a Lambda function, run every minute by EventBridge
# Scheduler, in each checker region. Results go to the one queue in eu-west-1
# (queue.tf), where the workers on EKS pick them up.
#
# IAM is global (one role serves every region); the function, its log group
# and its schedule are regional: the module infra/modules/checker-region,
# used once per region below.
#
# Cost: free tier (1 million Lambda requests and 14 million scheduler
# invocations a month; 3 regions × 1/minute ≈ 130,000 a month), logs a few MB.

locals {
  checker_name = "${local.name}-checker" # pingboard-dev-checker, in every region
  # Regions the checker runs in (step 4 adds two more, with a module call each).
  checker_regions = ["eu-west-1"]
  # Built by scripts/build-lambda.sh (dev-up.sh runs it before Terraform).
  checker_zip = "${path.root}/../../build/lambda/checker.zip"
  account_id  = data.aws_caller_identity.current.account_id
}

# --- The function's execution role: what the checker code may do ---

data "aws_iam_policy_document" "checker_lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "checker_lambda" {
  name                 = "${local.checker_name}-lambda"
  assume_role_policy   = data.aws_iam_policy_document.checker_lambda_trust.json
  permissions_boundary = local.permissions_boundary
}

# Write its own logs, send results to the queue. Nothing else: it can't read
# or delete messages, and it never gets near the database. (No
# logs:CreateLogGroup: Terraform creates the groups, with retention.)
data "aws_iam_policy_document" "checker_lambda" {
  statement {
    sid     = "OwnLogs"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [for r in local.checker_regions :
    "arn:aws:logs:${r}:${local.account_id}:log-group:/aws/lambda/${local.checker_name}:*"]
  }
  statement {
    sid       = "SendResults"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.results.arn]
  }
}

resource "aws_iam_role_policy" "checker_lambda" {
  name   = "${local.checker_name}-lambda"
  role   = aws_iam_role.checker_lambda.id
  policy = data.aws_iam_policy_document.checker_lambda.json
}

# --- The scheduler's role: EventBridge Scheduler invokes the function as this ---

# aws:SourceAccount: only schedules in OUR account may use this role (the
# "confused deputy" protection AWS recommends for service roles).
data "aws_iam_policy_document" "checker_scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "checker_scheduler" {
  name                 = "${local.checker_name}-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.checker_scheduler_trust.json
  permissions_boundary = local.permissions_boundary
}

# Invoke the checker functions, and nothing else.
data "aws_iam_policy_document" "checker_scheduler" {
  statement {
    actions = ["lambda:InvokeFunction"]
    resources = [for r in local.checker_regions :
    "arn:aws:lambda:${r}:${local.account_id}:function:${local.checker_name}"]
  }
}

resource "aws_iam_role_policy" "checker_scheduler" {
  name   = "${local.checker_name}-scheduler"
  role   = aws_iam_role.checker_scheduler.id
  policy = data.aws_iam_policy_document.checker_scheduler.json
}

# --- One region's checker per module call ---

module "checker_eu_west_1" {
  source = "../modules/checker-region"
  # The stack's default provider is eu-west-1. Step 4 adds aliased providers
  # (us-east-1, ap-southeast-1) and passes one to each module call.
  providers = { aws = aws }

  name               = local.checker_name
  zip_path           = local.checker_zip
  execution_role_arn = aws_iam_role.checker_lambda.arn
  scheduler_role_arn = aws_iam_role.checker_scheduler.arn
  api_url            = "https://${var.dashboard_domain}/api"
  queue_url          = aws_sqs_queue.results.url
  queue_region       = var.aws_region

  # The role's policy must exist before the first scheduled run.
  depends_on = [aws_iam_role_policy.checker_lambda, aws_iam_role_policy.checker_scheduler]
}
