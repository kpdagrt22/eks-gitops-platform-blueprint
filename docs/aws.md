# Run it on Amazon EKS

> **Nobody has done this yet.** The Terraform code is checked without an AWS account, including mocked tests for both egress modes and Cilium ENI pod subnets, but it has not been applied in an AWS account. Try it in a test account first.
>
> Two settings make the platform able to start and be reached on EKS:
>
> - **Egress (`egress_mode`):** `nat` creates one NAT Gateway and routes `nat_allowed_cidrs`; `mirror` creates ECR pull-through cache rules and keeps the private subnets without an internet route. See [Egress modes](#egress-modes).
> - **Pod addressing:** Cilium uses ENI IPAM on EKS. Terraform adds a secondary CIDR with two /20 pod subnets and gives `kube-system/cilium-operator` a Pod Identity role, so EKS control-plane ENIs and load balancers can reach pod addresses.
>
> If you try it, [tell us](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues) how far you got.

## What it costs

These are the prices for Mumbai (`ap-south-1`) on 26 Dec 2026, with the settings of [`terraform.tfvars.example`](../terraform/terraform.tfvars.example) (`egress_mode = "nat"`):

| What | Per hour |
| --- | --- |
| Nine VPC endpoints in two zones | $0.234 |
| The control plane of EKS | $0.100 |
| One machine (`t3.medium`) | $0.045 |
| The database (`db.t4g.micro`) | $0.021 |
| One NAT Gateway (`egress_mode = "nat"`) | $0.056, plus data processing |
| **Together with NAT** | **$0.456, about $330 a month, plus data processing** |

With `egress_mode = "mirror"` there is no NAT Gateway; the base table is about $0.40/hr (about $290 a month), plus ECR storage/requests for cached images. On top of the table come the [network](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) below it (about $0.08 an hour), the machines that Karpenter adds, disks, logs, keys and secrets. Remove everything when you are done, see [below](#remove-everything).

## Egress modes

Choose with `egress_mode` in `terraform.tfvars`:

| Mode | What Terraform creates | What is reachable | Cost / tradeoff |
| --- | --- | --- | --- |
| `nat` (in the example) | One NAT Gateway in the first public subnet, and one route per private route table for every CIDR in `nat_allowed_cidrs` (default `0.0.0.0/0`) | Public IPv4 destinations in `nat_allowed_cidrs` — GitHub, Helm chart repositories, container registries, GHCR and `sigstore.dev` with the default. Narrow the list to reduce exposure, though public registry addresses change. | NAT Gateway hourly charge plus data processing. Workload egress is still default-deny in Cilium where network policies exist. |
| `mirror` | ECR pull-through cache rules for `mirror_registries` (public ECR, `registry.k8s.io`, and Quay by default; Docker Hub and GHCR need a Secrets Manager `credential_arn`; Kyverno's `reg.kyverno.io` is not a supported ECR upstream and must be copied separately); no NAT Gateway or public route | Only VPC endpoints and cached ECR images. GitHub, Helm chart repositories, `sigstore.dev` and other public hosts are **not** reachable. | No NAT hourly charge; ECR storage and requests for cached images. You must mirror Git, Helm charts and registry references, and adapt signature/origin verification. |

The pull-through cache lets ECR fetch a public image on demand through the ECR service, while nodes pull it through the existing ECR interface endpoints. Terraform output `mirror_image_prefixes` shows the resulting `<account>.dkr.ecr.<region>.amazonaws.com/<prefix>` paths. Neither mode changes the Cilium NetworkPolicies that keep application egress closed by default.

## What you need

- The network and the key from [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf), in the same account
- Terraform 1.10 or newer, Helm 3.22.2, kubectl, Docker with Buildx, the AWS command line tool and the GitHub command line tool

## 1. Create the cluster

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# Fill in the outputs of the network, and your own address. Never commit this file.
terraform -chdir=terraform init
terraform -chdir=terraform plan -out=tfplan
terraform -chdir=terraform apply tfplan
aws eks update-kubeconfig --name eks-gitops-dev --region ap-south-1
```

This creates the cluster, the database, the rights for each controller (including the Cilium operator role for ENI pod networking), a secondary VPC CIDR with two /20 pod subnets, the egress resources for `egress_mode`, and five secrets. Terraform keeps generated passwords in its state, so treat the state like a password. If `10.21.0.0/16` overlaps another network attached to the VPC, set `cilium_pod_cidr_block` to an unused /19 or larger CIDR in `terraform.tfvars`.

## 2. Prepare images and Git for the chosen egress mode

With `egress_mode = "nat"` (the example), one NAT Gateway lets nodes pull public images, Helm charts and GitHub content through the CIDRs in `nat_allowed_cidrs`. Continue to step 3. If you narrowed `nat_allowed_cidrs`, make sure GitHub, the chart repositories and the registries used by the Applications are included.

With `egress_mode = "mirror"` there is no public route. Terraform creates ECR pull-through cache rules for `mirror_registries`; inspect the cache prefixes with:

```bash
terraform -chdir=terraform output -json mirror_image_prefixes
```

Point image references at the cached ECR paths (`<account>.dkr.ecr.<region>.amazonaws.com/<prefix>/<upstream-repo>`), including [`apps/gateway/values.yaml`](../apps/gateway/values.yaml), [`platform/workload-policies/values.yaml`](../platform/workload-policies/values.yaml), and each server in [`mcp-servers/`](../mcp-servers). The default rules cover public ECR, `registry.k8s.io`, and Quay. Docker Hub and GHCR require a Secrets Manager `credential_arn` in `mirror_registries`; Kyverno's `reg.kyverno.io` is not a supported ECR pull-through upstream, so copy its images into ECR separately. ECR fills a cached image on first pull through the ECR service, and nodes pull it through the existing ECR interface endpoints.

Also mirror the remaining inputs that have no AWS endpoint:

- Put a copy of this repository in a private Git server reachable through a VPC endpoint (or another private Git path), and update the `repoURL` fields in `clusters/dev/applications/` and `clusters/dev/bootstrap/root-application.yaml`.
- Mirror the Helm charts and OCI artifacts referenced by the Applications into a private registry/ECR and update their source URLs. Public Helm repositories and GitHub are not reachable in mirror mode.
- Kyverno's `verifyOrigin` and signature checks normally consult GHCR, GitHub attestations and `sigstore.dev`. Replace them with a verification path that works against the mirror, or keep those policies in report mode until one exists; do not turn on blocking with unverifiable mirror images.

## 3. Install Argo CD, which installs the rest

```bash
make gitops-bootstrap
```

[The order, and what each part does](../clusters/dev/README.md).

When Cilium is healthy, let it take over the network: set `enable_bootstrap_vpc_cni` and `enable_bootstrap_kube_proxy` to `false`, apply, and replace the machines. Cilium uses AWS ENI IPAM on EKS, so new pods receive VPC-routable addresses from the two tagged pod subnets. [ADR-002](adr/ADR-002-cilium-karpenter-and-gitops-platform.md) and [ADR-004](adr/ADR-004-cilium-eni-pod-networking-for-eks.md) explain why, and [runbook 02](runbooks/02-zero-downtime-upgrade-drill.md) how.

## 4. Use it

A person has to approve each client of the gateway. Terraform created one, `platform-admin`:

```bash
terraform -chdir=terraform output -raw gateway_approver_password
kubectl -n apps port-forward service/mcp-oauth21-security-gateway 8080:8080
curl -fsS http://127.0.0.1:8080/readyz
```

[The other addresses](../clusters/dev/README.md#operator-access) (Argo CD, Grafana, Prometheus) are also only reachable with a port-forward. For a public address, see [the settings of the gateway](../apps/gateway/values.yaml).

## Remove everything

```bash
CONFIRM_TEARDOWN=destroy-eks-gitops-platform bash scripts/teardown.sh
```

It refuses to run without this word, and if kubectl points to another cluster. It first removes what created machines and load balancers, waits until those are gone, and then runs `terraform destroy`. Afterwards, look into the AWS console: no cluster, database, load balancer or machine may be left.

The example settings are for a lab: they delete the database without a last copy. For anything that you want to keep, use the defaults in [`variables.tf`](../terraform/variables.tf).

## The whole picture

```mermaid
flowchart TB
  GH["This repository on GitHub"] --> ARGO
  subgraph VPC["The network from aws-zero-trust-landing-zone-tf"]
    subgraph EKS["EKS cluster"]
      ARGO["Argo CD"] --> SEC["Cilium, Kyverno, Falco,<br/>External Secrets"]
      ARGO --> OPS["Karpenter, load balancer controller,<br/>metrics-server"]
      ARGO --> OBS["Prometheus, Grafana, Loki, Alloy"]
      ARGO --> GW["Gateway"] --> MCP["MCP server"]
    end
    GW --> RDS[("PostgreSQL (RDS)<br/>audit trail and sessions")]
    SEC --> SM["Secrets Manager and KMS"]
    OPS --> EC2["More machines"]
  end
```
