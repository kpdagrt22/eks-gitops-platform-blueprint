locals {
  cluster_discovery_tag = "kubernetes.io/cluster/${local.name}"
}

# Project 1 private subnets have no NAT or internet route. Create the interface
# endpoints required by EKS, Karpenter, the AWS Load Balancer Controller, ESO,
# RDS, EKS Pod Identity, and CloudWatch Logs, skipping services Project 1 already
# exposes (sts, ecr.api, ecr.dkr by default).
resource "aws_security_group" "vpc_endpoints" {
  name        = "${local.name}-vpce"
  description = "HTTPS-only ingress from the VPC CIDR to Project 3 private interface endpoints."
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${local.name}-vpce" })
}

resource "aws_vpc_security_group_ingress_rule" "vpc_endpoints_https" {
  security_group_id = aws_security_group.vpc_endpoints.id
  description       = "Allow HTTPS (TCP 443) from the Project 1 VPC CIDR to private interface endpoints only."
  cidr_ipv4         = var.vpc_cidr_block
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443

  tags = merge(local.tags, { Name = "${local.name}-vpce-https" })
}

resource "aws_vpc_endpoint" "extra" {
  for_each = local.extra_interface_services

  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${local.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = toset(var.private_subnet_ids)
  security_group_ids  = [aws_security_group.vpc_endpoints.id]
  private_dns_enabled = true

  tags = merge(local.tags, {
    Name = "${local.name}-${replace(each.value, ".", "-")}-endpoint"
  })
}

# Discovery tags for the AWS Load Balancer Controller and future Karpenter
# EC2NodeClass subnet selectors. Project 1 leaves these subnets untagged.
resource "aws_ec2_tag" "public_subnet_elb" {
  for_each = toset(var.public_subnet_ids)

  resource_id = each.value
  key         = "kubernetes.io/role/elb"
  value       = "1"
}

resource "aws_ec2_tag" "public_subnet_cluster" {
  for_each = toset(var.public_subnet_ids)

  resource_id = each.value
  key         = local.cluster_discovery_tag
  value       = "shared"
}

resource "aws_ec2_tag" "private_subnet_internal_elb" {
  for_each = toset(var.private_subnet_ids)

  resource_id = each.value
  key         = "kubernetes.io/role/internal-elb"
  value       = "1"
}

resource "aws_ec2_tag" "private_subnet_cluster" {
  for_each = toset(var.private_subnet_ids)

  resource_id = each.value
  key         = local.cluster_discovery_tag
  value       = "shared"
}

# Private-only Karpenter discovery tag. EC2NodeClass selects these subnets so
# Karpenter nodes never land in public subnets.
resource "aws_ec2_tag" "private_subnet_karpenter" {
  for_each = toset(var.private_subnet_ids)

  resource_id = each.value
  key         = "karpenter.sh/discovery"
  value       = local.name
}
