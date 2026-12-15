# The dashboard: a private S3 bucket, served to browsers only through CloudFront.
#
#   browser --HTTPS--> CloudFront (edge) --signed request (OAC)--> private S3 bucket
#                                           anyone else ---------> 403
#
# The page's /api/... calls get a CloudFront route to the API in Phase 4; until
# then the page loads but its data calls fail.

# --- The bucket: private, encrypted, destroyable ---

# Bucket names are global across all AWS accounts: random suffix, kept in state.
resource "random_id" "dashboard_bucket_suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "dashboard" {
  bucket = "${local.name}-dashboard-${random_id.dashboard_bucket_suffix.hex}"
  # Destroyable by design: delete the bucket even with files in it (they are
  # only a copy of dashboard/ in git).
  force_destroy = true

  tags = { Name = "${local.name}-dashboard" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# No public access, ever. CloudFront doesn't need it: OAC requests are signed
# and allowed by the bucket policy below, which names one specific principal.
resource "aws_s3_bucket_public_access_block" "dashboard" {
  bucket                  = aws_s3_bucket.dashboard.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# --- The bucket policy: CloudFront may read, only for OUR distribution ---

data "aws_iam_policy_document" "dashboard_bucket" {
  statement {
    sid       = "CloudFrontReadsThroughOAC"
    effect    = "Allow"
    actions   = ["s3:GetObject"] # read files; not list, not write
    resources = ["${aws_s3_bucket.dashboard.arn}/*"]

    # Who: the CloudFront service...
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
    # ...but only when acting for this distribution. Without this condition,
    # ANY CloudFront distribution (anyone's account) could read the bucket.
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.dashboard.arn]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.dashboard.arn, "${aws_s3_bucket.dashboard.arn}/*"]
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

resource "aws_s3_bucket_policy" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id
  policy = data.aws_iam_policy_document.dashboard_bucket.json
  # The public access block must exist first, or AWS may judge the policy
  # against the account defaults while the bucket is being set up.
  depends_on = [aws_s3_bucket_public_access_block.dashboard]
}

# --- The content ---

# Terraform uploads the page and re-uploads whenever the file changes (etag =
# its MD5 hash). So `apply` alone recreates everything. Phase 7: CI deploys it.
resource "aws_s3_object" "index" {
  bucket       = aws_s3_bucket.dashboard.id
  key          = "index.html"
  source       = "${path.module}/../../dashboard/index.html"
  etag         = filemd5("${path.module}/../../dashboard/index.html")
  content_type = "text/html; charset=utf-8" # otherwise browsers may download it instead of showing it
  # Edges and browsers may reuse their copy for 60 s, then check for a new
  # one: a new version is live within a minute, no cache invalidation needed.
  cache_control = "max-age=60"
}

# --- CloudFront ---

# OAC: CloudFront signs every request to S3 (SigV4, the same signing the AWS
# CLI uses), so the bucket policy can tell real CloudFront requests apart.
resource "aws_cloudfront_origin_access_control" "dashboard" {
  name                              = "${local.name}-dashboard"
  description                       = "CloudFront -> private dashboard bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# AWS-managed policies, looked up by name (shared by everyone, free).
# CachingOptimized: cache by path only (no cookies/query strings), gzip/brotli.
data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

# SecurityHeadersPolicy adds response headers telling browsers: HTTPS only
# (HSTS), don't let other sites frame this page, don't guess content types,
# limit what the Referer header leaks.
# For /api/*: nothing cached (every request reaches the API), and all of the
# viewer's request (query string, headers like Content-Type, body) forwarded,
# except the Host header (the ALB doesn't know our domain name).
data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

# A CloudFront Function: a few lines of JavaScript run at the edge on each
# request. Removes the /api prefix, as nginx's proxy_pass does locally:
#   /api/status -> /status. (Free tier: 2 million invocations a month.)
resource "aws_cloudfront_function" "strip_api_prefix" {
  name    = "${local.name}-strip-api-prefix"
  runtime = "cloudfront-js-2.0"
  comment = "/api/x -> /x before forwarding to the API"
  publish = true
  code    = <<-EOT
    function handler(event) {
      var request = event.request;
      request.uri = request.uri.replace(/^\/api/, "") || "/";
      return request;
    }
  EOT
}

data "aws_cloudfront_response_headers_policy" "security_headers" {
  name = "Managed-SecurityHeadersPolicy"
}

resource "aws_cloudfront_distribution" "dashboard" {
  comment             = "${local.name} dashboard"
  enabled             = true
  default_root_object = "index.html" # what "/" serves
  # Extra hostnames this distribution answers to (needs a matching certificate).
  aliases         = [var.dashboard_domain]
  is_ipv6_enabled = true
  http_version    = "http2and3"
  # Edges in Europe + North America only: the cheapest class, and where we are.
  price_class = "PriceClass_100"

  # Where CloudFront fetches files from ("origin").
  origin {
    origin_id                = "dashboard-s3"
    domain_name              = aws_s3_bucket.dashboard.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.dashboard.id
  }

  # Second origin: the API's load balancer (alb.tf). Plain HTTP, see there.
  origin {
    origin_id   = "api-alb"
    domain_name = aws_lb.api.dns_name
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  # /api/* goes to the API: same hostname as the page, so no CORS (the page
  # calls /api/... exactly as it does through nginx locally).
  ordered_cache_behavior {
    path_pattern               = "/api/*"
    target_origin_id           = "api-alb"
    viewer_protocol_policy     = "https-only"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = data.aws_cloudfront_cache_policy.caching_disabled.id # live data: never cache
    origin_request_policy_id   = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.strip_api_prefix.arn
    }
  }

  # /target/* goes to the dummy target, through the same ALB (Phase 5): the
  # Lambda checkers monitor https://<domain>/target/. Never cached, so an
  # outage shows at once. Read-only, and no path rewriting (the pods serve the
  # page at /target/ as well).
  ordered_cache_behavior {
    path_pattern               = "/target/*"
    target_origin_id           = "api-alb"
    viewer_protocol_policy     = "https-only"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id   = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id
  }

  # Everything else: the static page from S3.
  default_cache_behavior {
    target_origin_id           = "dashboard-s3"
    viewer_protocol_policy     = "redirect-to-https" # http:// gets a redirect to https://
    allowed_methods            = ["GET", "HEAD"]     # read-only site
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = data.aws_cloudfront_cache_policy.caching_optimized.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none" # status pages are for everyone
    }
  }

  # HTTPS with our ACM certificate (domain.tf). Using the validation resource's
  # ARN (not the certificate's) makes Terraform wait until it is ISSUED.
  viewer_certificate {
    acm_certificate_arn = aws_acm_certificate_validation.dashboard.certificate_arn
    # SNI: the browser says which hostname it wants during the TLS handshake,
    # so edges can share IPs. Free; the alternative (dedicated IPs) is $600/month.
    ssl_support_method = "sni-only"
    # Oldest TLS version / ciphers accepted: TLS 1.2+, modern ciphers only.
    minimum_protocol_version = "TLSv1.2_2021"
  }

  tags = { Name = "${local.name}-dashboard" }
}
