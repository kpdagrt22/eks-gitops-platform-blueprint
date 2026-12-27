"""What check.py, attack.py and restore.py have in common: commands, and a client that signs in
to the gateway in the local cluster."""
import base64
import contextlib
import hashlib
import json
import os
import secrets
import subprocess
import sys
import time
from pathlib import Path
from urllib import error, parse, request

GATEWAY = "http://127.0.0.1:18080"
AUDIENCE = "https://gateway.example.invalid/mcp"
CALLBACK = "http://localhost/callback"
CLIENT = "local-check"
# Always the cluster of local/up.sh, never another one that kubectl points to.
KUBECONFIG = Path(__file__).resolve().parent.parent / ".local/kubeconfig"
if not KUBECONFIG.exists():
    sys.exit("error: the platform is not running; start it with: make local-up")
os.environ["KUBECONFIG"] = str(KUBECONFIG)


failures = []


def check(description, ok, detail=""):
    """Prints the result, and remembers a failure."""
    if not ok:
        failures.append(description)
    print(f"{'PASS' if ok else 'FAIL'}  {description}" + ("" if ok else f": {detail}"), flush=True)


def run(*command, stdin=None):
    return subprocess.run(command, input=stdin, capture_output=True, text=True)


def kubectl(*args, stdin=None):
    return run("kubectl", *args, stdin=stdin)


def database(sql):
    return run("docker", "exec", "-i", "eks-local-db", "psql", "-U", "gateway", "-qAt", "-v", "ON_ERROR_STOP=1", stdin=sql)


@contextlib.contextmanager
def port(namespace, service, ports):
    """Makes a service reachable on this machine."""
    forward = subprocess.Popen(["kubectl", "-n", namespace, "port-forward", f"service/{service}", ports],
                               stdout=subprocess.PIPE, text=True)
    try:
        forward.stdout.readline()  # it is ready when it prints the first line
        yield
    finally:
        forward.terminate()


def gateway_port(namespace="apps"):
    return port(namespace, "mcp-oauth21-security-gateway", "18080:8080")


def get_json(url, user=None):
    req = request.Request(url)
    if user:
        req.add_header("Authorization", "Basic " + base64.b64encode(":".join(user).encode()).decode())
    with request.urlopen(req, timeout=15) as response:
        return json.load(response)


def alerts():
    """The security alerts that Alertmanager has right now, from Prometheus and Falco:
    the descriptions by name."""
    with port("observability", "kube-prometheus-stack-alertmanager", "19093:9093"):
        active = get_json("http://127.0.0.1:19093/api/v2/alerts?" + parse.urlencode({"filter": 'area="security"'}))
    found = {}
    for alert in active:
        found.setdefault(alert["labels"]["alertname"], []).append(alert["annotations"]["description"])
    return found


def wait_for_alerts(*names, seconds=150):
    """Returns the alerts, as soon as these are among them or the time is over."""
    end = time.monotonic() + seconds
    while not set(names) <= set(active := alerts()) and time.monotonic() < end:
        time.sleep(5)
    return active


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


def register_client(client=CLIENT, agent="support-triage", audience=AUDIENCE):
    return database(f"""INSERT INTO oauth_clients
      (client_id, client_name, agent_id, redirect_uris, allowed_audiences, allowed_scopes, enabled)
      VALUES ('{client}', 'Local check', '{agent}', ARRAY['{CALLBACK}'], ARRAY['{audience}'],
              ARRAY['mcp:tools:read', 'mcp:tools:call'], true)
      ON CONFLICT DO NOTHING;""")


def secret(namespace, name):
    data = json.loads(kubectl("-n", namespace, "get", "secret", name, "-o", "json").stdout)["data"]
    return {key: base64.b64decode(value).decode() for key, value in data.items()}


def approver_password():
    return secret("default", "gateway-approver")["password"]


def sign_in(password, username="platform-admin", client=CLIENT, audience=AUDIENCE):
    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    status, target = send("/oauth/authorize", {
        "username": username, "password": password, "decision": "approve",
        "response_type": "code", "client_id": client, "redirect_uri": CALLBACK,
        "code_challenge": challenge, "code_challenge_method": "S256", "resource": audience})
    code = parse.parse_qs(parse.urlparse(target).query).get("code", [""])[0] if status in (302, 303) else ""
    return status, code, verifier


def get_tokens(code, verifier, client=CLIENT, audience=AUDIENCE):
    """Returns the status, and the answer with both tokens."""
    status, body = send("/oauth/token", {
        "grant_type": "authorization_code", "code": code, "redirect_uri": CALLBACK,
        "client_id": client, "code_verifier": verifier, "resource": audience})
    return status, json.loads(body)


def get_token(code, verifier, client=CLIENT, audience=AUDIENCE):
    status, answer = get_tokens(code, verifier, client, audience)
    return status, answer.get("access_token", "")


def refresh(refresh_token):
    status, body = send("/oauth/token", {"grant_type": "refresh_token", "refresh_token": refresh_token, "client_id": CLIENT})
    return status, json.loads(body)


def rpc(token, method, params=None):
    """Sends one MCP request through the gateway."""
    return send("/mcp", token=token, body={"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})


def call_tool(token, name, arguments):
    return rpc(token, "tools/call", {"name": name, "arguments": arguments})
