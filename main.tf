
terraform {
  required_version = "~> 1.14"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.26"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

locals {
  secrets = yamldecode(file("${path.module}/secrets.yaml"))
  config = {
    aws_region = "us-east-1"
  }
}

provider "aws" {
  region     = local.config.aws_region
  access_key = local.secrets.aws_access_key
  secret_key = local.secrets.aws_secret_key
}

# ─── SSH KEY PAIR ────────────────────────────────────────────────────────────

resource "tls_private_key" "main" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "aws_key_pair" "main" {
  key_name   = "poc-key"
  public_key = tls_private_key.main.public_key_openssh
  tags       = { Name = "poc-key" }
}

resource "local_sensitive_file" "private_key" {
  content         = tls_private_key.main.private_key_pem
  filename        = "${path.module}/poc-key.pem"
  file_permission = "0600"
}

# ─── AMI ─────────────────────────────────────────────────────────────────────

data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]

  # Match only the base AL2023 AMI — explicitly exclude ECS, EKS, and other variants
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-kernel-*-x86_64"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ─── VPC ─────────────────────────────────────────────────────────────────────

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "poc-vpc" }
}

# Secondary CIDR block attached to the VPC (used for the second ENI subnet).
# WARNING: 168.86.128.0/22 is a public IP range. AWS may reject it at apply
# time with "The CIDR block is not allowed". If that happens, swap it for
# 100.64.1.0/24 (carrier-grade NAT, always accepted) or any RFC 1918 range.
resource "aws_vpc_ipv4_cidr_block_association" "secondary" {
  vpc_id     = aws_vpc.main.id
  cidr_block = "168.86.128.0/22"
}

# ─── INTERNET GATEWAY ────────────────────────────────────────────────────────

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "poc-igw" }
}

# ─── SUBNETS ─────────────────────────────────────────────────────────────────

# Server 1 — us-east-1a
resource "aws_subnet" "subnet1" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true
  tags                    = { Name = "poc-subnet-1-us-east-1a" }
}

# Server 2 — us-east-1b
resource "aws_subnet" "subnet2" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "us-east-1b"
  map_public_ip_on_launch = true
  tags                    = { Name = "poc-subnet-2-us-east-1b" }
}

# Secondary ENI subnet — same AZ as server 1 (us-east-1a), carved from 168.86.128.0/22
resource "aws_subnet" "subnet_secondary" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "168.86.128.0/24"
  availability_zone = "us-east-1a"
  tags              = { Name = "poc-subnet-secondary-168.86.128.0/24" }

  depends_on = [aws_vpc_ipv4_cidr_block_association.secondary]
}

# ─── ROUTE TABLES ────────────────────────────────────────────────────────────

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "poc-rt-public" }
}

resource "aws_route_table_association" "subnet1" {
  subnet_id      = aws_subnet.subnet1.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "subnet2" {
  subnet_id      = aws_subnet.subnet2.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "subnet_secondary" {
  subnet_id      = aws_subnet.subnet_secondary.id
  route_table_id = aws_route_table.public.id
}

# ─── SECURITY GROUP ──────────────────────────────────────────────────────────

resource "aws_security_group" "poc" {
  name        = "poc-sg"
  description = "PoC SG - HTTP, SSH, ICMP, UDP traceroute, and SG self-referencing"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "poc-sg" }
}

# SG referencing: allow ALL traffic between any resource that shares this SG.
# This is the key rule for the PoC — server1 <-> server2 and server1 eth1
# all communicate via SG identity, not CIDR.
resource "aws_vpc_security_group_ingress_rule" "sg_self" {
  security_group_id            = aws_security_group.poc.id
  referenced_security_group_id = aws_security_group.poc.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic from members of this SG (SG referencing)"
}

# HTTP — port 80 from anywhere
resource "aws_vpc_security_group_ingress_rule" "http" {
  security_group_id = aws_security_group.poc.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  description       = "HTTP"
}

# SSH — port 22 from anywhere
resource "aws_vpc_security_group_ingress_rule" "ssh" {
  security_group_id = aws_security_group.poc.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
  description       = "SSH"
}

# ICMP — covers ping and ICMP-based traceroute (all types and codes)
resource "aws_vpc_security_group_ingress_rule" "icmp" {
  security_group_id = aws_security_group.poc.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = -1
  to_port           = -1
  ip_protocol       = "icmp"
  description       = "ICMP - ping and ICMP traceroute"
}

# UDP — standard traceroute port range
resource "aws_vpc_security_group_ingress_rule" "traceroute_udp" {
  security_group_id = aws_security_group.poc.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 33434
  to_port           = 33534
  ip_protocol       = "udp"
  description       = "UDP traceroute"
}

# Egress — unrestricted outbound
resource "aws_vpc_security_group_egress_rule" "all_outbound" {
  security_group_id = aws_security_group.poc.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "All outbound traffic"
}

# ─── EC2 INSTANCES ───────────────────────────────────────────────────────────

resource "aws_instance" "server1" {
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.subnet1.id
  key_name               = aws_key_pair.main.key_name
  vpc_security_group_ids = [aws_security_group.poc.id]

  user_data = <<-EOF
    #!/bin/bash
    dnf install -y nginx cowsay
    {
      echo '<pre>'
      cowsay "Server 1 | AZ: us-east-1a | Subnet: 10.0.0.0/24"
      echo '</pre>'
    } > /usr/share/nginx/html/index.html
    systemctl enable --now nginx
  EOF

  tags = { Name = "poc-server-1" }
}

resource "aws_instance" "server2" {
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.subnet2.id
  key_name               = aws_key_pair.main.key_name
  vpc_security_group_ids = [aws_security_group.poc.id]

  user_data = <<-EOF
    #!/bin/bash
    dnf install -y nginx cowsay
    {
      echo '<pre>'
      cowsay "Server 2 | AZ: us-east-1b | Subnet: 10.0.2.0/24"
      echo '</pre>'
    } > /usr/share/nginx/html/index.html
    systemctl enable --now nginx
  EOF

  tags = { Name = "poc-server-2" }
}

# ─── SECOND ENI (eth1 attached to server 1) ──────────────────────────────────

resource "aws_network_interface" "server1_eth1" {
  subnet_id       = aws_subnet.subnet_secondary.id
  security_groups = [aws_security_group.poc.id]
  description     = "Second NIC for poc-server-1 in 168.86.128.0/24"
  tags            = { Name = "poc-server1-eth1" }
}

resource "aws_network_interface_attachment" "server1_eth1" {
  instance_id          = aws_instance.server1.id
  network_interface_id = aws_network_interface.server1_eth1.id
  device_index         = 1
}

# ─── OUTPUTS ─────────────────────────────────────────────────────────────────

output "server1_ssh" {
  description = "SSH into server 1"
  value       = "ssh -i poc-key.pem ec2-user@${aws_instance.server1.public_ip}"
}

output "server2_ssh" {
  description = "SSH into server 2"
  value       = "ssh -i poc-key.pem ec2-user@${aws_instance.server2.public_ip}"
}

output "server1_http" {
  description = "Web page for server 1"
  value       = "http://${aws_instance.server1.public_ip}"
}

output "server2_http" {
  description = "Web page for server 2"
  value       = "http://${aws_instance.server2.public_ip}"
}

output "server1_eth0_private_ip" {
  description = "Server 1 primary NIC private IP (eth0, subnet 10.0.0.0/24)"
  value       = aws_instance.server1.private_ip
}

output "server1_eth1_private_ip" {
  description = "Server 1 second NIC private IP (eth1, subnet 168.86.128.0/24)"
  value       = aws_network_interface.server1_eth1.private_ip
}

output "server2_private_ip" {
  description = "Server 2 private IP (eth0, subnet 10.0.2.0/24)"
  value       = aws_instance.server2.private_ip
}
