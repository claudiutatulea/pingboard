output "vpc_id" {
  description = "ID of the dev VPC."
  value       = aws_vpc.main.id
}

output "public_subnet_ids" {
  description = "Public subnets (route to the internet gateway), one per AZ."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "Private subnets (no internet route), one per AZ."
  value       = aws_subnet.private[*].id
}

output "db_address" {
  description = "Database hostname (only resolvable to a private IP: reachable inside the VPC only)."
  value       = aws_db_instance.main.address
}

output "db_port" {
  description = "Database port."
  value       = aws_db_instance.main.port
}

output "db_name" {
  description = "Database name."
  value       = aws_db_instance.main.db_name
}

output "db_master_secret_arn" {
  description = "Secrets Manager secret holding the master username + password."
  value       = aws_db_instance.main.master_user_secret[0].secret_arn
}

output "db_clients_security_group_id" {
  description = "Attach this security group to anything that must reach the database."
  value       = aws_security_group.db_clients.id
}

output "dashboard_url" {
  description = "The dashboard on our domain (HTTPS, ACM certificate)."
  value       = "https://${var.dashboard_domain}/"
}

output "dashboard_cloudfront_url" {
  description = "The same dashboard on CloudFront's own name."
  value       = "https://${aws_cloudfront_distribution.dashboard.domain_name}/"
}

output "dashboard_bucket" {
  description = "Private bucket holding the dashboard files (not reachable directly)."
  value       = aws_s3_bucket.dashboard.bucket
}

output "dashboard_distribution_id" {
  description = "CloudFront distribution ID (for cache invalidations)."
  value       = aws_cloudfront_distribution.dashboard.id
}

output "eks_cluster_name" {
  description = "Name of the EKS cluster."
  value       = aws_eks_cluster.main.name
}

output "eks_kubeconfig_command" {
  description = "Adds the cluster to ~/.kube/config as context \"pingboard-dev\"."
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${aws_eks_cluster.main.name} --alias ${aws_eks_cluster.main.name}"
}

output "results_queue_url" {
  description = "URL of the SQS results queue (the app's SQS_QUEUE_URL on EKS)."
  value       = aws_sqs_queue.results.url
}

output "results_dlq_url" {
  description = "URL of the dead-letter queue (inspect failed messages here)."
  value       = aws_sqs_queue.results_dlq.url
}

output "api_target_group_arn" {
  description = "ALB target group the Load Balancer Controller fills with api pod IPs."
  value       = aws_lb_target_group.api.arn
}

output "api_url" {
  description = "The API through CloudFront (what the dashboard page calls)."
  value       = "https://${var.dashboard_domain}/api/"
}

output "target_target_group_arn" {
  description = "ALB target group the Load Balancer Controller fills with target pod IPs."
  value       = aws_lb_target_group.target.arn
}

output "public_target_url" {
  description = "The dummy target through CloudFront: what the Lambda checkers can monitor."
  value       = "https://${var.dashboard_domain}/target/"
}

output "checker_functions" {
  description = "The checker Lambda function in each region (region = function name)."
  value = {
    "eu-west-1"      = module.checker_eu_west_1.function_name
    "us-east-1"      = module.checker_us_east_1.function_name
    "ap-southeast-1" = module.checker_ap_southeast_1.function_name
  }
}

output "monitoring_public_ip" {
  description = "Public IP of the monitoring box (SSH only, from the admin IP). Ansible finds it by tag instead."
  value       = aws_instance.monitoring.public_ip
}

# Local ports 3001/9091 (not 3000/9090): a tunnel to the local test VM can run
# at the same time without a clash, and the URL tells which box you're on.
output "monitoring_tunnel" {
  description = "SSH tunnel to Grafana (localhost:3001) and Prometheus (localhost:9091) on the monitoring box."
  value       = "ssh -N -L 3001:127.0.0.1:3000 -L 9091:127.0.0.1:9090 ubuntu@${aws_instance.monitoring.public_ip}"
}
