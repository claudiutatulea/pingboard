variable "project" {
  description = "Project name, used in resource names and tags."
  type        = string
  default     = "pingboard"
}

variable "environment" {
  description = "Environment name, used in resource names and tags."
  type        = string
  default     = "dev"
}

variable "aws_region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-1"
}

variable "vpc_cidr" {
  description = "IP range of the VPC. /16 = 65,536 addresses, carved into /24 subnets."
  type        = string
  default     = "10.20.0.0/16"
}

variable "az_count" {
  description = "Availability Zones to spread subnets over. 2 = the minimum RDS, EKS and load balancers accept."
  type        = number
  default     = 2
}

# --- Database (database.tf) ---

variable "db_engine_version" {
  description = "Postgres major version (same as Compose). RDS picks the newest minor."
  type        = string
  default     = "18"
}

variable "db_instance_class" {
  description = "Instance size. db.t4g.micro: 2 vCPU (burstable, ARM), 1 GB RAM, ~$0.017/hour."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_allocated_storage" {
  description = "Disk size in GB (gp3; 20 is the minimum)."
  type        = number
  default     = 20
}

variable "db_name" {
  description = "Database created at startup."
  type        = string
  default     = "pingboard"
}

variable "db_username" {
  description = "Master user name (its password lives in Secrets Manager)."
  type        = string
  default     = "pingboard"
}

# --- Custom domain (domain.tf) ---

variable "dns_zone_name" {
  description = "Existing Route 53 hosted zone. Read only: never created or destroyed here."
  type        = string
  default     = "sodeep.link"
}

variable "dashboard_domain" {
  description = "Hostname the dashboard is served on (inside dns_zone_name)."
  type        = string
  default     = "pingboard.sodeep.link"
}
