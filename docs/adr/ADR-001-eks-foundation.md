# ADR-001: EKS Foundation, Networking, Secrets, and Data Ownership

- **Status:** Accepted
- **Date:** 2026-12-21
- **Scope:** Mega-PR #1 (`terraform/`, CI foundation)
- **Related:** [Project 1 landing zone](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf), [Project 2 MCP OAuth 2.1 gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway)

## Context

Project 3 builds an EKS GitOps platform blueprint for the CKA and Terraform Associate portfolio. It must consume Project 1's existing landing-zone outputs without modifying Project 1, and it must be ready to host the Project 2 gateway in Mega-PR #3. The foundation needs pinned, reproducible versions; private networking; KMS-backed Kubernetes Secrets; workload identity without static AWS credentials; an interruptible node lifecycle for Karpenter; and a private PostgreSQL 16 database for the gateway.

Project 1 provides a NAT-less VPC (`10.20.0.0/16`) across two Availability Zones (`ap-south-1a`, `ap-south-1b`): two public `/24` subnets and two private `/24` subnets with no default internet route. Its only interface endpoints are `sts`, `ecr.api`, and `ecr.dkr` (plus an S3 gateway endpoint). Its platform CMK is exported as `kms_key_arn` and delegates key administration to the account root, allowing same-account IAM policies to use it. Projects 1 and 2 also established a repo-local git identity and public-repository protections that this repository mirrors.

## Decisions

### 1. Use `terraform-aws-modules/eks/aws` 21.30.2 instead of hand-written native resources

The stack pins the official Terraform Registry module at exact version `21.30.2` for both the EKS cluster and its `//modules/karpenter` submodule.

**Why:** The module encodes mature EKS access-entry, add-on, managed-node-group, log-group, and encryption-policy behavior and includes the maintained Karpenter IAM/SQS/EventBridge/node-role wiring. Exact version pinning plus `.terraform.lock.hcl` gives reproducible provider and module behavior while keeping the root configuration small enough to audit.

**Tradeoff:** A module adds a third-party supply-chain dependency and some indirection versus native `aws_eks_cluster`/`aws_eks_node_group` resources. Native resources would allow full control, but would require reimplementing access entries, add-on conflict handling, Karpenter interruption rules, and node-role policies in this repository. The module's registry version pin is an acceptable, narrower risk than unmaintained hand-written wiring. Checkov's `CKV_TF_1` registry-module advisory is skipped inline on the two module blocks with that rationale.

**Alternatives rejected:** Native AWS provider resources (more code and maintenance); `terraform-aws-modules/eks/aws` unpinned or `~>` (less reproducible); community forks (less review and support).

### 2. Pin Kubernetes 1.36 and document the 1.37 upgrade path

The default `kubernetes_version` is `1.36`; the variable accepts `1.37` only for a deliberate future upgrade.

**Evidence (2026-12-21, `aws eks describe-cluster-versions --region ap-south-1`):**

- `1.37` — patch `1.37.1`, default version, `STANDARD_SUPPORT` through `2027-12-01`.
- `1.36` — patch `1.36.5`, `STANDARD_SUPPORT` through `2027-08-02`.
- `1.35` — patch `1.35.9`, `STANDARD_SUPPORT` through `2027-03-27`.

**Why choose 1.36 for the baseline:** Cilium `1.20.6` documents Kubernetes `1.33–1.36` in its compatibility matrix as its e2e-tested set. Karpenter `1.15.5` supports Kubernetes `1.36` (and `1.37` via `1.15.x`). Keeping the cluster at `1.36` means the CNI and autoscaler choices for Mega-PR #2 are inside documented compatibility bounds. The small lag from the AWS default (`1.37`) is worth avoiding an untested CNI combination in a portfolio baseline that claims operational rigor.

**Upgrade path to 1.37:**

1. Confirm Cilium documentation or release notes add 1.37 to the e2e-tested matrix, or validate a Cilium `1.20.6`/successor upgrade in the lab.
2. Review EKS add-on versions and Pod Identity compatibility (`eks-pod-identity-agent`, CoreDNS, VPC CNI if still present, kube-proxy until Cilium replacement).
3. Change `kubernetes_version` to `"1.37"` and apply only after a reviewed plan. EKS upgrades the control plane first.
4. Keep the minimal managed bootstrap node group and Karpenter NodePools rolling to the new AMI or replace nodes through Karpenter drift. Do not treat node replacement as an in-place OS upgrade; use PDBs and surge capacity.

### 3. Keep private networking, add missing endpoints, and plan Cilium overlay IPAM

- The EKS control plane always has private endpoint access enabled and is placed in the Project 1 private subnets. Public endpoint access remains enabled by default only with a mandatory non-empty operator CIDR allowlist; `0.0.0.0/0` and `::/0` are rejected by variable validation. Setting `cluster_endpoint_public_access = false` makes the endpoint private-only.
- The root module deduplicates Project 1 `interface_endpoint_ids` against additional services and creates only missing endpoints: `eks`, `ec2`, `elasticloadbalancing`, `logs`, `secretsmanager`, `kms`, `sqs`, `eks-auth`, and `autoscaling`. Project 1's existing `sts`, `ecr.api`, `ecr.dkr`, and S3 Gateway endpoint remain the shared source for those services. The additional interface endpoints use a dedicated security group that allows HTTPS (443) only from the Project 1 VPC CIDR.
- Project 1 subnets are untagged, so the stack adds discovery tags with `aws_ec2_tag`: `kubernetes.io/role/elb`, `kubernetes.io/role/internal-elb`, and `kubernetes.io/cluster/eks-gitops-dev = shared` (cluster name is derived from prefix/environment).
- Project 1's two private `/24` subnets provide roughly 502 usable VPC addresses. Mega-PR #2 installs Cilium `1.20.6` with kube-proxy replacement and overlay/tunnel IPAM so pod addresses do not consume VPC addresses. The bootstrap node group initially uses EKS-managed VPC CNI to bring nodes up; PR #2 migrates pod networking to Cilium and removes kube-proxy/VPC CNI as the active CNI once validated.

**Why:** There is no NAT Gateway or private internet route in Project 1, so every AWS API dependency must use an interface endpoint or the S3 gateway. The additions cover EKS, EC2/Karpenter, ELB, CloudWatch Logs, EKS Pod Identity (`eks-auth`), Secrets Manager, KMS, SQS interruption events, and EC2 Auto Scaling where needed.

### 4. Reuse the Project 1 CMK for Kubernetes Secrets envelope encryption

`create_kms_key = false` and `encryption_config = { provider_key_arn = var.kms_key_arn, resources = ["secrets"] }` configure EKS envelope encryption for Kubernetes Secrets using Project 1's platform key. The module's cluster encryption policy allows the EKS cluster role to use that key. The same key encrypts the EKS control-plane CloudWatch log group, RDS storage, Performance Insights, Secrets Manager secrets, Karpenter's SQS interruption queue, and bootstrap EBS volumes.

**Why:** It preserves one centrally managed, rotating CMK consistent with the Project 1 security model and avoids orphaned or duplicated keys. No KMS key policy is mutated by Project 3. The applying principal needs KMS permissions delegated by the existing account-root policy; the Karpenter controller policy is explicitly granted `kms:Decrypt`/`kms:GenerateDataKey` only via SQS, and the External Secrets Operator role only via Secrets Manager.

### 5. Prefer EKS Pod Identity over IRSA and prepare controller roles now

`authentication_mode = "API"`, `enable_irsa = false`, and the `eks-pod-identity-agent` add-on are configured. No OIDC provider or long-lived AWS credentials are created.

Roles prepared in this PR:

- **Karpenter controller + node role:** created by `modules/karpenter` 21.30.2 with a Pod Identity association (`kube-system/karpenter`), source-account/source-ARN trust conditions, SQS interruption queue and EventBridge rules.
- **AWS Load Balancer Controller:** `kube-system/aws-load-balancer-controller` association and role with the policy pinned from upstream `aws-load-balancer-controller` `v3.8.0` (`terraform/policies/aws-load-balancer-controller-iam-policy.json`).
- **External Secrets Operator:** `external-secrets/external-secrets` association and role restricted to `secretsmanager:GetSecretValue`/`DescribeSecret` on the three gateway secret ARNs and `kms:Decrypt` on the platform key with `kms:ViaService = secretsmanager.<region>.amazonaws.com`.

**Why Pod Identity:** It removes the OIDC provider and per-service-account trust-policy sprawl of IRSA, and credentials are injected by the EKS Pod Identity Agent without static secrets. IRSA remains a fallback if a controller or cross-account pattern requires OIDC federation.

### 6. Project 3 owns a private RDS PostgreSQL 16 instance for the gateway

The stack creates a private RDS PostgreSQL 16 instance in the Project 1 private subnets with:

- KMS storage encryption and Performance Insights using `kms_key_arn`, encrypted automated backups (7 days), storage autoscaling up to 100 GiB, enhanced monitoring, IAM database authentication, CloudWatch `postgresql`/`upgrade` exports, and `copy_tags_to_snapshot`.
- A `postgres16` parameter group enforcing `rds.force_ssl = 1`.
- A dedicated security group allowing TCP 5432 only from the EKS node security group.
- Secure defaults (`db_multi_az = true`, `db_deletion_protection = true`, `db_skip_final_snapshot = false`, `secret_recovery_window_in_days = 7`, `cluster_deletion_protection = true`) with explicit disposable-lab overrides in `terraform.tfvars.example`.

**Secrets:** A 32-character alphanumeric `random_password.db` (`special = false`, URL-safe) supplies the master password. `random_id` 32-byte values provide the unpadded base64url Ed25519 seed and trace KEK. The three values are written to KMS-encrypted Secrets Manager secrets:

- `<name>/gateway/database-url` — `postgres://<user>:<password>@<rds-endpoint>/<db>?sslmode=require`
- `<name>/gateway/jwt-private-key` — `GATEWAY_JWT_PRIVATE_KEY`
- `<name>/gateway/trace-kek` — `GATEWAY_TRACE_KEK`

The gateway's embedded migrations run at process startup with a migration lock (Project 2 behavior); no separate migration job is required. Mega-PR #3's ExternalSecret will project these into the gateway's three required environment variables; no secret values or plaintext Kubernetes Secret manifests belong in Git.

**Why Project 3 owns RDS:** It keeps the EKS platform stack self-contained, allows independent teardown, and avoids modifying the Project 2 ECS security group. The cost is a separate lab RDS instance, controlled by the teardown toggles.

## Consequences and Follow-ups

- **No `terraform apply` in CI.** CI performs static checks only: `terraform fmt -check`, `init -backend=false`, `validate`, TFLint, Checkov for Terraform and Kubernetes frameworks, Helm lint/template + kubeconform when charts/manifests exist, yamllint, actionlint, and Gitleaks. Live applies are an operator action with reviewed plans and short-lived credentials.
- **Apply prerequisites:** an operator principal with permissions for EKS, EC2/VPC endpoints and subnet tags, IAM, KMS grants, RDS, Secrets Manager, and CloudWatch Logs; real Project 1 outputs and an operator CIDR in `terraform.tfvars`.
- **Mega-PR #2:** installs Cilium, Karpenter NodePools (`EC2NodeClass` selecting the tagged node security group and private subnets), Argo CD, External Secrets Operator, `metrics-server`, and the AWS Load Balancer Controller using these roles/associations. Karpenter NodePools are the workload autoscaling layer; the managed bootstrap group stays minimal for system add-ons.
- **Mega-PR #3:** adds the Project 2 Helm chart (ExternalSecret, probes, PDB, HPA, ServiceMonitor, NetworkPolicy), observability stack/dashboard, CKA runbooks, and `ADR-002`/`ADR-003`.
- **Cost/lifecycle:** RDS and EKS incur ongoing lab cost until destroyed with the lab tfvars and `terraform destroy`. KMS key deletion scheduling and Project 1 state are outside this stack's ownership.

## References

- `terraform-aws-modules/terraform-aws-eks` `v21.30.2` (module, Karpenter submodule, inputs/outputs)
- AWS EKS Kubernetes version support, queried live for `ap-south-1`
- Cilium `1.20.6` Kubernetes compatibility documentation (`1.33–1.36` e2e matrix)
- Karpenter `1.15.5` compatibility matrix (`1.15.x` required for Kubernetes `1.37`)
- AWS Load Balancer Controller `v3.8.0` IAM policy (`docs/install/iam_policy.json`)
- Project 2 Terraform patterns for RDS forced TLS, `random_password` URL safety, `random_id` secrets, and gateway runtime env contract
