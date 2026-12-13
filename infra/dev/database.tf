# RDS Postgres: the managed version of the `postgres` container in Compose.
# AWS runs the server, OS, patching and storage; we get an endpoint + port 5432.
# Dev settings favour "destroy and recreate in one command" over keeping data.

# --- Where it lives: the private subnets (no route to the internet) ---

# A subnet group lists the subnets RDS may place the instance in. RDS demands
# at least 2 AZs even for a single instance (so it could move or go Multi-AZ).
resource "aws_db_subnet_group" "main" {
  name        = "${local.name}-db"
  description = "Private subnets for the ${local.name} database"
  subnet_ids  = aws_subnet.private[*].id

  tags = { Name = "${local.name}-db" }
}

# --- Who may connect: security groups (stateful firewalls on a resource) ---

# The "badge": anything that should talk to the database gets this group
# (Phase 4: the API/worker pods). It holds no inbound rules of its own.
resource "aws_security_group" "db_clients" {
  name        = "${local.name}-db-clients"
  description = "Attach to anything that may connect to the database"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-db-clients" }
}

# The database's own group. Terraform removes AWS's default "allow all
# outbound" rule from groups it creates, so with only the rule below, this
# group allows: inbound 5432 from badge holders, nothing else. (Replies to
# allowed connections always pass: security groups are stateful.)
resource "aws_security_group" "db" {
  name        = "${local.name}-db"
  description = "The database: Postgres only from the db-clients group"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-db" }
}

# Source is a security group, not an IP range: "members of db-clients",
# wherever they run in the VPC and whatever IPs they get.
resource "aws_vpc_security_group_ingress_rule" "db_from_clients" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.db_clients.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "Postgres from db-clients"
}

# The EKS nodes are database clients too: api and worker pods run there.
# Ideally only those pods would wear the badge ("security groups for pods"),
# but that needs instance types with trunk network interfaces, which t3
# doesn't have. So the source is the cluster security group (all nodes, and
# all pods on them). Still: only from inside our cluster, and the password
# is still required.
resource "aws_vpc_security_group_ingress_rule" "db_from_eks" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "Postgres from the EKS nodes and pods"
}

# Badge holders may open connections to the database, and only there (other
# groups attached to the same resource can allow more: groups add up).
resource "aws_vpc_security_group_egress_rule" "clients_to_db" {
  security_group_id            = aws_security_group.db_clients.id
  referenced_security_group_id = aws_security_group.db.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "Postgres to the database"
}

# --- The database instance ---

resource "aws_db_instance" "main" {
  identifier = "${local.name}-db"

  engine         = "postgres"
  engine_version = var.db_engine_version # major only: RDS picks the newest minor
  # Minor versions (18.3 -> 18.4) are bug/security fixes, applied by AWS in the
  # maintenance window. Major upgrades (18 -> 19) only when we change the variable.
  auto_minor_version_upgrade = true
  instance_class             = var.db_instance_class

  allocated_storage = var.db_allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true # with the AWS-managed key: free, nothing to manage

  db_name  = var.db_name # created at startup, like POSTGRES_DB in Compose
  username = var.db_username
  # RDS generates the password and stores it in Secrets Manager (and can rotate
  # it). It never appears in our code, the Terraform state or a terminal.
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false # no public IP, even if a route existed
  multi_az               = false # dev: one instance; prod would have a standby in a 2nd AZ
  # (The default parameter group for Postgres 15+ sets rds.force_ssl = 1:
  # connections must use TLS.)

  # --- Destroyable by design (dev only: prod flips all of these) ---
  backup_retention_period  = 0     # no automated backups: dev data is disposable
  skip_final_snapshot      = true  # destroy without leaving a (billed) snapshot behind
  deletion_protection      = false # otherwise destroy is refused
  delete_automated_backups = true
  apply_immediately        = true # changes now, not in the next maintenance window

  # Paid extras left off.
  performance_insights_enabled = false
  monitoring_interval          = 0

  tags = { Name = "${local.name}-db" }
}
