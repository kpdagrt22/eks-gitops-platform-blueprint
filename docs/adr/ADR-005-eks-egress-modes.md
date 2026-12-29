# ADR-005: EKS Egress — NAT Gateway or Private Mirror

- **Status:** Accepted for implementation; first live EKS validation pending
- **Date:** 2026-12-27
- **Related:** [ADR-001](ADR-001-eks-foundation.md), [ADR-004](ADR-004-cilium-eni-pod-networking-for-eks.md), [issue #11](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/11)

## Context

Project 1's private subnets have no NAT Gateway. EKS nodes and pods therefore cannot reach GitHub, public Helm repositories, container registries, or `sigstore.dev` by default. That blocks Argo CD, Cilium, Kyverno and the other platform components from starting unless the operator either adds an internet path or mirrors every dependency into the VPC.

## Decision

Add a Terraform setting `egress_mode` with two explicit modes:

- **`nat`** creates one NAT Gateway in the first public subnet, an Elastic IP, and one route per private route table for each CIDR in `nat_allowed_cidrs`. The default CIDR is `0.0.0.0/0` so a first install can reach GitHub and public registries; operators can narrow the list when their targets have stable CIDRs. The Cilium pod subnets reuse the private route tables and therefore inherit these routes.
- **`mirror`** creates no NAT Gateway or public routes. Instead it provisions ECR pull-through cache rules from `mirror_registries` (public ECR, `registry.k8s.io`, and Quay by default). Docker Hub and GHCR require a Secrets Manager `credential_arn`; `reg.kyverno.io` is not a supported ECR pull-through upstream and its images must be copied into ECR separately. Nodes pull cached images through the ECR interface endpoints. Git repositories, Helm charts and signature/origin verification inputs must be mirrored separately as documented in `docs/aws.md`.

The module default is `mirror` (no unexpected public egress or NAT cost). `terraform.tfvars.example` selects `nat` so the quickstart can start a new cluster.

## Consequences

- **Cost:** one NAT Gateway in `ap-south-1` is about `$0.056/hr` plus data processing (about `$41/month` if left running); the base EKS stack in the example rises from about `$0.40/hr` to about `$0.456/hr`. Mirror mode has no NAT hourly charge but incurs ECR storage and request charges for cached images.
- **Reachability:** `nat` with `0.0.0.0/0` reaches public IPv4 destinations; narrowing `nat_allowed_cidrs` reduces exposure but public registry/sigstore addresses can change. `mirror` reaches only VPC endpoints, ECR, and whatever is explicitly mirrored; GitHub, Helm repositories, `sigstore.dev` and the public internet stay unreachable. Cilium NetworkPolicies still restrict workload egress by default in both modes.
- **Operational work:** mirror mode requires maintaining a private Git mirror, private chart/OCI copies, and an offline-compatible image verification policy.
- **Validation:** `terraform test` covers both modes (NAT resources/routes, mirror ECR rules, and invalid mode input) with mocked AWS providers. A real AWS apply is still required to confirm NAT routing, ECR pull-through cache behavior, and Kyverno connectivity.
