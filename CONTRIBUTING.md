# Contributing

Bug reports, questions and pull requests are welcome. For anything larger than a small fix, open an issue first, so that we agree on the approach before you write code.

Report security problems privately, as described in [SECURITY.md](SECURITY.md), never in a public issue. That includes a way to get around one of the layers in [the attack](docs/attack.md).

## Test your change

Argo CD installs what is on GitHub, not what is on your machine. So the easiest way is to open a draft pull request: CI then starts the whole platform with your change, checks it, attacks it, and loses and restores its database. That takes about ten minutes.

If you may push to this repository, you can also do it on your machine:

```bash
git push            # Argo CD needs the commit on GitHub
make local-up       # uses the commit you are on
make attack
make restore-test
make local-down
```

Without a cluster, this checks every chart and manifest. It needs Helm 3.22.2, Docker and Python with PyYAML:

```bash
bash scripts/validate-k8s.sh
```

`make validate-all` runs all other checks too, and needs Terraform, TFLint, Checkov, yamllint and actionlint.

## Use it as your own

Fork the repository, and replace its address in the files that Argo CD reads:

```bash
grep -rl kpdagrt22/eks-gitops-platform-blueprint clusters local |
  xargs sed -i 's#kpdagrt22/eks-gitops-platform-blueprint#<you>/<your fork>#g'
```

Commit and push that to `main` of your fork. Then `make local-up` installs from there.

## Before you open a pull request

- Keep it to one change. If it makes something safer, add a check that fails without it to [`local/check.py`](local/check.py), or an attack to [`local/attack.py`](local/attack.py).
- A new MCP server is [one file](docs/add-an-mcp-server.md). Another new application goes into `clusters/dev/applications/` and, if it works without AWS, into `clusters/local/kustomization.yaml`. Its project must permit what it installs. `validate-k8s.sh` checks that.
- Pin versions and image digests.
- If a change costs money in AWS, say how much.
- Never commit account numbers, keys, kubeconfigs, state files or `terraform.tfvars`.
