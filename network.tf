resource "aws_vpc" "lab" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "vpc-sql-alwayson"
  }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id

  tags = {
    Name = "igw-sql-alwayson"
  }
}

resource "aws_subnet" "az1" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = var.subnet_az1_cidr
  availability_zone       = var.az1
  map_public_ip_on_launch = true

  tags = {
    Name = "snet-alwayson-az1"
  }
}

resource "aws_subnet" "az2" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = var.subnet_az2_cidr
  availability_zone       = var.az2
  map_public_ip_on_launch = true

  tags = {
    Name = "snet-alwayson-az2"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }

  tags = {
    Name = "rt-sql-alwayson-public"
  }
}

resource "aws_route_table_association" "az1" {
  subnet_id      = aws_subnet.az1.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "az2" {
  subnet_id      = aws_subnet.az2.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "alwayson" {
  name        = "sql-alwayson-sg"
  description = "Security Group do laboratorio SQL Server Always On (RDP e SQL restritos ao IP do admin)"
  vpc_id      = aws_vpc.lab.id

  ingress {
    description = "RDP restrito ao IP do administrador"
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = [var.allowed_rdp_cidr]
  }

  ingress {
    description = "SQL Server 1433 (Mixed Mode) restrito ao IP do administrador"
    from_port   = 1433
    to_port     = 1433
    protocol    = "tcp"
    cidr_blocks = [var.allowed_rdp_cidr]
  }

  ingress {
    description = "Trafego interno completo entre os nos da VPC (AD, DNS, WSFC, SMB Witness, SQL 1433, AG 5022)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    description = "Saida liberada para downloads (SQL Server 2022 Developer, updates, SSM)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "sg-sql-alwayson"
  }
}

