# Topics of the CKA and Terraform exams

This project started as practice for two exams. If you prepare for them too, here is where each topic is used.

## Certified Kubernetes Administrator (CKA)

| CKA domain | Where it is demonstrated | Evidence / runbook |
| --- | --- | --- |
| Cluster architecture, installation, configuration | EKS `1.36` Terraform module, managed node group, KMS envelope encryption, Pod Identity, Cilium overlay CNI, kube-proxy replacement, VPC endpoints | `terraform/eks.tf`, `terraform/iam.tf`, `platform/cilium/values.yaml`, [ADR-001](adr/ADR-001-eks-foundation.md), [ADR-002](adr/ADR-002-cilium-karpenter-and-gitops-platform.md) |
| Workloads and scheduling | Gateway Deployment (2 replicas, rolling `maxUnavailable: 0`, probes, resources), PDB, HPA, soft topology spread, Karpenter taint toleration, NodePools/EC2NodeClass | `apps/gateway/`, `platform/karpenter/`, [Runbook 02](runbooks/02-zero-downtime-upgrade-drill.md), [Runbook 03](runbooks/03-pod-troubleshooting-playbook.md) |
| Services and networking | ClusterIP Services, optional ALB Ingress, NetworkPolicy default-deny + explicit allows, Cilium/Hubble metrics, CoreDNS, Service/EndpointSlice debugging | `platform/network-policies/`, `apps/gateway/values.yaml`, `platform/observability/config/servicemonitor-*.yaml`, [Runbook 03](runbooks/03-pod-troubleshooting-playbook.md) |
| Storage | Ephemeral emptyDir for Prometheus/Alertmanager/Loki/Alloy with explicit tradeoffs; RDS persistence and backup/PITR awareness; KMS-encrypted EBS via Karpenter EC2NodeClass | `platform/observability/*/values.yaml`, `terraform/rds.tf`, [Runbook 01](runbooks/01-etcd-and-control-plane-backup-awareness.md) |
| Troubleshooting | Structured pod triage (Pending, image pull, CrashLoop, probes, DNS, NetworkPolicy/Hubble drops, ESO, Argo CD sync), Cilium status/logs, reconciliation checks | [Runbook 03](runbooks/03-pod-troubleshooting-playbook.md), [Runbook 02](runbooks/02-zero-downtime-upgrade-drill.md) |
| Security | RBAC/AppProjects, PSA restricted/baseline, non-root/read-only/seccomp/drop ALL pods, NetworkPolicies, ESO + Pod Identity, no plaintext secrets, KMS encryption | `clusters/dev/projects/`, `platform/namespaces/namespaces.yaml`, `apps/gateway/values.yaml`, `terraform/secrets.tf` + `terraform/iam.tf`, [ADR-003](adr/ADR-003-gitops-secrets-and-observability.md) |

## HashiCorp Terraform Associate

| Terraform Associate objective | Where it is demonstrated |
| --- | --- |
| IaC concepts and Terraform workflow (`init`, `validate`, `plan`, `apply`, `destroy`) | `terraform/`, manual quickstart, `scripts/teardown.sh`, CI runs fmt/init/validate only |
| Providers and version constraints | `terraform/versions.tf` (`aws ~> 6.75`, `random ~> 3.9`, Terraform `>= 1.10.0`), committed `.terraform.lock.hcl` |
| Resources, data sources, dependencies, and modules | VPC/KMS data sources and outputs of the network repository; EKS, Karpenter, RDS, Secrets Manager, VPC endpoint, IAM resources; implicit references drive ordering |
| Variables, outputs, locals, and tfvars files | `terraform/variables.tf`, `terraform/locals.tf`, `terraform/outputs.tf`, `terraform/terraform.tfvars.example`; real `terraform.tfvars` and state are git-ignored |
| State management and remote state awareness | State contains generated secrets and is never committed; documented versioned/encrypted S3 backend recovery in [Runbook 01](runbooks/01-etcd-and-control-plane-backup-awareness.md) |
| Provisioners and lifecycle behavior | No provisioners; bootstrap is a separate explicit shell script (`clusters/dev/bootstrap/bootstrap.sh`), avoiding Terraform-time cluster coupling; deletion/update behaviors documented for teardown/upgrade |
| Terraform Cloud/Enterprise vs. OSS workflow | OSS CLI/local backend with AWS Secrets Manager and ESO for runtime secrets; CI only validates the Terraform code (no cloud state mutation) |
| Security and secrets hygiene | Generated RDS password, JWT seed, trace KEK, and Grafana admin password stored in Secrets Manager + Terraform state (sensitive); Checkov scans Terraform with narrow documented skips |
