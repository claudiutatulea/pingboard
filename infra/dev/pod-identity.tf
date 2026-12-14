# EKS Pod Identity: AWS permissions for individual pods, not for the whole node.
#
# How it works: a pod runs under a Kubernetes ServiceAccount. An "association"
# links (cluster, namespace, service account) to an IAM role. When the pod's
# AWS SDK asks for credentials, the eks-pod-identity-agent on its node fetches
# temporary credentials for exactly that role. No keys anywhere, and each
# component gets only what it needs:
#
#   role                   used by (namespace/service account)     may do
#   pingboard-dev-checker  pingboard/checker                       send to the results queue
#   pingboard-dev-worker   pingboard/worker                        receive + delete from it
#   pingboard-dev-eso      external-secrets/external-secrets       read the database secret
#   pingboard-dev-vpc-cni  kube-system/aws-node                    attach pod IPs to nodes
#   pingboard-dev-aws-lbc  kube-system/aws-load-balancer-controller  register api pods in the ALB target group
#   pingboard-dev-keda     keda/keda-operator                      read the queue's depth (attributes)
#
# The api gets no role at all: it never talks to AWS.

locals {
  pod_roles = {
    checker = { namespace = "pingboard", service_account = "checker" }
    worker  = { namespace = "pingboard", service_account = "worker" }
    eso     = { namespace = "external-secrets", service_account = "external-secrets" }
    vpc-cni = { namespace = "kube-system", service_account = "aws-node" }
    aws-lbc = { namespace = "kube-system", service_account = "aws-load-balancer-controller" }
    keda    = { namespace = "keda", service_account = "keda-operator" }
  }
}

# Trust policy: the Pod Identity service may hand out this role, but only for
# OUR cluster, and only to the one namespace + service account it's meant for.
# EKS adds these as session tags when it assumes the role (hence
# sts:TagSession), and the conditions check them. Even a wrong association
# (another pod pointed at this role) would be refused.
data "aws_iam_policy_document" "pod_trust" {
  for_each = local.pod_roles

  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-arn"
      values   = [aws_eks_cluster.main.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = [each.value.namespace]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = [each.value.service_account]
    }
  }
}

resource "aws_iam_role" "pod" {
  for_each = local.pod_roles

  name                 = "${local.name}-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.pod_trust[each.key].json
  permissions_boundary = local.permissions_boundary
}

# --- What each role may do (inline policies: they belong to one role only) ---

# checker: put results on the queue. Nothing else: it can't read or delete
# messages, and it can't touch any other queue.
data "aws_iam_policy_document" "checker" {
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.results.arn]
  }
}

# worker: take results off the queue: receive, then delete once saved.
# It can't send (it never produces results).
data "aws_iam_policy_document" "worker" {
  statement {
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage"]
    resources = [aws_sqs_queue.results.arn]
  }
}

# External Secrets Operator: read the one secret RDS created for the database
# password. Not other secrets, and no write access.
data "aws_iam_policy_document" "eso" {
  statement {
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [aws_db_instance.main.master_user_secret[0].secret_arn]
  }
}

# AWS Load Balancer Controller: it can create and delete whole load balancers,
# and its official IAM policy allows all of that. We only use it to keep our
# ALB's target group up to date (TargetGroupBinding; Terraform owns the ALB),
# so it gets only that: read-only Describe calls (it looks up the target
# group, the VPC, the pods' network interfaces), and (de)registering targets
# in our one target group. It can't create, change or delete anything else.
data "aws_iam_policy_document" "aws_lbc" {
  statement {
    sid = "ReadOnlyLookups"
    actions = [
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeListeners",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
      "elasticloadbalancing:DescribeTags",
      "ec2:DescribeVpcs",
      "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeInstances",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeAvailabilityZones",
    ]
    resources = ["*"] # Describe calls can't be limited to resources
  }
  statement {
    sid       = "RegisterApiPods"
    actions   = ["elasticloadbalancing:RegisterTargets", "elasticloadbalancing:DeregisterTargets"]
    resources = [aws_lb_target_group.api.arn]
  }
}

# KEDA: read the queue's attributes (the message counts it scales the workers
# on). It can't see, send or delete a single message. KEDA's operator serves
# every ScaledObject in the cluster; a second app needing another queue would
# be added here.
data "aws_iam_policy_document" "keda" {
  statement {
    actions   = ["sqs:GetQueueAttributes"]
    resources = [aws_sqs_queue.results.arn]
  }
}

resource "aws_iam_role_policy" "pod" {
  for_each = {
    checker = data.aws_iam_policy_document.checker.json
    worker  = data.aws_iam_policy_document.worker.json
    eso     = data.aws_iam_policy_document.eso.json
    aws-lbc = data.aws_iam_policy_document.aws_lbc.json
    keda    = data.aws_iam_policy_document.keda.json
  }

  name   = "${local.name}-${each.key}"
  role   = aws_iam_role.pod[each.key].id
  policy = each.value
}

# vpc-cni: the AWS-managed CNI policy (network interfaces and IP addresses on
# EC2 instances). Moved here from the node role (step 4): now only the aws-node
# pods have it, not every process on the nodes. Linked to them by the add-on
# itself (pod_identity_association in eks.tf).
resource "aws_iam_role_policy_attachment" "vpc_cni" {
  role       = aws_iam_role.pod["vpc-cni"].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# --- The associations: (namespace, service account) → role ---
# vpc-cni is linked by its add-on instead (eks.tf).
resource "aws_eks_pod_identity_association" "pod" {
  for_each = { for k, v in local.pod_roles : k => v if k != "vpc-cni" }

  cluster_name    = aws_eks_cluster.main.name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.pod[each.key].arn
}
