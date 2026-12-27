# EKS GitOps Platform Blueprint

**A Kubernetes platform that gives AI agents access to internal tools, and limits what a tricked agent can do.**

[![CI](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/actions/workflows/ci.yml/badge.svg)](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

Teams want AI agents to use their systems, through servers that speak [MCP](https://modelcontextprotocol.io). Somebody has to run that, and has to answer the security team. This is a complete example that you can start on your laptop, attack, and take apart. Everything in it comes from Git, installed by Argo CD.

| You want to | What you get |
| --- | --- |
| Offer an MCP server to agents, with a login, rules and an audit trail | [The gateway and its settings](apps/README.md) |
| Let teams add their own MCP server with a pull request | [One file for each server](docs/add-an-mcp-server.md) |
| Show your security team what happens when an agent is tricked | [An attack that you can replay](docs/attack.md) |
| Only start images you know, and notice a break-in | [Policies and alerts](clusters/dev/README.md#policies-and-alerts) with Kyverno and Falco |
| Let Argo CD build a cluster in the right order, with only the rights it needs | [Applications and projects](clusters/dev/README.md) |
| Run it on Amazon EKS | [Terraform and a guide](docs/aws.md). Two known gaps are still open. |

> **Status: a tested lab project.** CI starts it in a real cluster with every change, and attacks it. It never ran on EKS, no company uses it yet, and nobody outside has reviewed it. Read the [limits](#limits) first.

## What happens when somebody tricks an agent

An AI agent for support reads a ticket, and an attacker wrote it. `make attack` plays what comes next. This is the result of a real run. CI repeats it with every change, and fails if a result differs.

| Attack | Result | By | Alert | Risk |
| --- | --- | --- | --- | --- |
| A ticket tells the agent to do bad things | **Not covered** | - | - | MCP06 |
| Read the tickets of another customer | Stopped | the policy of the gateway | AgentRefused | MCP02 |
| Use a tool that nobody gave the agent | Stopped | the policy of the gateway | AgentRefused | MCP02 |
| The maker of a tool changes its description, to trick the agent | Stopped | the list of approved tools | ToolChanged | MCP03 |
| Steal the token of an agent, and use it later | Stopped | the gateway, which ends the session | StolenTokenUsed | MCP01 |
| Guess the password of an approver | Stopped | the gateway, which slows it down | SignInsRefused | MCP07 |
| Go around the gateway, straight to the MCP server | Stopped | the network policies (Cilium) | TrafficBlocked | MCP07 |
| Replace the gateway with an image of unknown origin | Stopped | the image policies (Kyverno) | PodRefused | MCP04 |
| Break into the MCP server, open a shell and read its secrets | Seen, not stopped | the alerts (Falco) | Shell in a container | MCP01, MCP05 |
| From there, send the data to the internet | Stopped | the network policies (Cilium) | TrafficBlocked | MCP10 |
| Hide the data in names that are looked up (DNS) | Stopped | the network policies (Cilium) | - | MCP10 |
| Delete the traces from the audit trail | Seen, not stopped | the check of the audit trail | - | MCP08 |

The numbers are from the [OWASP MCP Top 10](https://owasp.org/www-project-mcp-top-10/). [More about the attack, and what is not covered](docs/attack.md).

## Try it

You need Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm, Python 3, about 6 GB of free memory and 15 minutes. It is tested on Linux.

```bash
git clone --branch v0.1.0 https://github.com/kpdagrt22/eks-gitops-platform-blueprint.git
cd eks-gitops-platform-blueprint
make local-up     # start the platform and check it
make attack       # see what a tricked agent can do
make local-down   # remove everything again
```

This needs no AWS account. A PostgreSQL container stands in for the database, generated values for AWS Secrets Manager, and a small script for the MCP server. The rest is the same as on EKS.

Argo CD installs the version that you cloned, from GitHub. It does not see files that are only on your machine. [CONTRIBUTING.md](CONTRIBUTING.md) says how to try a change, and how to make this repository your own.

## How it works

```mermaid
flowchart LR
  A["Agent"] -->|"signs in,<br/>a person approves"| G
  subgraph apps["Kyverno checks each image, Falco watches each container"]
    G["Gateway<br/>policy, approved tools"] --> M["MCP server"]
  end
  G --> D[("Audit trail")]
  A -.-x|"blocked by Cilium"| M
  M -.-x|"blocked by Cilium"| I["Internet"]
```

Each layer assumes that the one before it can fail. The gateway decides what an agent may do. The network makes sure that there is no way around it. The image policies make sure that it is the real gateway. The alerts tell you when somebody got in anyway.

| Part | What runs |
| --- | --- |
| Access for agents | [MCP security gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway) |
| Installation | Argo CD |
| Network | Cilium, closed by default in `apps`, `platform`, `observability` and next to each server of `mcp-servers/` |
| Images and alerts | Kyverno and Falco, with rules from [k8s-runtime-supplychain-hardening](https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening) |
| Secrets | External Secrets |
| Monitoring | Prometheus, Alertmanager and Grafana, with [alerts for security events](docs/alerts.md). Loki and Alloy for logs, only on EKS. |
| Machines (only on EKS) | Karpenter, load balancer controller, on the network of [aws-zero-trust-landing-zone-tf](https://github.com/kpdagrt22/aws-zero-trust-landing-zone-tf) |

## What is tested

| Test | What it shows |
| --- | --- |
| [`make local-up`](local/up.sh), in a real cluster (kind, Kubernetes 1.36) | Argo CD installs everything in the right order. [The check at the end](local/check.py) signs in to the gateway, calls tools, tries to get around the network and image policies, and waits for the alerts. It does the same with a second server, [the one of HashiCorp for Terraform](mcp-servers/terraform.yaml), which is only one file. |
| [`make attack`](local/attack.py), in the same cluster | The table above |
| [`make restore-test`](local/restore.py), in the same cluster | After the loss of the database, [the restore](docs/runbooks/04-restore-the-audit-trail.md) brings back the whole audit trail of the backup, and no ended session |
| [`scripts/validate-k8s.sh`](scripts/validate-k8s.sh) | Every chart and manifest fits its schema, and the Argo CD projects permit what they install |
| Terraform `validate`, `test`, TFLint and Checkov | The AWS code is valid, both egress modes plan as configured, the Cilium pod-network plan has its subnets and Pod Identity role, and common rules pass. CI never creates anything in AWS. |

**Not tested:** anything on EKS. The parts that only run there are Terraform, Karpenter, the load balancer controller, Loki and Alloy.

## Limits

- **It has not been run on EKS yet.** Terraform implements both egress modes ([#11](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/11)) and Cilium ENI pod networking ([#12](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/12)), and tests them with mocked AWS providers, but the first real AWS apply is still required.
- **It cannot stop the trick itself.** A gateway cannot tell a good text from a bad one. It limits what the agent can do afterwards.
- **An administrator can switch the layers off.** So can whoever may push to this repository, because Argo CD installs what is in Git. Protect both.
- **One cluster.** Each MCP server has a gateway of its own, but all gateways share one database and its keys.
- **The settings are for a lab:** one Kyverno pod, a small database, monitoring data that is lost on a restart.

## More

- [Run it on EKS](docs/aws.md): steps, costs, and how to remove it
- Runbooks: [backup of the cluster](docs/runbooks/01-etcd-and-control-plane-backup-awareness.md), [upgrade without downtime](docs/runbooks/02-zero-downtime-upgrade-drill.md), [a pod does not work](docs/runbooks/03-pod-troubleshooting-playbook.md), [the database is lost](docs/runbooks/04-restore-the-audit-trail.md)
- Decisions: [EKS](docs/adr/ADR-001-eks-foundation.md), [network, machines and Argo CD](docs/adr/ADR-002-cilium-karpenter-and-gitops-platform.md), [secrets and monitoring](docs/adr/ADR-003-gitops-secrets-and-observability.md), [Cilium ENI pod networking for EKS](docs/adr/ADR-004-cilium-eni-pod-networking-for-eks.md), [EKS egress: NAT or mirror](docs/adr/ADR-005-eks-egress-modes.md)
- [What each alert means, and what to do](docs/alerts.md), and [how the monitoring is set up](platform/observability/README.md)
- [Which topics of the CKA and Terraform exams are in here](docs/certifications.md)

Found a mistake, or does it not start on your machine? [Open an issue](https://github.com/kpdagrt22/eks-gitops-platform-blueprint/issues/new/choose). For your own changes, see [CONTRIBUTING.md](CONTRIBUTING.md), and for security problems [SECURITY.md](SECURITY.md).

[Apache License 2.0](LICENSE)
