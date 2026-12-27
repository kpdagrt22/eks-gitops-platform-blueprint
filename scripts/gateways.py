#!/usr/bin/env python3
"""Stops all gateways, and starts them again without the old sessions.

    python3 scripts/gateways.py stop gateway.log   # saves their logs into this file first
    python3 scripts/gateways.py start              # ends all sessions first

For a restore of the database, see docs/runbooks/04-restore-the-audit-trail.md. It
uses the cluster that kubectl points to."""
import json
import subprocess
import sys
from pathlib import Path

NAME = "mcp-oauth21-security-gateway"
LABEL = f"app.kubernetes.io/name={NAME}"
HELPER = "end-all-sessions"


def kubectl(*args, stdin=None, check=True):
    result = subprocess.run(["kubectl", *args], input=stdin, capture_output=True, text=True, encoding="utf-8")
    if check and result.returncode:
        sys.exit(f"error: kubectl {' '.join(args)}: {result.stderr.strip()}")
    return result


def gateways():
    found = json.loads(kubectl("get", "deployments", "--all-namespaces", "-l", LABEL, "-o", "json").stdout)["items"]
    if not found:
        sys.exit("error: there is no gateway in this cluster")
    return found


def stop(file):
    """An agent gets nothing without a gateway, and no gateway can write into a
    database that is only half restored. Argo CD leaves the number of pods to the
    autoscaler, which does nothing at 0."""
    if Path(file).exists():
        sys.exit(f"error: {file} exists already")
    lines = 0
    with open(file, "w", encoding="utf-8", newline="\n") as log:
        for gateway in gateways():
            namespace = gateway["metadata"]["namespace"]
            pods = kubectl("-n", namespace, "get", "pods", "-l", LABEL, "-o", "name").stdout.split()
            for pod in pods:
                text = kubectl("-n", namespace, "logs", pod, "-c", "gateway", "--tail=-1").stdout
                lines += text.count("\n")
                log.write(text)
    print(f"Saved {lines} lines of logs in {file}")
    for gateway in gateways():
        namespace = gateway["metadata"]["namespace"]
        kubectl("-n", namespace, "scale", f"deployment/{NAME}", "--replicas=0")
        kubectl("-n", namespace, "wait", "pods", "-l", LABEL, "--for=delete", "--timeout=120s", check=False)
        if left := kubectl("-n", namespace, "get", "pods", "-l", LABEL, "-o", "name").stdout.split():
            sys.exit(f"error: still running in {namespace}: {', '.join(left)}")
        print(f"Stopped the gateway in {namespace}")


def end_sessions(gateway):
    """All gateways share the database, so one of them is enough. It runs the command
    in a pod like the ones of the gateway, which is never ready for requests."""
    namespace, template = gateway["metadata"]["namespace"], gateway["spec"]["template"]
    container = template["spec"]["containers"][0]
    container["args"] = ["sessions", "-end", "-all", "-reason", "the database was restored"]
    for probe in ("livenessProbe", "startupProbe"):
        container.pop(probe, None)
    pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": HELPER, "labels": template["metadata"]["labels"]},
           "spec": {**template["spec"], "restartPolicy": "Never"}}
    kubectl("-n", namespace, "delete", "pod", HELPER, "--ignore-not-found")
    kubectl("-n", namespace, "create", "-f", "-", stdin=json.dumps(pod))
    try:
        # Until it is over, however it ends.
        kubectl("-n", namespace, "wait", f"pod/{HELPER}", "--timeout=120s",
                "--for=jsonpath={.status.containerStatuses[0].state.terminated.reason}")
        log = kubectl("-n", namespace, "logs", HELPER).stdout
        # The pod itself can still say "Running" at this moment.
        code = kubectl("-n", namespace, "get", "pod", HELPER, "-o",
                       "jsonpath={.status.containerStatuses[0].state.terminated.exitCode}").stdout
    finally:
        kubectl("-n", namespace, "delete", "pod", HELPER, "--ignore-not-found")
    if code != "0" and "nothing to end" not in log:
        sys.exit(f"error: the sessions have not ended, so the gateways stay stopped:\n{log}")
    print(log, end="")


def start():
    found = gateways()
    end_sessions(found[0])
    for gateway in found:
        kubectl("-n", gateway["metadata"]["namespace"], "scale", f"deployment/{NAME}", "--replicas=1")
    for gateway in found:
        namespace = gateway["metadata"]["namespace"]
        kubectl("-n", namespace, "rollout", "status", f"deployment/{NAME}", "--timeout=180s")
        print(f"Started the gateway in {namespace}")


if sys.argv[1:2] == ["stop"] and len(sys.argv) == 3:
    stop(sys.argv[2])
elif sys.argv[1:] == ["start"]:
    start()
else:
    sys.exit(__doc__)
