# EKS GitOps Platform Blueprint

A production-oriented Amazon EKS platform blueprint that pairs hands-on CKA operational depth with Terraform Associate-level infrastructure-as-code discipline.

> **Status:** Phase 0 repository bootstrap. Mega-PR #1 adds the Terraform EKS foundation, CI validation pipeline, and ADR-001.

## Planned Architecture

- **Infrastructure foundation:** Terraform-managed EKS cluster consuming Project 1 VPC/KMS outputs, with private networking, EKS Pod Identity, Karpenter IAM/SQS/NodeRole, and private RDS PostgreSQL 16.
- **GitOps platform:** Argo CD App-of-Apps, Cilium with kube-proxy replacement and default-deny NetworkPolicies, Karpenter Spot/On-Demand NodePools, and External Secrets Operator backed by AWS Secrets Manager.
- **Workloads and observability:** Helm chart for the Project 2 MCP OAuth 2.1 Security Gateway, `kube-prometheus-stack`, Loki, gateway latency/auth-denial dashboard, and CKA operational runbooks.

## Related Projects

- [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) — Project 1 landing-zone VPC, KMS, and security baseline.
- [mcp-oauth21-security-gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway) — Project 2 OAuth 2.1 + MCP security gateway.

## Security

Do not open public issues for vulnerabilities; follow [SECURITY.md](SECURITY.md).
