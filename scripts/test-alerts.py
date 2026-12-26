#!/usr/bin/env python3
"""Tests the alerts in platform/observability/config with promtool, and checks that
docs/alerts.md explains each security alert. Needs Docker and PyYAML."""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
OBSERVABILITY = ROOT / "platform/observability"
# The version that kube-prometheus-stack installs.
PROMETHEUS = "quay.io/prometheus/prometheus:v3.17.0"
RUNBOOK = "https://github.com/kpdagrt22/eks-gitops-platform-blueprint/blob/main/docs/alerts.md#"

rules = {file.stem: yaml.safe_load(file.read_text(encoding="utf-8"))["spec"]
         for file in (OBSERVABILITY / "config").glob("prometheus-rules-*.yaml")}
problems = []
with tempfile.TemporaryDirectory() as folder:
    for name, spec in rules.items():
        Path(folder, f"{name}.yaml").write_text(yaml.safe_dump(spec), encoding="utf-8")
    Path(folder, "rules.yaml").write_text(yaml.safe_dump(rules["prometheus-rules-security"]), encoding="utf-8")
    tests = (OBSERVABILITY / "tests/security-alerts.yaml").read_text(encoding="utf-8")
    Path(folder, "tests.yaml").write_text(tests, encoding="utf-8")
    Path(folder).chmod(0o755)
    script = "promtool check rules prometheus-rules-*.yaml && promtool test rules tests.yaml"
    result = subprocess.run(["docker", "run", "--rm", "--volume", f"{folder}:/rules:ro", "--workdir", "/rules",
                             "--entrypoint", "sh", PROMETHEUS, "-c", script])
    if result.returncode != 0:
        problems.append("promtool found a problem, see above")

headings = re.findall(r"^## (.+)$", (ROOT / "docs/alerts.md").read_text(encoding="utf-8"), re.M)
for alert in [rule for group in rules["prometheus-rules-security"]["groups"] for rule in group["rules"]]:
    name = alert["alert"]
    if alert["annotations"].get("runbook_url") != RUNBOOK + name.lower() or name not in headings:
        problems.append(f"docs/alerts.md has no section for {name}, or its runbook_url is wrong")
    if alert["labels"].get("area") != "security" or alert["labels"].get("severity") not in ("warning", "critical"):
        problems.append(f"{name} needs the labels area and severity")
    if f"alertname: {name}\n" not in tests and f"alertname: {name}," not in tests:
        problems.append(f"{name} has no test")
print("\n".join(problems) or "every security alert has a test and an explanation")
sys.exit(bool(problems))
