#!/usr/bin/env python3
"""Checks that the Argo CD projects permit everything that the Applications install.

Argo CD refuses a whole Application if its project forbids one resource, and it
only says so in the cluster. Usage: check-projects.py <directory with the charts
rendered by validate-k8s.sh, one file per chart>. Needs PyYAML."""
import sys
from fnmatch import fnmatchcase
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
# Kinds without a namespace. Custom resources are added from the rendered charts.
CLUSTER_SCOPED = {
    ("", "Namespace"), ("", "PersistentVolume"),
    ("admissionregistration.k8s.io", "MutatingWebhookConfiguration"),
    ("admissionregistration.k8s.io", "ValidatingAdmissionPolicy"),
    ("admissionregistration.k8s.io", "ValidatingAdmissionPolicyBinding"),
    ("admissionregistration.k8s.io", "ValidatingWebhookConfiguration"),
    ("apiextensions.k8s.io", "CustomResourceDefinition"),
    ("apiregistration.k8s.io", "APIService"),
    ("networking.k8s.io", "IngressClass"), ("node.k8s.io", "RuntimeClass"),
    ("rbac.authorization.k8s.io", "ClusterRole"), ("rbac.authorization.k8s.io", "ClusterRoleBinding"),
    ("scheduling.k8s.io", "PriorityClass"), ("storage.k8s.io", "StorageClass"),
}


def load(*files):
    for file in files:
        # BaseLoader keeps every value as text. The usual one stops at the "=" in
        # the Prometheus types.
        for document in yaml.load_all(file.read_text(encoding="utf-8"), Loader=yaml.BaseLoader):
            if document:
                yield from document["items"] if document["kind"] == "List" else [document]


def group(resource):
    return resource["apiVersion"].rpartition("/")[0]


def permits(rules, resource):
    return any(fnmatchcase(group(resource), rule["group"]) and fnmatchcase(resource["kind"], rule["kind"])
               for rule in rules)


rendered = {file.stem: list(load(file)) for file in Path(sys.argv[1]).glob("*.yaml")}
for resource in sum(rendered.values(), []):
    if resource["kind"] == "CustomResourceDefinition" and resource["spec"]["scope"] == "Cluster":
        CLUSTER_SCOPED.add((resource["spec"]["group"], resource["spec"]["names"]["kind"]))

projects = {p["metadata"]["name"]: p["spec"] for p in load(*(ROOT / "clusters/dev/projects").glob("*.yaml"))}
problems = set()
count = 0
apps = []
for app in load(*sorted((ROOT / "clusters/dev/applications").glob("*.yaml"))):
    if app["kind"] == "ApplicationSet":  # the one for mcp-servers/, rendered as one file for each server
        for file in sorted((ROOT / "mcp-servers").glob("*.yaml")):
            name = f"mcp-{file.stem}"
            spec = {**app["spec"]["template"]["spec"], "destination": {"namespace": name}}
            apps.append((name, spec, rendered[name] + [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": name}}]))
    else:
        apps.append((app["metadata"]["name"], app["spec"], None))

for name, spec, installs in apps:
    project = projects[spec["project"]]
    resources = []
    for source in spec.get("sources") or [spec["source"]]:
        if not any(fnmatchcase(source["repoURL"], allowed) for allowed in project["sourceRepos"]):
            problems.add(f"{name}: source {source['repoURL']}")
        if installs:
            continue
        if "chart" in source:
            resources += rendered[source["chart"]]
        elif source.get("path", "").startswith("charts/"):  # a chart in another repository
            resources += rendered[Path(source["path"]).name]
        elif "path" in source:
            resources += load(*(ROOT / source["path"]).glob("*.yaml"))
    resources = installs or resources
    if not resources:
        problems.add(f"{name}: no resources found")
    namespaces = [destination["namespace"] for destination in project["destinations"]]
    for resource in resources:
        count += 1
        kind = f"{resource['kind']}.{group(resource)}".rstrip(".")
        if (group(resource), resource["kind"]) in CLUSTER_SCOPED:
            if not permits(project["clusterResourceWhitelist"], resource):
                problems.add(f"{name}: cluster-wide {kind}")
            continue
        namespace = resource["metadata"].get("namespace") or spec["destination"]["namespace"]
        if not any(fnmatchcase(namespace, allowed) for allowed in namespaces):
            problems.add(f"{name}: {kind} {resource['metadata']['name']} in namespace {namespace}")
        if not permits(project["namespaceResourceWhitelist"], resource):
            problems.add(f"{name}: {kind}")

for problem in sorted(problems):
    print(f"error: the project does not permit: {problem}", file=sys.stderr)
print(f"checked {count} resources against {len(projects)} projects")
sys.exit(bool(problems))
