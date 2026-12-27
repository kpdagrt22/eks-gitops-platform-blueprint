# Cilium ENI IPAM on EKS needs VPC-routable pod addresses so that EKS-managed
# control-plane ENIs and load balancers can reach pods. Keep the Project 1
# private subnets for nodes, RDS, and endpoints; add a secondary CIDR and two
# /20 pod subnets, one in each Availability Zone, and reuse the private route
# tables (which already carry the S3 gateway endpoint).

data "aws_subnet" "private" {
  for_each = toset(var.private_subnet_ids)

  id = each.value
}

locals {
  private_subnets_by_az = {
    for subnet in data.aws_subnet.private : subnet.availability_zone => subnet
  }
  private_subnet_azs        = sort(keys(local.private_subnets_by_az))
  cilium_pod_cidr_prefix    = tonumber(split("/", var.cilium_pod_cidr_block)[1])
  cilium_pod_subnet_newbits = 20 - local.cilium_pod_cidr_prefix
  cilium_pod_subnets = {
    for index, az in local.private_subnet_azs :
    az => cidrsubnet(var.cilium_pod_cidr_block, local.cilium_pod_subnet_newbits, index)
  }
}

data "aws_route_table" "private" {
  for_each = local.private_subnets_by_az

  vpc_id = var.vpc_id

  filter {
    name   = "association.subnet-id"
    values = [each.value.id]
  }
}

resource "aws_vpc_ipv4_cidr_block_association" "cilium_pods" {
  vpc_id     = var.vpc_id
  cidr_block = var.cilium_pod_cidr_block

  lifecycle {
    precondition {
      condition     = length(var.private_subnet_ids) >= 2 && length(local.private_subnets_by_az) == length(var.private_subnet_ids)
      error_message = "private_subnet_ids must contain at least two subnets, each in a different Availability Zone, so Cilium pod subnets can be placed beside them."
    }

    precondition {
      condition     = alltrue([for subnet in data.aws_subnet.private : subnet.vpc_id == var.vpc_id])
      error_message = "Every private_subnet_ids entry must belong to var.vpc_id."
    }
  }
}

resource "aws_subnet" "cilium_pods" {
  for_each = local.cilium_pod_subnets

  vpc_id                  = var.vpc_id
  cidr_block              = each.value
  availability_zone       = each.key
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name                   = "${local.name}-cilium-pod-${each.key}"
    "cilium.io/pod-subnet" = "true"
  })

  depends_on = [aws_vpc_ipv4_cidr_block_association.cilium_pods]
}

resource "aws_route_table_association" "cilium_pods" {
  for_each = local.cilium_pod_subnets

  subnet_id      = aws_subnet.cilium_pods[each.key].id
  route_table_id = data.aws_route_table.private[each.key].id
}
