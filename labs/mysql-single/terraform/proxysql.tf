####################################################################################################################################
# ProxySQL, as in production: three nodes behind an internal TCP load balancer. The applications connect to the load
# balancer's name on port 3306, ProxySQL listens on 3306 itself, and connects to MySQL by DNS names.
# Only while var.proxysql is true (terraform apply -var proxysql=true); a plain terraform apply removes it again.
# Ansible installs and configures the nodes (../ansible/proxysql.yml).
#
#   proxysql-1 (us-east-1a)  ┐
#   proxysql-2 (us-east-1b)  ├─ NLB proxysql.lab.internal:3306 (production: a GCP internal passthrough load balancer)
#   proxysql-3 (us-east-1a)  ┘
#
# Private DNS zone lab.internal, only with ProxySQL: mysql-source, mysql-replica (while it exists) and proxysql.
####################################################################################################################################

locals {
  lab_dns_zone = "lab.internal"

  # Production runs Ubuntu 22.04; the lab takes 24.04. Two nodes in one zone, one in the other.
  proxysql_nodes = var.proxysql ? {
    "proxysql-1" = module.vpc.private_subnet_1_id
    "proxysql-2" = module.vpc.private_subnet_2_id
    "proxysql-3" = module.vpc.private_subnet_1_id
  } : {}
  proxysql_ssh_user      = "ubuntu"   # default user of the Ubuntu images
  proxysql_instance_type = "t3.small" # 2 vCPUs, 2 GB: ProxySQL, the PMM client and Dolphie
}

# Server image: the newest official Ubuntu 24.04 LTS, published by Canonical. Later image updates are ignored, as for
# the other servers.
data "aws_ami" "ubuntu_24" {
  count       = var.proxysql ? 1 : 0
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}


# Security group: the applications' port from the VPC (also the load balancer's health checks: an NLB keeps the
# client's address), ProxySQL's metrics (6070, no login) only from the PMM server's Prometheus, SSH and ping from the
# VPC. The admin port (6032) stays closed: its admin login works only from the node itself anyway.
######################################################################################

resource "aws_security_group" "proxysql" {
  count       = var.proxysql ? 1 : 0
  name        = "ProxySQL_SG"
  description = "ProxySQL: MySQL clients from the VPC, metrics from the PMM server"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  ingress {
    description = "MySQL clients and the NLB health checks"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  ingress {
    description     = "ProxySQL metrics (REST API), for Prometheus on the PMM server"
    from_port       = 6070
    to_port         = 6070
    protocol        = "tcp"
    security_groups = [module.pmm_server.pmm_server_security_group_id]
  }

  ingress {
    description = "Ping"
    from_port   = -1
    to_port     = -1
    protocol    = "icmp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}


# The nodes: no data disk, no IAM role. ProxySQL's query log would go to the 10 GB root disk; production's file leaves it off
# (README: ProxySQL, on demand).
######################################################################################

resource "aws_instance" "proxysql" {
  for_each = local.proxysql_nodes

  ami                    = data.aws_ami.ubuntu_24[0].id
  instance_type          = local.proxysql_instance_type
  subnet_id              = each.value
  vpc_security_group_ids = [aws_security_group.proxysql[0].id]
  key_name               = var.aws_key_pair

  credit_specification {
    cpu_credits = var.cpu_credits
  }

  root_block_device {
    volume_size = 10
    volume_type = "gp3"
    encrypted   = true
  }

  tags = {
    Name = each.key
  }

  lifecycle {
    ignore_changes = [ami]
  }
}


# The load balancer: internal, TCP 3306 to 3306, health check TCP on 3306 as in production. Cross-zone, so the three
# nodes share the traffic evenly, as behind GCP's load balancer. Idle connections are dropped after 600 s, GCP's
# default (AWS's own default is 350 s).
######################################################################################

resource "aws_lb" "proxysql" {
  count                            = var.proxysql ? 1 : 0
  name                             = "mysql-single-proxysql"
  internal                         = true
  load_balancer_type               = "network"
  subnets                          = [module.vpc.private_subnet_1_id, module.vpc.private_subnet_2_id]
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "proxysql" {
  count                = var.proxysql ? 1 : 0
  name                 = "mysql-single-proxysql"
  port                 = 3306
  protocol             = "TCP"
  vpc_id               = module.vpc.vpc_id
  deregistration_delay = 30

  # A node that doesn't answer twice in a row (about 10 s) gets no new connections; two answers bring it back.
  health_check {
    protocol            = "TCP"
    port                = "traffic-port"
    interval            = 5
    timeout             = 4
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "proxysql" {
  count                    = var.proxysql ? 1 : 0
  load_balancer_arn        = aws_lb.proxysql[0].arn
  port                     = 3306
  protocol                 = "TCP"
  tcp_idle_timeout_seconds = 600

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.proxysql[0].arn
  }
}

resource "aws_lb_target_group_attachment" "proxysql" {
  for_each = aws_instance.proxysql

  target_group_arn = aws_lb_target_group.proxysql[0].arn
  target_id        = each.value.id
  port             = 3306
}


# Private DNS zone lab.internal, only in this VPC: ProxySQL finds MySQL by name, as in production, and the
# applications find the load balancer. A rebuilt replica gets its new address under the same name; without a
# replica, its name doesn't resolve.
######################################################################################

resource "aws_route53_zone" "lab" {
  count         = var.proxysql ? 1 : 0
  name          = local.lab_dns_zone
  force_destroy = true

  vpc {
    vpc_id = module.vpc.vpc_id
  }
}

resource "aws_route53_record" "mysql_source" {
  count   = var.proxysql ? 1 : 0
  zone_id = aws_route53_zone.lab[0].zone_id
  name    = "mysql-source.${local.lab_dns_zone}"
  type    = "A"
  ttl     = 60
  records = [module.mysql_ec2_instance.private_ip]
}

resource "aws_route53_record" "mysql_replica" {
  count   = var.proxysql && var.mysql_replica ? 1 : 0
  zone_id = aws_route53_zone.lab[0].zone_id
  name    = "mysql-replica.${local.lab_dns_zone}"
  type    = "A"
  ttl     = 60
  records = [module.mysql_replica[0].private_ip]
}

resource "aws_route53_record" "proxysql" {
  count   = var.proxysql ? 1 : 0
  zone_id = aws_route53_zone.lab[0].zone_id
  name    = "proxysql.${local.lab_dns_zone}"
  type    = "A"

  alias {
    name                   = aws_lb.proxysql[0].dns_name
    zone_id                = aws_lb.proxysql[0].zone_id
    evaluate_target_health = false
  }
}
