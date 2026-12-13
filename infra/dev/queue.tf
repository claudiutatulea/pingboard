# The results queue: real SQS, replacing ElasticMQ. Same settings as
# queue/elasticmq.conf, so the app behaves the same on kind and on AWS.
# Cost: $0.40 per million requests after the first million each month (free
# tier); an idle queue costs nothing, so it doesn't matter that it's always there
# while the dev stack is up.

# Dead-letter queue: where a message lands after failing 5 times ("poison
# message"), instead of being retried forever. Inspect it by hand.
resource "aws_sqs_queue" "results_dlq" {
  name                      = "${local.name}-check-results-dlq"
  message_retention_seconds = 1209600 # 14 days (the maximum): time to investigate
  sqs_managed_sse_enabled   = true    # encrypted at rest with an SQS-owned key (free)
}

resource "aws_sqs_queue" "results" {
  name = "${local.name}-check-results"

  # After a worker receives a message, it's hidden from the others for 30 s.
  # Not deleted in time (worker crashed?) = visible again, someone retries.
  visibility_timeout_seconds = 30
  message_retention_seconds  = 345600 # 4 days (the default)
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.results_dlq.arn
    maxReceiveCount     = 5
  })
}

# Only our main queue may send its failures to this DLQ.
resource "aws_sqs_queue_redrive_allow_policy" "results_dlq" {
  queue_url = aws_sqs_queue.results_dlq.id

  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.results.arn]
  })
}
