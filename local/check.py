#!/usr/bin/env python3
"""Checks the platform from local/up.sh: signs in to the gateway, makes one tool
call that the policy allows and two that it refuses, tries to get around the network
policies and to start bad images. It does the same with the server that is only one
file in mcp-servers/. Then it checks that each of these raised its alert, and that
there was none before."""
import datetime
import json
import re
import sys
import time
from pathlib import Path
from urllib import error, parse

from client import (alerts, approver_password, call_tool, gateway_port, get_json, get_token, kubectl, port,
                    register_client, secret, sign_in, wait_for_alerts)

failed = False


def check(description, ok, detail=""):
    global failed
    failed = failed or not ok
    print(f"{'PASS' if ok else 'FAIL'}  {description}" + ("" if ok else f": {detail}"), flush=True)


PROMETHEUS = "http://127.0.0.1:19090/api/v1/query?"
CONFIG = Path(__file__).resolve().parent.parent / "platform/observability/config"
# The ones that the alert SecurityAlertsBlind waits for.
SOURCES = set(re.findall(r'absent\(up\{job="([^"]+)"', (CONFIG / "prometheus-rules-security.yaml").read_text(encoding="utf-8")))


def query(expression):
    """Asks Prometheus. Returns the series, or an error as text."""
    try:
        return get_json(PROMETHEUS + parse.urlencode({"query": expression}))["data"]["result"]
    except error.HTTPError as e:
        return e.read().decode()


def check_monitoring():
    """Before the first attack: Prometheus sees everything, and there is no alert."""
    missing = SOURCES
    with port("observability", "kube-prometheus-stack-prometheus", "19090:9090"):
        for _ in range(30):
            missing = SOURCES - {series["metric"]["job"] for series in query("up == 1")}
            if not missing:
                break
            time.sleep(5)
        down = [series["metric"] for series in query("up == 0")]
        gateways = {series["metric"]["namespace"] for series in query('up{job="mcp-oauth21-security-gateway-metrics"} == 1')}
    check("Prometheus reads the metrics of the gateway, Kyverno, Cilium and Falco", len(SOURCES) == 4 and not missing,
          f"{missing}; down: {down}")
    check("also the ones of the second gateway", gateways == {"apps", "mcp-terraform"}, gateways)
    time.sleep(60)  # each source again, and then the alerts
    active = alerts()
    check("a quiet platform raises no security alert", not active, active)


def check_security_alerts():
    expected = {"AgentRefused", "TrafficBlocked", "PodRefused", "Shell in a container"}
    active = wait_for_alerts(*expected)
    for name in sorted(expected):
        check(f"the alert {name!r} has arrived", name in active, active)
    others = {name: texts for name, texts in active.items() if name not in expected}
    check("there is no other security alert", not others, others)


def empty_panels(dashboard):
    """The panels without data, and what Prometheus answered."""
    empty = {}
    for panel in dashboard["panels"]:
        for target in panel.get("targets", []):
            result = query(target["expr"].replace("$__range", "10m").replace("$__rate_interval", "10m"))
            if not result or isinstance(result, str):
                empty[panel["title"]] = result
    return empty


def check_dashboards():
    admin = secret("observability", "grafana-admin")
    with port("observability", "kube-prometheus-stack-grafana", "13000:80"):
        found = get_json("http://127.0.0.1:13000/api/search?type=dash-db", (admin["admin-user"], admin["admin-password"]))
    with port("observability", "kube-prometheus-stack-prometheus", "19090:9090"):
        for file in sorted(CONFIG.glob("grafana-dashboard-*.yaml")):
            text = file.read_text(encoding="utf-8")
            dashboard = json.loads(text[text.index("json: |-") + len("json: |-"):])
            name = dashboard["title"]
            check(f"Grafana has the dashboard {name!r}", dashboard["uid"] in {d["uid"] for d in found}, [d["uid"] for d in found])
            # A panel with a rate needs two scrapes after the first event.
            end = time.monotonic() + 150
            while (empty := empty_panels(dashboard)) and time.monotonic() < end:
                time.sleep(10)
            check("each panel of it shows something", not empty, empty)


def check_gateway():
    result = register_client()
    check("a client can be registered", result.returncode == 0, result.stderr)

    status, code, _ = sign_in("wrong password")
    check("a wrong password is refused", not code, f"status {status}")
    status, code, verifier = sign_in(approver_password())
    check("the approver can sign in", bool(code), f"status {status}")
    status, token = get_token(code, verifier)
    check("the client gets a token", status == 200, f"status {status}")

    status, body = call_tool(token, "tickets.read", {"tenant": "acme-dev"})
    check("the agent may read tickets of its own tenant", status == 200 and "Ticket 4711" in body,
          f"status {status}: {body[:200]}")
    status, body = call_tool(token, "tickets.read", {"tenant": "other"})
    check("the agent may not read tickets of another tenant", status == 403, f"status {status}: {body[:200]}")
    status, body = call_tool(token, "billing.refund", {})
    check("the agent may not use a tool that is not in the policy", status == 403, f"status {status}: {body[:200]}")
    return token


def check_second_server(token_of_first):
    """The server from mcp-servers/terraform.yaml, which has a gateway of its own."""
    here = {"client": "local-check-terraform", "audience": "https://terraform.mcp.example.invalid/mcp"}
    result = register_client(agent="platform-helper", **here)
    check("the second server: a client can be registered", result.returncode == 0, result.stderr)
    status, code, verifier = sign_in(approver_password(), **here)
    check("the second server: the approver can sign in", bool(code), f"status {status}")
    status, token = get_token(code, verifier, **here)
    check("the second server: the client gets a token", status == 200, f"status {status}")

    # This one asks registry.terraform.io, the only address that the server may reach.
    for _ in range(3):
        status, body = call_tool(token, "get_latest_provider_version", {"namespace": "hashicorp", "name": "aws"})
        if status == 200 and re.search(r"\d+\.\d+\.\d+", body):
            break
        time.sleep(10)
    check("the second server: the agent can use its tool", status == 200 and re.search(r"\d+\.\d+\.\d+", body),
          f"status {status}: {body[:300]}")
    status, body = call_tool(token, "search_modules", {"module_query": "vpc"})
    check("the second server: the agent may not use a tool that is not in its file", status == 403, f"status {status}: {body[:200]}")
    status, body = call_tool(token_of_first, "get_latest_provider_version", {"namespace": "hashicorp", "name": "aws"})
    check("the second server: a token for the first one does not work", status == 401, f"status {status}: {body[:200]}")


def check_waves():
    """Pods that start before Cilium are not subject to the network policies."""
    pods = json.loads(kubectl("-n", "kube-system", "get", "pods", "-l", "k8s-app=cilium", "-o", "json").stdout)
    ready = max(c["lastTransitionTime"] for pod in pods["items"] for c in pod["status"]["conditions"]
                if c["type"] == "Ready")
    app = json.loads(kubectl("-n", "argocd", "get", "application", "metrics-server", "-o", "json").stdout)
    created = app["metadata"]["creationTimestamp"]
    check("Argo CD waited for Cilium before the next wave", ready <= created,
          f"Cilium was ready at {ready}, the next Application was created at {created}")


def second_server():
    """The pod of the MCP server from mcp-servers/terraform.yaml."""
    return kubectl("-n", "mcp-terraform", "get", "pods", "-l", "app.kubernetes.io/name=mcp-server",
                   "-o", "jsonpath={.items[0].metadata.name}").stdout


def check_network():
    # A pod in a namespace without network policies, like an agent that somebody
    # else runs in this cluster.
    image = kubectl("-n", "apps", "get", "deployment", "mcp-upstream",
                    "-o", "jsonpath={.spec.template.spec.containers[0].image}").stdout
    kubectl("-n", "default", "run", "agent", "--image", image, "--command", "--", "sleep", "infinity")
    result = kubectl("-n", "default", "wait", "pod/agent", "--for=condition=Ready", "--timeout=120s")
    check("an agent starts in the cluster", result.returncode == 0, result.stderr)

    def connects(namespace, pod, address, port):
        return kubectl("-n", namespace, "exec", pod, "--", "python3", "-c",
                       f"import socket; socket.create_connection(('{address}', {port}), 5)").returncode == 0

    check("the agent has a working network", connects("default", "agent", "kube-dns.kube-system", 53), "no connection")
    # The gateway has just used the MCP server and the database, so both are up.
    check("the agent cannot go around the gateway to the MCP server",
          not connects("default", "agent", "mcp-upstream.apps", 8080), "connected")
    server = "deployment/mcp-upstream"
    check("the MCP server cannot reach the database", not connects("apps", server, "10.20.2.10", 5432), "connected")
    check("the MCP server cannot reach the internet", not connects("apps", server, "1.1.1.1", 443), "connected")

    second = "mcp-server.mcp-terraform"
    result = kubectl("-n", "default", "exec", "agent", "--", "python3", "-c", f"import socket; socket.gethostbyname('{second}')")
    check("the agent finds the address of the second MCP server", result.returncode == 0, result.stderr)
    check("the agent cannot go around the gateway to the second MCP server",
          not connects("default", "agent", second, 8080), "connected")
    check("the first MCP server cannot reach the second one", not connects("apps", server, second, 8080), "connected")
    # Its image has no tools, so this brings some, in a debug container.
    pod = second_server()
    kubectl("-n", "mcp-terraform", "debug", pod, "--image", image, "--container", "debugger",
            "--profile", "restricted", "--", "sleep", "infinity")

    def from_second(code):
        return kubectl("-n", "mcp-terraform", "exec", pod, "--container", "debugger", "--", "python3", "-c", f"import socket; {code}")

    for _ in range(30):
        result = from_second("socket.create_connection(('registry.terraform.io', 443), 5)")
        if result.returncode == 0:
            break
        time.sleep(2)
    check("the second MCP server can reach the host in its file", result.returncode == 0, result.stderr)
    result = from_second("socket.create_connection(('1.1.1.1', 443), 5)")
    check("the second MCP server cannot reach another one", "timed out" in result.stderr, result.stderr or "connected")
    result = from_second("socket.gethostbyname('example.com')")
    check("the second MCP server cannot look up another one", "gaierror" in result.stderr, result.stderr or "found")


def check_images():
    """Asks the cluster to start pods, without starting them."""
    def refused_by(image, namespace="apps"):
        pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "probe", "namespace": namespace}, "spec": {
            "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "seccompProfile": {"type": "RuntimeDefault"}},
            "containers": [{"name": "app", "image": image, "securityContext": {
                "allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}
        result = kubectl("create", "--dry-run=server", "-f", "-", stdin=json.dumps(pod))
        if result.returncode == 0:
            return "nothing"
        policy = re.search(r"Policy (\S+) failed", result.stderr)
        return policy.group(1) if policy else result.stderr

    gateway = "ghcr.io/kpdagrt22/mcp-oauth21-security-gateway"
    reason = refused_by(gateway + ":0.4.1")
    check("the released image of the gateway may start", reason == "nothing", reason)
    # A part of the same image, for one kind of machine. Only the whole image has a
    # record of its build.
    reason = refused_by(gateway + "@sha256:ac86a4d36d1446fcb74e6d5982a8c7260e86f13846e1506a5cb19a11a3b75641")
    check("an image that nobody knows the origin of is refused", reason == "verify-origin-gateway", reason)
    reason = refused_by("busybox:1.37")
    check("an image from another registry is refused", reason == "allowed-registries", reason)
    reason = refused_by("busybox:1.37", "mcp-terraform")
    check("also next to the second MCP server", reason == "allowed-registries", reason)


def check_alerts():
    pod = kubectl("-n", "apps", "get", "pods", "-l", "app.kubernetes.io/name=mcp-oauth21-security-gateway",
                  "-o", "jsonpath={.items[0].metadata.name}").stdout
    image = kubectl("-n", "apps", "get", "deployment", "mcp-upstream",
                    "-o", "jsonpath={.spec.template.spec.containers[0].image}").stdout
    result = kubectl("-n", "apps", "exec", pod, "--", "sh", "-c", "id")
    check("the gateway has no shell of its own", result.returncode != 0, result.stdout)
    # So an attacker with access to the cluster brings one, in a debug container.
    result = kubectl("-n", "apps", "debug", pod, "--image", image, "--container", "debugger",
                     "--profile", "restricted", "--stdin", "--tty", "--", "sh", stdin="")
    detail = result.stderr
    kubectl("-n", "apps", "exec", "deployment/mcp-upstream", "--", "sh", "-c", "id")
    second = second_server()
    kubectl("-n", "mcp-terraform", "exec", second, "--container", "debugger", "--", "sh", "-c", "id")
    # That container shares the network of the gateway, which has to find its database
    # and the company login.
    result = kubectl("-n", "apps", "exec", pod, "--container", "debugger", "--",
                     "python3", "-c", "import socket; socket.gethostbyname('example.com')")
    check("the gateway can look up names outside of the cluster", result.returncode == 0, result.stderr)
    alerts = {"a shell in the gateway pod raises an alert": f"Shell in a container .*pod={pod} container=debugger ",
              "a shell in the MCP server raises an alert": "Shell in a container .*container=mcp-upstream ",
              "a shell next to the second MCP server raises an alert": f"Shell in a container .*pod={second} container=debugger "}
    for _ in range(20):
        log = kubectl("-n", "security", "logs", "daemonset/falco", "-c", "falco").stdout
        if all(re.search(pattern, log) for pattern in alerts.values()):
            break
        time.sleep(2)
    for description, pattern in alerts.items():
        check(description, re.search(pattern, log), (detail + log)[:1500])


def check_metrics():
    """metrics-server starts before the network policies exist, so it starts again."""
    kubectl("-n", "platform", "rollout", "restart", "deployment/metrics-server")
    result = kubectl("-n", "platform", "rollout", "status", "deployment/metrics-server", "--timeout=120s")
    check("metrics-server starts under the network policies", result.returncode == 0, result.stderr)
    start = datetime.datetime.now(datetime.timezone.utc)
    detail = ""
    for _ in range(24):
        result = kubectl("get", "--raw", "/apis/metrics.k8s.io/v1beta1/nodes")
        detail = result.stderr or result.stdout
        items = json.loads(result.stdout)["items"] if result.returncode == 0 else []
        if items and datetime.datetime.fromisoformat(items[0]["timestamp"].replace("Z", "+00:00")) > start:
            check("metrics-server reads new metrics from the nodes", True)
            return
        time.sleep(5)
    check("metrics-server reads new metrics from the nodes", False, detail[:300])


check_waves()
check_monitoring()
with gateway_port():
    first_token = check_gateway()
with gateway_port("mcp-terraform"):
    check_second_server(first_token)
check_network()
check_images()
check_alerts()
check_security_alerts()
check_dashboards()
check_metrics()
sys.exit(failed)
