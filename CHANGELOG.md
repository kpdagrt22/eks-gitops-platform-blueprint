# Changelog

## 0.1.0

The first release: a Kubernetes platform that gives AI agents access to internal tools, and limits what a tricked agent can do. You can start it on your laptop and attack it.

You need Docker, kind, kubectl, Helm, Python 3, about 6 GB of free memory and 15 minutes, but no AWS account:

```bash
git clone --branch v0.1.0 https://github.com/kpdagrt22/eks-gitops-platform-blueprint.git
cd eks-gitops-platform-blueprint
make local-up     # start the platform and check it
make attack       # see what a tricked agent can do
make local-down   # remove everything again
```

### What is in it

- **[A replayed attack](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/docs/attack.md).** An attacker writes a support ticket, and an agent reads it. The script then tries 11 things for real, from another customer's data to deleting the traces. The platform stops nine of them, and notices the other two.
- **[A gateway for agents](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/apps/README.md),** version 0.5.0, with a login, rules for each tool, approved tools and an audit trail.
- **[A new MCP server with one file](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/docs/add-an-mcp-server.md).** A team adds it with a pull request, and gets a gateway, a namespace and network rules of its own. The one of HashiCorp for Terraform is in there as an example.
- **[Policies and alerts](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/clusters/dev/README.md#policies-and-alerts):** Kyverno refuses images from registries that nobody allowed, and a gateway image without a signed record of its build. Cilium blocks connections that nobody allowed, and Falco notices a shell in a container. [Each alert](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/docs/alerts.md) says what to do.
- **[Runbooks](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/tree/v0.1.0/docs/runbooks),** for example for a lost database. CI loses it and restores it with every change.

### What does not work yet

It never ran on Amazon EKS. The Terraform code and [a guide](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/docs/aws.md) are there, but the cluster has no way to the internet ([#11](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/11)), and the Kubernetes API of EKS cannot reach the addresses of the pods ([#12](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/12)).

It is a lab project. No company uses it yet, and nobody outside has reviewed it. Read the [limits](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/v0.1.0/README.md#limits) first.
