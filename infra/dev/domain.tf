# The dashboard on our own domain: https://pingboard.sodeep.link
#
#   pingboard.sodeep.link --(A/AAAA alias)--> CloudFront --(OAC)--> S3
#
# The hosted zone (sodeep.link) is only READ here. It belongs to the domain:
# destroying and recreating it would give it new nameservers, and the domain
# would stop resolving until the registrar was updated.
data "aws_route53_zone" "main" {
  name         = var.dns_zone_name
  private_zone = false
}

# --- The certificate (ACM, free, renewed automatically) ---

# In us-east-1: CloudFront is configured from there and only accepts
# certificates from that region.
resource "aws_acm_certificate" "dashboard" {
  provider          = aws.us_east_1
  domain_name       = var.dashboard_domain
  validation_method = "DNS" # prove control of the domain with a DNS record

  # On a change (e.g. a new domain) create the new certificate first, move
  # CloudFront to it, then delete the old one: no moment without a certificate.
  lifecycle {
    create_before_destroy = true
  }

  tags = { Name = "${local.name}-dashboard" }
}

# ACM says "create this CNAME and I'll believe you control the domain". The
# record stays: ACM re-checks it for every automatic renewal.
# (for_each over the validation options: one per name on the certificate.)
resource "aws_route53_record" "dashboard_cert_validation" {
  for_each = {
    for o in aws_acm_certificate.dashboard.domain_validation_options : o.domain_name => o
  }

  zone_id = data.aws_route53_zone.main.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  records = [each.value.resource_record_value]
  ttl     = 300
  # The name is the same for every certificate of this domain in this account,
  # so a leftover record from an earlier run is taken over instead of failing.
  allow_overwrite = true
}

# Not an AWS object: makes Terraform wait (usually 1-5 min) until ACM has seen
# the record and issued the certificate.
resource "aws_acm_certificate_validation" "dashboard" {
  provider                = aws.us_east_1
  certificate_arn         = aws_acm_certificate.dashboard.arn
  validation_record_fqdns = [for r in aws_route53_record.dashboard_cert_validation : r.fqdn]
}

# --- The name itself: alias records → CloudFront ---

# Alias: answered by Route 53 with CloudFront's current IPs (free queries,
# follows CloudFront if its IPs change). A = IPv4, AAAA = IPv6.
resource "aws_route53_record" "dashboard" {
  for_each = toset(["A", "AAAA"])

  zone_id = data.aws_route53_zone.main.zone_id
  name    = var.dashboard_domain
  type    = each.value

  alias {
    name                   = aws_cloudfront_distribution.dashboard.domain_name
    zone_id                = aws_cloudfront_distribution.dashboard.hosted_zone_id # CloudFront's own (fixed) zone
    evaluate_target_health = false
  }
}
