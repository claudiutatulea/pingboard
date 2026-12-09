# The S3 bucket that stores Terraform state for every pingboard stack
# (bootstrap itself, then dev, ...). One object per stack, e.g. dev/terraform.tfstate.

# Bucket names are global across ALL AWS accounts, so "pingboard-tfstate" is
# probably taken. A random suffix makes it unique without using the account ID.
# random_id is generated once and then kept in state: the name never changes.
resource "random_id" "state_bucket_suffix" {
  byte_length = 4 # 8 hex characters
}

resource "aws_s3_bucket" "state" {
  bucket = "${var.project}-tfstate-${random_id.state_bucket_suffix.hex}"

  # The ONE deliberate exception to "destroyable by design": this bucket holds the
  # record of everything else. A plain `terraform destroy` here must fail.
  # To really remove it: delete this block, apply, then destroy.
  lifecycle {
    prevent_destroy = true
  }
}

# Versioning: every state write keeps the previous version, so a corrupted or
# wrongly-applied state can be rolled back (the "undo" for Terraform state).
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Old versions aren't kept forever: 90 days is plenty to notice a mistake.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {} # all objects

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    # Lock files are deleted after each run; clean up their leftover markers too.
    expiration {
      expired_object_delete_marker = true
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

# Encryption at rest with S3-managed keys (SSE-S3): free. State can contain
# secrets (e.g. database passwords), so it must never be readable in plain form.
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# No public access, ever: overrides any ACL or bucket policy that tries.
resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Bucket policy: refuse any request that isn't over HTTPS (encryption in transit).
data "aws_iam_policy_document" "state_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_tls_only.json

  # The public access block must exist first, or AWS may reject the policy call.
  depends_on = [aws_s3_bucket_public_access_block.state]
}
