# ADR-004: Cilium ENI Pod Networking for EKS

- **Status:** Accepted for implementation; first live EKS validation pending
- **Date:** 2026-12-27
- **Related:** [ADR-002](ADR-002-cilium-karpenter-and-gitops-platform.md), [issue #12](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/12)

## Context

ADR-002 used Cilium overlay/tunnel IPAM with `10.244.0.0/16` because Project 1's private `/24` subnets were too small for per-pod VPC addresses. On EKS, however, the managed Kubernetes API and load balancers need to reach pod IPs directly. With overlay pod addresses, EKS control-plane ENIs cannot call admission webhooks or metrics endpoints, and load balancers cannot target pods.

## Decision

- Keep the Project 1 private subnets for nodes, RDS, endpoints, and the bootstrap node group. Do not resize or replace them.
- Add a secondary VPC IPv4 CIDR (`cilium_pod_cidr_block`, default `10.21.0.0/16`) and create two `/20` pod subnets, one in each Availability Zone, tagged `cilium.io/pod-subnet=true`.
- Associate the pod subnets with the existing private route tables in their Availability Zones. They inherit the S3 gateway endpoint and whatever egress routes the private tables have: none in `egress_mode = "mirror"`, or the configured NAT routes in `egress_mode = "nat"` (ADR-005).
- Give the Cilium operator an EKS Pod Identity role (`kube-system/cilium-operator`) with the EC2 ENI permissions required by Cilium's AWS ENI IPAM. New ENIs inherit the node's security groups.
- Set Cilium to `eni.enabled: true`, `ipam.mode: eni`, and `routingMode: native`; select the pod subnets through `eni.nodeSpec.subnetTags`.
- Keep local `kind` on overlay/tunnel IPAM by overriding the Cilium Helm values in `clusters/local/kustomization.yaml`.

## Consequences

- Pod IPs are VPC-routable, so EKS webhooks and IP-target load balancers can reach them.
- Each pod consumes a VPC address. Two `/20` subnets provide about 8,000 addresses; change `cilium_pod_cidr_block` if `10.21.0.0/16` overlaps another attached network.
- Cilium operator IAM permissions are needed for ENI lifecycle. The operator role is scoped through Pod Identity to the `kube-system/cilium-operator` service account.
- The secondary CIDR, subnets, route associations, and Pod Identity role are covered by `terraform test` with mocked AWS providers. A first real EKS apply is still required to confirm subnet selection, ENI creation, and webhook connectivity.
