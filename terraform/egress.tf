# EKS nodes have no internet route by default. Two explicit modes are supported:
# - nat: one NAT Gateway in the first public subnet. Only the CIDRs in
#   nat_allowed_cidrs are routed from the private route tables through it.
# - mirror: no NAT Gateway. ECR pull-through cache rules let nodes pull public
#   images through the existing ECR interface endpoints; Git and Helm charts
#   must be mirrored separately (see docs/aws.md).

resource "aws_eip" "nat" {
  count = var.egress_mode == "nat" ? 1 : 0

  domain = "vpc"
  tags   = merge(local.tags, { Name = "${local.name}-nat-eip" })
}

resource "aws_nat_gateway" "main" {
  count = var.egress_mode == "nat" ? 1 : 0

  allocation_id = aws_eip.nat[0].id
  subnet_id     = var.public_subnet_ids[0]

  tags = merge(local.tags, { Name = "${local.name}-nat" })

  depends_on = [aws_eip.nat]
}

locals {
  nat_routes = var.egress_mode == "nat" ? {
    for pair in setproduct(sort(keys(local.private_subnets_by_az)), var.nat_allowed_cidrs) :
    "${pair[0]}:${pair[1]}" => {
      availability_zone = pair[0]
      cidr              = pair[1]
    }
  } : {}
}

resource "aws_route" "private_to_nat" {
  for_each = local.nat_routes

  route_table_id         = data.aws_route_table.private[each.value.availability_zone].id
  destination_cidr_block = each.value.cidr
  nat_gateway_id         = aws_nat_gateway.main[0].id

  depends_on = [aws_nat_gateway.main]
}

resource "aws_ecr_pull_through_cache_rule" "mirror" {
  for_each = var.egress_mode == "mirror" ? var.mirror_registries : {}

  ecr_repository_prefix = each.key
  upstream_registry_url = each.value.upstream_registry_url
  credential_arn        = each.value.credential_arn
}
