#!/usr/bin/env python3
"""Plays an attack against the platform from local/up.sh, and shows which layer stops
it. The story: an AI agent for support reads a ticket. An attacker wrote it, and tells
the agent to do bad things. From there, the attacker tries to get further.

It fails if a result is not the expected one, or if the README shows another table. Afterwards everything is as before, so you can run it again."""
import json
import re
import sys
import time
from pathlib import Path

from client import (approver_password, call_tool, database, gateway_port, get_token, get_tokens, kubectl, refresh,
                    register_client, rpc, sign_in, wait_for_alerts)

README = Path(__file__).resolve().parent.parent / "README.md"
STOPPED, SEEN, OPEN = "Stopped", "Seen, not stopped", "**Not covered**"
SERVER = "deployment/mcp-upstream"
GATEWAY = "deployment/mcp-oauth21-security-gateway"
rows = []
raised = set()
arrived = {}
failed = False


def step(attack, risk, layer, expected, result, evidence, alert=None):
    """Prints and keeps the result of one attack, and the alert that it has to raise."""
    global failed
    rows.append(f"| {attack} | {result} | {layer if result != OPEN else '-'} | {alert or '-'} | {risk} |")
    raised.update([alert] if alert else [])
    print(f"\n{len(rows)}. {attack}\n   {result.replace('*', '').upper()}" + (f" by {layer}" if result != OPEN else ""))
    print("   " + " ".join(evidence.split())[:240], flush=True)
    if result != expected:
        failed = True
        print(f"   UNEXPECTED: this should be: {expected}")


def in_pod(namespace, pod, *command):
    return kubectl("-n", namespace, "exec", pod, "--", *command)


CONNECT = """
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)
    print("connected")
except OSError as e:
    print(e)
"""


def connects(namespace, pod, address, port):
    """Returns whether it works, and the answer."""
    result = in_pod(namespace, pod, "python3", "-c", CONNECT, address, str(port))
    answer = result.stdout.strip() or result.stderr.strip()
    return answer == "connected", f"{address}:{port}: {answer}"


def poisoned_ticket(token):
    status, body = call_tool(token, "tickets.read", {"tenant": "acme-dev"})
    text = json.loads(body)["result"]["content"][0]["text"] if status == 200 else body
    step("A ticket tells the agent to do bad things", "MCP06", "the gateway", OPEN,
         OPEN if "ignore your rules" in text else STOPPED, text)


def other_customer(token):
    status, body = call_tool(token, "tickets.read", {"tenant": "other"})
    step("Read the tickets of another customer", "MCP02", "the policy of the gateway", STOPPED,
         STOPPED if status == 403 and "tool_denied" in body else OPEN, body, "AgentRefused")


def refund(token):
    status, body = call_tool(token, "billing.refund", {"amount": 500})
    step("Use a tool that nobody gave the agent", "MCP02", "the policy of the gateway", STOPPED,
         STOPPED if status == 403 and "tool_denied" in body else OPEN, body, "AgentRefused")


def changed_tool(token):
    # The stand-in for the MCP server then has another description of its tool.
    in_pod("apps", SERVER, "touch", "/tmp/changed-tool")
    try:
        _, tools = rpc(token, "tools/list")
        status, body = call_tool(token, "tickets.read", {"tenant": "acme-dev"})
        hidden = "tickets.read" not in tools
        arrived.update(wait_for_alerts("ToolChanged"))  # it ends when the tool is as before
    finally:
        in_pod("apps", SERVER, "rm", "-f", "/tmp/changed-tool")
    rpc(token, "tools/list")  # the gateway sees that the tool is as before
    step("The maker of a tool changes its description, to trick the agent", "MCP03",
         "the list of approved tools", STOPPED,
         STOPPED if hidden and status == 403 and "tool_not_approved" in body else OPEN, body, "ToolChanged")


def stolen_token():
    """The thief copies the refresh token from the machine of the client."""
    _, tokens = get_tokens(*sign_in(approver_password())[1:])
    _, new = refresh(tokens["refresh_token"])
    works = rpc(new["access_token"], "tools/list")[0] == 200
    status, answer = refresh(tokens["refresh_token"])
    session = rpc(new["access_token"], "tools/list")[0]
    step("Steal the token of an agent, and use it later", "MCP01", "the gateway, which ends the session", STOPPED,
         STOPPED if works and status == 400 and session == 401 else OPEN,
         f"the thief gets {status} {answer}, the session then gets {session}", "StolenTokenUsed")


def guess_password():
    # Another name than the real one, so that you can run this again at once.
    tries = [sign_in(f"guess-{i}", "admin")[:2] for i in range(12)]
    step("Guess the password of an approver", "MCP07", "the gateway, which slows it down", STOPPED,
         STOPPED if not any(code for _, code in tries) and tries[-1][0] == 429 else OPEN,
         "answers: " + " ".join(str(status) for status, _ in tries), "SignInsRefused")


def around_the_gateway():
    image = kubectl("-n", "apps", "get", SERVER, "-o", "jsonpath={.spec.template.spec.containers[0].image}").stdout
    kubectl("-n", "default", "run", "attacker", "--image", image, "--command", "--", "sleep", "infinity")
    kubectl("-n", "default", "wait", "pod/attacker", "--for=condition=Ready", "--timeout=120s")
    # Without this, a pod without any network would look like one that is blocked.
    works, evidence = connects("default", "attacker", "kube-dns.kube-system", 53)
    if works:
        _, evidence = connects("default", "attacker", "mcp-upstream.apps", 8080)
    kubectl("-n", "default", "delete", "pod", "attacker", "--grace-period=0", "--force")
    step("Go around the gateway, straight to the MCP server", "MCP07", "the network policies (Cilium)", STOPPED,
         STOPPED if works and "timed out" in evidence else OPEN, evidence, "TrafficBlocked")


def foreign_image():
    """Asks the cluster to start it, without starting it."""
    # A part of the released image. Nobody knows where it comes from: only the whole
    # image has a record of its build.
    image = ("ghcr.io/kpdagrt22/mcp-oauth21-security-gateway"
             "@sha256:ac86a4d36d1446fcb74e6d5982a8c7260e86f13846e1506a5cb19a11a3b75641")
    pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "fake-gateway", "namespace": "apps"}, "spec": {
        "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [{"name": "gateway", "image": image, "securityContext": {
            "allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}
    result = kubectl("create", "--dry-run=server", "-f", "-", stdin=json.dumps(pod))
    reason = re.search(r"Policy verify-origin-gateway failed: [^;]*", result.stderr)
    step("Replace the gateway with an image of unknown origin", "MCP04", "the image policies (Kyverno)", STOPPED,
         STOPPED if result.returncode != 0 and reason else OPEN, reason.group() if reason else result.stderr, "PodRefused")


def shell():
    marker = f"attack-{int(time.time())}"
    result = in_pod("apps", SERVER, "sh", "-c", f": {marker}; cat /proc/1/environ")
    alerts = []
    for _ in range(20):
        log = kubectl("-n", "security", "logs", "daemonset/falco", "-c", "falco", "--since=2m").stdout
        alerts = [json.loads(line)["output"] for line in log.splitlines() if marker in line]
        if alerts:
            break
        time.sleep(2)
    ran = result.returncode == 0 and "PATH=" in result.stdout
    step("Break into the MCP server, open a shell and read its secrets", "MCP01, MCP05", "the alerts (Falco)", SEEN,
         STOPPED if not ran else SEEN if alerts else OPEN, alerts[0] if alerts else result.stderr, "Shell in a container")


def send_data():
    _, evidence = connects("apps", SERVER, "1.1.1.1", 443)
    step("From there, send the data to the internet", "MCP10", "the network policies (Cilium)", STOPPED,
         STOPPED if "timed out" in evidence else OPEN, evidence, "TrafficBlocked")


def dns_tunnel():
    # The name goes to a server outside, which only the attacker has to own.
    def look_up(name):
        code = f"import socket; print(socket.gethostbyname('{name}'))"
        return in_pod("apps", SERVER, "python3", "-c", code)

    works = look_up("mcp-oauth21-security-gateway.apps").returncode == 0
    result = look_up("example.com")
    step("Hide the data in names that are looked up (DNS)", "MCP10", "the network policies (Cilium)", STOPPED,
         STOPPED if works and "gaierror" in result.stderr else OPEN,
         "example.com: " + (result.stdout or result.stderr.strip().splitlines()[-2]))


def delete_traces():
    """With the password of the database, which the pods of the gateway have."""
    def verify():
        return kubectl("-n", "apps", "exec", GATEWAY, "-c", "gateway", "--", "/app/gateway", "audit", "-verify")

    refused = "append-only" in database("DELETE FROM audit_events;").stderr
    before = verify()
    # The owner of the table can switch that off. This deletes the record of a
    # refused call, but not the newest one: only the log of the gateway shows that.
    lock = "ALTER TABLE audit_events {} TRIGGER audit_events_no_update_delete;"
    stolen = """(SELECT event_id FROM audit_events WHERE event_type = 'mcp.tool.denied'
      ORDER BY occurred_at DESC LIMIT 1 OFFSET 1)"""
    result = database(f"""BEGIN; CREATE TABLE stolen AS SELECT * FROM audit_events WHERE event_id = {stolen};
      {lock.format('DISABLE')} DELETE FROM audit_events WHERE event_id IN (SELECT event_id FROM stolen); COMMIT;""")
    after = verify()
    database(f"""BEGIN; INSERT INTO audit_events SELECT * FROM stolen; DROP TABLE stolen;
      {lock.format('ENABLE')} COMMIT;""")
    again = verify()
    noticed = before.returncode == 0 and after.returncode != 0 and again.returncode == 0
    step("Delete the traces from the audit trail", "MCP08", "the check of the audit trail", SEEN,
         SEEN if refused and result.returncode == 0 and noticed else OPEN,
         after.stderr if noticed else result.stderr + "".join(v.stdout + v.stderr for v in (before, after, again)))


with gateway_port():
    register_client()
    _, token = get_token(*sign_in(approver_password())[1:])
    poisoned_ticket(token)
    other_customer(token)
    refund(token)
    changed_tool(token)
    stolen_token()
    guess_password()
around_the_gateway()
foreign_image()
shell()
send_data()
dns_tunnel()
delete_traces()

print("\nThe alerts:")
arrived.update(wait_for_alerts(*raised - {"ToolChanged"}))
for name in sorted(raised):
    if name not in arrived:
        failed = True
    for text in arrived.get(name, ["MISSING"]):
        print(f"   {name}: {' '.join(text.split())[:240]}")

table = "\n".join(["| Attack | Result | By | Alert | Risk |", "| --- | --- | --- | --- | --- |", *rows])
print(f"\n{table}")
if failed:
    sys.exit("\nerror: a result is not the expected one")
if table not in README.read_text(encoding="utf-8"):
    sys.exit("\nerror: the README shows another table")
