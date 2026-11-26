#!/usr/bin/env bash
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#
# run.sh
# Bootstraps the in-VNet test runner inside Azure Container Instances: prepares tooling, runs the private-path
# data-plane tests, then runs the Foundry agent test. Results are written to stdout for the orchestrator.

## Required Environment Variables:
# AZURE_CLIENT_ID   - Client ID of the runner user-assigned managed identity
# RUN_AGENT_TESTS   - "true" to run the Foundry agent test after the network tests
# (See vnet_tests.py and agent_test.py for the remaining variables.)

set -euo pipefail

readonly RUNNER_DIR="/mnt/runner"
readonly WORK_DIR="/tmp/rayfin"

log() {
  printf "========== %s ==========\n" "$1"
}

install_sqlcmd() {
  local archive="${WORK_DIR}/sqlcmd.tar.bz2"
  local url="https://github.com/microsoft/go-sqlcmd/releases/latest/download/sqlcmd-linux-amd64.tar.bz2"
  if ! curl -fsSL --retry 3 -o "${archive}" "${url}"; then
    echo "WARN: go-sqlcmd download failed"
    return 0
  fi
  python3 - "${archive}" "${WORK_DIR}/bin" <<'PY'
import sys
import tarfile
from pathlib import Path

target = Path(sys.argv[2])
target.mkdir(parents=True, exist_ok=True)
with tarfile.open(sys.argv[1], "r:bz2") as archive:
    member = next(m for m in archive.getmembers() if m.name.endswith("sqlcmd"))
    member.name = "sqlcmd"
    archive.extract(member, target, filter="data")
(target / "sqlcmd").chmod(0o755)
PY
}

create_venv() {
  local venv="${WORK_DIR}/venv"
  if python3 -m venv "${venv}"; then
    echo "${venv}/bin/python"
    return 0
  fi
  echo "WARN: python3 -m venv failed; installing python3-pip" >&2
  tdnf install -y python3-pip >&2 || true
  python3 -m venv "${venv}" >&2
  echo "${venv}/bin/python"
}

main() {
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"

  log "Runner environment"
  echo "UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Host: $(cat /etc/hostname 2>/dev/null || true)"
  echo "Python: $(python3 --version 2>&1)"

  log "Installing go-sqlcmd"
  install_sqlcmd
  if command -v sqlcmd >/dev/null 2>&1; then
    sqlcmd --version 2>&1 | head -n 1 || true
  fi

  log "Network and data-plane tests"
  python3 "${RUNNER_DIR}/vnet_tests.py" || true

  if [[ "${RUN_AGENT_TESTS:-true}" == "true" ]]; then
    log "Foundry agent tests"
    local python_bin
    python_bin="$(create_venv)"
    "${python_bin}" -m pip install --quiet --disable-pip-version-check \
      -r "${RUNNER_DIR}/requirements.txt" 2>&1 | tail -n 3 || true
    OPENAPI_SPEC_PATH="${RUNNER_DIR}/fabric-gateway.openapi.json" \
      "${python_bin}" "${RUNNER_DIR}/agent_test.py" || true
  else
    echo "RESULT|AGENT-00-setup|SKIP|RUN_AGENT_TESTS is not true"
  fi

  log "Runner finished"
  echo "RUNNER_DONE|$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

main "$@"
