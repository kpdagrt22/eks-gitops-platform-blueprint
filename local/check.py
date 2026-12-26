#!/usr/bin/env python3
"""Checks the platform from local/up.sh: signs in to the gateway, makes one tool
call that the policy allows and two that it refuses, tries to get around the network
policies and to start bad images, and checks that a shell raises an alert."""
import base64
import datetime
import hashlib
import json
import re
import secrets
import subprocess
import sys
import time
from urllib import error, parse, request

GATEWAY = "http://127.0.0.1:18080"
AUDIENCE = "https://gateway.example.invalid/mcp"
CALLBACK = "http://localhost/callback"
CLIENT = "local-check"
failed = False


def check(description, ok, detail=""):
    global failed
    failed = failed or not ok
    print(f"{'PASS' if ok else 'FAIL'}  {description}" + ("" if ok else f": {detail}"), flush=True)


def run(*command, stdin=None):
    return subprocess.run(command, input=stdin, capture_output=True, text=True)


def kubectl(*args, stdin=None):
    return run("kubectl", *args, stdin=stdin)


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def send(path, form=None, body=None, token=None):
    """Returns the status, and the redirect target or the body."""
    data = parse.urlencode(form).encode() if form else json.dumps(body).encode()
    req = request.Request(GATEWAY + path, data)
    if token:
        req.add_header("Authorization", "Bearer " + token)
        req.add_header("Content-Type", "application/json")
    try:
        with request.build_opener(NoRedirect).open(req, timeout=15) as response:
            return response.status, response.read().decode()
    except error.HTTPError as e:
        return e.code, e.headers.get("Location") or e.read().decode()


def sign_in(password):
    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    status, target = send("/oauth/authorize", {
        "username": "platform-admin", "password": password, "decision": "approve",
        "response_type": "code", "client_id": CLIENT, "redirect_uri": CALLBACK,
        "code_challenge": challenge, "code_challenge_method": "S256", "resource": AUDIENCE})
    code = parse.parse_qs(parse.urlparse(target).query).get("code", [""])[0] if status in (302, 303) else ""
    return status, code, verifier


def check_gateway():
    sql = f"""INSERT INTO oauth_clients
      (client_id, client_name, agent_id, redirect_uris, allowed_audiences, allowed_scopes, enabled)
      VALUES ('{CLIENT}', 'Local check', 'support-triage', ARRAY['{CALLBACK}'], ARRAY['{AUDIENCE}'],
              ARRAY['mcp:tools:read', 'mcp:tools:call'], true)
      ON CONFLICT DO NOTHING;"""
    result = run("docker", "exec", "-i", "eks-local-db", "psql", "-U", "gateway", "-v", "ON_ERROR_STOP=1", stdin=sql)
    check("a client can be registered", result.returncode == 0, result.stderr)

    secret = json.loads(kubectl("-n", "default", "get", "secret", "gateway-approver", "-o", "json").stdout)
    password = base64.b64decode(secret["data"]["password"]).decode()
    status, code, _ = sign_in("wrong password")
    check("a wrong password is refused", not code, f"status {status}")
    status, code, verifier = sign_in(password)
    check("the approver can sign in", bool(code), f"status {status}")
    status, body = send("/oauth/token", {
        "grant_type": "authorization_code", "code": code, "redirect_uri": CALLBACK,
        "client_id": CLIENT, "code_verifier": verifier, "resource": AUDIENCE})
    check("the client gets a token", status == 200, f"status {status}")
    token = json.loads(body).get("access_token", "") if status == 200 else ""

    def call(tool, arguments):
        return send("/mcp", token=token, body={"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                               "params": {"name": tool, "arguments": arguments}})

    status, body = call("tickets.read", {"tenant": "acme-dev"})
    check("the agent may read tickets of its own tenant", status == 200 and "stub executed tickets.read" in body,
          f"status {status}: {body[:200]}")
    status, body = call("tickets.read", {"tenant": "other"})
    check("the agent may not read tickets of another tenant", status == 403, f"status {status}: {body[:200]}")
    status, body = call("billing.refund", {})
    check("the agent may not use a tool that is not in the policy", status == 403, f"status {status}: {body[:200]}")


def check_waves():
    """Pods that start before Cilium are not subject to the network policies."""
    pods = json.loads(kubectl("-n", "kube-system", "get", "pods", "-l", "k8s-app=cilium", "-o", "json").stdout)
    ready = max(c["lastTransitionTime"] for pod in pods["items"] for c in pod["status"]["conditions"]
                if c["type"] == "Ready")
    app = json.loads(kubectl("-n", "argocd", "get", "application", "metrics-server", "-o", "json").stdout)
    created = app["metadata"]["creationTimestamp"]
    check("Argo CD waited for Cilium before the next wave", ready <= created,
          f"Cilium was ready at {ready}, the next Application was created at {created}")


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


def check_images():
    """Asks the cluster to start pods, without starting them."""
    def refused_by(image):
        pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "probe", "namespace": "apps"}, "spec": {
            "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "seccompProfile": {"type": "RuntimeDefault"}},
            "containers": [{"name": "app", "image": image, "securityContext": {
                "allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}
        result = run("kubectl", "create", "--dry-run=server", "-f", "-", stdin=json.dumps(pod))
        if result.returncode == 0:
            return "nothing"
        policy = re.search(r"Policy (\S+) failed", result.stderr)
        return policy.group(1) if policy else result.stderr

    gateway = "ghcr.io/kpdagrt22/mcp-oauth21-security-gateway"
    reason = refused_by(gateway + ":0.3.0")
    check("the released image of the gateway may start", reason == "nothing", reason)
    # A part of the same image, for one kind of machine. Only the whole image has a
    # record of its build.
    reason = refused_by(gateway + "@sha256:ac86a4d36d1446fcb74e6d5982a8c7260e86f13846e1506a5cb19a11a3b75641")
    check("an image that nobody knows the origin of is refused", reason == "verify-origin-gateway", reason)
    reason = refused_by("busybox:1.37")
    check("an image from another registry is refused", reason == "allowed-registries", reason)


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
    alerts = {"a shell in the gateway pod raises an alert": f"Shell in a container .*pod={pod} container=debugger ",
              "a shell in the MCP server raises an alert": "Shell in a container .*container=mcp-upstream "}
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


forward = subprocess.Popen(
    ["kubectl", "-n", "apps", "port-forward", "service/mcp-oauth21-security-gateway", "18080:8080"],
    stdout=subprocess.PIPE, text=True)
try:
    forward.stdout.readline()  # it is ready when it prints the first line
    check_waves()
    check_gateway()
    check_network()
    check_images()
    check_alerts()
    check_metrics()
finally:
    forward.terminate()
sys.exit(failed)
