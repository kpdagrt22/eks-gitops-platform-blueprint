# Runbook 01 - etcd and Control-Plane Backup Awareness (EKS)

- **Audience:** platform operator / on-call engineer
- **Scope:** `eks-gitops-dev` (EKS `1.36`, managed control plane)
- **CKA alignment:** cluster architecture, control-plane components, etcd backup/restore concepts, cluster lifecycle
- **Related:** [ADR-001](../adr/ADR-001-eks-foundation.md), [Runbook 02](02-zero-downtime-upgrade-drill.md), [Runbook 03](03-pod-troubleshooting-playbook.md)

## 1. What AWS manages vs. what this repository owns

Amazon EKS runs the Kubernetes control plane (kube-apiserver, etcd, scheduler,
controller manager) in an AWS-managed account and across multiple Availability
Zones. **You do not have SSH access to EKS control-plane nodes and cannot run
`etcdctl snapshot save` against the EKS-managed etcd cluster.** AWS owns etcd
backup, replication, patching, and control-plane availability; the EKS SLA
depends on that responsibility split.

This repository owns the **customer side of the shared-responsibility model**:

| Area | AWS responsibility (EKS) | Customer responsibility (this repo) |
| --- | --- | --- |
| etcd / control plane | Multi-AZ etcd, snapshots, control-plane patching, API availability | Choose and schedule Kubernetes versions; validate workloads before upgrades; keep add-ons compatible |
| Kubernetes API audit logs | Deliver control-plane logs to CloudWatch Logs | Configure retention and access in Terraform; forward/retain evidence as required (`cluster_log_retention_days`, KMS-encrypted CloudWatch log group) |
| Cluster configuration | EKS cluster and managed control plane | Terraform configuration, state file, lockfile, change history |
| Workloads and GitOps | Node/pod infrastructure | Git manifests, Argo CD Applications, Helm values, AppProject boundaries |
| Data | RDS infrastructure availability | RDS automated backups/PITR, snapshot copies, deletion protection, restore drills, database credentials |
| Secrets | Secrets Manager/KMS availability | Secret definitions, IAM scope, recovery windows, rotation plan, ESO sync health |
| Nodes | Managed node group lifecycle (if used) | Karpenter NodePools/NodeClaims, bootstrap node group, PDBs, disruption budgets |
| Network policy and CNI | VPC/subnet/endpoint availability | Cilium configuration, NetworkPolicies, flow logs/observability |

> **Never attempt to restore EKS-managed etcd, replace control-plane
> certificates, or run `etcdctl` against EKS endpoints.** Those actions are for
> self-managed clusters and will either be impossible or can break the cluster.

## 2. Self-managed etcd concepts (CKA knowledge, not an EKS procedure)

You should be able to explain these for CKA even though EKS applies them
internally:

- **etcd** is a distributed key-value store and the source of truth for cluster
  state. It uses Raft; a healthy cluster needs a **quorum** (`(n/2)+1` members).
- Control-plane components (`kube-apiserver`, `kube-controller-manager`,
  `kube-scheduler`) talk to etcd only through the API server.
- A consistent backup in a self-managed cluster is an etcd snapshot taken with
  the etcd client certificates, for example:
  `ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert=... --cert=... --key=... snapshot save /backup/etcd-snapshot.db`
  followed by `snapshot status` verification. **This is illustrative theory
  only for EKS.**
- Restoring etcd is a cluster-level, quorum-sensitive event: it must be done
  member-by-member with the same cluster configuration, certificates, and data
  directory, followed by API server/controller/scheduler validation.
- Static Pod manifests (`/etc/kubernetes/manifests`) define self-managed control
  plane components; EKS hides this layer.

## 3. Customer-side backups that actually matter on EKS

Because cluster state is reconstructed declaratively from Git and Terraform,
recovery is centered on four artifacts:

### 3.1 Terraform state and configuration

- **Location and protection:** use an encrypted, versioned S3 backend with
  state locking (for example S3 native lockfile or DynamoDB). Terraform state is
  sensitive and is **never committed** to Git (`*.tfstate`, `.terraform/`, and
  `terraform.tfvars` are git-ignored).
- **Backup/versioning:** enable S3 versioning and lifecycle/version retention on
  the state bucket; restrict bucket/KMS permissions to the platform team.
- **Recovery check:** `terraform -chdir=terraform state list` and
  `terraform -chdir=terraform plan` should be runnable against a recovered copy
  of state. Do not run `terraform apply` during a recovery test without a change
  review.
- **Secrets stored in state:** Terraform generates the RDS password, JWT
  signing seed, trace KEK, and Grafana admin password, and writes them into
  state and Secrets Manager. Treat state access as credential access and
  rotate secrets if state is exposed (see section 5).

### 3.2 GitOps repository and Argo CD

- Git history (`main` branch protection, required CI check, linear history) is
  the backup of desired cluster state. Rebuilding the cluster means re-running
  the manual Terraform plan/apply and `make gitops-bootstrap`.
- Argo CD stores only sync metadata in the cluster; it is not a backup system.
  Any manual `kubectl edit`/`kubectl patch` drift is corrected by `selfHeal`, so
  intentional changes must land in Git.
- Tag releases or retain commit SHAs for the known-good Terraform and GitOps
  revisions. PR #3 merge commit is the reference point for this runbook set.

### 3.3 RDS PostgreSQL

- Terraform configures the private PostgreSQL 16 instance with
  `db_backup_retention_period` (the example lab uses `7` days),
  `performance_insights_enabled`, KMS encryption, and `force_ssl = 1`.
- Production/shared defaults in `variables.tf` keep `db_multi_az = true`,
  `db_deletion_protection = true`, and `db_skip_final_snapshot = false`; the
  example lab tfvars intentionally relax these for a disposable stack.
- Verify automated backups and point-in-time recovery (PITR) in the AWS console
  or CLI:
  `aws rds describe-db-instances --db-instance-identifier <name> --query 'DBInstances[0].[BackupRetentionPeriod,MultiAZ,DeletionProtection,LatestRestorableTime]'`
- **Restore drill (non-destructive):** restore to a new identifier with
  `aws rds restore-db-instance-to-point-in-time ... --db-instance-identifier <restore-drill-name>`,
  confirm the gateway schema is readable from a bastion/port-forward within the
  VPC (no public access), then delete the drill instance. Never restore over the
  live instance in place.

### 3.4 Secrets Manager, KMS, and EKS configuration

- Four Secrets Manager secrets are KMS-encrypted with the Project 1 CMK:
  `${name}/gateway/database-url`, `${name}/gateway/jwt-private-key`,
  `${name}/gateway/trace-kek`, and `${name}/grafana/admin`.
- `secret_recovery_window_in_days` defaults to `7`; the disposable lab example
  sets `0`. Deleting a secret with a non-zero window leaves it recoverable with
  `aws secretsmanager restore-secret`; preserving the KMS key and IAM policy is
  what allows External Secrets Operator to sync again.
- Back up the **configuration**, not copies of secret values in Git or tickets.
  If values are lost, rotates/recreates them through Terraform and let ESO
  re-sync in-cluster Secrets (see section 5).
- EKS add-on versions, access entries, Pod Identity associations, VPC endpoint
  configuration, and node group settings are all defined in Terraform. Export
  `terraform output -json` only to a secure location if an incident record
  requires it.

### 3.5 Audit logs and platform logs

- EKS control-plane audit/API logs go to the KMS-encrypted CloudWatch Logs
  group (`cluster_log_retention_days = 365` in the example).
- Fluent-level pod logs in the lab live in Loki with a 168-hour (7-day)
  retention on an `emptyDir`; **they are not a backup of audit evidence**. For
  compliance, export/ship logs to durable storage (CloudWatch Logs, S3) before
  relying on Loki.
- Gateway audit records are persisted in PostgreSQL, encrypted with
  `GATEWAY_TRACE_KEK`; a database restore without the matching KEK cannot
  decrypt historical audit records. Treat the KEK and database backups as a
  pair.

## 4. Scheduled backup-awareness checklist (operator)

Perform monthly and before risky changes:

- [ ] Terraform state bucket: versioning enabled, encryption enabled, access
      limited; latest state object exists and `terraform plan` runs cleanly
      (static review only unless a change is intended).
- [ ] Git: `main` is protected, CI is green at the deployed commit; record the
      deployed Terraform + GitOps commit SHAs in the change ticket.
- [ ] RDS: `BackupRetentionPeriod > 0`, latest restorable time is recent,
      `DeletionProtection` matches environment intent, and an isolated PITR
      drill has been performed within the last 90 days.
- [ ] Secrets Manager: all secrets of [ADR-003](../adr/ADR-003-gitops-secrets-and-observability.md) exist, KMS key is enabled and not
      scheduled for deletion, ESO `ExternalSecret` status is `SecretSynced`.
- [ ] KMS: Project 1 CMK deletion protection and key policy are intact.
- [ ] CloudWatch: EKS control-plane log group retention and KMS encryption set.
- [ ] Observability: Prometheus target and alert health checked; Loki ready.

## 5. Recovery scenarios

| Scenario | Recovery action |
| --- | --- |
| Accidental deletion of a Kubernetes object | Revert the offending commit or let Argo CD `selfHeal` recreate it from Git; do not hand-edit live objects |
| Accidental deletion of a Secrets Manager secret | If recovery window > 0, restore the secret version; otherwise rotate/recreate via Terraform and refresh ESO; never commit new secret values |
| Corrupted/lost RDS data | Restore to a point in time into a new instance, validate schema and audit decryptability with the current KEK, then perform a reviewed cutover |
| Lost Terraform state | Restore the previous object version from the versioned S3 backend; if unavailable, import resources carefully in a non-production account before touching the lab |
| Full cluster loss | Re-run manual `terraform apply` (operator workstation, never CI) with the recorded commit, then `make gitops-bootstrap`; ESO re-syncs the Kubernetes Secrets |
| Suspected secret exposure | Rotate affected secret(s), update KMS/Secrets Manager/IAM, restart dependent pods, review CloudTrail and API audit logs |
| Cluster behaves inconsistently after an upgrade | See [Runbook 02](02-zero-downtime-upgrade-drill.md); do not attempt etcd surgery on EKS |

## 6. What not to do

- Do not run `kubectl delete namespace kube-system`, delete EKS-managed
  webhooks/CRDs, or modify Cilium/CNI state as a troubleshooting shortcut.
- Do not copy `kubeconfig`, Terraform state, secret values, or database URLs
  into Git, tickets, chat, or logs.
- Do not disable `cluster_log_retention_days`/KMS encryption to "save cost" on
  shared environments.
- Do not treat Loki emptyDir data or Prometheus 24h TSDB as backups.
