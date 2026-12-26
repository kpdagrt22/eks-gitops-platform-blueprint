# Observability Stack (`observability` namespace)

Monitoring and logs for the gateway and the platform, with small settings for a
lab. Argo CD installs everything from this repository, and no secret is in Git.

**What an alert means and what to do:** [docs/alerts.md](../../docs/alerts.md).

Prometheus, Alertmanager and Grafana also run in the local cluster, where CI
checks that the alerts arrive. Loki and Alloy only run on EKS, and are only
checked against their schemas.

## Components

| Component | Chart / image | Argo CD Application | Wave | Notes |
| --- | --- | --- | --- | --- |
| kube-prometheus-stack | chart `96.9.1` (`v0.96.0`), Prometheus `v3.17.0-distroless`, Grafana `15.5.0` | `observability` (`clusters/dev/applications/60-observability.yaml`) | `0` | CRDs, Operator, Prometheus, Alertmanager, Grafana, kube-state-metrics; node-exporter and EKS-managed control-plane scrape targets disabled |
| Loki | chart `7.7.0`, image `3.6.20` (`loki.image.tag` explicitly overridden) | `loki` (`65-loki.yaml`) | `5` | Single-binary, filesystem TSDB schema v13, 168h retention, `emptyDir` `/var/loki` |
| Grafana Alloy | chart `1.17.0` (`v1.23.0`) | `alloy` (`66-alloy.yaml`) | `10` | Single-replica Deployment; API-based pod log collection (no root/hostPath) |
| Dashboards / rules / ServiceMonitors | Raw manifests | `observability-config` (`70-observability-config.yaml`) | `10` | Dashboards "Security" and "MCP OAuth 2.1 Security Gateway", alerts, ServiceMonitors for Cilium, Hubble, Kyverno, Falcosidekick and Karpenter |
| Grafana admin ExternalSecret | Raw manifest | `observability-secrets` (`58-observability-secrets.yaml`) | `-2` | Syncs `eks-gitops-dev/grafana/admin` into Secret `grafana-admin` |

Promtail is intentionally **not used**: Helm chart `6.17.1` is marked deprecated
and the upstream project is retired; Alloy is the supported replacement.

## Files

- `kube-prometheus-stack/values.yaml` — values for the Prometheus community
  chart. `grafana.admin.existingSecret: grafana-admin` avoids a Helm-generated
  random admin password on every render. Prometheus selectors are released
  (`*NilUsesHelmValues: false`) so ServiceMonitors and PrometheusRules anywhere
  in the cluster are discovered. ClusterIP Grafana is port-forwarded in the lab;
  no Grafana Ingress/admin password is committed.
- `loki/values.yaml` — `deploymentMode: SingleBinary`; read/write/backend
  replicas `0`; `singleBinary.extraVolumes`/`extraVolumeMounts` provide an
  `emptyDir` at `/var/loki` so the read-only root filesystem works. Caches,
  canary, test, gateway, MinIO, and self-monitoring ServiceMonitor are off.
- `alloy/values.yaml` — `controller.type: deployment`, one replica, non-root
  `65532:65532`, read-only rootfs with `/tmp` emptyDir, RuntimeDefault seccomp,
  dropped capabilities, no hostPath mounts. Pipeline: `discovery.kubernetes`
  (role `pod`) → `discovery.relabel` → `loki.source.kubernetes` →
  `loki.process` (`cluster=eks-gitops-dev`) → `loki.write` to
  `http://loki.observability.svc.cluster.local:3100/loki/api/v1/push`. RBAC is
  narrowed to `pods` and `pods/log` get/list/watch; the ServiceAccount token is
  mounted only because API-based log streaming requires it.
- `secrets/grafana-admin-external-secret.yaml` — ESO `ExternalSecret` for
  `grafana-admin` using `ClusterSecretStore/aws-secretsmanager`.
- `config/grafana-dashboard-gateway.yaml` — ConfigMap labeled
  `grafana_dashboard: "1"`; Grafana's dashboard sidecar loads it from any
  namespace. The JSON dashboard charts all six gateway metric families.
- `config/grafana-dashboard-security.yaml` — the numbers behind the security
  alerts, from all four layers.
- `config/prometheus-rules-gateway.yaml` — alerts for p95 latency and 5xx ratio.
- `config/prometheus-rules-security.yaml` — [alerts for security events](../../docs/alerts.md).
  `tests/security-alerts.yaml` has their tests, and `make alerts-test` runs them.
- `config/servicemonitor-cilium-agent.yaml`,
  `config/servicemonitor-cilium-operator.yaml`,
  `config/servicemonitor-hubble.yaml`,
  `config/servicemonitor-karpenter.yaml` — raw `monitoring.coreos.com/v1`
  ServiceMonitors selecting Services in `kube-system`.
- `config/servicemonitor-kyverno.yaml`,
  `config/servicemonitor-falcosidekick.yaml` — the same for `security`.

## Gateway Metrics and Alerts

ServiceMonitor `apps/mcp-oauth21-security-gateway` scrapes `:9090/metrics` every
30s. The public `:8080/metrics` path returns `404` by design.

| Metric family | Dashboard | Alert |
| --- | --- | --- |
| `gateway_http_requests_total` | HTTP requests by route/status class | `MCPGatewayHigh5xxRate` (>5% for 5m) |
| `gateway_http_request_duration_seconds_bucket` | Latency p50/p95/p99 | `MCPGatewayHighP95Latency` (>1.5s for 10m) |
| `gateway_oauth_events_total` | OAuth events | `StolenTokenUsed` |
| `gateway_oauth_rejections_total` | Rejections by reason | `SignInsRefused` |
| `gateway_mcp_decisions_total` | MCP decisions | `AgentRefused` |
| `gateway_audit_operations_total` | Audit encrypt/persist | `AuditRecordFailed` |
| `gateway_tools_not_approved` | Changed tools right now | `ToolChanged` |

Alertmanager runs with a `null` receiver in the lab so alert state is visible and
rule evaluation is testable without shipping credentials to Slack/PagerDuty.
Wire a receiver in the operator overlay for real paging. Prometheus retention is
24h and Loki retention is 168h on `emptyDir`; neither is a backup or durable
audit store (see Runbook 01).

## Access

All services are ClusterIP. Use port-forward from an operator workstation with a
valid kubeconfig; the VPC CIDR ingress NetworkPolicy allows Grafana `3000` and
Prometheus `9090` for port-forward/internal lab access.

```bash
# Grafana -> http://127.0.0.1:3000
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80
# Admin username/password (read from the ESO-synced Secret; do not paste/commit):
kubectl -n observability get secret grafana-admin \
  -o jsonpath='{.data.admin-user}' | base64 -d; echo
kubectl -n observability get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | base64 -d; echo

# Prometheus -> http://127.0.0.1:9090
kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090:9090
# Alertmanager -> http://127.0.0.1:9093
kubectl -n observability port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
# Loki API -> http://127.0.0.1:3100/ready
kubectl -n observability port-forward svc/loki 3100:3100
```

## Pod Security and NetworkPolicy

- Namespace `observability` enforces `baseline` PSA (audit/warn `restricted`).
  `nodeExporter` is disabled because it uses hostPath/host namespaces; Alloy
  uses the Kubernetes API instead of hostPath; Loki and Alloy run non-root with
  RuntimeDefault seccomp and read-only root filesystems.
- Policies in `platform/network-policies/observability/`: default-deny, DNS,
  Cilium kube-apiserver egress, Prometheus scrape egress (apps `9090`, platform
  `9090`/`10250`, kube-system `8080`/`9153`, VPC `10250`/`9962`/`9963`/`9965`),
  intra-namespace traffic, Prometheus Operator webhook ingress from the VPC CIDR
  (`10250`), and UI/operator ingress on `3000`/`9090`. External ingress remains
  denied.
- Prometheus scrapes gateway pods only through their chart NetworkPolicy
  (observability namespace → port `9090`). Alloy reaches the Kubernetes API for
  pod discovery/logs and Loki `:3100` inside the namespace; Loki is not exposed
  outside the namespace.

## Cost and Production Notes

Lab cost controls: single replicas, emptyDir storage everywhere, Prometheus 24h
retention, no node-exporter, no cache/MinIO/canary/gateway components in Loki,
no persistent volumes (no EBS CSI dependency), no NAT Gateway or external log
SaaS. Production follow-ups: HA Prometheus/Alertmanager, durable Loki storage
(S3 via Project 1 gateway endpoint or EBS CSI), Alertmanager receiver secrets,
node-exporter with an explicit PSA decision, and Grafana SSO instead of local
admin credentials.

See [ADR-003](../../docs/adr/ADR-003-gitops-secrets-and-observability.md) for
decisions/tradeoffs and [Runbook 03](../../docs/runbooks/03-pod-troubleshooting-playbook.md)
for troubleshooting.
