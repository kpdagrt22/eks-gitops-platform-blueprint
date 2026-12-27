module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"
  #checkov:skip=CKV_TF_1:Official Terraform Registry module pinned to exact immutable release 21.30.2; registry version pinning is the supported supply-chain mechanism for this module.

  name               = local.name
  kubernetes_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  endpoint_private_access      = true
  endpoint_public_access       = var.cluster_endpoint_public_access
  endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true
  enable_irsa                              = false
  deletion_protection                      = var.cluster_deletion_protection

  # Use the Project 1 platform CMK instead of creating another KMS key.
  create_kms_key = false
  encryption_config = {
    provider_key_arn = var.kms_key_arn
    resources        = ["secrets"]
  }
  attach_encryption_policy = true

  create_cloudwatch_log_group            = true
  cloudwatch_log_group_retention_in_days = var.cluster_log_retention_days
  cloudwatch_log_group_kms_key_id        = var.kms_key_arn
  enabled_log_types                      = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

  addons = merge(
    {
      "eks-pod-identity-agent" = {
        before_compute = true
        most_recent    = true
      }
      "coredns" = {
        most_recent = true
      }
    },
    # Temporary bootstrap CNI/kube-proxy add-ons. They are kept while Argo CD
    # bootstraps Cilium; after Cilium overlay networking and kube-proxy
    # replacement are healthy, set both variables to false and re-apply to
    # complete the CNI migration described in ADR-002.
    var.enable_bootstrap_vpc_cni ? {
      "vpc-cni" = {
        before_compute = true
        most_recent    = true
      }
    } : {},
    var.enable_bootstrap_kube_proxy ? {
      "kube-proxy" = {
        most_recent = true
      }
    } : {},
  )

  # Minimal bootstrap node group for CoreDNS, the Pod Identity agent, Argo CD,
  # Cilium, and Karpenter itself. Karpenter manages workload capacity from PR #2.
  eks_managed_node_groups = {
    bootstrap = {
      name           = "${local.name}-bootstrap"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.bootstrap_node_instance_types
      capacity_type  = "ON_DEMAND"

      # The module's default IAM role name prefix exceeds IAM's 38-character
      # name_prefix limit with the eks-gitops-dev cluster name.
      iam_role_name            = "${local.name}-bootstrap-node"
      iam_role_use_name_prefix = false

      min_size     = 1
      max_size     = 2
      desired_size = 1

      subnet_ids = var.private_subnet_ids
      labels     = { "platform-role" = "bootstrap" }

      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
        instance_metadata_tags      = "disabled"
      }

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 20
            volume_type           = "gp3"
            encrypted             = true
            kms_key_id            = var.kms_key_arn
            delete_on_termination = true
          }
        }
      }

      update_config = {
        max_unavailable = 1
      }

      tags = merge(local.tags, { Name = "${local.name}-bootstrap" })
    }
  }

  node_security_group_tags = {
    "karpenter.sh/discovery" = local.name
  }

  tags = merge(local.tags, { Name = local.name })
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"
  #checkov:skip=CKV_TF_1:Official Terraform Registry submodule pinned to exact immutable release 21.30.2, matching the parent EKS module.

  cluster_name = module.eks.cluster_name
  region       = local.region

  create_pod_identity_association        = true
  namespace                              = "kube-system"
  service_account                        = "karpenter"
  iam_role_source_arn_condition          = true
  node_iam_role_name                     = "${local.name}-karpenter-node"
  node_iam_role_use_name_prefix          = false
  node_iam_role_source_account_condition = true

  enable_spot_termination                 = true
  queue_name                              = "${local.name}-karpenter"
  queue_managed_sse_enabled               = false
  queue_kms_master_key_id                 = var.kms_key_arn
  queue_kms_data_key_reuse_period_seconds = 300

  iam_policy_statements = [
    {
      sid       = "AllowKmsForInterruptionQueue"
      effect    = "Allow"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.kms_key_arn]
      condition = [
        {
          test     = "StringEquals"
          variable = "kms:ViaService"
          values   = ["sqs.${local.region}.amazonaws.com"]
        }
      ]
    },
    {
      sid       = "AllowKmsForNodeEbsVolumes"
      effect    = "Allow"
      actions   = ["kms:CreateGrant", "kms:GenerateDataKeyWithoutPlaintext", "kms:DescribeKey"]
      resources = [var.kms_key_arn]
      condition = [
        {
          test     = "StringEquals"
          variable = "kms:ViaService"
          values   = ["ec2.${local.region}.amazonaws.com"]
        }
      ]
    }
  ]

  tags = merge(local.tags, { Name = "${local.name}-karpenter" })
}
