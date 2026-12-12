# The network: one VPC, a public and a private subnet in each of 2 AZs.
# Public/private is decided by the ROUTE TABLE, not the name: public subnets
# route to the internet gateway, private ones only within the VPC.
# No NAT gateway (~€35/month just for existing): private subnets have no
# internet access at all. Fine for RDS; AWS services can be reached through
# VPC endpoints later if something private needs them.

locals {
  name = "${var.project}-${var.environment}" # e.g. pingboard-dev-vpc
  azs  = slice(data.aws_availability_zones.available.names, 0, var.az_count)
}

# The AZs this account can use in the region (skipping ones that need opting in).
data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr

  # DNS inside the VPC: needed for RDS endpoint names, VPC endpoints, EKS.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${local.name}-vpc" }
}

# The VPC's door to the internet (free; only data transfer costs).
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${local.name}-igw" }
}

# cidrsubnet(range, newbits, n): split the /16 into /24s (8 more bits) and take
# number n. Public: 10.20.0.0/24, 10.20.1.0/24. Private: 10.20.10.0/24, 10.20.11.0/24.
resource "aws_subnet" "public" {
  count = var.az_count

  vpc_id            = aws_vpc.main.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index)

  # Instances launched here get a public IP: the EKS nodes live here (Phase 4,
  # option A) and, with no NAT gateway, that IP is their only way out to the
  # internet (pulling images, the checker pinging URLs). Inbound is still
  # closed by their security group. Each public IPv4 costs ~$0.005/hour.
  # (RDS is in the private subnets; the ALB in step 6 manages its own IPs.)
  map_public_ip_on_launch = true

  tags = { Name = "${local.name}-public-${local.azs[count.index]}" }
}

resource "aws_subnet" "private" {
  count = var.az_count

  vpc_id            = aws_vpc.main.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + count.index)

  tags = { Name = "${local.name}-private-${local.azs[count.index]}" }
}

# Public route table: everything not inside the VPC goes to the internet gateway.
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "${local.name}-public" }
}

# Private route table: no routes added, so only the implicit "local" route
# (traffic within 10.20.0.0/16). This is what makes these subnets private.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${local.name}-private" }
}

resource "aws_route_table_association" "public" {
  count          = var.az_count
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  count          = var.az_count
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# Every VPC comes with a "default" security group that lets its members talk to
# each other freely. Terraform adopts it and, with no rule blocks, removes all
# its rules: nothing can silently rely on it. (On destroy it's only forgotten;
# AWS deletes it together with the VPC.)
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${local.name}-default-unused" }
}
