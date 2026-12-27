# ADR-003: GitOps Secrets, Gateway Workload Hardening, and Observability

- **Status:** Accepted
- **Date:** 2026-12-21
- **Scope:** Mega-PR #3 (`feat/gateway-observability-and-runbooks`)
- **Related:** ADR-001 EKS foundation, ADR-002 Cilium/Karpenter/GitOps platform,
  Project 1 landing zone, Project 2 `mcp-oauth21-security-gateway`

## Context

Mega-PR #1 provisioned the private EKS `1.36` cluster, KMS-encrypted RDS
PostgreSQL 16, and three Secrets Manager entries for the gateway. Mega-PR #2
added the GitOps platform layer: Cilium `1.20.6`, Karpenter `1.15.5`, Argo CD
`10.20.12`, External Secrets Operator `2.15.0`, AWS Load Balancer Controller
`3.8.0`, metrics-server `3.14.0`, default-deny network baselines, and an
`observability` AppProject/namespace placeholder. Mega-PR #3 must deliver the
final operational layer:

- A hardened Helm chart for the Project 2 OAuth 2.1 + MCP security gateway,
  GitOps-managed through Argo CD, with no plaintext `Secret` manifests.
- Metrics, logs, dashboards, alerts, and log shipping that fit a NAT-less,
  cost-minimal lab and the existing Pod Security Admission (PSA) profiles.
- CKA-oriented runbooks, guarded teardown, and CI checks that validate every
  rendered chart, CRD instance, and hardened workload.

Constraints carried over from earlier decisions: no `terraform apply` or live
AWS mutation in CI, zero plaintext credentials in Git, pinned tool/chart
versions, SHA-pinned GitHub Actions, and a disposable-lab bias with a clear
production hardening path.

## Decisions

### 1. Secrets stay in AWS Secrets Manager and flow through ESO

Terraform defines five KMS-encrypted Secrets Manager entries under
`${name_prefix}-${environment}` (`eks-gitops-dev` in the lab):

| Secret | Consumer | Keys |
| --- | --- | --- |
| `<name>/gateway/database-url` | Gateway chart `ExternalSecret` | `GATEWAY_DATABASE_URL` |
| `<name>/gateway/jwt-private-key` | Gateway chart `ExternalSecret` | `GATEWAY_JWT_PRIVATE_KEY` |
| `<name>/gateway/trace-kek` | Gateway chart `ExternalSecret` | `GATEWAY_TRACE_KEK` |
| `<name>/gateway/approvers` | Gateway chart `ExternalSecret` | `GATEWAY_APPROVERS` (bcrypt hashes only) |
| `<name>/mcp-servers/approvers` | `platform/mcp-server` `ExternalSecret`, for each gateway of `mcp-servers/` | `GATEWAY_APPROVERS`, only those of its own agents |
| `<name>/mcp-servers/<server>/<KEY>` | `platform/mcp-server` `ExternalSecret`, only for that server | The variables under `secrets` in its file |
| `<name>/grafana/admin` | `platform/observability/secrets` `ExternalSecret` | JSON `admin-user`, `admin-password` |

- ESO runs as `external-secrets/external-secrets` with an EKS Pod Identity
  association. The `ClusterSecretStore` `aws-secretsmanager` has **no** `auth`
  or `serviceAccountRef` block; ESO uses the Pod Identity credentials.
- The ESO IAM role is scoped to these secrets (for the MCP servers, to the
  prefix `<name>/mcp-servers/`) and to `kms:Decrypt` on the Project 1 CMK with
  `kms:ViaService=secretsmanager.<region>.amazonaws.com`.
- Terraform generates the Grafana admin password with `random_password` and
  stores `{admin-user, admin-password}` JSON in Secrets Manager. The
  `kube-prometheus-stack` values set `grafana.admin.existingSecret: grafana-admin`;
  without it, the Grafana subchart generates a random `adminPassword` via Helm
  `randAlphaNum` on every render, causing Argo CD drift and tempting plaintext
  values into Git.
- The gateway `ExternalSecret` is rendered by the gateway Helm chart (replacing
  the PR #2 scaffold `apps/gateway/external-secret.yaml`) so secret wiring and
  workload ownership stay in one Application. The `apps` AppProject explicitly
  does not whitelist the `Secret` kind; ESO owns the generated Secret in-cluster.
- `grafana-admin` is created by a wave `-2` Application so it exists before the
  wave `0` kube-prometheus-stack Grafana pod starts.
- No plaintext Kubernetes `Secret` manifests, tokens, database URLs, signing
  keys, or KEKs exist in Git; Terraform state is git-ignored and treated as
  sensitive. The lab keeps a `CKV2_AWS_57` Checkov skip for each generated
  secret because a rotation Lambda is out of scope for the disposable lab; the
  production recommendation is rotation/SSO.

### 2. Gateway chart hardening and in-cluster upstream stub

> **Changed on 2026-12-26:** the gateway now publishes its own chart, which
> replaces the copy that this section describes. The settings are in
> `apps/gateway/`, and the stub is in `apps/mcp-upstream/`.

`charts/mcp-oauth21-security-gateway` (chart `0.2.0`, app `0.2.0`) packages the
Project 2 image contract:

- **Pod/container security:** `runAsNonRoot`, user/group `65532:65532`,
  `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`,
  `privileged: false`, `capabilities.drop: [ALL]`, `seccompProfile:
  RuntimeDefault`, `automountServiceAccountToken: false`, no host namespaces or
  hostPath. This satisfies the `restricted` PSA enforced by the `apps` namespace.
- **Availability:** two replicas, `RollingUpdate` `maxUnavailable: 0`, PDB
  `minAvailable: 1`, HPA `2-5` on CPU/memory, soft zone topology spread,
  preferred pod anti-affinity, explicit CPU/memory requests+limits, and
  Karpenter workload toleration `dedicated=workloads:NoSchedule`.
- **Runtime contract:** ports `8080` (public HTTP: `/healthz`, `/readyz`,
  OAuth/MCP) and `9090` (metrics only; public `/metrics` returns `404`), probes
  on `/healthz`/`/readyz`, policy ConfigMap mounted read-only at
  `/app/configs/policy.json` with a checksum rollout annotation, and env vars
  `GATEWAY_ENV=production`, `GATEWAY_OAUTH_ISSUER`, `GATEWAY_AUDIENCE`,
  `GATEWAY_UPSTREAM_MCP_URL`, `GATEWAY_UPSTREAM_TIMEOUT`, `GATEWAY_POLICY_PATH`,
  `GATEWAY_TRACE_KEY_ID`, `OTEL_SERVICE_NAME`.
- **Chart-owned observability/networking:** `ServiceMonitor` (port `metrics`,
  `/metrics`, 15s), ServiceMonitor-selector compatibility with the KPS
  Prometheus, default-deny `NetworkPolicy` plus explicit allows (ALB/VPC to
  gateway `8080`, `observability` to gateway `9090`, DNS, RDS `5432`, upstream),
  and an optional ALB `Ingress` disabled by default with `certificateArn`/host
  values.
- **NAT-less upstream:** Project 2 accepts `http`/`https` upstream URLs in all
  environments and requires the setting explicitly in production. The chart
  defaults `config.upstreamMcpUrl` to
  `http://mcp-upstream.apps.svc.cluster.local:8080/mcp` and deploys an optional
  hardened `upstreamStub` (enabled by default, single replica, Python 3.12
  Alpine digest-pinned, non-root `65532`, read-only rootfs, dropped
  capabilities, RuntimeDefault seccomp, `/tmp` emptyDir, `/healthz` probes, no
  ServiceAccount token, closed egress by default-deny). The stub mirrors
  Project 2's `dev-upstream` JSON-RPC responder (`initialize`, `ping`,
  `tools/list`, `tools/call`) and needs no internet egress.
- **Real upstream migration:** set `upstreamStub.enabled=false`, point
  `config.upstreamMcpUrl` at an in-cluster MCP Service, and align
  `networkPolicy.upstreamNamespace`, `upstreamPodLabels`, and `upstreamPort`.
  No external FQDN/NAT policy is required.
- **Image supply chain:** the chart uses the published image of the Project 2
  release `v0.2.0`, pinned by digest. Nodes without internet access need a copy
  in ECR; the digest stays the same. The rendered Deployment carries one narrow
  inline Checkov skip (see "Validation" below).
- **AppProject:** `apps` allows Git source only, namespace `apps` only, no
  cluster-scoped resources, no `Secret` kind; chart kinds (ConfigMap, Service,
  ServiceAccount, Deployment, HPA, PDB, Ingress, NetworkPolicy, ExternalSecret,
  ServiceMonitor) are all whitelisted.

### 3. Observability stack: cost-minimal lab, production-ready interfaces

Versions verified on 2026-12-21 and pinned in Application manifests and
`scripts/validate-k8s.sh`:

| Component | Helm chart | App/image | Notes |
| --- | --- | --- | --- |
| kube-prometheus-stack | `96.9.1` | Prometheus `v0.96.0` chart app; images Prometheus `v3.17.0-distroless`, Grafana chart `15.5.0` | CRDs enabled, Prometheus Operator, Prometheus, Alertmanager, Grafana, KSM, default rules |
| Loki | `7.7.0` | `3.6.20` (explicit `loki.image.tag` override; chart values default to `3.6.11`) | Single-binary, emptyDir `/var/loki` |
| Alloy | `1.17.0` | `v1.23.0` | Single-replica Deployment, API-based pod log collection |
| Promtail | `6.17.1` (deprecated) | `3.5.1` | **Excluded**: Helm index marks deprecated, upstream repository archived/removed; Alloy is the supported replacement |

**kube-prometheus-stack (`platform/observability/kube-prometheus-stack/values.yaml`):**

- `crds.enabled: true`, default rules enabled, KSM enabled.
- `nodeExporter.enabled: false`: node-exporter uses host namespaces/hostPath
  mounts incompatible with the namespace's `baseline` PSA enforce level; the lab
  also avoids its per-node footprint. Production enablement requires an explicit
  PSA/security decision.
- `kubeEtcd`, `kubeControllerManager`, `kubeScheduler`, `kubeProxy` scrape
  targets disabled: EKS owns those control-plane components, and Cilium replaces
  kube-proxy; leaving them enabled produces permanently-down targets. EKS
  `kube-apiserver` (via `kubernetes` Service), `kubelet`, and `CoreDNS` scraping
  remain enabled.
- Grafana: ClusterIP, no persistence, existing admin secret `grafana-admin`,
  sidecar dashboards label `grafana_dashboard=1` across all namespaces.
- Prometheus: 1 replica, 24h retention, emptyDir, selectors set to
  `*NilUsesHelmValues: false` with empty namespace selectors so raw
  ServiceMonitors and PrometheusRules in this repo are honored; Alertmanager
  single replica/emptyDir with lab `null` receiver (operator wires a real
  receiver outside Git).
- Single-replica Prometheus/Alertmanager are intentional lab cost choices; no
  HA or long-term storage is claimed.

**Loki (`platform/observability/loki/values.yaml`):**

- `deploymentMode: SingleBinary`, `singleBinary.replicas: 1`; read/write/backend
  replicas forced to `0` (the chart's default SimpleScalable mode would create
  unused components).
- `loki.image.tag: "3.6.20"` so the deployed image matches the chart
  `appVersion` rather than the lagging default `3.6.1x`.
- `auth_enabled: false`, replication factor `1`, filesystem object store, TSDB
  schema `v13` starting `2024-04-01`, 168h (7-day) retention with compactor.
- `singleBinary.persistence.enabled: false` with explicit `emptyDir` volume
  mounted at `/var/loki` because the chart omits the data mount when persistence
  is disabled while `readOnlyRootFilesystem: true` is enforced.
- `chunksCache`, `resultsCache`, `lokiCanary`, `test`, `gateway`, `minio`, and
  `monitoring.serviceMonitor` disabled. With the gateway disabled, the push/query
  Service is `loki` on port `3100`.
- Non-root UID/GID `10001`, RuntimeDefault seccomp, read-only rootfs, dropped
  capabilities, explicit CPU/memory requests+limits. `emptyDir` is ephemeral by
  design; durable log storage is a production extension (S3 via Project 1 gateway
  endpoint, EBS CSI, or CloudWatch Logs shipping).

**Alloy (`platform/observability/alloy/values.yaml`):**

- Single-replica `Deployment` controller (not DaemonSet) using
  `discovery.kubernetes "pod"` → `discovery.relabel` → `loki.source.kubernetes`
  → `loki.process` (static label `cluster=eks-gitops-dev`) → `loki.write` to
  `http://loki.observability.svc.cluster.local:3100/loki/api/v1/push`.
- `loki.source.kubernetes` tails pod logs **through the Kubernetes API**
  (`pods/log`) and explicitly requires no root, privileged container, hostPath,
  or host log mounts; this fits `baseline` PSA and avoids a DaemonSet/root
  reader. Tradeoff: more kubelet/API log streaming than node file tailing,
  acceptable for the lab. RBAC is narrowed to `pods` and `pods/log`
  get/list/watch (the chart still appends its built-in node metrics rules, but
  no Secrets/ConfigMaps read permissions are granted by our override).
- Security contexts mirror gateway hardening: non-root `65532:65532`,
  RuntimeDefault seccomp, read-only rootfs with `/tmp` emptyDir, drop ALL,
  no privilege escalation; `serviceAccount.automountServiceAccountToken: true`
  is required for API discovery/log streaming. CRDs are not created by Alloy.
- Logging/tracing: metrics in Prometheus, logs in Loki, gateway traces via
  optional OTLP (`OTEL_EXPORTER_OTLP_ENDPOINT` empty by default). No external
  collector or SaaS dependency is introduced.

**Gateway observability:**

- ServiceMonitor in the gateway chart scrapes `/metrics` on port `9090` every
  15s.
- Raw `ServiceMonitor`s in `platform/observability/config` scrape Cilium agent
  (`kube-system` `app.kubernetes.io/name: cilium-agent`, port `metrics` 9962),
  Cilium operator (`io.cilium/app: operator`, `name: cilium-operator`, port
  `metrics` 9963), Hubble (`k8s-app: hubble`, port `hubble-metrics` 9965), and
  Karpenter (`app.kubernetes.io/name: karpenter`, `app.kubernetes.io/instance:
  karpenter`, port `http-metrics` 8080). Cilium values enable
  `prometheus.metricsService: true` and `operator.prometheus.metricsService:
  true`; built-in chart ServiceMonitors stay disabled to avoid CRD-ordering and
  `Capabilities.APIVersions` rendering issues.
- `PrometheusRule` `mcp-oauth21-security-gateway` alerts on p95 latency > 1.5s
  (10m), 5xx ratio > 5% (5m), OAuth rejection rate > 1/s (5m), MCP
  deny/method_denied/rate_limited > 0.5/s (5m), and any audit
  encrypt/persist error (5m).
- Grafana dashboard ConfigMap `grafana-dashboard-mcp-gateway` (label
  `grafana_dashboard: "1"`) covers all six `gateway_*` metric families:
  HTTP request totals, latency histogram quantiles, OAuth events/rejections, MCP
  decisions, and audit operations.

### 4. Sync ordering, network policies, and validation

- **Argo CD waves:** `-40` namespaces, `-30` Cilium, `-20` LBC/metrics-server,
  `-10` Karpenter/ESO, `-5` NodePools/ESO config/network policies, `-2`
  observability secrets (Grafana admin), `0` kube-prometheus-stack (CRDs),
  `5` Loki, `10` Alloy + observability config (ServiceMonitors/Rules/dashboard),
  `15` gateway chart. Monitoring custom resources never render before KPS CRDs
  exist.
- **NetworkPolicies:** PR #2's gateway-specific policies in
  `platform/network-policies/apps` are removed and replaced by chart-owned
  policies because the gateway now lives in a Helm chart. Observability policies
  gain intra-namespace traffic, Prometheus Operator admission webhook
  (VPC CIDR → 10250), and Prometheus egress ports (Karpenter 8080, Cilium
  operator 9963, CoreDNS 9153). UI ingress allows VPC CIDR access to Grafana
  3000 and Prometheus 9090 for `kubectl port-forward`/internal lab use; external
  ingress stays default-denied.
- **Validation:** `scripts/validate-k8s.sh` now lints/templates **10 charts**
  (six existing + local gateway chart + KPS + Loki + Alloy), validates them and
  raw manifests with kubeconform `-strict -summary -kubernetes-version 1.36.0
  -skip CustomResourceDefinition` plus the pinned Datree CRDs-catalog commit
  `6e41066928e40c53fca051e347546547ec96bb43` (confirmed
  `monitoring.coreos.com/servicemonitor_v1` and `prometheusrule_v1` schemas
  exist there). CI runs Checkov Terraform, raw Kubernetes (skipping `charts`),
  and rendered gateway chart scans. The rendered gateway scan has **0 failed
  checks** with exactly one narrow inline annotation skip on the gateway
  Deployment:
  - `CKV_K8S_35` — Project 2's runtime contract consumes the ESO-managed
    secret values as environment variables; the distroless image has no wrapper
    to read mounted files, and no plaintext Secret is stored in Git.

  A second skip, `CKV_K8S_43`, appears only if you empty `image.digest`.

## Consequences

**Positive:**

- One Git commit defines gateway, secrets sync, monitoring, logging, alerts,
  dashboard, network policy, and runbooks; Argo CD reconciles the whole stack
  without plaintext Kubernetes `Secret` manifests.
- Grafana admin credentials no longer drift on every render; ESO IAM scope
  remains explicit and narrow.
- The gateway runs under `restricted` PSA, observability under `baseline`
  without hostPath node-exporter exceptions, and the lab adds no NAT Gateway or
  external log collector.
- Cilium, Hubble, Karpenter, and gateway metrics are scraped with strict CRD
  validation, and five actionable alerts cover latency, errors, OAuth abuse,
  policy denials, and audit failures.
- Everything needed to operate, upgrade, troubleshoot, and destroy the lab is
  documented and statically verified.

**Tradeoffs / risks:**

- Single-replica Prometheus, Alertmanager, Loki, Alloy, and KPS components are
  not HA; node drains can briefly interrupt metrics/logs and Alertmanager has a
  `null` receiver.
- Loki uses emptyDir with 7-day retention; pod restart loses buffered/lab logs.
  Durable log storage/HA is a production follow-up.
- The images come from public registries, which the nodes cannot reach without a
  NAT gateway or a mirror. This repository does not solve that yet.
- Upstream stub is a lab JSON-RPC responder, not a production MCP server. Replace
  it via values and align the chart NetworkPolicy.
- API-based Alloy collection increases kube-apiserver/kubelet log-stream load
  versus node file tailing; for large clusters, switch to a node-based Alloy
  DaemonSet with a documented hostPath/PSA exception or a log collector DaemonSet
  with tightly scoped privileges.
- Cilium `1.20.6`/Karpenter `1.15.5` compatibility with future EKS minors must
  be checked before upgrading; see Runbook 02.
- `terraform destroy`/teardown is destructive; the script requires an explicit
  `CONFIRM_TEARDOWN` value and matching kubeconfig context, but operators must
  still verify the target account/context.
