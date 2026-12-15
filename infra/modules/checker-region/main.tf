# One region's checker: the Lambda function, its log group, and the schedule
# that invokes it every minute. Used once per region (infra/dev/checker.tf).
# Everything here is regional; the IAM roles are global and passed in.

# Created by Terraform, with a retention period, BEFORE the function exists.
# Otherwise Lambda creates the group itself on the first run: logs kept forever,
# and a group Terraform doesn't know survives `terraform destroy` (a leftover).
resource "aws_cloudwatch_log_group" "checker" {
  name              = "/aws/lambda/${var.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_lambda_function" "checker" {
  function_name = var.name
  description   = "Pingboard checker: checks every monitor once, sends results to SQS"
  role          = var.execution_role_arn

  runtime       = "python3.14"
  architectures = ["x86_64"]                   # what build-lambda.sh packages for
  handler       = "app.lambda_handler.handler" # module app/lambda_handler.py, function handler
  filename      = var.zip_path
  # Terraform uploads a new version only when the zip's content changes
  # (build-lambda.sh makes identical zips for identical code).
  source_code_hash = filebase64sha256(var.zip_path)

  # Lambda gives a function CPU in proportion to its memory. 128 MB measured
  # 103 MB used (step 3): too tight. 256 MB: headroom + faster. Billed per
  # GB-second: 3 regions × every minute ≈ 65,000 GB-s/month, inside the free
  # 400,000. Timeout below the 1-minute schedule: a slow round ends before
  # the next one starts.
  memory_size = 256
  timeout     = 50

  environment {
    variables = {
      API_URL               = var.api_url
      SQS_QUEUE_URL         = var.queue_url
      SQS_REGION            = var.queue_region
      CHECK_TIMEOUT_SECONDS = tostring(var.check_timeout_seconds)
      # AWS_REGION is set by Lambda itself (reserved).
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.checker.name
  }
}

# The scheduler invokes the function asynchronously. If a run fails, don't
# retry it: the next run is a minute away anyway, and a late retry would only
# overlap with it.
resource "aws_lambda_function_event_invoke_config" "checker" {
  function_name                = aws_lambda_function.checker.function_name
  maximum_retry_attempts       = 0
  maximum_event_age_in_seconds = 60
}

# EventBridge Scheduler: AWS's managed cron. Every minute it invokes the
# function through the scheduler role (it needs permission, like any caller).
resource "aws_scheduler_schedule" "checker" {
  name                = var.name
  description         = "Run the Pingboard checker every minute"
  schedule_expression = "rate(1 minute)"

  flexible_time_window {
    mode = "OFF" # on the minute, not "sometime within a window"
  }

  target {
    arn      = aws_lambda_function.checker.arn
    role_arn = var.scheduler_role_arn
    input    = jsonencode({}) # the event: the handler doesn't need one

    retry_policy {
      maximum_retry_attempts = 0 # same reasoning as above
    }
  }
}
