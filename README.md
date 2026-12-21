# EKS GitOps Platform Blueprint

A production-oriented Amazon EKS platform blueprint that pairs hands-on CKA operational depth with Terraform Associate-level infrastructure-as-code discipline.

> **Status:** Mega-PR #1 — Terraform EKS foundation and CI validation. Cilium, Karpenter NodePools, Argo CD, External Secrets Operator, the gateway Helm chart, observability stack, and CKA runbooks follow in Mega-PRs #2 and #3.

## Architecture

### Implemented in Mega-PR #1

- **CI validation (`.github/workflows/ci.yml`):** pinned GitHub Actions, Gitleaks, Terraform formatting/init/validate, TFLint, Checkov (Terraform and Kubernetes frameworks), Helm, kubeconform, yamllint, and actionlint. No `terraform apply` runs in CI.
- **EKS foundation (`terraform/`):** consumes Project 1 VPC/KMS outputs; provisions EKS `1.36` with `terraform-aws-modules/eks/aws` `21.30.2`, KMS envelope encryption for Kubernetes Secrets, KMS-encrypted control-plane logs, Pod Identity, and a minimal managed bootstrap node group.
- **Private networking:** adds the missing interface endpoints required in Project 1's NAT-less VPC (deduplicated against Project 1's `sts`, `ecr.api`, `ecr.dkr` endpoints), tags subnets for load-balancer/Karpenter discovery, and restricts the EKS public endpoint to configurable operator CIDRs (private endpoint always enabled).
- **Karpenter foundation:** IAM controller/node roles, Pod Identity association, SQS interruption queue, and EventBridge rules through the EKS module's Karpenter submodule.
- **Controller identities:** EKS Pod Identity roles and associations for AWS Load Balancer Controller (`v3.8.0` policy) and External Secrets Operator (scoped only to the three gateway Secrets Manager secret ARNs).
- **Gateway data layer:** private, KMS-encrypted RDS PostgreSQL 16 with forced TLS (`rds.force_ssl = 1`) plus AWS Secrets Manager entries for `GATEWAY_DATABASE_URL`, `GATEWAY_JWT_PRIVATE_KEY`, and `GATEWAY_TRACE_KEK`.

See [ADR-001](docs/adr/ADR-001-eks-foundation.md) for the module vs. native-resource tradeoff, Kubernetes `1.36` vs. `1.37` rationale and upgrade path, NAT-less networking, KMS, Pod Identity, and RDS ownership decisions.

### Planned for Mega-PRs #2 and #3

- **GitOps platform:** Cilium `1.20.6` with kube-proxy replacement and default-deny NetworkPolicies (overlay/tunnel IPAM to avoid `/24` exhaustion), Karpenter `1.15.5` Spot/On-Demand NodePools, Argo CD `10.20.12` App-of-Apps + RBAC, External Secrets Operator `2.15.0`, AWS Load Balancer Controller, and `metrics-server`.
- **Gateway and observability:** Helm chart for the Project 2 MCP OAuth 2.1 Security Gateway, `kube-prometheus-stack`, Loki, Grafana dashboard for gateway latency/auth-denial metrics, CKA runbooks, and ADR-002/003.

## Terraform Foundation Usage

Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` (ignored by Git) and fill in Project 1 outputs, an operator CIDR, and lab or production toggles. Static validation only:

```bash
make validate-all
```

or directly:

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false -input=false -no-color
terraform -chdir=terraform validate -no-color
(cd terraform && tflint --init && tflint --recursive --format compact)
checkov -d terraform --framework terraform --compact --quiet
checkov -d . --framework kubernetes --compact --quiet
```

No account IDs, personal emails, credentials, or real environment CIDRs are committed. `.terraform.lock.hcl` is committed; state and `terraform.tfvars` are ignored.

## Related Projects

- [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) — Project 1 landing-zone VPC, KMS, and security baseline.
- [mcp-oauth21-security-gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway) — Project 2 OAuth 2.1 + MCP security gateway.

## Security

Do not open public issues for vulnerabilities; follow [SECURITY.md](SECURITY.md).
