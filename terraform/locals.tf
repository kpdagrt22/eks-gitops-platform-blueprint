data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region
  name       = "${var.name_prefix}-${var.environment}"

  tags = {
    Project     = "eks-gitops-platform-blueprint"
    Environment = var.environment
    ManagedBy   = "terraform"
    CostCenter  = "portfolio-lab"
  }

  extra_interface_services = var.create_missing_interface_endpoints ? toset([
    for service in var.additional_interface_endpoints : service
    if !contains(keys(var.interface_endpoint_ids), service)
  ]) : toset([])
}
