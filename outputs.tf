output "aws_region" {
  description = "Região AWS do laboratório."
  value       = var.aws_region
}

output "vpc_id" {
  description = "ID da VPC criada."
  value       = aws_vpc.lab.id
}

output "subnet_az1_id" {
  description = "ID da Subnet 1 (AZ 1: sql01)."
  value       = aws_subnet.az1.id
}

output "subnet_az2_id" {
  description = "ID da Subnet 2 (AZ 2: sql02)."
  value       = aws_subnet.az2.id
}

output "security_group_id" {
  description = "ID do Security Group do laboratório."
  value       = aws_security_group.alwayson.id
}

output "scripts_bucket_name" {
  description = "Nome do bucket S3 privado de scripts."
  value       = aws_s3_bucket.scripts.bucket
}

output "dns_suffix" {
  description = "Sufixo DNS do Workgroup Cluster."
  value       = var.dns_suffix
}

output "sql_nodes_instance_ids" {
  description = "Instance IDs das instâncias EC2 de SQL Server."
  value       = { for k, v in aws_instance.sql : k => v.id }
}

output "sql_nodes_private_ips" {
  description = "IPs privados primários dos nós SQL Server."
  value       = { for k, v in aws_instance.sql : k => v.private_ip }
}

output "sql_nodes_public_ips" {
  description = "Elastic IPs públicos dos nós SQL Server (RDP e SQL restritos ao seu IP)."
  value       = { for k, v in aws_eip.sql : k => v.public_ip }
}

output "sql_nodes_public_dns" {
  description = "DNS públicos dos Elastic IPs dos nós SQL Server."
  value       = { for k, v in aws_eip.sql : k => v.public_dns }
}

output "cluster_name" {
  description = "Nome do Workgroup WSFC (Domain-Independent)."
  value       = local.cluster_name
}

output "cluster_ips" {
  description = "IPs Multi-Subnet do WSFC (AZ 1 e AZ 2)."
  value       = [var.cluster_ip_az1, var.cluster_ip_az2]
}

output "availability_group_name" {
  description = "Nome do Always On Availability Group."
  value       = local.ag_name
}

output "listener_fqdn" {
  description = "FQDN do Multi-Subnet Always On Listener (usar MultiSubnetFailover=True)."
  value       = "${local.listener_name}.${var.dns_suffix}"
}

output "listener_ips" {
  description = "IPs privados Multi-Subnet do Listener (AZ 1 e AZ 2 — nativo da AWS sem Load Balancer)."
  value       = [var.listener_ip_az1, var.listener_ip_az2]
}

output "test_database_name" {
  description = "Banco de dados de teste já replicado em Always On."
  value       = local.test_database_name
}

