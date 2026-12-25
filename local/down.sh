#!/usr/bin/env bash
# Removes everything that local/up.sh created.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
NAME="eks-local"
export KUBECONFIG="${PWD}/.local/kubeconfig"

kind delete cluster --name "${NAME}"
docker rm -f "${NAME}-db" >/dev/null 2>&1 || true
docker network rm "${NAME}" >/dev/null 2>&1 || true
rm -rf .local
