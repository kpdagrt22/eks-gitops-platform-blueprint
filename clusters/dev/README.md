# Argo CD Bootstrap and App-of-Apps (`clusters/dev`)

This directory is the operator bootstrap and GitOps control plane for the `dev`
EKS cluster (`eks-gitops-dev`). Desired state for every workload, secret sync,
network policy, ServiceMonitor, alert, dashboard, and runbook is reconciled by
Argo CD from this repository. No `terraform apply` or live AWS call runs in CI.

## Bootstrap Sequence

The operator must have a kubeconfig for the cluster created by `terraform/` plus
Argo CD / Helm / Terraform available locally.

1. Run `bash clusters/dev/bootstrap/bootstrap.sh` (or `make gitops-bootstrap`).
   The script:
   - reads `cluster_endpoint` from existing Terraform state (never writes a
     credential or endpoint into Git);
   - creates/updates `kube-system/cilium-k8s-service` with key `host`, used by
     Cilium `k8sServiceHostRef` while bootstrapping;
   - installs/updates Argo CD chart `10.20.12` (`v3.6.6`) in namespace `argocd`
     using `bootstrap/argocd-values.yaml` (including `argocd-rbac-cm`);
   - applies the five `projects/` AppProjects and the root App-of-Apps
     `bootstrap/root-application.yaml`.
2. Argo CD reconciles `clusters/dev/applications/` in deterministic sync waves:

| Wave | Applications | Purpose |
| --- | --- | --- |
| `-40` | `namespaces` | Create `platform`, `apps`, `observability`, `external-secrets` with PSA labels |
| `-30` | `cilium` | Cilium `1.20.6` overlay CNI + kube-proxy replacement; metrics Services enabled for later ServiceMonitors |
| `-20` | `aws-load-balancer-controller`, `metrics-server`, `kyverno` | Ingress and HPA metrics prerequisites; Kyverno `1.20` |
| `-10` | `karpenter-controller`, `external-secrets`, `workload-policies`, `falco` | Pod Identity controllers and ESO CRDs; the rules for pods in `apps`; alerts when somebody opens a shell or reads a secret there |
| `-5` | `karpenter-nodepools`, `external-secrets-config`, `network-policies-*` | EC2NodeClass/NodePools, ClusterSecretStore, default-deny baselines |
| `-2` | `observability-secrets` | ESO `ExternalSecret` for `grafana-admin` (before Grafana starts) |
| `0` | `observability` | kube-prometheus-stack `96.9.1` (CRDs, Operator, Prometheus, Alertmanager, Grafana, KSM) |
| `5` | `loki` | Loki `7.7.0` single-binary (`loki.image.tag: 3.6.20`) |
| `10` | `alloy`, `observability-config`, `mcp-upstream` | Alloy `1.17.0` API-based log shipping; PrometheusRule, Grafana dashboard ConfigMap, Cilium/Hubble/Karpenter ServiceMonitors; the stand-in for an MCP server |
| `15` | `mcp-oauth21-security-gateway` | The [published chart](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/tree/main/deploy/helm/mcp-oauth21-security-gateway) of the gateway `0.5.0` with the settings in [`apps/gateway`](../../apps/gateway/) |
| `15` | `mcp-servers` (ApplicationSet) | One Application `mcp-<name>` for each file in [`mcp-servers/`](../../mcp-servers): the server, its network rules and a gateway. [How to add one](../../docs/add-an-mcp-server.md) |

All Applications use automated sync with `prune: true`, `selfHeal: true`,
`ServerSideApply=true`, and `ApplyOutOfSyncOnly=true`. Chart values are sourced
from this Git repository using multi-source `ref: values`. Monitoring custom
resources and the gateway ServiceMonitor only render after wave `0` has
installed the `monitoring.coreos.com` CRDs.

In a new cluster, a wave starts when all Applications of the wave before it are
synced and healthy. The health check in `bootstrap/argocd-values.yaml` makes the
root Application wait. If it waits too long, `kubectl -n argocd get applications`
shows for which Application.

### AppProjects and least privilege

- `root` — manages only `Application` and `ApplicationSet` objects in `argocd`.
- `platform` — platform charts in `kube-system`, `platform`, `external-secrets`, `security`,
  and `cilium-secrets` with explicit cluster-resource kinds.
- `apps` — this repository and the published gateway chart, namespace `apps`
  only, no cluster-scoped resources, **no `Secret` kind**; allows Deployments, Services,
  ConfigMaps, ServiceAccounts, HPAs, PDBs, Ingress, NetworkPolicies,
  ExternalSecrets, and ServiceMonitors.
- `mcp-servers` — the same sources and nearly the same kinds as `apps`, only for the
  namespaces `mcp-*`, which it may create. Also without the `Secret` kind.
- `observability` — Git, Prometheus community, and Grafana chart repositories;
  namespace `observability`; cluster whitelist covers KPS CRDs, ClusterRoles/
  bindings, admission webhooks, and APIService; namespace-scoped resources are
  allowed inside the `observability` namespace (including chart-generated
  non-credential resources; no credentials come from Git).

## Gateway Image and Upstream Before First Sync

- The gateway chart uses the image of its release, pinned by digest. The nodes
  cannot reach GHCR without a NAT gateway: copy the image to ECR first and set
  `image.repository` in `apps/gateway/values.yaml` (see step 2 of
  [Run it on Amazon EKS](../../docs/aws.md)). Until then the gateway pods show `ImagePullBackOff`.
- `apps/mcp-upstream` is a stand-in for an MCP server, with two tickets. Only the gateway may connect to it. [`apps/README.md`](../../apps/README.md)
  and [`docs/add-an-mcp-server.md`](../../docs/add-an-mcp-server.md) say how to use your own server.
- For a public address, set `issuer` and `ingress` in `apps/gateway/values.yaml`.
  The network policy already allows the VPC, so also the load balancer. Without
  it, use a port-forward.

## Policies and alerts

- [`platform/workload-policies/values.yaml`](../../platform/workload-policies/values.yaml)
  says which images may start in `apps` and the namespaces `mcp-*`: from which registries, and that the gateway
  image must come from a release of its repository. For another MCP server, add its
  registry there first. Otherwise its pods do not start.
- **If Kyverno is down, no new pods start in `apps` and `mcp-*`.** What runs keeps running.
  [The way out](https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening/blob/main/docs/from-reporting-to-blocking.md#5-be-ready-for-a-crash-of-kyverno).
- The alerts of Falco go to Alertmanager, like those of Prometheus.
  [What each alert means, what to do, and how to send them to Slack](../../docs/alerts.md).
- The policies and the rules of Falco come from
  [k8s-runtime-supplychain-hardening](https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening),
  at the commit in `22-workload-policies.yaml` and `22-falco.yaml`.

## Operator Access

```bash
# Argo CD UI (ClusterIP only)
kubectl -n argocd port-forward svc/argocd-server 8080:443

# Gateway health (port-forward from workstation)
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway 8080:8080
curl -fsS http://127.0.0.1:8080/healthz
curl -fsS http://127.0.0.1:8080/readyz

# Gateway internal metrics
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway-metrics 9090:9090
curl -fsS http://127.0.0.1:9090/metrics | grep '^gateway_'

# Observability UI/APIs (see platform/observability/README.md for credential handling)
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80
kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090:9090
```

The Grafana admin credential is generated by Terraform, stored in Secrets
Manager (`eks-gitops-dev/grafana/admin`), and synced by ESO into
`observability/grafana-admin` (keys `admin-user`, `admin-password`). Never print
or commit Secret values.

## Cilium CNI Migration (ADR-002)

Terraform keeps temporary EKS-managed `vpc-cni` and `kube-proxy` add-ons while
Argo CD bootstraps Cilium. After Cilium reports healthy with overlay IPAM and
kube-proxy replacement, set `enable_bootstrap_vpc_cni = false` and
`enable_bootstrap_kube_proxy = false` in the operator's `terraform.tfvars`,
review/apply that change, and recreate/roll workloads as described in
`docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md` and
`docs/runbooks/02-zero-downtime-upgrade-drill.md`. `kubeProxy`, `kubeEtcd`,
`kubeControllerManager`, and `kubeScheduler` monitoring targets are disabled in
KPS values because EKS manages those components (or Cilium replaces kube-proxy).

## RBAC and Security Notes

- `argocd-rbac-cm` defines `readonly` (default), `platform-admin`, and `ci-sync`
  roles. `ci-sync` is a local account whose API key is stored only in the
  operator's CI secret store; no token or password is committed.
- Argo CD server stays ClusterIP. The initial `admin` password is generated
  in-cluster by the chart; disable/remove `admin` once SSO is configured.
- No AWS account IDs, personal emails, kubeconfigs, endpoints, credentials, or
  plaintext Kubernetes `Secret` manifests are committed.
- `observability` enforces `baseline` PSA and disables `nodeExporter` (hostPath);
  `apps` enforces `restricted` PSA and the gateway chart satisfies it. See
  [ADR-003](../../docs/adr/ADR-003-gitops-secrets-and-observability.md).

## Synthesis, Recovery, and Teardown

- **Normal change:** open a PR, wait for required `ci` check, merge to `main`,
  then let Argo CD self-heal. `terraform/` changes remain manual operator
  `terraform plan/apply` steps with review.
- **Full lab rebuild:** restore/recreate Terraform state and apply (operator
  workstation), then re-run `make gitops-bootstrap`. ESO re-syncs the
  Secrets Manager values. See
  [Runbook 01](../../docs/runbooks/01-etcd-and-control-plane-backup-awareness.md).
- **Upgrades:** follow
  [Runbook 02](../../docs/runbooks/02-zero-downtime-upgrade-drill.md).
- **Troubleshooting:** follow
  [Runbook 03](../../docs/runbooks/03-pod-troubleshooting-playbook.md).
- **Guarded teardown:**
  ```bash
  CONFIRM_TEARDOWN=destroy-eks-gitops-platform bash scripts/teardown.sh
  ```
  The script validates the kubeconfig context against Terraform outputs, freezes
  Argo CD auto-sync, deletes workload/observability apps, removes Karpenter
  NodePools/NodeClaims while the Karpenter controller is alive, waits for
  LoadBalancers/ALBs, deletes remaining apps and namespaces, and finally runs
  `terraform destroy`. Without the exact confirmation value it exits without
  changing anything.
