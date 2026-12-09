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
