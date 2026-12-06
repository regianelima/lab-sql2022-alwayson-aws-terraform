variable "aws_region" {
  description = "Região AWS onde o laboratório será provisionado."
  type        = string
  default     = "us-east-1"
}

variable "az1" {
  description = "Availability Zone 1 (hospeda sql01)."
  type        = string
  default     = "us-east-1a"
}

variable "az2" {
  description = "Availability Zone 2 (hospeda sql02)."
  type        = string
  default     = "us-east-1b"
}

variable "allowed_rdp_cidr" {
  description = "Seu IP público (formato CIDR, ex.: 1.2.3.4/32) autorizado a acessar RDP (3389) e SQL (1433)."
  type        = string
}

variable "vpc_cidr" {
  description = "Bloco CIDR da VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "subnet_az1_cidr" {
  description = "CIDR da Subnet 1 (AZ 1: sql01)."
  type        = string
  default     = "10.20.1.0/24"
}

variable "subnet_az2_cidr" {
  description = "CIDR da Subnet 2 (AZ 2: sql02)."
  type        = string
  default     = "10.20.2.0/24"
}

variable "sql01_private_ip" {
  description = "IP privado primário do nó sql01 na Subnet 1."
  type        = string
  default     = "10.20.1.11"
}

variable "sql02_private_ip" {
  description = "IP privado primário do nó sql02 na Subnet 2."
  type        = string
  default     = "10.20.2.12"
}

variable "cluster_ip_az1" {
  description = "IP privado secundário em sql01 reservado para o Cluster WSFC na AZ 1."
  type        = string
  default     = "10.20.1.40"
}

variable "cluster_ip_az2" {
  description = "IP privado secundário em sql02 reservado para o Cluster WSFC na AZ 2."
  type        = string
  default     = "10.20.2.40"
}

variable "listener_ip_az1" {
  description = "IP privado secundário em sql01 reservado para o Always On Listener na AZ 1."
  type        = string
  default     = "10.20.1.50"
}

variable "listener_ip_az2" {
  description = "IP privado secundário em sql02 reservado para o Always On Listener na AZ 2."
  type        = string
  default     = "10.20.2.50"
}

variable "dns_suffix" {
  description = "Sufixo DNS primário compartilhado entre os nós no Workgroup Cluster."
  type        = string
  default     = "sqllab.local"
}

variable "admin_username" {
  description = "Usuário administrador local idêntico nos dois nós Windows (usado pelo Workgroup WSFC e RDP)."
  type        = string
  default     = "sqladmin"
}

variable "admin_password" {
  description = "Senha forte para o administrador Windows nos dois nós."
  type        = string
  sensitive   = true
}

variable "sql_sa_password" {
  description = "Senha forte para o login SQL 'sa' (Mixed Mode habilitado para conexão direta pelo SSMS)."
  type        = string
  sensitive   = true
}

variable "sql_cert_password" {
  description = "Senha forte para criptografar os certificados X.509 usados no endpoint Always On (TCP 5022)."
  type        = string
  sensitive   = true
}

variable "sql_instance_type" {
  description = "Tipo das instâncias EC2 de SQL Server (m7i-flex.large = 2 vCPUs / 8 GB RAM, elegível ao AWS Free Tier)."
  type        = string
  default     = "m7i-flex.large"
}

variable "tags" {
  description = "Tags padrão aplicadas a todos os recursos na AWS."
  type        = map(string)
  default = {
    Ambiente = "lab"
    Curso    = "sql-server-expert"
    Lab      = "01-alwayson-sql2022-aws"
    IaC      = "terraform"
  }
}
