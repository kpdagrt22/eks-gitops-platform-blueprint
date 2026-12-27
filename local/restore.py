#!/usr/bin/env python3
"""Loses the database of the local platform and restores it from a backup, in the
order of docs/runbooks/04-restore-the-audit-trail.md. Then it checks what came back:
the audit trail up to the backup, and nobody's session."""
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from urllib import error, parse

from client import (CLIENT, approver_password, call_tool, check, database, failures, gateway_port, get_token,
                    get_tokens, kubectl, refresh, register_client, run, secret, sign_in)

ROOT = Path(__file__).resolve().parent.parent
DATABASE = "eks-local-db"
GATEWAY = "deployment/mcp-oauth21-security-gateway"
LOG, BACKUP = ROOT / ".local/gateway.log", ROOT / ".local/backup.dump"
TICKET = {"tenant": "acme-dev"}
RECORDS = "SELECT event_id FROM audit_events ORDER BY event_id;"


def gateway(*args, stdin=None):
    """Runs a command of the gateway in one of its pods."""
    return kubectl("-n", "apps", "exec", "-i", GATEWAY, "-c", "gateway", "--", "/app/gateway", *args, stdin=stdin)


def sessions():
    lines = gateway("sessions", "-json", "-client", CLIENT).stdout.splitlines()
    return {json.loads(line)["session_id"] for line in lines}


def new_session():
    before = sessions()
    _, tokens = get_tokens(*sign_in(approver_password())[1:])
    return (sessions() - before).pop(), tokens


def step(*command):
    """Runs one step of the restore. The rest makes no sense if it fails."""
    print(f"      {' '.join(command)}", flush=True)
    result = run(*command)
    if result.returncode:
        sys.exit(f"error: {result.stderr or result.stdout}")
    return result.stdout


def start_database(image, password):
    # The same address as before. On RDS, the restored database gets the old name.
    os.environ["POSTGRES_PASSWORD"] = password
    step("docker", "run", "-d", "--name", DATABASE, "--network", "eks-local", "--ip", "10.20.2.10",
         "-e", "POSTGRES_USER=gateway", "-e", "POSTGRES_PASSWORD", "-e", "POSTGRES_DB=gateway", image)
    for _ in range(60):  # until it listens on the network, which it only does after its first start
        if run("docker", "exec", DATABASE, "pg_isready", "-h", "127.0.0.1").returncode == 0:
            return
        time.sleep(1)
    sys.exit("error: the new database does not start")


print("Before")
with gateway_port():
    register_client()
    _, kept = new_session()
    stolen, tokens = new_session()
    status, _ = call_tool(kept["access_token"], "tickets.read", TICKET)
    check("an agent can work", status == 200, status)

    with open(BACKUP, "wb") as backup:
        subprocess.run(["docker", "exec", DATABASE, "pg_dump", "-U", "gateway", "-Fc", "gateway"], stdout=backup, check=True)
    saved = database(RECORDS).stdout.split()
    print(f"      The backup has {len(saved)} records and {BACKUP.stat().st_size // 1024} KiB")

    # After the backup, an agent works, and somebody ends the session of a thief.
    status, _ = call_tool(kept["access_token"], "tickets.read", TICKET)
    result = gateway("sessions", "-end", "-session", stolen, "-reason", "the laptop was stolen")
    check("a stolen session is over", status == 200 and result.returncode == 0 and refresh(tokens["refresh_token"])[0] == 400,
          f"{status} {result.stderr}")
    lost = set(database(RECORDS).stdout.split()) - set(saved)

    print("The database is gone")
    image = run("docker", "inspect", "-f", "{{.Config.Image}}", DATABASE).stdout.strip()
    password = parse.unquote(parse.urlparse(secret("apps", "gateway-runtime-secrets")["GATEWAY_DATABASE_URL"]).password)
    begin = time.monotonic()
    step("docker", "rm", "--force", "--volumes", DATABASE)
    try:
        status, body = call_tool(kept["access_token"], "tickets.read", TICKET)
    except (error.URLError, OSError) as problem:
        status, body = 0, str(problem)
    check("without a database, an agent gets nothing", status != 200, body[:200])

print("The restore")
LOG.unlink(missing_ok=True)
print(step(sys.executable, "scripts/gateways.py", "stop", str(LOG)), end="")
start_database(image, password)
with open(BACKUP, "rb") as backup:
    subprocess.run(["docker", "exec", "-i", DATABASE, "pg_restore", "-U", "gateway", "-d", "gateway", "--exit-on-error"],
                   stdin=backup, check=True)
running = kubectl("get", "pods", "--all-namespaces", "-o", "name", "-l", "app.kubernetes.io/name=mcp-oauth21-security-gateway").stdout
check("no gateway came back too early", not running, running)
ended = step(sys.executable, "scripts/gateways.py", "start")
print(ended, end="")

print("After")
with gateway_port():
    for _ in range(30):
        code, verifier = sign_in(approver_password())[1:]
        status, token = get_token(code, verifier) if code else (0, "")
        if status == 200:
            status, _ = call_tool(token, "tickets.read", TICKET)
            break
        time.sleep(2)
    seconds = time.monotonic() - begin
    check("an agent can work again, after a new approval", status == 200, status)
    # Without the step that ends all sessions, the thief would be back: the backup
    # does not know that the session is over.
    status, answer = refresh(tokens["refresh_token"])
    check("the session of the thief came back with the backup, and was ended again", stolen in ended and status == 400,
          f"{status} {answer.get('error')}\n{ended}")
    status, answer = refresh(kept["refresh_token"])
    check("nobody else is still signed in", status == 400, f"{status} {answer.get('error')}")

now = set(database(RECORDS).stdout.split())
check("every record of the backup is there", set(saved) <= now, f"{len(set(saved) - now)} are missing")
result = gateway("audit", "-verify")
check("each one can be read, and has not changed", result.returncode == 0, result.stdout + result.stderr)
check("nobody can delete one", "append-only" in database("DELETE FROM audit_events;").stderr, "deleted")
result = gateway("audit", "-verify", "-log", "-", stdin=LOG.read_text(encoding="utf-8"))
gaps = re.findall(r"records? (\d+)(?: to (\d+))? (?:is|are) missing", result.stderr)
missing = sum(int(last or first) - int(first) + 1 for first, last in gaps)
check("the old log shows that newer records are lost", lost and not lost & now and missing > 0, result.stdout + result.stderr)

print(f"\nFrom the loss until an agent could work again: {seconds:.0f} seconds, with {len(saved)} records.")
print(f"Written after the backup and lost: {len(lost)} records. The old log shows {missing} of them.")
sys.exit(bool(failures))
