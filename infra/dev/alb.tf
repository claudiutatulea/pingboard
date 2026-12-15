# The public way in to the API: browser → CloudFront (/api/*) → ALB → api pods.
# Phase 5 adds a second path: /target/* → the dummy target pods, so the Lambda
# checkers (outside the cluster, in 3 regions) have something to monitor and
# an outage to detect.
#
# Terraform creates the load balancer; inside the cluster, the AWS Load
# Balancer Controller only keeps its target group filled with the IPs of the
# api pods (a TargetGroupBinding in the Helm chart). Why not an Ingress, where
# the controller creates the ALB itself:
#   - CloudFront needs the ALB's address: here it's known in the same apply
#   - an ALB created from inside the cluster is unknown to Terraform and blocks
#     deleting the VPC unless removed first; this one is destroyed like the rest
#   - the controller only needs to register/deregister targets (see pod-identity.tf)
#
# Cost while up: ALB ~$0.025/hour + 2 public IPv4 ~$0.01/hour + traffic (tiny).

# CloudFront's servers ("origin-facing") as an AWS-managed list of IP ranges:
# the ALB accepts connections from CloudFront only, nobody else.
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "API load balancer: HTTP from CloudFront only, to the api pods only"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${local.name}-alb" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_cloudfront" {
  security_group_id = aws_security_group.alb.id
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  description       = "HTTP from CloudFront"
}

# The pods run on the EKS nodes with VPC IPs (target type "ip"): the ALB
# talks straight to them on 8000, through the cluster security group.
resource "aws_vpc_security_group_egress_rule" "alb_to_pods" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 8000
  to_port                      = 8000
  description                  = "To the api pods"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_target" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  description                  = "To the target pods"
}

# ...and the other side: the cluster's group lets the ALB in, on 8000 and 8080 only.
# Managed here (not by the controller), so Terraform knows to remove it
# before deleting the ALB's group.
resource "aws_vpc_security_group_ingress_rule" "pods_from_alb" {
  security_group_id            = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8000
  to_port                      = 8000
  description                  = "API load balancer to the api pods"
}

resource "aws_vpc_security_group_ingress_rule" "target_from_alb" {
  security_group_id            = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  description                  = "API load balancer to the target pods"
}

resource "aws_lb" "api" {
  name               = "${local.name}-api"
  load_balancer_type = "application"               # HTTP-aware (layer 7)
  internal           = false                       # reachable from the internet (CloudFront)...
  security_groups    = [aws_security_group.alb.id] # ...but only CloudFront gets in
  subnets            = aws_subnet.public[*].id

  # Drop malformed HTTP headers instead of passing them on.
  drop_invalid_header_fields = true
}

# The pods behind it. target_type "ip": pod IPs, not nodes (vpc-cni gives pods
# real VPC IPs). Filled and emptied by the Load Balancer Controller.
resource "aws_lb_target_group" "api" {
  name        = "${local.name}-api"
  vpc_id      = aws_vpc.main.id
  target_type = "ip"
  protocol    = "HTTP"
  port        = 8000

  # The ALB's own probe: only healthy pods get traffic.
  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  # When a pod goes away, finish its open requests for up to 15 s (default 300).
  deregistration_delay = 15
}

# HTTP between CloudFront and the ALB: it runs over AWS's network, and an ALB
# certificate would need its own domain name. Viewers still only get HTTPS.
# Production would add HTTPS here (ACM certificate on e.g. api.<domain>).
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.api.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

# --- /target/*: the dummy target, public for the Lambda checkers ---

# The target pods (nginx). Same mechanism as the api: a TargetGroupBinding in
# the chart keeps it filled with the target pods' IPs. Scaling the target to 0
# empties it, and the ALB answers 503: an outage every region can see.
resource "aws_lb_target_group" "target" {
  name        = "${local.name}-target"
  vpc_id      = aws_vpc.main.id
  target_type = "ip"
  protocol    = "HTTP"
  port        = 8080

  health_check {
    path                = "/"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  deregistration_delay = 15
}

# The ALB forwards by path: /target/* to the target, everything else (the
# listener's default action) to the api. The pods serve the page at /target/
# too (chart: target.yaml), so no path rewriting is needed.
resource "aws_lb_listener_rule" "target" {
  listener_arn = aws_lb_listener.http.arn
  priority     = 10 # rules are tried in priority order, then the default action

  condition {
    path_pattern {
      values = ["/target/*"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.target.arn
  }
}
