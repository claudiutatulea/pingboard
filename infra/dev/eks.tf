# EKS: AWS runs the Kubernetes control plane (API server, etcd, scheduler: the
# part kind runs in its "control-plane" container), we run the worker nodes as
# EC2 instances in a managed node group.
#
# Cost while it exists (eu-west-1): control plane $0.10/hour + 2 × t3.medium
# ~$0.09/hour + 2 public IPv4 $0.01/hour + disks ~$0.005/hour ≈ $0.21/hour.
# Destroy after every session. Takes ~10-15 min to create, ~10 min to destroy.
#
# Order matters, and Terraform derives most of it from references:
#   IAM roles → cluster → vpc-cni, kube-proxy, pod identity agent (add-ons that
#   must exist before nodes join) → node group → coredns (needs nodes to run on)
#   → access entry (who may use kubectl).

data "aws_caller_identity" "current" {}

locals {
  cluster_name = local.name # pingboard-dev
  # Ceiling on every role we create (the TerraformCaller-Pingboard policy only
  # lets us create pingboard-* roles that carry this boundary).
  permissions_boundary = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# ---------------------------------------------------------------------------
# IAM role for the control plane: what AWS's EKS service may do in our
# account on the cluster's behalf (manage its network interfaces in our VPC,
# describe instances, create load balancer security groups, ...).
# ---------------------------------------------------------------------------

# Trust policy = WHO may assume the role. Here: only the EKS service.
# sts:TagSession lets EKS attach session tags (required for some EKS features).
data "aws_iam_policy_document" "eks_cluster_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "eks_cluster" {
  name                 = "${local.name}-eks-cluster"
  assume_role_policy   = data.aws_iam_policy_document.eks_cluster_trust.json
  permissions_boundary = local.permissions_boundary
}

# AmazonEKSClusterPolicy (AWS-managed, the one EKS requires): EC2 network
# interfaces + security groups in the cluster's VPC, describe/attach for EBS
# and load balancers, and creating EKS's service-linked role. Nothing outside
# what a control plane needs.
resource "aws_iam_role_policy_attachment" "eks_cluster" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ---------------------------------------------------------------------------
# The cluster (control plane)
# ---------------------------------------------------------------------------
resource "aws_eks_cluster" "main" {
  name     = local.cluster_name
  version  = var.eks_version
  role_arn = aws_iam_role.eks_cluster.arn

  vpc_config {
    # The control plane puts its network interfaces (how it reaches the nodes)
    # in these subnets: the private ones, 2 AZs.
    subnet_ids = aws_subnet.private[*].id
    # Two doors to the Kubernetes API:
    #   private: from inside the VPC (nodes use this one)
    #   public:  from the internet (your kubectl); every request still needs
    #            valid AWS credentials AND an access entry (below)
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = var.eks_public_access_cidrs
  }

  # Who can use the cluster is managed through the EKS API ("access entries"),
  # not the old aws-auth ConfigMap inside the cluster. And no hidden admin for
  # whoever created it: the access entry below makes that explicit.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  # Don't let EKS install its default networking add-ons unmanaged: we install
  # them as managed add-ons below, where Terraform can see and update them.
  bootstrap_self_managed_addons = false

  # STANDARD: when this version's standard support ends, EKS upgrades the
  # cluster instead of moving it to EXTENDED support, which costs 6× as much
  # ($0.60/hour instead of $0.10). A forgotten old cluster must not get expensive.
  upgrade_policy {
    support_type = "STANDARD"
  }

  # The role's policy must be attached before the cluster is created, and
  # stay attached until after it's deleted (otherwise deletion can hang).
  depends_on = [aws_iam_role_policy_attachment.eks_cluster]
}

# ---------------------------------------------------------------------------
# Add-ons: cluster components that AWS packages, versions and updates.
# version = the default for our Kubernetes version (looked up, not guessed).
# ---------------------------------------------------------------------------
data "aws_eks_addon_version" "default" {
  for_each = toset(["vpc-cni", "kube-proxy", "eks-pod-identity-agent", "coredns"])

  addon_name         = each.key
  kubernetes_version = aws_eks_cluster.main.version
}

# Installed before the nodes: a node is only "Ready" once networking runs on it.
#   vpc-cni:    gives every pod a real IP address from the VPC (kind: kindnet)
#   kube-proxy: makes Service IPs work on each node
#   eks-pod-identity-agent: hands AWS credentials to pods (pod-identity.tf)
resource "aws_eks_addon" "before_nodes" {
  for_each = toset(["vpc-cni", "kube-proxy", "eks-pod-identity-agent"])

  cluster_name  = aws_eks_cluster.main.name
  addon_name    = each.key
  addon_version = data.aws_eks_addon_version.default[each.key].version

  # vpc-cni only: its pods (service account aws-node) get their own role
  # through Pod Identity, instead of the CNI policy sitting on the node role.
  dynamic "pod_identity_association" {
    for_each = each.key == "vpc-cni" ? [1] : []
    content {
      role_arn        = aws_iam_role.pod["vpc-cni"].arn
      service_account = "aws-node"
    }
  }

  depends_on = [aws_iam_role_policy_attachment.vpc_cni]
}

# coredns (DNS inside the cluster: "api" → the api Service) runs as normal
# pods, so it needs nodes. Created before the nodes, it waits ~20 min and fails.
resource "aws_eks_addon" "coredns" {
  cluster_name  = aws_eks_cluster.main.name
  addon_name    = "coredns"
  addon_version = data.aws_eks_addon_version.default["coredns"].version

  depends_on = [aws_eks_node_group.main]
}

# ---------------------------------------------------------------------------
# IAM role for the worker nodes (the EC2 instances)
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "eks_node_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "eks_node" {
  name                 = "${local.name}-eks-node"
  assume_role_policy   = data.aws_iam_policy_document.eks_node_trust.json
  permissions_boundary = local.permissions_boundary
}

# The two policies the nodes themselves need, both AWS-managed:
#   AmazonEKSWorkerNodePolicy: join the cluster (describe the cluster and
#     its own instance; nothing else)
#   AmazonEC2ContainerRegistryPullOnly: pull images from ECR (read only: no
#     push, no delete). Covers our images and EKS's own add-on images.
# The CNI policy (attach pod IPs) used to be here too; since step 5 only the
# vpc-cni pods have it (pod-identity.tf). These are the node's permissions,
# NOT the app's: our pods get their own, narrower roles through Pod Identity.
resource "aws_iam_role_policy_attachment" "eks_node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEC2ContainerRegistryPullOnly",
  ])

  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

# ---------------------------------------------------------------------------
# Managed node group: EKS creates and replaces the EC2 instances for us
# (through an Auto Scaling group) and drains them properly on updates.
# ---------------------------------------------------------------------------
resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.name}-nodes"
  node_role_arn   = aws_iam_role.eks_node.arn
  version         = aws_eks_cluster.main.version

  # Public subnets (decision "option A"): outbound internet through the
  # internet gateway, no NAT gateway. Nothing can connect IN: the nodes'
  # security group (created by EKS) only allows traffic from the cluster itself,
  # and there's no SSH access (no remote_access block).
  subnet_ids = aws_subnet.public[*].id

  ami_type       = "AL2023_x86_64_STANDARD" # Amazon Linux 2023, EKS-optimized
  instance_types = [var.eks_node_instance_type]
  capacity_type  = "ON_DEMAND"
  disk_size      = 20 # GB per node, gp3

  scaling_config {
    desired_size = var.eks_node_count
    min_size     = var.eks_node_count
    max_size     = var.eks_node_count + 1 # room for one extra node during updates
  }

  # During an update, replace one node at a time.
  update_config {
    max_unavailable = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_node, # policies first, removed last
    aws_eks_addon.before_nodes,              # networking ready when nodes join
  ]
}

# ---------------------------------------------------------------------------
# Access: who may use kubectl on this cluster. An "access entry" maps an IAM
# identity to Kubernetes permissions. Here: whoever runs Terraform (you, as
# DevOpsAdmin; the ARN is looked up, never written in the repo) gets cluster admin.
# ---------------------------------------------------------------------------
resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = data.aws_caller_identity.current.arn
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_eks_access_entry.admin.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster" # all namespaces
  }
}
