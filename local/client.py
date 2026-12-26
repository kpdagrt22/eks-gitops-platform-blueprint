"""What check.py and attack.py have in common: commands, and a client that signs in
to the gateway in the local cluster."""
import base64
import contextlib
import hashlib
import json
import os
import secrets
import subprocess
import sys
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


def run(*command, stdin=None):
    return subprocess.run(command, input=stdin, capture_output=True, text=True)


def kubectl(*args, stdin=None):
    return run("kubectl", *args, stdin=stdin)


def database(sql):
    return run("docker", "exec", "-i", "eks-local-db", "psql", "-U", "gateway", "-qAt", "-v", "ON_ERROR_STOP=1", stdin=sql)


@contextlib.contextmanager
def gateway_port():
    """Makes the gateway reachable on this machine."""
    forward = subprocess.Popen(
        ["kubectl", "-n", "apps", "port-forward", "service/mcp-oauth21-security-gateway", "18080:8080"],
        stdout=subprocess.PIPE, text=True)
    try:
        forward.stdout.readline()  # it is ready when it prints the first line
        yield
    finally:
        forward.terminate()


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


def register_client():
    return database(f"""INSERT INTO oauth_clients
      (client_id, client_name, agent_id, redirect_uris, allowed_audiences, allowed_scopes, enabled)
      VALUES ('{CLIENT}', 'Local check', 'support-triage', ARRAY['{CALLBACK}'], ARRAY['{AUDIENCE}'],
              ARRAY['mcp:tools:read', 'mcp:tools:call'], true)
      ON CONFLICT DO NOTHING;""")


def approver_password():
    secret = json.loads(kubectl("-n", "default", "get", "secret", "gateway-approver", "-o", "json").stdout)
    return base64.b64decode(secret["data"]["password"]).decode()


def sign_in(password):
    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    status, target = send("/oauth/authorize", {
        "username": "platform-admin", "password": password, "decision": "approve",
        "response_type": "code", "client_id": CLIENT, "redirect_uri": CALLBACK,
        "code_challenge": challenge, "code_challenge_method": "S256", "resource": AUDIENCE})
    code = parse.parse_qs(parse.urlparse(target).query).get("code", [""])[0] if status in (302, 303) else ""
    return status, code, verifier


def get_token(code, verifier):
    status, body = send("/oauth/token", {
        "grant_type": "authorization_code", "code": code, "redirect_uri": CALLBACK,
        "client_id": CLIENT, "code_verifier": verifier, "resource": AUDIENCE})
    return status, json.loads(body).get("access_token", "") if status == 200 else ""


def rpc(token, method, params=None):
    """Sends one MCP request through the gateway."""
    return send("/mcp", token=token, body={"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})


def call_tool(token, name, arguments):
    return rpc(token, "tools/call", {"name": name, "arguments": arguments})
