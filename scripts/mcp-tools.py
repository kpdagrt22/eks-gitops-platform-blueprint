#!/usr/bin/env python3
"""Writes the tools and instructions of an MCP server into its file in mcp-servers/.

Starts the image from the file on this machine, without the internet, asks it for
its tools, and keeps the ones that the policy knows. Read them, because a model
follows what is in there. It also checks the policy.
Needs Docker and PyYAML.

    python3 scripts/mcp-tools.py terraform          # writes them
    python3 scripts/mcp-tools.py --check            # all files, fails if one differs
"""
import json
import re
import secrets
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
VERSION = re.search(r"targetRevision: ([0-9.]+)\n", (ROOT / "clusters/dev/applications/57-mcp-servers.yaml").read_text(encoding="utf-8"))[1]
GATEWAY = f"ghcr.io/kpdagrt22/mcp-oauth21-security-gateway:{VERSION}"


def docker(*args, check=True):
    result = subprocess.run(["docker", *args], capture_output=True, text=True, encoding="utf-8")
    if check and result.returncode:
        sys.exit(f"error: docker {args[0]}: {result.stderr.strip()}")
    return result


def tools_of(name, config, folder):
    """Returns the tools as the gateway writes them."""
    (folder / "policy.json").write_text(json.dumps(config["policy"]), encoding="utf-8")
    gateway = ["run", "--rm", "--user", "0", "--volume", f"{folder}:/files"]
    result = docker(*gateway, GATEWAY, "-check-policy", "/files/policy.json", check=False)
    if result.returncode:
        sys.exit(f"error: the policy of {name} is not valid: {result.stderr.strip()}")

    server = config["server"]
    if server.get("secrets"):
        print(f"{name}: starts without its secrets {server['secrets']}. Some servers then offer fewer tools.", file=sys.stderr)
    # A network without a way out: this may be an image that nobody has looked at yet.
    network = container = f"mcp-tools-{secrets.token_hex(4)}"
    docker("network", "create", "--internal", network)
    try:
        environment = [arg for key, value in server.get("env", {}).items() for arg in ("--env", f"{key}={value}")]
        docker("run", "--detach", "--name", container, "--network", network, "--read-only", "--tmpfs", "/tmp",
               "--user", str(server.get("user", 65532)), "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
               "--memory", "512m", *environment, server["image"])
        url = f"http://{container}:{server['port']}{server.get('path', '/mcp')}"
        for _ in range(30):
            result = docker(*gateway, "--network", network, GATEWAY, "tools", "-url", url,
                            "-policy", "/files/policy.json", "-file", "/files/tools.json", "-write", check=False)
            if result.returncode == 0:
                return json.loads((folder / "tools.json").read_text(encoding="utf-8"))
            time.sleep(2)
        logs = docker("logs", "--tail", "20", container, check=False)
        sys.exit(f"error: {name} did not answer: {result.stderr.strip()}\n{logs.stdout}{logs.stderr}")
    finally:
        docker("rm", "--force", container, check=False)
        docker("network", "rm", network, check=False)


def main():
    check = "--check" in sys.argv
    names = [arg for arg in sys.argv[1:] if arg != "--check"] or (
        [file.stem for file in sorted((ROOT / "mcp-servers").glob("*.yaml"))] if check else [])
    if not names:
        sys.exit(__doc__)
    failed = False
    for name in names:
        file = ROOT / "mcp-servers" / f"{name}.yaml"
        text = file.read_text(encoding="utf-8")
        config = yaml.safe_load(text)
        with tempfile.TemporaryDirectory() as folder:
            tools = tools_of(name, config, Path(folder))
        missing = sorted(set(config["policy"]["tools"]) - set(tools["tools"]))
        if missing:
            sys.exit(f"error: {name} has no tool {', '.join(missing)}, but its policy knows it")
        if tools == config["approvedTools"]:
            print(f"{name}: the {len(tools['tools'])} approved tools are the ones of the image")
        elif check:
            failed = True
            print(f"error: {name} has other tools or instructions than the approved ones; run: make mcp-tools SERVER={name}", file=sys.stderr)
        else:
            # JSON is YAML too. It is the last entry of the file.
            before, found, _ = text.partition("\napprovedTools:")
            if not found:
                sys.exit(f"error: {file} needs approvedTools as its last entry")
            block = json.dumps(tools, indent=2, ensure_ascii=True).replace("\n", "\n  ")
            file.write_text(f"{before}{found}\n  {block}\n", encoding="utf-8", newline="\n")
            print(f"{name}: wrote {len(tools['tools'])} tools. Read them: git diff {file.relative_to(ROOT).as_posix()}")
    return failed


if __name__ == "__main__":
    sys.exit(main())
