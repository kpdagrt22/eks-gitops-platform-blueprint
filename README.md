# EKS GitOps Platform Blueprint

[![CI](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/actions/workflows/ci.yml/badge.svg)](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/actions/workflows/ci.yml)

A production-oriented Amazon EKS platform blueprint that pairs hands-on **CKA**
operational depth with **Terraform Associate**-level infrastructure-as-code
discipline. It is the third project in a three-part portfolio and integrates the
first two as real dependencies:

- [Project 1 - `aws-zero-trust-landing-zone-tf`](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf):
  NAT-less VPC, private subnets across two AZs, KMS CMK, VPC endpoints, and
  security baseline.
- [Project 2 - `mcp-oauth21-security-gateway`](https://github.com/kpdagrt22/mcp-oauth21-security-gateway):
  OAuth 2.1 + MCP security gateway with PostgreSQL audit storage, policy engine,
  Prometheus metrics, and a hardened distroless runtime.
- **Project 3 (this repository):** EKS `1.36`, Terraform foundation, Cilium
  overlay CNI, Karpenter, Argo CD App-of-Apps, External Secrets Operator,
  gateway Helm chart, and a complete observability/runbook layer.

> **Status:** Mega-PR #3 (`feat/gateway-observability-and-runbooks`) completes
> the stack: gateway chart + Argo CD Application, kube-prometheus-stack, Loki,
> Alloy, gateway alerts/dashboard, CKA runbooks, guarded teardown, ADR-003, and
> CI validation (10 Helm charts + strict CRDs + Checkov on the rendered gateway).
> CI also starts the platform in a [local cluster](#try-it-without-aws) and calls
> tools through the gateway. **No `terraform apply` or live AWS mutation runs in
> GitHub Actions**, so the AWS parts are only checked statically.

## What happens when somebody tricks an agent

An AI agent for support reads a ticket, and an attacker wrote it. `make attack` plays what comes next, in the [local cluster](#try-it-without-aws). This is the result of a real run. CI repeats it with every change, and fails if a result differs.

| Attack | Result | By | Risk |
| --- | --- | --- | --- |
| A ticket tells the agent to do bad things | **Not covered** | - | MCP06 |
| Read the tickets of another customer | Stopped | the policy of the gateway | MCP02 |
| Use a tool that nobody gave the agent | Stopped | the policy of the gateway | MCP02 |
| The maker of a tool changes its description, to trick the agent | Stopped | the list of approved tools | MCP03 |
| Go around the gateway, straight to the MCP server | Stopped | the network policies (Cilium) | MCP07 |
| Replace the gateway with an image of unknown origin | Stopped | the image policies (Kyverno) | MCP04 |
| Break into the MCP server, open a shell and read its secrets | Seen, not stopped | the alerts (Falco) | MCP01, MCP05 |
| From there, send the data to the internet | Stopped | the network policies (Cilium) | MCP10 |
| Hide the data in names that are looked up (DNS) | Stopped | the network policies (Cilium) | MCP10 |
| Delete the traces from the audit trail | Seen, not stopped | the check of the audit trail | MCP08 |

The numbers are from the [OWASP MCP Top 10](https://owasp.org/www-project-mcp-top-10/). [More about the attack, and what is not covered](docs/attack.md).

## Architecture

```mermaid
flowchart TB
  subgraph AWS["AWS account (ap-south-1) - Project 1 landing zone + Project 3 Terraform"]
    subgraph VPC["NAT-less VPC 10.20.0.0/16 - two private /24 subnets across 2 AZs"]
      subgraph EKS["EKS 1.36 control plane (AWS-managed, KMS audit logs)"]
        subgraph SYS["Managed bootstrap node group"]
          CIL["Cilium 1.20.6<br/>overlay CNI + kube-proxy replacement"]
          KARP["Karpenter 1.15.5"]
          LBC["AWS Load Balancer Controller 3.8.0"]
          MS["metrics-server 3.14.0"]
          ESO["External Secrets Operator 2.15.0"]
          ARGO["Argo CD 10.20.12"]
        end
        subgraph OBS["namespace observability - baseline PSA"]
          KPS["kube-prometheus-stack 96.9.1<br/>Prometheus + Alertmanager + Grafana + KSM"]
          LOKI["Loki 7.7.0 single-binary<br/>3.6.20 / emptyDir"]
          ALLOY["Alloy 1.17.0 / v1.23.0<br/>API pod log collection"]
        end
        subgraph APPS["namespace apps - restricted PSA"]
          GW["mcp-oauth21-security-gateway<br/>2 replicas - PDB - HPA - :8080 / :9090"]
          STUB["mcp-upstream stub<br/>hardened JSON-RPC Service :8080"]
        end
      end
      RDS[("RDS PostgreSQL 16<br/>KMS-encrypted - private")]
      VPCE["Interface + S3 gateway VPC endpoints<br/>ECR, STS, EC2, ELB, Logs, Secrets Manager, KMS, SQS"]
      SM["Secrets Manager + KMS CMK<br/>3 gateway keys + grafana/admin"]
    end
    NODES["Karpenter Spot + On-Demand nodes<br/>dedicated=workloads:NoSchedule"]
  end

  GH["GitHub repository<br/>main + required CI"] -->|"GitOps sync"| ARGO
  ARGO --> CIL & KARP & LBC & MS & ESO & KPS & LOKI & ALLOY & GW & STUB
  KARP --> NODES
  GW -->|"PostgreSQL 5432"| RDS
  GW -->|"JSON-RPC :8080"| STUB
  GW -->|"env secrets"| SM
  ESO -->|"GetSecretValue + KMS decrypt"| SM
  KPS -->|"scrape :9090/metrics"| GW
  KPS -->|"scrape kube-system metrics"| CIL & KARP
  ALLOY -->|"Kubernetes API pods/log"| EKS
  ALLOY -->|"Loki push :3100"| LOKI
  KPS -->|"logs query"| LOKI
  LBC -->|"ALB (optional ingress)"| GW
```

### Gateway request and observability flow

```mermaid
sequenceDiagram
  autonumber
  participant Client as MCP client / operator
  participant GW as Gateway pod (:8080)
  participant SM as ESO-synced Secret
  participant RDS as RDS PostgreSQL
  participant Stub as mcp-upstream stub (:8080)
  participant Prom as Prometheus
  participant Alloy as Alloy
  participant Loki as Loki

  Client->>GW: HTTPS/HTTP OAuth + JSON-RPC MCP request (optional ALB or port-forward)
  GW->>SM: runtime env (DB URL, JWT key, trace KEK)
  GW->>RDS: policy / client / audit persistence (TLS)
  GW->>Stub: authorized upstream MCP call (no Authorization forwarding)
  Stub-->>GW: JSON-RPC result
  GW-->>Client: response (public :8080/metrics returns 404)
  Prom->>GW: GET :9090/metrics every 15s
  Prom->>Prom: evaluate gateway_* alerts
  Alloy->>GW: discover pod + read logs via Kubernetes API
  Alloy->>Loki: push labeled logs
```

### Implemented across the three Mega-PRs

| Area | Implementation |
| --- | --- |
| **EKS foundation (PR #1)** | Consumes Project 1 VPC/KMS outputs; EKS `1.36` via `terraform-aws-modules/eks/aws` `21.30.2`; KMS Secret envelope encryption + control-plane log encryption; Pod Identity roles; minimal managed bootstrap node group; missing VPC interface endpoints; private KMS-encrypted RDS PostgreSQL 16 with forced TLS; four gateway Secrets Manager entries |
| **GitOps platform (PR #2)** | Argo CD `10.20.12` App-of-Apps + least-privilege AppProjects; Cilium `1.20.6` overlay IPAM + kube-proxy replacement; Karpenter `1.15.5` Spot/On-Demand NodePools + EC2NodeClass; LBC `3.8.0`; metrics-server `3.14.0`; ESO `2.15.0` + `ClusterSecretStore`; default-deny NetworkPolicies; pinned kubeconform CRD catalog |
| **Gateway + observability + ops (PR #3)** | published gateway chart with the settings in `apps/gateway` (PDB, HPA, ServiceMonitor, NetworkPolicy, optional ALB Ingress, ESO `ExternalSecret`) and a stand-in MCP server; KPS `96.9.1`; Loki `7.7.0` (`3.6.20`, single-binary); Alloy `1.17.0` (`v1.23.0`, API log collection); Grafana dashboard + 5 gateway alerts; Cilium/Hubble/Karpenter ServiceMonitors; `grafana/admin` secret + ESO sync; runbooks 01-03; guarded teardown; ADR-003; CI hardening |

### Pinned component versions

| Component | Version | Source |
| --- | --- | --- |
| EKS | `1.36` (baseline approved with Cilium `1.20.6` / Karpenter `1.15.5`) | Terraform `kubernetes_version` |
| Cilium | chart `1.20.6` | `https://helm.cilium.io` |
| Karpenter | chart `1.15.5` | `oci://public.ecr.aws/karpenter/karpenter` |
| AWS Load Balancer Controller | chart `3.8.0` | `https://aws.github.io/eks-charts` |
| metrics-server | chart `3.14.0` (image `v0.9.2`) | `https://kubernetes-sigs.github.io/metrics-server` |
| External Secrets Operator | chart `2.15.0` | `https://charts.external-secrets.io` |
| Kyverno | chart `3.10.0` (`v1.20.0`) | `https://kyverno.github.io/kyverno` |
| Falco | chart `9.2.2` (`0.45.2`) | `https://falcosecurity.github.io/charts` |
| Policies and Falco rules | a commit of `main` | `https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening` |
| Argo CD | chart `10.20.12` (`v3.6.6`) | `https://argoproj.github.io/argo-helm` |
| kube-prometheus-stack | chart `96.9.1` (`v0.96.0`) | `https://prometheus-community.github.io/helm-charts` |
| Loki | chart `7.7.0` (explicit `loki.image.tag: "3.6.20"`) | `https://grafana.github.io/helm-charts` |
| Grafana Alloy | chart `1.17.0` (`v1.23.0`) | `https://grafana.github.io/helm-charts` |
| Gateway | chart `0.3.0` | `oci://ghcr.io/kpdagrt22/charts/mcp-oauth21-security-gateway` |
| Promtail | excluded (chart `6.17.1` deprecated) | replaced by Alloy |

Verified on 2026-12-21: the KPS chart bundles Grafana `15.5.0`,
kube-state-metrics `9.2.0`, and Prometheus Operator assets; Loki chart `7.7.0`
reports `appVersion: 3.6.20` but its values default to an older image tag, so
the repository explicitly overrides `loki.image.tag` to `3.6.20`. Promtail
`6.17.1` is marked deprecated in the Grafana Helm index and its upstream
repository is retired.

## Repository Layout

```text
apps/                                  Settings of the gateway, and a stand-in MCP server
clusters/dev/
  bootstrap/                           Argo CD bootstrap script, values, root Application
  projects/                            root, platform, apps, observability AppProjects
  applications/                        App-of-Apps Applications in sync-wave order
clusters/local/                        The Applications that also run without AWS
local/                                 Scripts that start, check and remove the local cluster
platform/
  cilium/ karpenter/ aws-load-balancer-controller/ metrics-server/ external-secrets/
  namespaces/                          Namespace + Pod Security labels
  network-policies/                    Default-deny + explicit allow policies (apps, observability, platform)
  observability/
    kube-prometheus-stack/values.yaml  KPS values (existingSecret Grafana, node-export disabled)
    loki/values.yaml                   Single-binary Loki values
    alloy/values.yaml                  API-based Alloy deployment values
    secrets/ grafana-admin ExternalSecret
    config/                            PrometheusRule, dashboard ConfigMap, Cilium/Hubble/Karpenter ServiceMonitors
apps/                                  Documentation pointers (gateway workload lives in the chart)
terraform/                             EKS, Karpenter, IAM/Pod Identity, RDS, Secrets Manager, VPC endpoints
scripts/validate-k8s.sh                Local/CI chart + raw manifest strict validation
scripts/check-projects.py              Checks the AppProjects against what the charts install
scripts/teardown.sh                    Guarded one-command lab teardown
docs/adr/ADR-001..003                  Architecture decision records
docs/runbooks/01..03                   CKA operational runbooks
.github/workflows/ci.yml               Static checks and the local cluster (no AWS apply)
```

## Try It Without AWS

This starts the platform on your machine. It needs Docker, [kind](https://kind.sigs.k8s.io/),
kubectl, Helm, Python 3 and curl, and is tested on Linux:

```bash
make local-up
make attack     # shows what a tricked agent can do
make local-down # removes everything again
```

Argo CD installs Cilium, metrics-server, the network policies, External Secrets
and the gateway from the same files as on EKS. A PostgreSQL container stands in
for RDS, and values generated for this run stand in for Secrets Manager. At the
end, [`local/check.py`](local/check.py) signs in to the gateway, makes one tool
call that the policy allows and two that it refuses, and tries to reach the
database and the internet from another pod. CI does the same on every pull
request.

It does not cover Terraform, the load balancer controller, Karpenter and the
monitoring stack. Argo CD reads from GitHub, so push your changes to this
repository before you test them.

## Quickstart (Operator Workstation)

Everything below is an operator procedure for AWS. CI never runs Terraform apply
or `scripts/teardown.sh`.

### Prerequisites

- AWS credentials with permissions for the Project 1 + Project 3 stack, an AWS
  CLI profile, and a kubeconfig populated after the EKS cluster exists.
- Terraform `1.17.3` (or `>= 1.10.0` compatible), Helm `3.22.2`, `kubectl`,
  Docker with Buildx (for copying the gateway image to ECR), `bash`, and optionally
  `tflint`, `checkov`, `yamllint`, `actionlint`, `gitleaks`.
- Project 1 outputs (`vpc_id`, `private_subnet_ids`, KMS key ARN, endpoint IDs).

### 1. Configure and apply the Terraform foundation (manual, reviewed)

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# Fill in Project 1 outputs and your operator public CIDR; never commit tfvars.
terraform -chdir=terraform init
terraform -chdir=terraform plan -out=tfplan-foundation
# Review the plan; CI never runs apply.
terraform -chdir=terraform apply tfplan-foundation
```

Terraform creates the EKS cluster, Karpenter/IAM resources, RDS, VPC endpoints,
and the five KMS-encrypted Secrets Manager entries
(`gateway/database-url`, `gateway/jwt-private-key`, `gateway/trace-kek`,
`gateway/approvers`, `grafana/admin`). Update kubeconfig for `eks-gitops-dev` using the AWS CLI
`aws eks update-kubeconfig --name eks-gitops-dev --region ap-south-1`.

### 2. Copy the images to a registry that the cluster can reach

> **Known gap:** the private subnets have no route to the internet, but Argo CD,
> Cilium and the other charts use images from public registries, and Argo CD
> must read this repository on GitHub. This repository does not solve that yet.
> Before step 3, either mirror those images and the Git repository inside the
> VPC, or add a NAT gateway to the Project 1 VPC (it costs money).
>
> **Second known gap:** pods get addresses from the overlay network of Cilium,
> which the Kubernetes API of EKS
> [cannot reach](https://docs.cilium.io/en/stable/installation/k8s-install-helm/).
> It cannot call metrics-server or the webhooks of Kyverno, the load balancer controller,
> External Secrets and the Prometheus Operator, and an ALB cannot send traffic to
> the pods. They need `hostNetwork` or addresses from the VPC (the ENI mode of
> Cilium). This repository does not solve that yet.
>
> **Third known gap:** Kyverno asks GHCR and `sigstore.dev` for the origin of the
> gateway image, which needs a way to the internet.

The gateway chart names the image of its release by digest. Nodes without
internet access need a copy in ECR. Create the ECR repository first, then:

```bash
image=ghcr.io/kpdagrt22/mcp-oauth21-security-gateway
digest=sha256:fdf97608750dc7386cc832a7b38473f2bff32614b45a0fe633ecfa110baa7dcf
gh attestation verify "oci://${image}@${digest}" -R kpdagrt22/mcp-oauth21-security-gateway
docker buildx imagetools create \
  --tag <your-ecr-registry>/mcp-oauth21-security-gateway:0.3.0 "${image}@${digest}"
```

The copy keeps the digest. In `apps/gateway/values.yaml`, set only
`image.repository`, in a reviewed PR.

### 3. Bootstrap Argo CD and GitOps

```bash
make gitops-bootstrap
# or: bash clusters/dev/bootstrap/bootstrap.sh
```

This installs Argo CD `10.20.12`, applies the AppProjects, and submits
`platform-root`. Argo CD then reconciles the sync waves:

| Wave | Applications |
| --- | --- |
| `-40` | `namespaces` |
| `-30` | `cilium` |
| `-20` | `aws-load-balancer-controller`, `metrics-server`, `kyverno` |
| `-10` | `karpenter-controller`, `external-secrets`, `workload-policies`, `falco` |
| `-5` | `karpenter-nodepools`, `external-secrets-config`, `network-policies-{apps,observability,platform}` |
| `-2` | `observability-secrets` (Grafana admin ExternalSecret) |
| `0` | `observability` (kube-prometheus-stack + CRDs) |
| `5` | `loki` |
| `10` | `alloy`, `observability-config` (dashboard, rules, Cilium/Hubble/Karpenter ServiceMonitors), `mcp-upstream` |
| `15` | `mcp-oauth21-security-gateway` |

After Cilium is healthy on overlay IPs and kube-proxy replacement is active,
perform the phased CNI migration in
[ADR-002](docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md) and
[Runbook 02](docs/runbooks/02-zero-downtime-upgrade-drill.md): set
`enable_bootstrap_vpc_cni = false` and `enable_bootstrap_kube_proxy = false` in
`terraform.tfvars`, review/apply, and roll bootstrap nodes.

> **MCP server:** the gateway talks to a stand-in that does nothing. To use your
> own server, see [`apps/README.md`](apps/README.md).

### 4. Access the gateway and observability

A person has to sign in and approve each client of the gateway. Terraform
creates the approver `platform-admin`; the cluster only gets the bcrypt hash of
the password:

```bash
terraform -chdir=terraform output -raw gateway_approver_password
```

```bash
# Gateway health/readiness via port-forward
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway 8080:8080
curl -fsS http://127.0.0.1:8080/healthz
curl -fsS http://127.0.0.1:8080/readyz

# Gateway metrics on dedicated internal port
kubectl -n apps port-forward svc/mcp-oauth21-security-gateway-metrics 9090:9090
curl -fsS http://127.0.0.1:9090/metrics | grep '^gateway_'

# Argo CD UI
kubectl -n argocd port-forward svc/argocd-server 8080:443

# Grafana -> http://127.0.0.1:3000 (read admin credential from ESO-synced Secret; never print/commit values)
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80

# Prometheus and Alertmanager
kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090:9090
kubectl -n observability port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
```

**Optional public ALB for the gateway:** set `ingress.enabled=true`,
`ingress.certificateArn=<ACM ARN>`, `ingress.host`, and update
`config.oauthIssuer`/`config.audience` to the public HTTPS URL in a reviewed PR.
The chart enables the ALB Ingress with `target-type: ip`, health check
`/healthz`, HTTPS listener, and NetworkPolicy ingress from the VPC CIDR. Keep
`ingress.enabled=false` for a ClusterIP-only lab.

## Observability

- **Metrics:** Prometheus (`kube-prometheus-stack` `96.9.1`) runs 1 replica with
  24h retention/emptyDir and scrapes gateway `:9090/metrics` every 15s, plus
  Cilium agent (`9962`), Cilium operator (`9963`), Hubble (`9965`), Karpenter
  (`8080`), kube-state-metrics, kubelet, CoreDNS, and kube-apiserver. EKS-managed
  `etcd`/`scheduler`/`controller-manager` and obsolete `kube-proxy` targets are
  disabled; `nodeExporter` is disabled to stay compatible with `baseline` PSA
  and reduce lab footprint.
- **Logs:** Alloy (`1.17.0` / `v1.23.0`) runs one Deployment using
  `discovery.kubernetes` + `loki.source.kubernetes` through the Kubernetes API
  (non-root, no hostPath, read-only rootfs) and pushes labeled pod logs to Loki
  (`7.7.0`, image `3.6.20`, single-binary, emptyDir `/var/loki`, 168h retention,
  auth disabled inside the default-deny namespace).
- **Dashboard:** ConfigMap `observability/grafana-dashboard-mcp-gateway` (label
  `grafana_dashboard: "1"`) charts all six gateway metric families:
  `gateway_http_requests_total`, `gateway_http_request_duration_seconds_bucket`,
  `gateway_oauth_events_total`, `gateway_oauth_rejections_total`,
  `gateway_mcp_decisions_total`, `gateway_audit_operations_total`.
- **Alerts:** `PrometheusRule/mcp-oauth21-security-gateway` alerts on p95 latency
  > 1.5s (10m), 5xx ratio > 5% (5m), OAuth rejection rate > 1/s (5m), MCP
  deny/method_denied/rate_limited > 0.5/s (5m), and any audit encrypt/persist
  error (5m). Alertmanager uses a `null` receiver in the lab; wire a real
  receiver/secret in an operator overlay.
- See [`platform/observability/README.md`](platform/observability/README.md) and
  [ADR-003](docs/adr/ADR-003-gitops-secrets-and-observability.md) for details.

## Security Model

- **No plaintext secrets in Git:** no Kubernetes `Secret` manifests containing
  credentials; runtime values come from AWS Secrets Manager via ESO Pod Identity.
  Terraform generates the RDS password, 32-byte base64url JWT seed/trace KEK,
  and Grafana admin password; Terraform state is git-ignored and sensitive.
- **Least-privilege IAM:** ESO's role can read exactly four Secrets Manager ARNs
  and decrypt only through Secrets Manager with the Project 1 CMK; Karpenter,
  LBC, and node roles are scoped in Terraform.
- **Namespace and workload isolation:** `apps` enforces `restricted` PSA;
  `observability`, `platform`, and `external-secrets` enforce `baseline`.
  Gateway and stub pods run non-root `65532:65532`, read-only rootfs, dropped
  ALL capabilities, RuntimeDefault seccomp, no privilege escalation, no SA token
  on gateway/stub workload pods. Default-deny NetworkPolicies with explicit
  allowlists cover `apps`, `observability`, and `platform`.
- **GitOps boundaries:** Argo CD AppProjects restrict source repositories,
  namespaces, and cluster-scoped resources; `apps` has no cluster-scoped
  whitelist and no `Secret` kind.
- **CI hygiene:** Gitleaks, Terraform fmt/validate/TFLint/Checkov, raw
  Kubernetes Checkov, rendered gateway Checkov, YAML lint, shell syntax checks,
  Helm lint/template + strict kubeconform, actionlint, and the platform in a
  local cluster; all Actions are pinned to commit SHAs and no AWS credentials are
  used.
- Report vulnerabilities privately per [SECURITY.md](SECURITY.md).

## Static Validation and CI

Run everything locally (tools pinned in CI):

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false -input=false -no-color
terraform -chdir=terraform validate -no-color
(cd terraform && tflint --init && tflint --recursive --format compact)
checkov -d terraform --framework terraform --compact --quiet
checkov -d . --framework kubernetes --compact --quiet --skip-path charts
bash -n scripts/validate-k8s.sh
bash -n clusters/dev/bootstrap/bootstrap.sh
bash -n scripts/teardown.sh
bash -n local/up.sh
bash -n local/down.sh
bash scripts/validate-k8s.sh
yamllint -c .yamllint.yml .github clusters local platform apps charts
actionlint -color
gitleaks detect --source . --verbose
```

`scripts/validate-k8s.sh` fully lints and renders **10 charts** (the six PR #2
charts + local gateway chart + kube-prometheus-stack `96.9.1` + Loki `7.7.0` +
Alloy `1.17.0`) with Helm `3.22.2`, and runs kubeconform `v0.8.0` in strict mode
against Kubernetes `1.36.0` schemas plus the pinned Datree CRDs-catalog commit
`6e41066928e40c53fca051e347546547ec96bb43`. It validates every rendered chart
and raw repository manifest (including `ServiceMonitor`, `PrometheusRule`,
`ExternalSecret`, `Application`, `AppProject`, Cilium/Karpenter CRDs); CRD
envelopes are skipped with `-skip CustomResourceDefinition` because they have no
default schema.

It also runs `scripts/check-projects.py` (needs PyYAML), which fails if an
AppProject forbids something that an Application installs. Argo CD would refuse
that whole Application, and report it only in the cluster.

CI Checkov runs three scans (Checkov `3.4.15`, action pinned by SHA):

| Scan | Result | Notes |
| --- | --- | --- |
| Terraform (`terraform/`) | 103 passed, 0 failed, 7 skipped | Skips are documented lab exceptions: four generated gateway secrets + Grafana admin (`CKV2_AWS_57` rotation) and existing RDS/CloudWatch lab skips |
| Raw Kubernetes (repository) | 92 passed, 0 failed | Includes the stand-in MCP server |
| Rendered gateway (published chart with `apps/gateway/values.yaml`, `.ci/rendered/gateway`) | 0 failed | Leaves out `CKV_K8S_21` (Helm sets the namespace during the installation) and `CKV_K8S_35` (the gateway reads its secrets only from environment variables) |

The rendered gateway output directory `.ci/` is ephemeral and git-ignored.
`make validate-all` runs the local equivalents; `make gateway-checkov` renders
the gateway chart to `.ci/rendered/gateway` and scans it with Checkov.

## CKA and Terraform Associate Competency Map

### Certified Kubernetes Administrator (CKA)

| CKA domain | Where it is demonstrated | Evidence / runbook |
| --- | --- | --- |
| Cluster architecture, installation, configuration | EKS `1.36` Terraform module, managed node group, KMS envelope encryption, Pod Identity, Cilium overlay CNI, kube-proxy replacement, VPC endpoints | `terraform/eks.tf`, `terraform/iam.tf`, `platform/cilium/values.yaml`, [ADR-001](docs/adr/ADR-001-eks-foundation.md), [ADR-002](docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md) |
| Workloads and scheduling | Gateway Deployment (2 replicas, rolling `maxUnavailable: 0`, probes, resources), PDB, HPA, soft topology spread, Karpenter taint toleration, NodePools/EC2NodeClass | `charts/mcp-oauth21-security-gateway/`, `platform/karpenter/`, [Runbook 02](docs/runbooks/02-zero-downtime-upgrade-drill.md), [Runbook 03](docs/runbooks/03-pod-troubleshooting-playbook.md) |
| Services and networking | ClusterIP Services, optional ALB Ingress, NetworkPolicy default-deny + explicit allows, Cilium/Hubble metrics, CoreDNS, Service/EndpointSlice debugging | `platform/network-policies/`, chart `templates/networkpolicy.yaml` + `templates/ingress.yaml`, `platform/observability/config/servicemonitor-*.yaml`, [Runbook 03](docs/runbooks/03-pod-troubleshooting-playbook.md) |
| Storage | Ephemeral emptyDir for Prometheus/Alertmanager/Loki/Alloy with explicit tradeoffs; RDS persistence and backup/PITR awareness; KMS-encrypted EBS via Karpenter EC2NodeClass | `platform/observability/*/values.yaml`, `terraform/rds.tf`, [Runbook 01](docs/runbooks/01-etcd-and-control-plane-backup-awareness.md) |
| Troubleshooting | Structured pod triage (Pending, image pull, CrashLoop, probes, DNS, NetworkPolicy/Hubble drops, ESO, Argo CD sync), Cilium status/logs, reconciliation checks | [Runbook 03](docs/runbooks/03-pod-troubleshooting-playbook.md), [Runbook 02](docs/runbooks/02-zero-downtime-upgrade-drill.md) |
| Security | RBAC/AppProjects, PSA restricted/baseline, non-root/read-only/seccomp/drop ALL pods, NetworkPolicies, ESO + Pod Identity, no plaintext secrets, KMS encryption | `clusters/dev/projects/`, `platform/namespaces/namespaces.yaml`, chart templates, `terraform/secrets.tf` + `terraform/iam.tf`, [ADR-003](docs/adr/ADR-003-gitops-secrets-and-observability.md) |

### HashiCorp Terraform Associate

| Terraform Associate objective | Where it is demonstrated |
| --- | --- |
| IaC concepts and Terraform workflow (`init`, `validate`, `plan`, `apply`, `destroy`) | `terraform/`, manual quickstart, `scripts/teardown.sh`, CI runs fmt/init/validate only |
| Providers and version constraints | `terraform/versions.tf` (`aws ~> 6.75`, `random ~> 3.9`, Terraform `>= 1.10.0`), committed `.terraform.lock.hcl` |
| Resources, data sources, dependencies, and modules | VPC/KMS data sources and outputs consumed from Project 1; EKS, Karpenter, RDS, Secrets Manager, VPC endpoint, IAM resources; implicit references drive ordering |
| Variables, outputs, locals, and tfvars files | `terraform/variables.tf`, `terraform/locals.tf`, `terraform/outputs.tf`, `terraform/terraform.tfvars.example`; real `terraform.tfvars` and state are git-ignored |
| State management and remote state awareness | State contains generated secrets and is never committed; documented versioned/encrypted S3 backend recovery in [Runbook 01](docs/runbooks/01-etcd-and-control-plane-backup-awareness.md) |
| Provisioners and lifecycle behavior | No provisioners; bootstrap is a separate explicit shell script (`clusters/dev/bootstrap/bootstrap.sh`), avoiding Terraform-time cluster coupling; deletion/update behaviors documented for teardown/upgrade |
| Terraform Cloud/Enterprise vs. OSS workflow | OSS CLI/local backend with AWS Secrets Manager and ESO for runtime secrets; CI only validates the Terraform code (no cloud state mutation) |
| Security and secrets hygiene | Generated RDS password, JWT seed, trace KEK, and Grafana admin password stored in Secrets Manager + Terraform state (sensitive); Checkov scans Terraform with narrow documented skips |

## Cost and Teardown

### Lab cost drivers

This blueprint avoids a NAT Gateway and external log SaaS, but it is still a
real AWS footprint while running. Main drivers in `ap-south-1` (verify current
AWS pricing before running):

- **EKS control plane** hourly cluster fee.
- **EC2**: minimal `t3.medium`-class managed bootstrap node group plus Karpenter
  Spot (weight 80) / On-Demand fallback nodes when workloads request capacity.
  Gateway requests `2 x 100m CPU / 128Mi`; observability is small but adds pods.
- **RDS** `db.t4g.micro` single-AZ in the disposable lab (Multi-AZ in secure
  defaults), 20 GiB gp3 storage minimum, backups/Performance Insights.
- **VPC interface endpoints** per AZ-hour for ECR API/DKR, EKS, EC2, ELB, Logs,
  Secrets Manager, KMS, SQS, STS, EKS Auth, Autoscaling (created only if missing);
  S3 gateway endpoint is free.
- **KMS**, **CloudWatch Logs** (365-day retention default in example), four
  Secrets Manager secrets, and small EBS volumes for nodes.
- **No cost:** NAT Gateway (none), Loki/Prometheus PVCs (emptyDir), node-exporter
  DaemonSet (disabled), caches/MinIO/canary (disabled), external MCP egress
  (in-cluster stub).

### Teardown (guarded, one command)

```bash
CONFIRM_TEARDOWN=destroy-eks-gitops-platform bash scripts/teardown.sh
```

Without the exact `CONFIRM_TEARDOWN` value the script refuses to act. With it,
the script:

1. Verifies `kubectl`/`terraform`, reads `cluster_name`/`cluster_arn` outputs,
   requires the current kubeconfig context to match `eks-gitops-dev`, and checks
   API reachability; aborts on any mismatch.
2. Disables `platform-root` Argo CD auto-sync and deletes gateway/observability
   Applications (foreground cascade) so LoadBalancer/Ingress resources are
   released while controllers are still alive.
3. Deletes the `karpenter-nodepools` Application and waits for NodePools,
   NodeClaims, Karpenter-labelled nodes, and (when `aws` CLI is authenticated)
   Karpenter-tagged EC2 instances to disappear while the Karpenter controller is
   still running.
4. Deletes any remaining Ingress/LoadBalancer Services and waits for LBC-tagged
   ALBs to disappear.
5. Deletes remaining Applications (controllers before Cilium, `namespaces` last)
   and runs `terraform -chdir=terraform destroy -auto-approve -input=false`.

After teardown, verify in the AWS console that no EKS clusters, RDS instances,
load balancers, or Karpenter EC2 instances remain. The example `terraform.tfvars`
uses disposable-lab settings (`db_skip_final_snapshot = true`,
`secret_recovery_window_in_days = 0`, deletion protection off); use the secure
defaults for any shared or production environment.

## Runbooks and Architecture Decisions

- [ADR-001: EKS Foundation](docs/adr/ADR-001-eks-foundation.md)
- [ADR-002: Cilium Overlay CNI, Karpenter NodePools, and GitOps Boundaries](docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md)
- [ADR-003: GitOps Secrets, Gateway Workload Hardening, and Observability](docs/adr/ADR-003-gitops-secrets-and-observability.md)
- [Runbook 01: etcd and Control-Plane Backup Awareness (EKS)](docs/runbooks/01-etcd-and-control-plane-backup-awareness.md)
- [Runbook 02: Zero-Downtime Kubernetes Upgrade Drill](docs/runbooks/02-zero-downtime-upgrade-drill.md)
- [Runbook 03: Pod Troubleshooting Playbook](docs/runbooks/03-pod-troubleshooting-playbook.md)
- [Observability stack guide](platform/observability/README.md)
- [The gateway and your own MCP server](apps/README.md)
- [Argo CD bootstrap and App-of-Apps](clusters/dev/README.md)

## Related Projects

- [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) — Project 1: VPC, KMS, VPC endpoints, security baseline consumed by this repository.
- [mcp-oauth21-security-gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway) — Project 2: OAuth 2.1 + MCP security gateway, whose published chart this repository installs.
