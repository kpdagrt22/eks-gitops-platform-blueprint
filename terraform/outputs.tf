output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_arn" {
  description = "EKS cluster ARN."
  value       = module.eks.cluster_arn
}

output "cluster_version" {
  description = "EKS Kubernetes version."
  value       = module.eks.cluster_version
}

output "cluster_endpoint" {
  description = "EKS cluster API endpoint."
  value       = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64-encoded EKS cluster certificate authority data."
  value       = module.eks.cluster_certificate_authority_data
  sensitive   = true
}

output "cluster_primary_security_group_id" {
  description = "EKS-created cluster primary security group ID."
  value       = module.eks.cluster_primary_security_group_id
}

output "cluster_security_group_id" {
  description = "EKS module-created cluster security group ID."
  value       = module.eks.cluster_security_group_id
}

output "node_security_group_id" {
  description = "EKS module node security group ID (also tagged for Karpenter discovery)."
  value       = module.eks.node_security_group_id
}

output "cloudwatch_log_group_name" {
  description = "KMS-encrypted EKS control-plane CloudWatch Logs group."
  value       = module.eks.cloudwatch_log_group_name
}

output "created_interface_endpoint_ids" {
  description = "Map of additional interface endpoint service names to endpoint IDs created by this stack."
  value       = { for service, endpoint in aws_vpc_endpoint.extra : service => endpoint.id }
}

output "karpenter_controller_role_arn" {
  description = "Karpenter controller IAM role ARN (assumed via EKS Pod Identity)."
  value       = module.karpenter.iam_role_arn
}

output "karpenter_interruption_queue_name" {
  description = "Karpenter SQS interruption queue name."
  value       = module.karpenter.queue_name
}

output "karpenter_node_iam_role_arn" {
  description = "Karpenter node IAM role ARN."
  value       = module.karpenter.node_iam_role_arn
}

output "karpenter_node_iam_role_name" {
  description = "Karpenter node IAM role name."
  value       = module.karpenter.node_iam_role_name
}

output "aws_load_balancer_controller_role_arn" {
  description = "AWS Load Balancer Controller IAM role ARN for the kube-system/aws-load-balancer-controller Pod Identity association."
  value       = aws_iam_role.aws_load_balancer_controller.arn
}

output "cilium_operator_role_arn" {
  description = "Cilium operator IAM role ARN for the kube-system/cilium-operator Pod Identity association."
  value       = aws_iam_role.cilium_operator.arn
}

output "cilium_pod_cidr_block" {
  description = "Secondary VPC CIDR block used for Cilium ENI pod addresses."
  value       = aws_vpc_ipv4_cidr_block_association.cilium_pods.cidr_block
}

output "cilium_pod_subnet_ids" {
  description = "Map of Availability Zone to Cilium ENI pod subnet ID."
  value       = { for az, subnet in aws_subnet.cilium_pods : az => subnet.id }
}

output "egress_mode" {
  description = "Selected EKS node egress mode: nat or mirror."
  value       = var.egress_mode
}

output "nat_gateway_id" {
  description = "NAT Gateway ID when egress_mode = \"nat\"; null otherwise."
  value       = var.egress_mode == "nat" ? aws_nat_gateway.main[0].id : null
}

output "mirror_image_prefixes" {
  description = "Map of ECR pull-through cache prefix to the ECR image prefix used by nodes when egress_mode = \"mirror\"."
  value = {
    for prefix, rule in aws_ecr_pull_through_cache_rule.mirror :
    prefix => "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com/${rule.ecr_repository_prefix}"
  }
}

output "external_secrets_role_arn" {
  description = "External Secrets Operator IAM role ARN for the external-secrets/external-secrets Pod Identity association."
  value       = aws_iam_role.external_secrets.arn
}

output "rds_endpoint" {
  description = "Private RDS PostgreSQL endpoint (host:port)."
  value       = aws_db_instance.postgres.endpoint
}

output "rds_port" {
  description = "RDS PostgreSQL port."
  value       = aws_db_instance.postgres.port
}

output "database_url_secret_arn" {
  description = "Secrets Manager ARN holding GATEWAY_DATABASE_URL."
  value       = aws_secretsmanager_secret.database_url.arn
}

output "jwt_private_key_secret_arn" {
  description = "Secrets Manager ARN holding GATEWAY_JWT_PRIVATE_KEY."
  value       = aws_secretsmanager_secret.jwt_private_key.arn
}

output "trace_kek_secret_arn" {
  description = "Secrets Manager ARN holding GATEWAY_TRACE_KEK."
  value       = aws_secretsmanager_secret.trace_kek.arn
}

output "approvers_secret_arn" {
  description = "Secrets Manager ARN holding GATEWAY_APPROVERS."
  value       = aws_secretsmanager_secret.approvers.arn
}

output "gateway_approver_password" {
  description = "Password of the gateway approver platform-admin. The cluster only gets its bcrypt hash."
  value       = random_password.gateway_approver.result
  sensitive   = true
}

output "grafana_admin_secret_arn" {
  description = "Secrets Manager ARN holding the Grafana local admin credential JSON consumed by External Secrets Operator."
  value       = aws_secretsmanager_secret.grafana_admin.arn
}
