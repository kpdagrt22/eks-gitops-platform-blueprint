# Security Policy

## Supported Versions

This repository is under active development. Security fixes are applied to the latest commit on `main`; older commits and downstream forks are not supported.

| Version | Supported |
| --- | --- |
| `main` (latest) | :white_check_mark: |
| Older commits / forks | :x: |

## Reporting a Vulnerability

**Do not open a public issue, discussion, or pull request for suspected vulnerabilities.**

Report privately through GitHub Private Vulnerability Reporting:

1. Open the repository's **Security** tab and select **Report a vulnerability**:
   <https://github.com/kpdagrt22/eks-gitops-platform-blueprint/security/advisories/new>
2. Include the affected component, reproduction steps or proof of concept, potential impact, and any suggested remediation.

Please redact AWS account IDs, account-specific ARNs, credentials, Terraform state, kubeconfigs, tokens, database URLs, signing keys, and any personal or customer data. If a credential may have been exposed, revoke or rotate it immediately before sharing details.

### What to Expect

- Acknowledgement within **3 business days**.
- Initial triage and severity assessment within **7 business days**.
- Coordinated disclosure after a fix or mitigation is available. We will credit reporters who wish to be acknowledged.
- No bug bounty or monetary compensation is currently offered.

## Scope

**In scope:** Terraform configurations under `terraform/`, CI workflows, IAM trust and permission policies, Kubernetes and GitOps manifests under `clusters/`, `platform/`, and `apps/`, Helm charts, operational scripts, and documentation maintained in this repository.

**Out of scope:** Vulnerabilities in AWS, GitHub, Kubernetes, Helm charts, or other third-party services; findings requiring compromised credentials or prior cluster access; social engineering; and denial-of-service testing against deployed environments.

## Secrets and Credential Hygiene

- No AWS access keys, account IDs, private keys, kubeconfigs, OAuth tokens, database passwords, or environment-specific `terraform.tfvars` files may be committed.
- Terraform state contains secret material and is git-ignored; remote state must use encryption and least-privilege access.
- Kubernetes secrets must be delivered through External Secrets Operator from AWS Secrets Manager; no plaintext Kubernetes Secret manifests are stored in Git.
- GitHub secret scanning, push protection, Dependabot alerts, Gitleaks in CI, and pre-commit hygiene guard against accidental credential commits.
