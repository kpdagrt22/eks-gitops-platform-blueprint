data "aws_iam_policy_document" "rds_monitoring_assume_role" {
  statement {
    sid     = "RdsMonitoringAssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name                 = "${local.name}-rds-monitoring"
  description          = "RDS enhanced monitoring role scoped to publishing metric streams to CloudWatch Logs."
  assume_role_policy   = data.aws_iam_policy_document.rds_monitoring_assume_role.json
  max_session_duration = 3600

  tags = merge(local.tags, { Name = "${local.name}-rds-monitoring" })
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# ---------------------------------------------------------------------------
# EKS Pod Identity roles for Mega-PR #2 controllers
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "pod_identity_assume_role" {
  statement {
    sid     = "EksPodIdentityAssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [module.eks.cluster_arn]
    }
  }
}

resource "aws_iam_role" "aws_load_balancer_controller" {
  name                 = "${local.name}-aws-lbc"
  description          = "AWS Load Balancer Controller role assumed via EKS Pod Identity in kube-system."
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume_role.json
  max_session_duration = 3600

  tags = merge(local.tags, { Name = "${local.name}-aws-lbc" })
}

resource "aws_iam_policy" "aws_load_balancer_controller" {
  name        = "${local.name}-aws-lbc"
  description = "AWS Load Balancer Controller permissions pinned to upstream policy v3.8.0."
  policy      = file("${path.module}/policies/aws-load-balancer-controller-iam-policy.json")

  tags = merge(local.tags, { Name = "${local.name}-aws-lbc" })
}

resource "aws_iam_role_policy_attachment" "aws_load_balancer_controller" {
  role       = aws_iam_role.aws_load_balancer_controller.name
  policy_arn = aws_iam_policy.aws_load_balancer_controller.arn
}

resource "aws_eks_pod_identity_association" "aws_load_balancer_controller" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.aws_load_balancer_controller.arn

  tags = merge(local.tags, { Name = "${local.name}-aws-lbc" })
}

data "aws_iam_policy_document" "external_secrets" {
  statement {
    sid    = "ReadGatewayAndGrafanaAdminSecretsOnly"
    effect = "Allow"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
    ]
    resources = [
      aws_secretsmanager_secret.database_url.arn,
      aws_secretsmanager_secret.jwt_private_key.arn,
      aws_secretsmanager_secret.trace_kek.arn,
      aws_secretsmanager_secret.approvers.arn,
      aws_secretsmanager_secret.grafana_admin.arn,
      # For the servers in mcp-servers/. The platform chart only asks for the ones of each server.
      "arn:${local.partition}:secretsmanager:${local.region}:${local.account_id}:secret:${local.name}/mcp-servers/*",
    ]
  }

  statement {
    sid       = "DecryptGatewayAndGrafanaSecretsViaSecretsManagerOnly"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${local.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "external_secrets" {
  name                 = "${local.name}-external-secrets"
  description          = "External Secrets Operator role assumed via EKS Pod Identity, scoped to the secrets of the gateways, the MCP servers and Grafana."
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume_role.json
  max_session_duration = 3600

  tags = merge(local.tags, { Name = "${local.name}-external-secrets" })
}

resource "aws_iam_policy" "external_secrets" {
  name        = "${local.name}-external-secrets"
  description = "Read the gateway secrets and Grafana admin credential and decrypt only through Secrets Manager."
  policy      = data.aws_iam_policy_document.external_secrets.json

  tags = merge(local.tags, { Name = "${local.name}-external-secrets" })
}

resource "aws_iam_role_policy_attachment" "external_secrets" {
  role       = aws_iam_role.external_secrets.name
  policy_arn = aws_iam_policy.external_secrets.arn
}

resource "aws_eks_pod_identity_association" "external_secrets" {
  cluster_name    = module.eks.cluster_name
  namespace       = "external-secrets"
  service_account = "external-secrets"
  role_arn        = aws_iam_role.external_secrets.arn

  tags = merge(local.tags, { Name = "${local.name}-external-secrets" })
}

# Cilium's ENI IPAM mode makes pod IPs VPC-routable. Only the operator talks
# to EC2; the agent receives addresses through CiliumNode status. The EC2
# actions follow the Cilium ENI required-privileges list.
data "aws_iam_policy_document" "cilium_operator" {
  statement {
    sid     = "CreateNetworkInterfacesForCiliumPodSubnets"
    effect  = "Allow"
    actions = ["ec2:CreateNetworkInterface"]
    resources = concat([
      for subnet in aws_subnet.cilium_pods : "arn:${local.partition}:ec2:${local.region}:${local.account_id}:subnet/${subnet.id}"
      ], [
      "arn:${local.partition}:ec2:${local.region}:${local.account_id}:network-interface/*",
      "arn:${local.partition}:ec2:${local.region}:${local.account_id}:security-group/${module.eks.node_security_group_id}",
      "arn:${local.partition}:ec2:${local.region}:${local.account_id}:security-group/${module.eks.cluster_primary_security_group_id}",
    ])
  }

  statement {
    sid    = "ManageCreatedNetworkInterfacesForPodIPs"
    effect = "Allow"

    actions = [
      "ec2:AssignPrivateIpAddresses",
      "ec2:AttachNetworkInterface",
      "ec2:CreateTags",
      "ec2:DeleteNetworkInterface",
      "ec2:ModifyNetworkInterfaceAttribute",
    ]

    resources = [
      "arn:${local.partition}:ec2:${local.region}:${local.account_id}:network-interface/*",
      "arn:${local.partition}:ec2:${local.region}:${local.account_id}:instance/*",
    ]
  }

  statement {
    sid    = "DescribeNetworkingForPodIPs"
    effect = "Allow"

    actions = [
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeRouteTables",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeTags",
      "ec2:DescribeVpcs",
    ]

    resources = ["*"]
  }
}

resource "aws_iam_role" "cilium_operator" {
  name                 = "${local.name}-cilium-operator"
  description          = "Cilium operator role assumed via EKS Pod Identity in kube-system to allocate VPC pod addresses."
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume_role.json
  max_session_duration = 3600

  tags = merge(local.tags, { Name = "${local.name}-cilium-operator" })
}

resource "aws_iam_policy" "cilium_operator" {
  name        = "${local.name}-cilium-operator"
  description = "Create and attach ENIs for Cilium ENI IPAM, and describe the VPC networking used to select pod subnets."
  policy      = data.aws_iam_policy_document.cilium_operator.json

  tags = merge(local.tags, { Name = "${local.name}-cilium-operator" })
}

resource "aws_iam_role_policy_attachment" "cilium_operator" {
  role       = aws_iam_role.cilium_operator.name
  policy_arn = aws_iam_policy.cilium_operator.arn
}

resource "aws_eks_pod_identity_association" "cilium_operator" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "cilium-operator"
  role_arn        = aws_iam_role.cilium_operator.arn

  tags = merge(local.tags, { Name = "${local.name}-cilium-operator" })
}
