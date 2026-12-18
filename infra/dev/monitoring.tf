# The monitoring box (Phase 6): one small EC2 instance that runs Prometheus,
# Grafana and the exporters. Terraform creates it, its network rules and its
# IAM role; Ansible configures everything inside it (ansible/, playbook
# monitoring.yml, dynamic inventory inventory/aws_ec2.yml finds it by tag).
#
# Nothing on it is reachable from the internet except SSH, and SSH only from
# the IP that ran `terraform plan`. Grafana (3000) and Prometheus (9090)
# listen on localhost: reach them through an SSH tunnel (output monitoring_tunnel).
#
# Cost while it exists (eu-west-1): t4g.small ~$0.017/hour + public IPv4
# $0.005/hour + 10 GB gp3 ~$0.001/hour ≈ $0.023/hour.

# ---------------------------------------------------------------------------
# Which image: Ubuntu LTS for ARM, from Canonical's public SSM parameter (an
# AMI ID differs per region and changes with every Ubuntu update; the
# parameter always points to the current one).
# ---------------------------------------------------------------------------
data "aws_ssm_parameter" "ubuntu_arm64" {
  name = "/aws/service/canonical/ubuntu/server/${var.monitoring_ubuntu_version}/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

# ---------------------------------------------------------------------------
# Who may SSH in: the public IP of whoever runs `terraform plan` (your home
# connection), looked up now. It ends up in the state (in S3), never in the
# repo. A new IP at home → the next plan updates the rule.
# ---------------------------------------------------------------------------
data "http" "my_ip" {
  url = "https://checkip.amazonaws.com"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && can(cidrhost("${trimspace(self.response_body)}/32", 0))
      error_message = "checkip.amazonaws.com didn't return an IPv4 address."
    }
  }
}

locals {
  admin_cidr = "${trimspace(data.http.my_ip.response_body)}/32"
}

resource "aws_security_group" "monitoring" {
  name        = "${local.name}-monitoring"
  description = "Monitoring box: SSH from the admin IP only"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${local.name}-monitoring" }
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_ssh" {
  security_group_id = aws_security_group.monitoring.id
  description       = "SSH from the admin IP (looked up at plan time)"
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = local.admin_cidr
}

# Out: anything (apt, GitHub releases, apt.grafana.com, the public site it
# probes, the CloudWatch API in step 4).
resource "aws_vpc_security_group_egress_rule" "monitoring_all" {
  security_group_id = aws_security_group.monitoring.id
  description       = "All outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ---------------------------------------------------------------------------
# The SSH key: your existing public key (a public key isn't secret). Ansible
# and the tunnel log in as "ubuntu" with the matching private key.
# ---------------------------------------------------------------------------
resource "aws_key_pair" "monitoring" {
  key_name   = "${local.name}-monitoring"
  public_key = file(pathexpand(var.monitoring_ssh_public_key))
}

# ---------------------------------------------------------------------------
# IAM: the role the box runs as. An EC2 instance gets a role through an
# "instance profile" (a wrapper; Lambda and EKS take a role directly).
# Programs on the box (YACE) get its temporary credentials from the metadata
# service: no keys on disk.
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "monitoring_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "monitoring" {
  name                 = "${local.name}-monitoring"
  assume_role_policy   = data.aws_iam_policy_document.monitoring_trust.json
  permissions_boundary = local.permissions_boundary
}

# What YACE needs to turn CloudWatch metrics into Prometheus metrics, and
# nothing else: read-only, and only in the regions we use.
#   tag:GetResources         find our resources by tag (Project=pingboard)
#   cloudwatch:ListMetrics   which metrics exist for them
#   cloudwatch:GetMetricData fetch the values (+ GetMetricStatistics, the older
#                            API YACE falls back to for some services)
# These actions have no resource-level permissions (AWS's Service
# Authorization Reference lists only "*" for them), so "*" is the narrowest
# resource there is; the region condition narrows it instead.
# Not granted: iam:ListAccountAliases (YACE runs with
# -disable-account-alias-lookup) and anything that writes.
data "aws_iam_policy_document" "monitoring" {
  statement {
    sid = "ReadCloudWatchMetricsOfTaggedResources"
    actions = [
      "tag:GetResources",
      "cloudwatch:ListMetrics",
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = local.checker_regions
    }
  }
}

resource "aws_iam_role_policy" "monitoring" {
  name   = "${local.name}-monitoring"
  role   = aws_iam_role.monitoring.id
  policy = data.aws_iam_policy_document.monitoring.json
}

resource "aws_iam_instance_profile" "monitoring" {
  name = "${local.name}-monitoring"
  role = aws_iam_role.monitoring.name
}

# ---------------------------------------------------------------------------
# The instance
# ---------------------------------------------------------------------------
resource "aws_instance" "monitoring" {
  ami                    = data.aws_ssm_parameter.ubuntu_arm64.value
  instance_type          = var.monitoring_instance_type
  subnet_id              = aws_subnet.public[0].id # public IP via map_public_ip_on_launch
  vpc_security_group_ids = [aws_security_group.monitoring.id]
  key_name               = aws_key_pair.monitoring.key_name
  iam_instance_profile   = aws_iam_instance_profile.monitoring.name

  # IMDSv2 only: the metadata service (where the box gets its role's
  # credentials) needs a session token first, which blocks tricking a program
  # on the box into fetching the credentials with a plain GET.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 10
    encrypted   = true
  }

  # The dynamic inventory finds the box by this tag (ansible/inventory/aws_ec2.yml).
  tags = {
    Name = "${local.name}-monitoring"
    Role = "monitoring"
  }

  lifecycle {
    # A newer Ubuntu image appearing mid-session shouldn't replace the box;
    # the next dev-up starts from the current image anyway.
    ignore_changes = [ami]
  }
}
