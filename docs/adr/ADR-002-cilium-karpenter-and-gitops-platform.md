# ADR-002: Cilium Overlay CNI, Karpenter NodePools, and GitOps Platform Boundaries

- **Status:** Accepted; EKS pod addressing updated by [ADR-004](ADR-004-cilium-eni-pod-networking-for-eks.md) (overlay/tunnel remains for local kind)
- **Date:** 2026-12-21
- **Scope:** Mega-PR #2 (`feat/gitops-platform-layer`)
- **Related:** ADR-001 EKS foundation, Project 1 landing zone, Project 2 gateway

## Context

Mega-PR #1 created the EKS `1.36` cluster with Project 1's NAT-less VPC (`10.20.0.0/16`, two private `/24` subnets across two Availability Zones), Project 1 CMK integration, EKS Pod Identity roles, and temporary EKS-managed `vpc-cni` and `kube-proxy` add-ons for initial bootstrap. Mega-PR #2 must deliver the GitOps platform layer: Cilium `1.20.6` with kube-proxy replacement and overlay IPAM, Karpenter `1.15.5` Spot/On-Demand NodePools, Argo CD `10.20.12`/`v3.6.6` App-of-Apps with least-privilege projects/RBAC, External Secrets Operator `2.15.0` using Pod Identity, `aws-load-balancer-controller` `3.8.0`, `metrics-server` `3.14.0` with image `v0.9.2`, and default-deny network baselines for `platform`, `apps`, and `observability`.

Projects 1 and 2 established a security-first, static-validation-only workflow: no `terraform apply` in CI, no AWS account IDs/personal emails in code, no plaintext Secrets in Git, repo-local noreply identity, and pinned Actions/tools.

## Decisions

### 1. Cilium is the primary CNI with overlay/tunnel IPAM and kube-proxy replacement

`platform/cilium/values.yaml` pins Cilium chart `1.20.6` with:

- `kubeProxyReplacement: true`; `k8sServicePort: "443"`; `k8sServiceHostRef` pointing at `kube-system/cilium-k8s-service` key `host`.
- `ipam.mode: cluster-pool`, `clusterPoolIPv4PodCIDRList: ["10.244.0.0/16"]`, `clusterPoolIPv4MaskSize: 24`; `routingMode: tunnel`, `tunnelProtocol: vxlan`, `autoDirectNodeRoutes: false`.
- `cni.install: true`, `cni.exclusive: true`.
- `operator.skipCRDCreation: false`; Hubble enabled with metrics (`dns:query;ignoreAAAA`, `drop`, `tcp`, `flow`, `icmp`, `http`); Hubble relay/UI disabled; Hubble TLS auto method `cronJob`.
- `operator.replicas: 1`, `prometheus.enabled: true`, `operator.prometheus.enabled: true`.

**Why overlay IPAM:** Project 1 has only two private `/24` subnets with no NAT. Per-pod VPC IP allocation would exhaust `10.20.2.0/24` and `10.20.3.0/24` quickly. The overlay CIDR `10.244.0.0/16` avoids overlap with Project 1 VPC `10.20.0.0/16` and default EKS service CIDRs, while pod packets are tunneled over node/underlay addresses. Node ENIs, RDS, and interface endpoints remain on the Project 1 private subnets.

**Bootstrap API discovery:** Cilium's Helm `k8sServiceHost: auto` uses Helm `lookup`, which is not reliable in Argo CD repo-server rendering. `clusters/dev/bootstrap/bootstrap.sh` instead reads `terraform output -raw cluster_endpoint` and writes a `kube-system/cilium-k8s-service` ConfigMap (`host` key, scheme removed). The value is never committed. Helm templates only set `k8sServiceHostRef`, which renders deterministically.

**Cilium TLS certs:** The default Helm cert-generation method can regenerate certs on every GitOps render. `hubble.tls.auto.method: cronJob` lets the in-cluster certgen CronJob own cert lifecycle and avoids GitOps drift; no TLS private key is committed.

**Phased CNI migration:** PR #1 Terraform defines bootstrap add-on toggles `enable_bootstrap_vpc_cni` and `enable_bootstrap_kube_proxy` (default `true`). Operator procedure:

1. Apply PR #2 additive Terraform changes (deterministic Karpenter role, KMS EBS grants, private subnet discovery tag; toggles remain `true`).
2. Bootstrap Argo CD while temporary VPC CNI/kube-proxy provide initial pod connectivity. Argo CD wave `-30` installs Cilium.
3. Verify Cilium agents/operator are ready, CiliumNetworkPolicy CRDs are established, tunnels are active, and kube-proxy replacement is active.
4. Set both bootstrap toggles to `false` in the operator's `terraform.tfvars`; review and apply so EKS removes the `vpc-cni`/`kube-proxy` add-ons.
5. Recreate/roll workloads as needed so pods receive Cilium overlay addresses; the bootstrap node group remains on Cilium CNI after node rollout.

**Why not enable Cilium without bootstrap CNI:** Argo CD pods must schedule before Cilium exists; temporary VPC CNI/kube-proxy avoids an unreachable GitOps control plane. Leaving VPC CNI/kube-proxy permanently would defeat overlay IPAM and kube-proxy replacement.

### 2. Karpenter NodePools separate workload capacity from the bootstrap system node group

- Terraform makes the Karpenter node role deterministic: `node_iam_role_name = "eks-gitops-dev-karpenter-node"`, `node_iam_role_use_name_prefix = false`. This matches `EC2NodeClass.spec.role`.
- Terraform tags private subnets with `karpenter.sh/discovery = eks-gitops-dev`; the EKS node security group already carries the same tag from PR #1. Public subnets are not tagged, so Karpenter cannot launch public nodes.
- Karpenter controller policy gains KMS permissions for EBS using Project 1 CMK: `kms:CreateGrant`, `kms:GenerateDataKeyWithoutPlaintext`, `kms:DescribeKey`, restricted by `kms:ViaService = ec2.ap-south-1.amazonaws.com`.
- `EC2NodeClass` (`karpenter.k8s.aws/v1`) uses AL2023, `al2023@latest`, private subnet/security-group discovery, encrypted gp3 `/dev/xvda` with `kmsKeyID: alias/aws-zero-trust-dev-platform`, `associatePublicIPAddress: false`, and IMDSv2 (`httpTokens: required`, `httpPutResponseHopLimit: 1`).
- Two `NodePool`s (`karpenter.sh/v1`): `spot` (weight 80, limits `cpu: "8"`, `memory: 32Gi`) and `on-demand` (weight 20, limits `cpu: "4"`, `memory: 16Gi`). Both use `consolidationPolicy: WhenEmptyOrUnderutilized`, `consolidateAfter: 1m`, 10% disruption budget, amd64/linux requirements, instance categories `c/m/r`, generation `>4`, and workload taint `dedicated=workloads:NoSchedule`.
- Controller Helm values use `clusterName: eks-gitops-dev`, `interruptionQueue: eks-gitops-dev-karpenter`, `serviceAccount.name: karpenter`, `replicas: 1` for the single bootstrap-node lab (scale system/node groups before raising replicas).

**Why:** Karpenter manages workload capacity from Spot with On-Demand fallback and cost caps. The taint keeps application and observability workloads off the minimal bootstrap node group; PR #3 workload charts will add the matching toleration. The bootstrap group remains for system add-ons and Karpenter itself.

### 3. Argo CD App-of-Apps with deterministic waves and least-privilege AppProjects/RBAC

- Argo CD chart `10.20.12` (`v3.6.6`) is bootstrapped by Helm and stays ClusterIP-only in namespace `argocd`.
- Root Application `platform-root` (AppProject `root`) only manages `Application` resources in `argocd` from this Git repository.
- Child Application sync waves: `-40` namespaces; `-30` Cilium; `-20` AWS Load Balancer Controller + metrics-server; `-10` Karpenter controller + External Secrets Operator; `-5` Karpenter NodePools + ESO config + network policies; `0` apps (and observability in PR #3). All automated with prune/selfHeal and `ServerSideApply=true`.
- AppProjects: `root` (Application only), `platform` (only allowlisted chart/Git sources and namespaces `kube-system`, `external-secrets`, `platform`, `cilium-secrets` plus explicit cluster-resource kinds), `apps` (Git only, namespace `apps`, no cluster-scoped resources, no Secret kind), `observability` (Git, Prometheus community, Grafana; namespace `observability`, prepared for PR #3).
- `argocd-rbac-cm` roles: `readonly` (default), `platform-admin` (breakglass operations), `ci-sync` (application get/sync and read-only metadata). CI uses a local API-key account whose token is stored only in the CI secret store; no credential in Git. Group/account bindings use logical groups (`platform-admins`, `ci-sync`), no personal emails.

**Why:** Explicit AppProject boundaries reduce blast radius of a compromised Application, prevent arbitrary cluster-scoped resource or Secret creation from Git, and make sync ordering reproducible. `ServerSideApply=true` avoids annotation-size errors for large CRDs.

### 4. EKS Pod Identity for controller roles; ESO has no auth block

PR #1 created Pod Identity associations: `kube-system/aws-load-balancer-controller`, `kube-system/karpenter`, and `external-secrets/external-secrets`. Chart service account names/namespaces match those associations.

- LBC chart `3.8.0` (app `v3.8.0`) runs as service account `aws-load-balancer-controller` in `kube-system` with defaultTargetType `ip`; its role policy is already pinned to upstream `v3.8.0`.
- ESO chart `2.15.0` (`v2.15.0`) runs as `external-secrets/external-secrets` with `installCRDs: true`. Per ESO AWS docs, EKS Pod Identity uses the controller's default AWS credential chain; the `ClusterSecretStore` has **no `auth` block and no `serviceAccountRef`**. `ExternalSecret` references only Secrets Manager key names; zero plaintext Kubernetes `Secret` manifests are stored in Git.
- metrics-server chart `3.14.0` with `image.tag: v0.9.2` (verified image; chart packages app `0.9.0`) runs in namespace `platform`, which gives the platform default-deny baseline a concrete protected workload.
- `kube-system`, `argocd`, and `external-secrets` are intentionally not default-denied in PR #2 to avoid breaking cluster control plane, GitOps, or webhook bootstrap; `platform`, `apps`, and `observability` have baseline policies.

**Why:** Pod Identity eliminates OIDC/IRSA sprawl and static keys. ESO with omitted auth is the documented Pod Identity pattern and prevents misconfigured `serviceAccountRef` token errors. Least-privilege IAM role from PR #1 restricts ESO to the three gateway secret ARNs and KMS decrypt only via Secrets Manager.

### 5. Default-deny NetworkPolicy baselines with explicit allow rules

For `platform`, `apps`, and `observability`:

- Baseline default-deny ingress+egress in each namespace.
- DNS egress to `kube-system` `k8s-app: kube-dns` (UDP/TCP 53).
- CiliumNetworkPolicy `toEntities: [kube-apiserver]` TCP 443.
- Gateway pods in `apps` (label `app.kubernetes.io/name: mcp-oauth21-security-gateway`): ingress from VPC CIDR `10.20.0.0/16` on 8080 for ALB; ingress from `observability` on internal metrics 9090; egress to Project 1 private subnet CIDRs `10.20.2.0/24` and `10.20.3.0/24` on PostgreSQL 5432; CiliumNetworkPolicy upstream MCP egress via `toFQDNs: mcp-upstream.example.invalid` TCP 443 with matching DNS rule (placeholder per approval; replaced with in-cluster upstream hostname in PR #3).
- Platform metrics: ingress from VPC CIDR/observability on 10250/9090 and egress to VPC CIDR 10250 for metrics-server/kubelets.
- Observability metrics scraping: egress to `apps` 9090, `platform` 10250/9090, `kube-system` 8080/9153, and VPC CIDR 10250 (kubelets) and 9962/9963/9965 (Cilium and Hubble, which use the network of the nodes); optional Grafana UI ingress from VPC CIDR 3000.

Cilium does not apply address ranges to cluster nodes by default. `policyCIDRMatchMode: [nodes]` changes that; without it, the rules for the VPC CIDR block metrics-server and Prometheus from the kubelets.

**Upstream MCP caveat:** Project 1 private subnets have no NAT route. An FQDN allow policy is necessary but not sufficient for an external internet upstream: the approved PR #2 placeholder is for an in-cluster upstream MCP Service/DNS target added in PR #3, or requires an operator-approved network path. In-cluster target must be updated in `platform/network-policies/apps/50-allow-gateway-upstream-mcp.yaml` before PR #3 deployment.

### 6. CI validates schema via pinned Helm charts, kubeconform, and CRD catalog

- `scripts/validate-k8s.sh` checks Helm `3.22.2`, pulls the six pinned charts into temp storage, runs `helm lint` and `helm template --include-crds --skip-tests`, and validates raw repo manifests + rendered charts with kubeconform `v0.8.0` (`-strict -summary -kubernetes-version 1.36.0`) using pinned Datree CRDs-catalog commit `6e41066928e40c53fca051e347546547ec96bb43` for CRs (`CiliumNetworkPolicy v2`, `EC2NodeClass/NodePool v1`, `Application/AppProject v1alpha1`, `ClusterSecretStore/ExternalSecret v1`).
- `-skip CustomResourceDefinition` skips only CRD definition envelopes emitted by upstream charts (no default schema); all custom resource instances are strictly validated against catalog schemas. No `-ignore-missing-schemas`.
- Checkov Kubernetes scans repository-owned raw manifests (not upstream chart internals); upstream charts are covered by Helm lint/template + kubeconform. Zero Checkov skips are expected for PR #2 raw manifests; any unavoidable false positive must be a narrow inline skip with rationale documented in the PR report.
- CI also runs `bash -n scripts/validate-k8s.sh` and `bash -n clusters/dev/bootstrap/bootstrap.sh`, yamllint, actionlint, Terraform fmt/validate/TFLint/Checkov, and Gitleaks. No `terraform apply` runs in CI. The `local-platform` job runs the platform in a kind cluster.

## Consequences

- **Bootstrap order matters:** Terraform apply/add-on migration and Argo CD bootstrap are manual operator actions. CI needs no AWS credentials.
- **Bootstrap capacity:** lab uses one bootstrap system node and one replica of Karpenter/LBC/metrics-server to avoid Pending replicas; production should scale the system node group to at least two nodes across two AZs and then raise replicas/PDBs.
- **Cost controls:** Spot preferred by weight 80 with CPU/memory NodePool limits; On-Demand capped at 4 CPU/16Gi; consolidation enabled. Karpenter nodes use Project 1 CMK and stay private.
- **Follow-ups in PR #3:** gateway Helm chart and tolerations, upstream MCP target and NetworkPolicy hostname updates, ServiceMonitors/dashboard/Loki, observability Application wave 0, and full CKA operational runbooks.
