# Run it on Amazon EKS

> **Nobody has done this yet.** The Terraform code is only checked without an AWS account, and two known gaps stop the platform from starting:
>
> - **No way to the internet** ([#11](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/11)). The images come from public registries, Argo CD reads from GitHub, and Kyverno asks GHCR and `sigstore.dev` for the origin of the gateway image. Until this is solved, copy the images and this repository into the VPC, or add a NAT gateway. It costs money.
> - **The Kubernetes API cannot reach the pods** ([#12](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/12)). Pods get addresses from the overlay network of Cilium, which the API of EKS [does not know](https://docs.cilium.io/en/stable/installation/k8s-install-helm/). So it cannot call metrics-server or the webhooks of Kyverno, External Secrets, the load balancer controller and the Prometheus Operator. A load balancer cannot reach the pods either.
>
> If you try it, [tell us](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues) how far you got.

## What it costs

These are the prices for Mumbai (`ap-south-1`) on 26 Dec 2026, with the settings of [`terraform.tfvars.example`](../terraform/terraform.tfvars.example):

| What | Per hour |
| --- | --- |
| Nine VPC endpoints in two zones | $0.234 |
| The control plane of EKS | $0.100 |
| One machine (`t3.medium`) | $0.045 |
| The database (`db.t4g.micro`) | $0.021 |
| **Together** | **$0.40, about $290 a month** |

On top of that come the [network](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) below it (about $0.08 an hour), the machines that Karpenter adds, disks, logs, keys and secrets. Remove everything when you are done, see [below](#remove-everything).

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

This creates the cluster, the database, the rights for each controller and five secrets. Terraform keeps generated passwords in its state, so treat the state like a password.

## 2. Copy the images to a registry that the cluster can reach

The gateway chart names the image of its release by digest. Create a repository in ECR, then copy the image with the record of its build:

```bash
image=ghcr.io/kpdagrt22/mcp-oauth21-security-gateway
digest=sha256:0db281a8ecc25606dfc4e34c6ae9537d3b08f321484fbb5a0e55e87c348d0931
gh attestation verify "oci://${image}@${digest}" -R kpdagrt22/mcp-oauth21-security-gateway
docker buildx imagetools create \
  --tag <your-ecr-registry>/mcp-oauth21-security-gateway:0.4.0 "${image}@${digest}"
```

The copy keeps the digest. Set `image.repository` in [`apps/gateway/values.yaml`](../apps/gateway/values.yaml), and add the new name to the policies in [`platform/workload-policies/values.yaml`](../platform/workload-policies/values.yaml).

This command copies only the image, not its build record. The policy `verifyOrigin` then refuses it. Copy the record as well. [`oras cp --recursive`](https://oras.land/docs/commands/oras_cp) should do both, but nobody has tried it here.

## 3. Install Argo CD, which installs the rest

```bash
make gitops-bootstrap
```

[The order, and what each part does](../clusters/dev/README.md).

When Cilium is healthy, let it take over the network: set `enable_bootstrap_vpc_cni` and `enable_bootstrap_kube_proxy` to `false`, apply, and replace the machines. [ADR-002](adr/ADR-002-cilium-karpenter-and-gitops-platform.md) explains why, and [runbook 02](runbooks/02-zero-downtime-upgrade-drill.md) how.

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
