# Runbook 03 - Pod Troubleshooting Playbook

- **Audience:** platform operator / on-call engineer
- **Scope:** pods in `argocd`, `apps`, `observability`, `platform`,
  `external-secrets`, and `kube-system` on `eks-gitops-dev`
- **CKA alignment:** workload troubleshooting, scheduling, probes, Services and
  DNS, NetworkPolicy/CNI, logs and events, resource limits
- **Related:** [Runbook 01](01-etcd-and-control-plane-backup-awareness.md),
  [Runbook 02](02-zero-downtime-upgrade-drill.md),
  [ADR-003](../adr/ADR-003-gitops-secrets-and-observability.md)

> Never paste Secret values, decoded `data` fields, kubeconfigs, database URLs,
> JWT keys, or KEKs into tickets/chat. Use `kubectl get ... -o jsonpath` only to
> check key names or readiness, never to print values.

## 1. First five minutes: scope and triage

```bash
# What is broken and where?
kubectl get pods -A -o wide | grep -Ev 'Running|Completed' || true
kubectl get applications -n argocd -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status'
kubectl get events -A --sort-by=.lastTimestamp | tail -n 40

# Focus pod: status, conditions, events, container states
kubectl -n apps describe pod -l app.kubernetes.io/name=mcp-oauth21-security-gateway
kubectl -n apps get pods -l app.kubernetes.io/name=mcp-oauth21-security-gateway -o wide
```

Classify the symptom before changing anything:

| Symptom | Likely layer | Start here |
| --- | --- | --- |
| `Pending` | Scheduler, taints, resources, PDB | Section 2 |
| `ImagePullBackOff`/`ErrImagePull` | Image registry, ECR endpoints, pull policy | Section 3 |
| `CrashLoopBackOff`/restarts | Config, secrets, probes, dependencies | Sections 4-6 |
| `Running` but unreachable | Service selector/port, NetworkPolicy, DNS, readiness | Sections 5-8 |
| Argo CD `Degraded`/`OutOfSync` | Sync error, immutable field, CRD/webhook ordering | Section 9 |
| ESO sync failure | Pod Identity, IAM/KMS, secret key, ClusterSecretStore | Section 7 |
| Elevated 5xx / auth denies | Gateway dependencies, OAuth/policy, postgres, upstream | Sections 6, 8, 10 |

## 2. Pending pods: scheduling and capacity

1. Read the scheduler message from `describe pod` (`FailedScheduling`) and
   events.
2. **Taints/tolerations:** Karpenter workload NodePools carry
   `dedicated=workloads:NoSchedule`. Gateway chart pods include that toleration;
   the upstream stub also needs to run (it inherits the chart toleration only if
   configured; check `kubectl -n apps get deployment mcp-upstream -o yaml`). A
   pod without the toleration stays Pending on workload nodes.
   ```bash
   kubectl get nodes -o custom-columns='NAME:.metadata.name,TAINTS:.spec.taints[*].key,READY:.status.conditions[-1].status'
   kubectl get nodepools.karpenter.sh -o yaml
   kubectl get nodeclaims.karpenter.sh
   ```
3. **Karpenter capacity:** verify NodePool limits (`spec.limits.cpu/memory`),
   NodeClass subnet/SG discovery tags, interruption queue, and Karpenter
   controller logs:
   ```bash
   kubectl -n kube-system logs deployment/karpenter --tail=100
   ```
   `WhenEmptyOrUnderutilized` consolidation may remove a node and launch a new
   one; temporary Pending while capacity is created is normal. Persistent
   Pending with `no instance type satisfied requirements` means the NodePool
   requirements or Spot capacity need adjustment in Git.
4. **Requests/limits and quotas:** check container requests against allocatable
   capacity and any `ResourceQuota`/`LimitRange`.
   ```bash
   kubectl describe node <node> | sed -n '/Allocated resources/,/Events/p'
   kubectl -n apps get resourcequota,limitrange
   ```
5. **Topology/affinity/PDB:** gateway has soft zone spread and preferred
   anti-affinity (not hard blockers); PDB `minAvailable: 1` blocks voluntary
   evictions/drains, not scheduling. Single-node clusters can schedule both
   replicas if resources allow.
6. **Pod Security:** `apps` enforces `restricted`, `observability`/`platform`
   enforce `baseline`. A pod rejected by PSA appears in events/ReplicaSet
   status; fix the chart/manifest, never weaken namespace labels ad hoc.

## 3. Image pulls and ECR in the NAT-less VPC

`ImagePullBackOff` / `ErrImagePull` checks:

```bash
kubectl -n apps describe pod -l app.kubernetes.io/name=mcp-oauth21-security-gateway
kubectl get events -n apps --field-selector reason=Failed
```

- **Gateway image:** Project 2 does not publish an image from its own CI. The
  default chart values (`mcp-oauth21-security-gateway:1.0.0`) are a placeholder
  until an operator builds and pushes the distroless image to ECR (or another
  registry reachable through Project 1 endpoints) and sets `image.repository`,
  a non-`latest` tag, and preferably `image.digest` in Git.
- **ECR private endpoints:** Project 1/Terraform provide interface endpoints for
  `ecr.api` and `ecr.dkr` plus S3 gateway endpoint for image layers; there is no
  NAT Gateway. Verify endpoints exist and are `available`:
  ```bash
  aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=<project1-vpc-id> \
    --query 'VpcEndpoints[].{Service:ServiceName,State:State}'
  ```
- **Default tag + `pullPolicy: Always`** is intentional for immutable redeploys;
  a missing tag or digest mismatch will keep failing. Confirm the digest exists
  in ECR.
- **Python stub image:** `python:3.12-alpine` is digest-pinned in chart values;
  if the registry is unreachable in a locked-down environment, mirror it to ECR
  and override `upstreamStub.image.repository`/`digest`.

## 4. CrashLoopBackOff and configuration errors

```bash
kubectl -n apps logs deployment/mcp-oauth21-security-gateway --all-containers --tail=100
kubectl -n apps logs deployment/mcp-oauth21-security-gateway --previous --tail=100
kubectl -n apps get events --sort-by=.lastTimestamp | tail -n 30
```

For the gateway, check in this order:

1. **Required runtime env/secret keys exist** (names only, not values):
   ```bash
   kubectl -n apps get externalsecret gateway-runtime-secrets
   kubectl -n apps get secret gateway-runtime-secrets -o jsonpath='{.data}' | tr ',' '\n' | cut -d: -f1
   ```
   Expected key names: `GATEWAY_DATABASE_URL`, `GATEWAY_JWT_PRIVATE_KEY`,
   `GATEWAY_TRACE_KEK`. Project 2 rejects `production` mode if any is missing,
   if base64url key length is not 32 bytes, or if issuer/audience/upstream are
   omitted. The chart supplies `GATEWAY_ENV=production`, `GATEWAY_OAUTH_ISSUER`,
   `GATEWAY_AUDIENCE`, `GATEWAY_UPSTREAM_MCP_URL`, `GATEWAY_UPSTREAM_TIMEOUT`,
   `GATEWAY_POLICY_PATH`, `GATEWAY_TRACE_KEY_ID`, and `OTEL_SERVICE_NAME`.
2. **Policy file mount:** `GATEWAY_POLICY_PATH=/app/configs/policy.json` must
   match the ConfigMap volume (`/app/configs`) and key (`policy.json`). Policy
   changes trigger a rollout through the `checksum/policy` annotation.
3. **Database reachability:** `/readyz` checks store readiness; liveness uses
   `/healthz`. RDS is private and reachable only from the VPC subnets allowed by
   the chart NetworkPolicy (`10.20.2.0/24`, `10.20.3.0/24`, TCP 5432). Verify
   RDS status and credentials; never print `GATEWAY_DATABASE_URL`.
4. **Probe loops:** liveness failure restarts the pod; readiness failure removes
   it from Service endpoints without restarting. `describe pod` shows recent
   probe failures. Confirm `/healthz` and `/readyz` via port-forward when the
   pod is Running.
5. **Read-only filesystem:** the distroless gateway expects no writable paths
   except the read-only policy mount; the Python stub gets `/tmp` via emptyDir
   because `readOnlyRootFilesystem: true` is enforced.

## 5. Probes, Services, endpoints, and DNS

```bash
kubectl -n apps get svc mcp-oauth21-security-gateway -o wide
kubectl -n apps get endpointslices -l kubernetes.io/service-name=mcp-oauth21-security-gateway
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway 8080:8080
# In another shell:
curl -fsS http://127.0.0.1:8080/healthz
curl -fsS http://127.0.0.1:8080/readyz
# Metrics are only on the internal port (not the public Service port):
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway 9090:9090
curl -fsS http://127.0.0.1:9090/metrics | grep '^gateway_' | head
```

- **Empty endpoints:** readiness failing, wrong selector labels
  (`app.kubernetes.io/name`, `app.kubernetes.io/instance`), or network policy
  blocking kubelet probes. Gateway NetworkPolicy allows 8080 from the VPC CIDR
  and 9090 from `observability`.
- **Public `/metrics` returns 404 by design:** metrics live on `:9090` only.
- **CoreDNS:** test in-cluster DNS with a temporary debug pod or `kubectl run`:
  ```bash
  kubectl -n apps run dns-debug --rm -it --restart=Never --image=busybox:1.36 -- \
    nslookup mcp-upstream.apps.svc.cluster.local
  kubectl -n kube-system get pods -l k8s-app=kube-dns
  kubectl -n kube-system logs deployment/coredns --tail=50
  ```
  Remember `apps`, `observability`, and `platform` default-deny egress except
  explicit policies; the chart gateway NetworkPolicy allows DNS to `kube-dns`.

## 6. Gateway request failures and upstream MCP

- **Symptom: MCP requests fail after auth succeeds.**
  - Confirm the in-cluster upstream stub is Ready:
    `kubectl -n apps get deployment,svc,endpoints mcp-upstream`.
  - Default `config.upstreamMcpUrl` is
    `http://mcp-upstream.apps.svc.cluster.local:8080/mcp`; there is **no NAT
    Gateway and no external upstream egress**. A real upstream must be an
    in-cluster Service (or reachable through approved Project 1 VPC endpoints).
  - Chart NetworkPolicy permits gateway egress only to DNS, RDS subnets, and the
    configured `upstreamNamespace`/`upstreamPodLabels`/`upstreamPort`. If you
    point at a different Service, update those values in Git.
  - Stub logs: `kubectl -n apps logs deployment/mcp-upstream --tail=50`.
    The stub answers JSON-RPC `initialize`, `ping`, `tools/list`, `tools/call`
    and `/healthz`.
- **OAuth 401/403 spikes:** compare `gateway_oauth_rejections_total` by
  `reason` and `gateway_oauth_events_total` in Grafana/Prometheus. Check
  `GATEWAY_OAUTH_ISSUER`/`GATEWAY_AUDIENCE` match the token issuer/audience and
  clock skew; ensure clients use the configured OAuth flow.
- **MCP denies/rate limits:** inspect `gateway_mcp_decisions_total{decision=...}`
  and the mounted `policy.json` ConfigMap. `billing.refund` is intentionally
  unavailable to `support-triage` in the example policy; `tickets.update`
  critical priority is intentionally denied.
- **Audit errors:** `gateway_audit_operations_total{outcome="error"}` rising
  means PostgreSQL or trace KEK encryption/persistence is failing; check RDS
  health and ESO secret sync. Do not rotate the KEK casually: historical audit
  rows require the matching KEK to decrypt.

## 7. External Secrets Operator and EKS Pod Identity

```bash
kubectl -n apps get externalsecret gateway-runtime-secrets -o yaml
kubectl -n observability get externalsecret grafana-admin -o yaml
kubectl -n external-secrets get pods
kubectl -n external-secrets logs deployment/external-secrets --tail=100
kubectl get clustersecretstore aws-secretsmanager -o yaml
```

Common failure modes and checks:

- **`SecretStore`/`ClusterSecretStore` not valid:** the lab store
  `aws-secretsmanager` uses EKS Pod Identity with **no** `auth` or
  `serviceAccountRef` block; ESO inherits credentials from the Pod Identity
  association on `external-secrets/external-secrets`.
- **`AccessDenied`:** IAM role must allow `secretsmanager:GetSecretValue` and
  `DescribeSecret` on the four exact secret ARNs and `kms:Decrypt` on the
  Project 1 CMK only with `kms:ViaService=secretsmanager.ap-south-1.amazonaws.com`.
  The Grafana admin secret (`<name>/grafana/admin`) is included in that scope.
- **Secret name mismatch:** Terraform creates
  `eks-gitops-dev/gateway/database-url`, `.../gateway/jwt-private-key`,
  `.../gateway/trace-kek`, and `.../grafana/admin`. Remote refs in the chart and
  `platform/observability/secrets/grafana-admin-external-secret.yaml` must match
  `local.name` (`<name_prefix>-<environment>`).
- **Status `SecretSyncedError`:** read the `status.conditions[].message` in
  `describe externalsecret`, not Secret values.
- **Grafana login drift:** Grafana uses `admin.existingSecret: grafana-admin`
  with keys `admin-user` and `admin-password`, sourced from the ESO-synced
  Secret. Never set `grafana.adminPassword` in values; it would create plaintext
  or render-time random drift.

## 8. Cilium, Hubble, and NetworkPolicy

```bash
# Cilium agent/operator health
kubectl -n kube-system get pods -l k8s-app=cilium -o wide
kubectl -n kube-system exec ds/cilium -- cilium-dbg status --all-health
kubectl -n kube-system exec ds/cilium -- cilium-dbg endpoint list | head

# Live flow observation (Hubble CLI via port-forward or cilium-dbg)
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 2>/dev/null || true
hubble observe --namespace apps --last 100
kubectl -n kube-system exec ds/cilium -- hubble observe --last 50 --verdict DROPPED
```

Common patterns:

- `DROPPED` flows between `observability` and `apps:9090` → check Prometheus
  egress policy `platform/network-policies/observability/30-allow-metrics-scraping.yaml`
  and the gateway chart NetworkPolicy ingress on 9090.
- `DROPPED` flows from gateway to upstream stub → check `upstreamPodLabels`
  (`app.kubernetes.io/name: mcp-upstream-stub`), namespace `apps`, port 8080,
  and the stub NetworkPolicy (`mcp-upstream-allow`). Gateway egress policy uses
  the chart's `networkPolicy.upstream*` values; if you deploy a different
  upstream, update values in Git.
- `DROPPED` DNS → check `10-allow-dns.yaml` and CoreDNS labels.
- Prometheus cannot scrape kubelet/cAdvisor or CoreDNS → verify VPC CIDR 10250
  and `kube-system` 9153 egress in `30-allow-metrics-scraping.yaml`. Cilium
  agent/operator/Hubble metrics Services only exist because
  `prometheus.metricsService` / `operator.prometheus.metricsService` are true in
  `platform/cilium/values.yaml`; ServiceMonitors live in
  `platform/observability/config/` so CRDs exist first.
- Karpenter metrics: ServiceMonitor selects `kube-system` Service `karpenter`
  port `http-metrics` (8080); egress port 8080 is allowed in the observability
  metrics policy.
- Do not disable policies to "test"; use Hubble flow verdicts and adjust the
  narrow policy in Git instead.

## 9. Argo CD, CRDs, and observability components

- **Application status:**
  ```bash
  kubectl -n argocd get applications
  kubectl -n argocd describe application observability
  kubectl -n argocd logs deployment/argo-cd-argocd-application-controller --tail=100
  ```
- **Sync waves:** namespaces `-40`, Cilium `-30`, LBC/metrics-server `-20`,
  Karpenter/ESO `-10`, NodePools/ESO config/network policies `-5`,
  observability secrets `-2`, kube-prometheus-stack/CRDs `0`, Loki `5`,
  Alloy/observability config `10`, gateway chart `15`. A `ServiceMonitor` or
  `PrometheusRule` application syncing before KPS CRDs exist shows
  `no matches for kind`; let earlier waves complete rather than applying raw CRs
  manually.
- **Prometheus:** `kubectl -n observability get prometheus,servicemonitors,prometheusrules`;
  check `Prometheus` status and targets via port-forward
  `svc/kube-prometheus-stack-prometheus 9090:9090` (`/api/v1/targets`).
- **Grafana:** `kubectl -n observability get deployment kube-prometheus-stack-grafana`;
  logs; port-forward `svc/kube-prometheus-stack-grafana 3000:80`. Dashboard
  ConfigMap must carry label `grafana_dashboard: "1"`; sidecar search namespace
  is `ALL`.
- **Loki:** `kubectl -n observability get statefulset,pods,svc loki`; `/ready`
  check; logs. If Loki is OOMKilled, check memory limits and ingestion volume;
  it is single-binary `emptyDir` lab mode (no persistence beyond pod lifetime).
- **Alloy:** `kubectl -n observability logs deployment/alloy -c alloy --tail=100`.
  It collects pod logs through the Kubernetes API (`loki.source.kubernetes`) and
  needs the ServiceAccount token plus `pods`/`pods/log` get/list/watch RBAC. Do
  not add hostPath/root mounts; baseline PSA rejects hostPath and the API-based
  approach needs no host access.
- **Alertmanager:** single replica with default `null` receiver in the lab;
  alerts are visible in Alertmanager UI via port-forward
  `svc/kube-prometheus-stack-alertmanager 9093:9093`. Wiring pager/email is an
  operator extension documented in ADR-003.

## 10. Logs, audit, and traces

- **Pod logs:** `kubectl logs` is quickest for a single pod; Loki/Grafana
  queries `{namespace="apps", app="mcp-oauth21-security-gateway"}` (labels from
  Alloy relabeling) for retention up to 168h. Loki data is `emptyDir`; do not
  rely on it as durable audit storage.
- **Events:** `kubectl get events -A --sort-by=.lastTimestamp` is the first
  source for scheduling, probe, image pull, and mount failures.
- **Gateway metrics (Prometheus):**
  - `gateway_http_requests_total` (route, status_class)
  - `gateway_http_request_duration_seconds_bucket` (route, latency histogram)
  - `gateway_oauth_events_total` (event)
  - `gateway_oauth_rejections_total` (reason)
  - `gateway_mcp_decisions_total` (decision)
  - `gateway_audit_operations_total` (operation, outcome)
- **Alerts in `platform/observability/config/prometheus-rules-gateway.yaml`:**
  p95 latency > 1.5s for 10m; 5xx ratio > 5% for 5m; OAuth rejection rate > 1/s
  for 5m; MCP deny/method_denied/rate_limited > 0.5/s for 5m; any audit
  operation errors for 5m.
- **Traces:** set `config.otelExporterOtlpEndpoint` to an in-cluster OTLP
  collector; the chart emits `OTEL_SERVICE_NAME` and does not require an
  external collector for lab startup. If enabled, add egress NetworkPolicy to
  the collector port.
- **EKS audit logs:** query the KMS-encrypted CloudWatch log group from
  Terraform output `cloudwatch_log_group_name` for API calls (who deleted what,
  RBAC denials). Use AWS CLI/console; never print secret payloads.

## 11. Escalation and data collection

If the issue is not resolved after one pass through this playbook:

1. Capture `kubectl get pods -A -o wide`, recent events, Argo CD Application
   conditions, Cilium `status`, and relevant controller logs with timestamps.
2. Note the deployed commit SHA, Terraform plan/apply state, and whether a
   change window is active.
3. Redact Secret values, decoded fields, kubeconfigs, account IDs, and personal
   data before attaching diagnostics to a ticket.
4. For a full lab reset, use [teardown](../../scripts/teardown.sh) and
   [Runbook 01](01-etcd-and-control-plane-backup-awareness.md) recovery steps;
   never improvise destructive cluster surgery during an incident.
