# EKS GitOps Platform Blueprint

A production-oriented Amazon EKS platform blueprint that pairs hands-on CKA operational depth with Terraform Associate-level infrastructure-as-code discipline.

> **Status:** Mega-PR #2 — GitOps platform layer (Cilium, Karpenter, Argo CD, External Secrets Operator, AWS Load Balancer Controller, metrics-server, and default-deny network baselines). Mega-PR #3 adds the Project 2 gateway Helm chart, observability stack/dashboard, CKA runbooks, and ADR-003.

## Architecture

### Implemented in Mega-PR #1

- **CI validation (`.github/workflows/ci.yml`):** SHA-pinned GitHub Actions, Gitleaks, Terraform fmt/init/validate, TFLint, Checkov (Terraform and Kubernetes frameworks), Helm, kubeconform, yamllint, and actionlint. No `terraform apply` runs in CI.
- **EKS foundation (`terraform/`):** consumes Project 1 VPC/KMS outputs; provisions EKS `1.36` with `terraform-aws-modules/eks/aws` `21.30.2`, KMS envelope encryption for Kubernetes Secrets, KMS-encrypted control-plane logs, Pod Identity, and a minimal managed bootstrap node group.
- **Private networking and Karpenter/controller foundation:** missing interface endpoints in the NAT-less Project 1 VPC, subnet discovery tags, Karpenter IAM/SQS/EventBridge/node-role module, Pod Identity roles for AWS Load Balancer Controller and External Secrets Operator, and private KMS-encrypted RDS PostgreSQL 16 with forced TLS plus the three gateway Secrets Manager entries.

### Implemented in Mega-PR #2

- **Argo CD bootstrap and App-of-Apps (`clusters/dev/`):** chart `10.20.12` (`v3.6.6`) in `argocd`, `platform-root` App-of-Apps, deterministic sync waves (`-40` namespaces, `-30` Cilium, `-20` LBC + metrics-server, `-10` Karpenter + ESO, `-5` NodePools/ESO config/network policies, `0` apps/observability), least-privilege AppProjects (`root`, `platform`, `apps`, `observability`), and `argocd-rbac-cm` roles `readonly`, `platform-admin`, and `ci-sync`.
- **Cilium CNI (`1.20.6`):** kube-proxy replacement, API endpoint via bootstrap ConfigMap (`k8sServiceHostRef`), overlay/tunnel IPAM (`10.244.0.0/16`) preserving Project 1's `/24` subnets, Hubble metrics hooks, and phased bootstrap add-on toggles (`enable_bootstrap_vpc_cni`, `enable_bootstrap_kube_proxy`) for migrating off VPC CNI/kube-proxy.
- **Karpenter (`1.15.5`, OCI `public.ecr.aws/karpenter`):** deterministic Terraform node role, private subnet/SG discovery tags, KMS EBS grant permissions, `EC2NodeClass` with AL2023/IMDSv2/KMS-encrypted gp3 volumes, and Spot + On-Demand `NodePool`s with `WhenEmptyOrUnderutilized` consolidation, CPU/memory limits, and workload taint `dedicated=workloads:NoSchedule`.
- **AWS Load Balancer Controller (`3.8.0` / `v3.8.0`) and metrics-server (`3.14.0`, image `v0.9.2`):** wired through GitOps via EKS Pod Identity and installed as approved platform prerequisites. LBC runs in `kube-system`; metrics-server runs in `platform`.
- **External Secrets Operator (`2.15.0` / `v2.15.0`):** Pod Identity service account `external-secrets/external-secrets`, `ClusterSecretStore` `aws-secretsmanager` for `ap-south-1` (no auth block), and `apps/gateway/external-secret.yaml` mapping the three gateway Secrets Manager keys into `apps/gateway-runtime-secrets` with zero plaintext `Secret` manifests in Git.
- **Network security baselines:** default-deny ingress/egress NetworkPolicies plus explicit allow rules for DNS, kube-apiserver, metrics scraping, ALB ingress, RDS PostgreSQL 5432, and upstream MCP egress (placeholder `mcp-upstream.example.invalid` per approval) in `platform`, `apps`, and `observability`.
- **Validation tooling (`scripts/validate-k8s.sh`):** pinned Helm `3.22.2` chart lint/render and kubeconform `v0.8.0` strict schema validation for standard resources, rendered charts, and third-party CRDs via pinned Datree CRDs-catalog commit `6e41066928e40c53fca051e347546547ec96bb43`.

See [ADR-001](docs/adr/ADR-001-eks-foundation.md) for the EKS foundation decisions and [ADR-002](docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md) for Cilium overlay CNI migration, Karpenter NodePools, Argo CD/ESO boundaries, and network policies.

### Planned for Mega-PR #3

- Project 2 `mcp-oauth21-security-gateway` Helm chart consuming `apps/gateway-runtime-secrets` (non-root `65532:65532`, read-only rootfs, PDB, HPA, probes, ServiceMonitor, NetworkPolicy, toleration for Karpenter workload taint).
- `kube-prometheus-stack` `96.9.1`, Loki `7.7.0`, custom gateway latency/auth-denial Grafana dashboard, and the `observability` wave-0 Application.
- CKA operational runbooks (etcd/control-plane state, zero-downtime upgrade drill, pod troubleshooting, one-command teardown), portfolio README polish, and ADR-003.

## Terraform Foundation Usage

Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` (ignored by Git) and fill in Project 1 outputs, an operator CIDR, and lab or production toggles. Static validation only:

```bash
make validate-all
```

No `terraform apply` runs in CI. Before using Cilium as the primary CNI, follow the phased migration in ADR-002: apply the additive PR #2 Terraform changes with `enable_bootstrap_vpc_cni = true` and `enable_bootstrap_kube_proxy = true`, bootstrap Argo CD/Cilium, verify Cilium health, then set both toggles to `false` and re-apply to retire VPC CNI and kube-proxy.

## GitOps Bootstrap

With a kubeconfig for the `eks-gitops-dev` cluster and Helm/Terraform/kubectl available locally:

```bash
make gitops-bootstrap
# or: bash clusters/dev/bootstrap/bootstrap.sh
```

The bootstrap script reads `terraform output -raw cluster_endpoint`, creates the `kube-system/cilium-k8s-service` ConfigMap (`host` key), installs/updates Argo CD `10.20.12`, applies AppProjects, and submits the root App-of-Apps. No endpoint, password, or token is committed. See `clusters/dev/README.md` for sync waves, RBAC, and CNI migration steps.

## Static Validation (Local and CI)

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false -input=false -no-color
terraform -chdir=terraform validate -no-color
(cd terraform && tflint --init && tflint --recursive --format compact)
checkov -d terraform --framework terraform --compact --quiet
checkov -d . --framework kubernetes --compact --quiet
bash -n scripts/validate-k8s.sh
bash -n clusters/dev/bootstrap/bootstrap.sh
bash scripts/validate-k8s.sh
yamllint -c .yamllint.yml .github clusters platform apps
actionlint -color
gitleaks detect --source . --verbose
```

`scripts/validate-k8s.sh` renders all six pinned platform/bootstrap charts and validates rendered resources plus repository raw manifests with kubeconform strict schemas and the pinned CRD catalog. CRD definition envelopes emitted by upstream charts are skipped via kubeconform `-skip CustomResourceDefinition` because no default schema exists; all custom resource instances (`CiliumNetworkPolicy`, `EC2NodeClass`, `NodePool`, `Application`, `AppProject`, `ClusterSecretStore`, `ExternalSecret`) are strictly validated.

## Security and Repository Rules

- No AWS account IDs, personal emails, credentials, or plaintext Kubernetes `Secret` manifests are committed.
- Terraform state, `terraform.tfvars`, and `.terraform/` are git-ignored; `.terraform.lock.hcl` is committed.
- `main` is protected by required check `ci` (strict), linear history, conversation resolution, admin enforcement, and blocked force pushes/deletions.
- Report vulnerabilities privately via [SECURITY.md](SECURITY.md).

## Related Projects

- [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) — Project 1 landing-zone VPC, KMS, and security baseline.
- [mcp-oauth21-security-gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway) — Project 2 OAuth 2.1 + MCP security gateway.
