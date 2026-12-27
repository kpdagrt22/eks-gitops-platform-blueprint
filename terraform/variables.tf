variable "aws_region" {
  description = "AWS Region for the EKS platform stack (must match Project 1)."
  type        = string
  default     = "ap-south-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a valid AWS Region code, such as ap-south-1."
  }
}

variable "environment" {
  description = "Environment label used for resource names and default tags."
  type        = string
  default     = "dev"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,18}[a-z0-9]$", var.environment))
    error_message = "environment must be 2-20 lowercase letters, digits, or hyphens, and begin and end with a letter or digit."
  }
}

variable "name_prefix" {
  description = "Short lowercase prefix for EKS platform resources."
  type        = string
  default     = "eks-gitops"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,18}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 2-20 lowercase letters, digits, or hyphens, and begin and end with a letter or digit."
  }
}

# ---------------------------------------------------------------------------
# Project 1 landing-zone inputs
# ---------------------------------------------------------------------------

variable "vpc_id" {
  description = "Project 1 output vpc_id."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "vpc_id must be a valid VPC ID."
  }
}

variable "vpc_cidr_block" {
  description = "Project 1 output vpc_cidr_block (used for private interface-endpoint ingress and network documentation)."
  type        = string

  validation {
    condition     = can(cidrhost(var.vpc_cidr_block, 0))
    error_message = "vpc_cidr_block must be a valid IPv4 CIDR block."
  }
}

variable "public_subnet_ids" {
  description = "Project 1 output public_subnet_ids (tagged for internet-facing load balancer discovery)."
  type        = list(string)

  validation {
    condition     = length(var.public_subnet_ids) >= 2 && alltrue([for id in var.public_subnet_ids : can(regex("^subnet-[0-9a-f]+$", id))])
    error_message = "public_subnet_ids must contain at least two valid subnet IDs in two Availability Zones."
  }
}

variable "private_subnet_ids" {
  description = "Project 1 output private_subnet_ids (used for EKS control plane ENIs, bootstrap nodes, RDS, and Karpenter nodes)."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2 && alltrue([for id in var.private_subnet_ids : can(regex("^subnet-[0-9a-f]+$", id))])
    error_message = "private_subnet_ids must contain at least two valid subnet IDs in two Availability Zones."
  }
}

variable "kms_key_arn" {
  description = "Project 1 output kms_key_arn (platform CMK used for EKS Secrets envelope encryption, control-plane logs, RDS, Secrets Manager, SQS, and EBS)."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-zA-Z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/.+$", var.kms_key_arn))
    error_message = "kms_key_arn must be a valid KMS key ARN."
  }
}

variable "interface_endpoint_ids" {
  description = "Project 1 output interface_endpoint_ids. Must contain the existing sts, ecr.api, and ecr.dkr interface endpoints."
  type        = map(string)

  validation {
    condition = alltrue([
      for service in ["sts", "ecr.api", "ecr.dkr"] : contains(keys(var.interface_endpoint_ids), service)
      ]) && alltrue([
      for id in values(var.interface_endpoint_ids) : can(regex("^vpce-[0-9a-f]+$", id))
    ])
    error_message = "interface_endpoint_ids must map sts, ecr.api, and ecr.dkr (plus any other existing services) to valid VPC endpoint IDs."
  }
}

variable "create_missing_interface_endpoints" {
  description = "Create the additional interface endpoints required by private EKS/Karpenter/controller workloads when absent from Project 1."
  type        = bool
  default     = true
}

variable "additional_interface_endpoints" {
  description = "AWS service names (without the com.amazonaws.<region>. prefix) to create when missing from interface_endpoint_ids."
  type        = list(string)
  default     = ["eks", "ec2", "elasticloadbalancing", "logs", "secretsmanager", "kms", "sqs", "eks-auth", "autoscaling"]

  validation {
    condition     = length(var.additional_interface_endpoints) > 0 && alltrue([for service in var.additional_interface_endpoints : can(regex("^[a-z0-9.-]+$", service))])
    error_message = "additional_interface_endpoints must contain valid AWS endpoint service names."
  }
}

# ---------------------------------------------------------------------------
# EKS cluster
# ---------------------------------------------------------------------------

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Locked default 1.36 (Cilium 1.20.6 e2e-tested matrix + Karpenter 1.15.x); 1.37 is allowed only after Cilium compatibility validation."
  type        = string
  default     = "1.36"

  validation {
    condition     = contains(["1.36", "1.37"], var.kubernetes_version)
    error_message = "kubernetes_version must be 1.36 (approved baseline) or 1.37 (after Cilium e2e compatibility is confirmed)."
  }
}

variable "cluster_endpoint_public_access" {
  description = "Enable the EKS public API endpoint restricted to cluster_endpoint_public_access_cidrs. Set false for a private-only endpoint."
  type        = bool
  default     = true
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "Operator CIDR allowlist for the EKS public API endpoint. Must be non-empty and must not contain 0.0.0.0/0 or ::/0 when public access is enabled."
  type        = list(string)
  default     = []

  validation {
    condition = !var.cluster_endpoint_public_access || (
      length(var.cluster_endpoint_public_access_cidrs) > 0 &&
      alltrue([for cidr in var.cluster_endpoint_public_access_cidrs : can(cidrhost(cidr, 0))]) &&
      alltrue([for cidr in var.cluster_endpoint_public_access_cidrs : cidr != "0.0.0.0/0" && cidr != "::/0"])
    )
    error_message = "cluster_endpoint_public_access_cidrs must contain at least one operator CIDR and must never allow 0.0.0.0/0 or ::/0 when public access is enabled."
  }
}

variable "cluster_deletion_protection" {
  description = "Enable EKS cluster deletion protection (secure default; set false for disposable lab teardown)."
  type        = bool
  default     = true
}

variable "cluster_log_retention_days" {
  description = "Retention in days for the KMS-encrypted EKS control-plane CloudWatch Logs group."
  type        = number
  default     = 365

  validation {
    condition     = contains([365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.cluster_log_retention_days)
    error_message = "cluster_log_retention_days must be at least 365 and a CloudWatch Logs-supported retention value."
  }
}

variable "bootstrap_node_instance_types" {
  description = "Instance types for the minimal EKS-managed bootstrap node group."
  type        = list(string)
  default     = ["t3.medium"]

  validation {
    condition     = length(var.bootstrap_node_instance_types) > 0
    error_message = "bootstrap_node_instance_types must contain at least one instance type."
  }
}

variable "enable_bootstrap_vpc_cni" {
  description = "Temporarily install the EKS-managed VPC CNI add-on while Argo CD bootstraps Cilium overlay networking. Set false after Cilium is healthy to complete the CNI migration described in ADR-002."
  type        = bool
  default     = true
}

variable "enable_bootstrap_kube_proxy" {
  description = "Temporarily install the EKS-managed kube-proxy add-on while Argo CD bootstraps Cilium kube-proxy replacement. Set false after Cilium is healthy to complete the migration described in ADR-002."
  type        = bool
  default     = true
}

variable "cilium_pod_cidr_block" {
  description = "Secondary IPv4 CIDR block added to the Project 1 VPC for Cilium ENI pod addresses. Must be /19 or larger so two /20 pod subnets fit, and must not overlap the VPC or any other attached network."
  type        = string
  default     = "10.21.0.0/16"

  validation {
    condition     = can(cidrhost(var.cilium_pod_cidr_block, 0)) && try(tonumber(split("/", var.cilium_pod_cidr_block)[1]), 99) <= 19
    error_message = "cilium_pod_cidr_block must be a valid IPv4 CIDR block of /19 or larger (for example, 10.21.0.0/16)."
  }
}

variable "egress_mode" {
  description = "How private nodes reach public images and Git: \"nat\" creates one NAT Gateway and routes nat_allowed_cidrs through it; \"mirror\" leaves no internet route and creates ECR pull-through cache rules for mirror_registries."
  type        = string
  default     = "mirror"

  validation {
    condition     = contains(["nat", "mirror"], var.egress_mode)
    error_message = "egress_mode must be \"nat\" or \"mirror\"."
  }
}

variable "nat_allowed_cidrs" {
  description = "IPv4 CIDRs routed from the private route tables to the NAT Gateway when egress_mode = \"nat\". Use 0.0.0.0/0 for the first install so GitHub and public registries work, or narrow it to destinations you control."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition     = length(var.nat_allowed_cidrs) > 0 && alltrue([for cidr in var.nat_allowed_cidrs : can(cidrhost(cidr, 0))])
    error_message = "nat_allowed_cidrs must contain at least one valid IPv4 CIDR block."
  }
}

variable "mirror_registries" {
  description = "ECR pull-through cache rules created when egress_mode = \"mirror\": map of ECR repository prefix to upstream registry settings. Docker Hub and GHCR need a Secrets Manager credential_arn; public ECR, registry.k8s.io and Quay do not. Kyverno's reg.kyverno.io is not a supported ECR upstream."
  type = map(object({
    upstream_registry_url = string
    credential_arn        = optional(string)
  }))
  default = {
    "kubernetes" = { upstream_registry_url = "registry.k8s.io" }
    "public-ecr" = { upstream_registry_url = "public.ecr.aws" }
    "quay"       = { upstream_registry_url = "quay.io" }
  }

  validation {
    condition = length(var.mirror_registries) > 0 && alltrue([
      for prefix, registry in var.mirror_registries :
      can(regex("^[a-z0-9][a-z0-9-]{0,19}$", prefix)) &&
      can(regex("^[a-z0-9][a-z0-9.-]*$", registry.upstream_registry_url)) &&
      (registry.credential_arn == null || can(regex("^arn:aws[a-zA-Z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", registry.credential_arn)))
    ])
    error_message = "mirror_registries must map lowercase repository prefixes (letters, digits, hyphens; up to 20 characters) to upstream_registry_url and an optional valid Secrets Manager credential_arn."
  }
}

# ---------------------------------------------------------------------------
# Gateway RDS PostgreSQL 16 + Secrets Manager
# ---------------------------------------------------------------------------

variable "db_engine_version" {
  description = "RDS PostgreSQL 16 engine version (major version or full version)."
  type        = string
  default     = "16"

  validation {
    condition     = can(regex("^16(\\.[0-9]+)?$", var.db_engine_version))
    error_message = "db_engine_version must select PostgreSQL 16."
  }
}

variable "db_instance_class" {
  description = "RDS PostgreSQL instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_name" {
  description = "Application database name for the gateway."
  type        = string
  default     = "gateway"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.db_name))
    error_message = "db_name must begin with a lowercase letter and contain only lowercase letters, digits, or underscores."
  }
}

variable "db_username" {
  description = "RDS master username for the gateway."
  type        = string
  default     = "gateway_app"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.db_username))
    error_message = "db_username must begin with a lowercase letter and contain only lowercase letters, digits, or underscores."
  }
}

variable "db_allocated_storage" {
  description = "Initial RDS storage in GiB."
  type        = number
  default     = 20
}

variable "db_max_allocated_storage" {
  description = "Maximum RDS autoscaling storage in GiB (0 disables storage autoscaling)."
  type        = number
  default     = 100

  validation {
    condition     = var.db_max_allocated_storage == 0 || var.db_max_allocated_storage >= var.db_allocated_storage
    error_message = "db_max_allocated_storage must be 0 or at least db_allocated_storage."
  }
}

variable "db_backup_retention_period" {
  description = "Automated RDS backup retention in days."
  type        = number
  default     = 7

  validation {
    condition     = var.db_backup_retention_period >= 1 && var.db_backup_retention_period <= 35
    error_message = "db_backup_retention_period must be between 1 and 35 days."
  }
}

variable "db_multi_az" {
  description = "Enable RDS Multi-AZ (secure default true; lab terraform.tfvars.example overrides false to reduce cost)."
  type        = bool
  default     = true
}

variable "db_deletion_protection" {
  description = "Enable RDS deletion protection (secure default true; lab terraform.tfvars.example overrides false for teardown)."
  type        = bool
  default     = true
}

variable "db_skip_final_snapshot" {
  description = "Skip the final RDS snapshot during destroy (secure default false; lab terraform.tfvars.example overrides true)."
  type        = bool
  default     = false
}

variable "db_apply_immediately" {
  description = "Apply RDS modifications immediately rather than during the maintenance window."
  type        = bool
  default     = false
}

variable "gateway_approver_agents" {
  description = "Agents that the generated gateway approver may approve. Each one must exist in the gateway policy, or the gateway does not start."
  type        = list(string)
  default     = ["support-triage"]

  validation {
    condition     = length(var.gateway_approver_agents) > 0
    error_message = "gateway_approver_agents must name at least one agent."
  }
}

variable "mcp_server_approver_agents" {
  description = "Agents of the servers in mcp-servers/ that the same approver may approve."
  type        = list(string)
  default     = ["platform-helper"]

  validation {
    condition     = length(var.mcp_server_approver_agents) > 0
    error_message = "mcp_server_approver_agents must name at least one agent."
  }
}

variable "secret_recovery_window_in_days" {
  description = "Secrets Manager recovery window. 0 forces immediate deletion for clean lab teardown; 7-30 for shared or production environments."
  type        = number
  default     = 7

  validation {
    condition     = var.secret_recovery_window_in_days == 0 || (var.secret_recovery_window_in_days >= 7 && var.secret_recovery_window_in_days <= 30)
    error_message = "secret_recovery_window_in_days must be 0 or between 7 and 30."
  }
}
