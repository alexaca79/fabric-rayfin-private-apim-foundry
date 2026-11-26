#!/usr/bin/env python3
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
"""In-VNet data-plane tests for the Fabric workspace private link chain (standard library only).

Runs inside the ACI runner subnet with the runner user-assigned managed identity and verifies:

* Private DNS: workspace FQDNs, the SQL endpoint, APIM, the SQL API, and Foundry resolve to VNet addresses.
* Direct private access: Fabric REST, OneLake DFS, and SQL TDS succeed through the workspace private endpoint.
* Public denial: the same workspace through public endpoints is rejected by the inbound policy.
* APIM: the gateway is reached through its private endpoint, validates Entra tokens, and proxies Fabric REST,
  OneLake, and the private SQL API.

Output lines: RESULT|<test id>|<PASS|FAIL|SKIP|INFO>|<detail>
"""

from __future__ import annotations

import base64
import ipaddress
import json
import os
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass

EXIT_SUCCESS = 0
EXIT_FAILURE = 1

FABRIC_API_RESOURCE = "https://api.fabric.microsoft.com"
STORAGE_RESOURCE = "https://storage.azure.com/"
ONELAKE_VERSION = "2023-11-03"


@dataclass
class HttpResult:
    """HTTP status, body text, and headers of a request."""

    status: int
    body: str
    headers: dict[str, str]

    def json(self) -> object:
        """Parse the body as JSON, returning an empty dict when it isn't JSON."""
        try:
            return json.loads(self.body)
        except ValueError:
            return {}


FAILURES: list[str] = []


def emit(test_id: str, status: str, detail: str) -> None:
    """Print a single machine-readable result line."""
    if status == "FAIL":
        FAILURES.append(test_id)
    clean = detail.replace("\r", " ").replace("\n", " ").replace("|", "/")
    print(f"RESULT|{test_id}|{status}|{clean[:900]}", flush=True)


def env(name: str, default: str | None = None) -> str:
    """Return an environment variable or raise when it's required and missing."""
    value = os.environ.get(name, default)
    if value is None:
        raise RuntimeError(f"Missing environment variable {name}")
    return value


def http_request(
    method: str,
    url: str,
    token: str | None = None,
    headers: dict[str, str] | None = None,
    timeout: int = 90,
    json_body: object | None = None,
) -> HttpResult:
    """Send an HTTP request and return the result without raising on HTTP error codes."""
    data = json.dumps(json_body).encode("utf-8") if json_body is not None else None
    request = urllib.request.Request(url, method=method, data=data)
    if data is not None:
        request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    for key, value in (headers or {}).items():
        request.add_header(key, value)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return HttpResult(response.status, response.read().decode("utf-8", "replace"), dict(response.headers))
    except urllib.error.HTTPError as error:
        return HttpResult(error.code, error.read().decode("utf-8", "replace"), dict(error.headers or {}))
    except (urllib.error.URLError, TimeoutError, socket.timeout, ConnectionError) as error:
        return HttpResult(0, f"{type(error).__name__}: {error}", {})


def token_from_identity_endpoint(resource: str, client_id: str) -> str | None:
    """Get a managed identity token from IDENTITY_ENDPOINT, MSI_ENDPOINT, or IMDS."""
    candidates: list[tuple[str, dict[str, str]]] = []
    if os.environ.get("IDENTITY_ENDPOINT") and os.environ.get("IDENTITY_HEADER"):
        query = urllib.parse.urlencode({"resource": resource, "api-version": "2019-08-01", "client_id": client_id})
        candidates.append((f"{os.environ['IDENTITY_ENDPOINT']}?{query}", {"X-IDENTITY-HEADER": os.environ["IDENTITY_HEADER"]}))
    if os.environ.get("MSI_ENDPOINT"):
        query = urllib.parse.urlencode({"resource": resource, "api-version": "2017-09-01", "clientid": client_id})
        candidates.append((f"{os.environ['MSI_ENDPOINT']}?{query}", {"Secret": os.environ.get("MSI_SECRET", "")}))
    query = urllib.parse.urlencode({"resource": resource, "api-version": "2018-02-01", "client_id": client_id})
    candidates.append((f"http://169.254.169.254/metadata/identity/oauth2/token?{query}", {"Metadata": "true"}))

    for url, headers in candidates:
        for _ in range(6):
            result = http_request("GET", url, headers=headers, timeout=15)
            if result.status == 200:
                return json.loads(result.body)["access_token"]
            time.sleep(5)
    return None


def token_from_azure_cli(resource: str, client_id: str) -> str | None:
    """Fall back to the Azure CLI managed identity login when the identity endpoints aren't reachable."""
    if not shutil.which("az"):
        return None
    login = subprocess.run(
        ["az", "login", "--identity", "--client-id", client_id, "--allow-no-subscriptions", "--output", "none"],
        capture_output=True,
        text=True,
        check=False,
    )
    if login.returncode != 0:
        subprocess.run(
            ["az", "login", "--identity", "--username", client_id, "--allow-no-subscriptions", "--output", "none"],
            capture_output=True,
            text=True,
            check=False,
        )
    result = subprocess.run(
        ["az", "account", "get-access-token", "--resource", resource, "--query", "accessToken", "--output", "tsv"],
        capture_output=True,
        text=True,
        check=False,
    )
    return result.stdout.strip() or None


def get_token(resource: str, client_id: str) -> str | None:
    """Get a managed identity access token for the resource."""
    return token_from_identity_endpoint(resource, client_id) or token_from_azure_cli(resource, client_id)


def jwt_claims(token: str) -> dict[str, object]:
    """Decode JWT claims without validation (diagnostics only)."""
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        return json.loads(base64.urlsafe_b64decode(payload))
    except (IndexError, ValueError):
        return {}


def resolve(host: str) -> list[str]:
    """Resolve a host name to IPv4 addresses."""
    try:
        infos = socket.getaddrinfo(host, 443, family=socket.AF_INET, type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        raise RuntimeError(f"DNS resolution failed: {error}") from error
    return sorted({info[4][0] for info in infos})


def test_dns(test_id: str, host: str, network: ipaddress.IPv4Network) -> None:
    """Verify that a host resolves only to addresses inside the VNet."""
    try:
        addresses = resolve(host)
    except RuntimeError as error:
        emit(test_id, "FAIL", f"{host}: {error}")
        return
    inside = [a for a in addresses if ipaddress.ip_address(a) in network]
    if addresses and len(inside) == len(addresses):
        emit(test_id, "PASS", f"{host} -> {', '.join(addresses)} (private endpoint in {network})")
    else:
        emit(test_id, "FAIL", f"{host} -> {', '.join(addresses)} (expected addresses in {network})")


def error_code(result: HttpResult) -> str:
    """Extract a Fabric/OneLake error code from a response body when present."""
    data = result.json()
    if isinstance(data, dict):
        for key in ("errorCode", "code"):
            if data.get(key):
                return str(data[key])
        nested = data.get("error")
        if isinstance(nested, dict) and nested.get("code"):
            return str(nested["code"])
    return result.body[:160]


def expect_denied(test_id: str, description: str, result: HttpResult) -> None:
    """Verify a public-path request was rejected by the workspace inbound policy."""
    if result.status in (401, 403):
        emit(test_id, "PASS", f"{description} rejected with HTTP {result.status} ({error_code(result)})")
    else:
        emit(test_id, "FAIL", f"{description} returned HTTP {result.status}; expected 403. Body: {result.body[:200]}")


def run_sqlcmd(server: str, database: str, client_id: str, query: str) -> subprocess.CompletedProcess[str] | None:
    """Run a query with go-sqlcmd using the user-assigned managed identity."""
    if not shutil.which("sqlcmd"):
        return None
    return subprocess.run(
        [
            "sqlcmd",
            "-S", server,
            "-d", database,
            "--authentication-method", "ActiveDirectoryManagedIdentity",
            "-U", client_id,
            "-Q", f"SET NOCOUNT ON; {query}",
            "-h", "-1",
            "-W",
            "-l", "60",
        ],
        capture_output=True,
        text=True,
        timeout=180,
        check=False,
    )


def run() -> int:
    """Run all in-VNet tests."""
    client_id = env("AZURE_CLIENT_ID")
    network = ipaddress.ip_network(env("VNET_ADDRESS_PREFIX"))
    workspace_id = env("FABRIC_WORKSPACE_ID")
    lakehouse_id = env("FABRIC_LAKEHOUSE_ID")
    lakehouse_name = env("FABRIC_LAKEHOUSE_NAME")
    api_host = env("FABRIC_API_HOST")
    dfs_host = env("FABRIC_DFS_HOST")
    sql_server = env("FABRIC_SQL_SERVER")
    apim_base = env("APIM_FABRIC_BASE_URL").rstrip("/")
    canary = env("EXPECTED_CANARY")
    expected_products = int(env("EXPECTED_PRODUCT_COUNT"))
    expected_top = env("EXPECTED_TOP_CATEGORY")
    runner_oid = env("RUNNER_PRINCIPAL_ID")
    expect_public_denied = env("EXPECT_PUBLIC_DENIED", "true").lower() == "true"

    # 1. Private DNS resolution
    dns_targets = [
        ("DNS-01-fabric-api", api_host),
        ("DNS-02-fabric-dfs", dfs_host),
        ("DNS-03-fabric-onelake", env("FABRIC_ONELAKE_HOST")),
        ("DNS-04-fabric-blob", env("FABRIC_BLOB_HOST")),
        ("DNS-05-fabric-sql", sql_server),
        ("DNS-06-apim-gateway", env("APIM_HOST")),
        ("DNS-07-sql-api", env("SQLAPI_HOST")),
    ]
    for index, host in enumerate([h for h in env("FOUNDRY_HOSTS", "").split(",") if h], start=8):
        dns_targets.append((f"DNS-{index:02d}-foundry-{host.split('.')[1]}", host))
    for test_id, host in dns_targets:
        test_dns(test_id, host, network)
    try:
        public_ips = resolve("api.fabric.microsoft.com")
        emit("DNS-99-public-fabric-api", "INFO", f"api.fabric.microsoft.com -> {', '.join(public_ips)} (public endpoint, not the workspace FQDN)")
    except RuntimeError as error:
        emit("DNS-99-public-fabric-api", "INFO", str(error))

    # 2. Managed identity tokens
    fabric_token = get_token(FABRIC_API_RESOURCE, client_id)
    storage_token = get_token(STORAGE_RESOURCE, client_id)
    gateway_token = get_token(env("GATEWAY_AUDIENCE"), client_id)
    for test_id, token in (("TOKEN-01-fabric", fabric_token), ("TOKEN-02-storage", storage_token), ("TOKEN-03-gateway", gateway_token)):
        if token:
            claims = jwt_claims(token)
            emit(test_id, "PASS", f"aud={claims.get('aud')} oid={claims.get('oid')}")
        else:
            emit(test_id, "FAIL", "Could not get a managed identity token")

    # 3. Direct Fabric REST API through the workspace private endpoint
    if fabric_token:
        result = http_request("GET", f"https://{api_host}/v1/workspaces/{workspace_id}", fabric_token)
        data = result.json()
        if result.status == 200 and isinstance(data, dict) and data.get("id") == workspace_id:
            emit("FABRIC-01-private-api-workspace", "PASS", f"GET workspace via {api_host}: {data.get('displayName')}")
        else:
            emit("FABRIC-01-private-api-workspace", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

        result = http_request("GET", f"https://{api_host}/v1/workspaces/{workspace_id}/items", fabric_token)
        items = result.json().get("value", []) if isinstance(result.json(), dict) else []
        names = sorted({f"{i.get('displayName')} ({i.get('type')})" for i in items})
        if result.status == 200 and any(i.get("id") == lakehouse_id for i in items):
            emit("FABRIC-02-private-api-items", "PASS", f"{len(items)} items: {', '.join(names)}")
        else:
            emit("FABRIC-02-private-api-items", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

        if expect_public_denied:
            result = http_request("GET", f"https://api.fabric.microsoft.com/v1/workspaces/{workspace_id}/items", fabric_token)
            expect_denied("FABRIC-03-public-api-denied-from-vnet", "Public api.fabric.microsoft.com", result)
    else:
        emit("FABRIC-01-private-api-workspace", "SKIP", "No Fabric token")

    # 4. Direct OneLake DFS through the workspace private endpoint
    canary_path = f"{workspace_id}/{lakehouse_id}/Files/seed/canary.json"
    if storage_token:
        result = http_request("GET", f"https://{dfs_host}/{canary_path}", storage_token, {"x-ms-version": ONELAKE_VERSION})
        if result.status == 200 and canary in result.body:
            emit("ONELAKE-01-private-dfs-read", "PASS", f"Read Files/seed/canary.json via {dfs_host} (canary matched)")
        else:
            emit("ONELAKE-01-private-dfs-read", "FAIL", f"HTTP {result.status}: {result.body[:300]}")
        if expect_public_denied:
            result = http_request("GET", f"https://onelake.dfs.fabric.microsoft.com/{canary_path}", storage_token, {"x-ms-version": ONELAKE_VERSION})
            expect_denied("ONELAKE-02-public-dfs-denied-from-vnet", "Public onelake.dfs.fabric.microsoft.com", result)
    else:
        emit("ONELAKE-01-private-dfs-read", "SKIP", "No storage token")

    # 5. Direct SQL TDS through the workspace private endpoint
    sql = run_sqlcmd(sql_server, lakehouse_name, client_id, "SELECT TOP 1 code FROM dbo.canary")
    if sql is None:
        emit("SQL-01-private-tds-query", "SKIP", "go-sqlcmd isn't available in the runner")
    elif sql.returncode == 0 and canary in sql.stdout:
        emit("SQL-01-private-tds-query", "PASS", f"sqlcmd -S {sql_server} returned the canary over TDS")
    else:
        emit("SQL-01-private-tds-query", "FAIL", f"exit {sql.returncode}: {(sql.stdout + sql.stderr)[:400]}")

    # 6. APIM gateway through its private endpoint
    result = http_request("GET", f"{apim_base}/whoami")
    if result.status == 401:
        emit("APIM-01-rejects-missing-token", "PASS", "Request without a token returned 401")
    else:
        emit("APIM-01-rejects-missing-token", "FAIL", f"HTTP {result.status}: {result.body[:200]}")

    if not gateway_token:
        emit("APIM-02-whoami-private-endpoint", "SKIP", "No gateway token")
        return EXIT_FAILURE

    result = http_request("GET", f"{apim_base}/whoami", gateway_token)
    data = result.json() if result.status == 200 else {}
    if isinstance(data, dict) and data.get("viaPrivateEndpoint") is True and data.get("callerObjectId") == runner_oid:
        emit("APIM-02-whoami-private-endpoint", "PASS", f"viaPrivateEndpoint=true connection={data.get('privateEndpointConnection')} callerIp={data.get('callerIp')}")
    else:
        emit("APIM-02-whoami-private-endpoint", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    result = http_request("GET", f"{apim_base}/workspace", gateway_token)
    data = result.json()
    if result.status == 200 and isinstance(data, dict) and data.get("id") == workspace_id:
        emit("APIM-03-fabric-rest-workspace", "PASS", f"APIM -> Fabric REST private endpoint: {data.get('displayName')}")
    else:
        emit("APIM-03-fabric-rest-workspace", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    result = http_request("GET", f"{apim_base}/items", gateway_token)
    if result.status == 200 and lakehouse_name in result.body:
        emit("APIM-04-fabric-rest-items", "PASS", f"APIM listed items including {lakehouse_name}")
    else:
        emit("APIM-04-fabric-rest-items", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    result = http_request("GET", f"{apim_base}/lakehouse/seed-file?name=canary.json", gateway_token)
    if result.status == 200 and canary in result.body:
        emit("APIM-05-onelake-file", "PASS", "APIM -> OneLake private endpoint returned canary.json")
    else:
        emit("APIM-05-onelake-file", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    # The SQL API container starts on its first private request (public traffic never reaches it), so warm it up.
    warmup_started = time.monotonic()
    for _ in range(6):
        warmup = http_request("GET", f"{apim_base}/sql/diag", gateway_token, timeout=130)
        if warmup.status == 200:
            break
        time.sleep(10)
    emit("APIM-00-sql-api-warmup", "INFO", f"SQL API warm-up returned HTTP {warmup.status} after {time.monotonic() - warmup_started:.0f}s")

    result = http_request("GET", f"{apim_base}/sql/canary", gateway_token, timeout=150)
    if result.status == 200 and canary in result.body:
        emit("APIM-06-sql-canary", "PASS", f"APIM -> SQL API -> Fabric SQL private endpoint ({result.json().get('elapsedMs')} ms)")
    else:
        emit("APIM-06-sql-canary", "FAIL", f"HTTP {result.status}: {result.body[:400]}")

    result = http_request("GET", f"{apim_base}/sql/products", gateway_token, timeout=150)
    data = result.json()
    if result.status == 200 and isinstance(data, dict) and data.get("rowCount") == expected_products:
        emit("APIM-07-sql-products", "PASS", f"{data.get('rowCount')} products")
    else:
        emit("APIM-07-sql-products", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    result = http_request("GET", f"{apim_base}/sql/sales-by-category", gateway_token, timeout=150)
    data = result.json()
    rows = data.get("rows", []) if isinstance(data, dict) else []
    if result.status == 200 and rows and rows[0].get("category") == expected_top:
        emit("APIM-08-sql-sales-by-category", "PASS", f"top={rows[0].get('category')} revenue={rows[0].get('revenue')}")
    else:
        emit("APIM-08-sql-sales-by-category", "FAIL", f"HTTP {result.status}: {result.body[:300]}")

    result = http_request("GET", f"{apim_base}/sql/diag", gateway_token)
    data = result.json()
    resolution = data.get("resolution", []) if isinstance(data, dict) else []
    workspace_hosts = [r for r in resolution if r.get("host") != "api.fabric.microsoft.com"]
    if result.status == 200 and workspace_hosts and all(r.get("private") for r in workspace_hosts):
        emit("APIM-09-sql-api-private-dns", "PASS", "; ".join(f"{r['host']}={','.join(r.get('addresses', []))}" for r in workspace_hosts))
    else:
        emit("APIM-09-sql-api-private-dns", "FAIL", f"HTTP {result.status}: {json.dumps(resolution)[:400]}")

    result = http_request("GET", f"{apim_base}/lakehouse/seed-file?name=..%2Fsecret.json", gateway_token)
    if result.status == 400:
        emit("APIM-10-rejects-path-traversal", "PASS", "Seed file name validation returned 400")
    else:
        emit("APIM-10-rejects-path-traversal", "FAIL", f"HTTP {result.status}: {result.body[:200]}")

    # 7. APIM Foundry gateway: APIM -> Foundry model through the Foundry private endpoint
    foundry_base = env("APIM_FOUNDRY_BASE_URL").rstrip("/")
    nonce = env("FOUNDRY_NONCE")
    result = http_request("POST", f"{foundry_base}/chat", json_body={"prompt": "hello"})
    if result.status == 401:
        emit("APIM-11-foundry-rejects-missing-token", "PASS", "POST /foundry/chat without a token returned 401")
    else:
        emit("APIM-11-foundry-rejects-missing-token", "FAIL", f"HTTP {result.status}: {result.body[:200]}")

    result = http_request(
        "POST",
        f"{foundry_base}/chat",
        gateway_token,
        json_body={"prompt": f"Reply with exactly this text and nothing else: {nonce}"},
        timeout=150,
    )
    data = result.json() if result.status == 200 else {}
    gateway = data.get("gateway", {}) if isinstance(data, dict) else {}
    answer = str(data.get("answer", "")) if isinstance(data, dict) else ""
    if result.status == 200 and nonce in answer and gateway.get("viaPrivateEndpoint") is True and gateway.get("callerObjectId") == runner_oid:
        emit(
            "APIM-12-foundry-chat-via-private-endpoints",
            "PASS",
            f"answer='{answer[:80]}' model={data.get('model')} via {gateway.get('privateEndpointConnection')} -> {gateway.get('foundryHost')}",
        )
    else:
        emit("APIM-12-foundry-chat-via-private-endpoints", "FAIL", f"HTTP {result.status}: {result.body[:400]}")

    return EXIT_FAILURE if FAILURES else EXIT_SUCCESS


def main() -> int:
    """Main entry point with error handling."""
    try:
        return run()
    except Exception as error:  # noqa: BLE001 - report unexpected errors to the orchestrator
        emit("VNET-00-setup", "FAIL", f"{type(error).__name__}: {error}")
        return EXIT_FAILURE


if __name__ == "__main__":
    sys.exit(main())
