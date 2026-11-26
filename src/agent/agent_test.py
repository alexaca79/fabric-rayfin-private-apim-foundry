#!/usr/bin/env python3
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
"""Foundry agent test for the Fabric workspace private link chain.

Creates (or versions) a prompt agent that uses the small model deployment and an OpenAPI tool pointing at the
private APIM gateway. The tool authenticates with the Foundry project managed identity through an OpenAPI
project connection. Questions can only be answered by calling the gateway, which reaches Fabric through the
workspace private endpoint, so a correct canary code proves the full chain:

    Foundry agent (VNet-injected data proxy) -> APIM private endpoint -> APIM VNet integration
        -> Fabric workspace private endpoint (SQL analytics endpoint and OneLake)

The script runs inside the in-VNet ACI runner because the Foundry account has public network access disabled.

Required environment variables:
    FOUNDRY_PROJECT_ENDPOINT        Project endpoint (https://<account>.services.ai.azure.com/api/projects/<project>)
    FOUNDRY_MODEL_DEPLOYMENT_NAME   Model deployment name (for example gpt-5.4-nano)
    OPENAPI_CONNECTION_ID           Full resource ID of the ProjectManagedIdentity OpenAPI connection
    APIM_FABRIC_BASE_URL            Base URL of the Fabric gateway API on APIM
    OPENAPI_SPEC_PATH               Path to the OpenAPI spec template
    EXPECTED_CANARY                 Canary code seeded into the lakehouse
    EXPECTED_PRODUCT_COUNT          Number of products in the seed data
    EXPECTED_TOP_CATEGORY           Category with the highest revenue in the seed data
    AGENT_SUBNET_PREFIX             Address prefix of the delegated agent subnet (for example 10.70.4.0/24)
    FOUNDRY_PROJECT_PRINCIPAL_ID    Object ID of the Foundry project managed identity
    AZURE_CLIENT_ID                 Client ID of the runner user-assigned managed identity

Output lines:
    RESULT|<test id>|<PASS|FAIL|SKIP>|<detail>
    EVIDENCE|<test id>|<json>
"""

from __future__ import annotations

import ipaddress
import json
import os
import sys
import time
from pathlib import Path
from typing import Any

EXIT_SUCCESS = 0
EXIT_FAILURE = 1
EXIT_ERROR = 2

AGENT_NAME = "rayfin-fabric-private-link-agent"
MAX_ATTEMPTS = 3

INSTRUCTIONS = (
    "You answer questions about the Rayfin Microsoft Fabric lakehouse. "
    "Always call the rayfin_fabric_gateway tool to get data; never guess or invent values. "
    "Keep answers short and include the exact values returned by the tool."
)


def emit(kind: str, test_id: str, *fields: str) -> None:
    """Print a single machine-readable line for the orchestrator."""
    clean = [f.replace("\r", " ").replace("\n", " ").replace("|", "/") for f in fields]
    print("|".join([kind, test_id, *clean]), flush=True)


def require_env(names: list[str]) -> dict[str, str]:
    """Return required environment variables or raise when any are missing."""
    missing = [n for n in names if not os.environ.get(n)]
    if missing:
        raise RuntimeError(f"Missing environment variables: {', '.join(missing)}")
    return {n: os.environ[n] for n in names}


def load_spec(path: Path, base_url: str) -> dict[str, Any]:
    """Load the OpenAPI spec template and point it at the APIM gateway."""
    text = path.read_text(encoding="utf-8").replace("__APIM_FABRIC_BASE_URL__", base_url)
    return json.loads(text)


def describe_output(response: Any) -> list[dict[str, Any]]:
    """Summarize response output items so tool calls (and their raw outputs) can be shown as evidence."""
    items: list[dict[str, Any]] = []
    for item in getattr(response, "output", None) or []:
        data = item.model_dump() if hasattr(item, "model_dump") else dict(getattr(item, "__dict__", {}))
        summary: dict[str, Any] = {"type": data.get("type")}
        for key in ("name", "status", "call_id", "arguments"):
            if data.get(key):
                summary[key] = data[key]
        if data.get("type", "").endswith("_output"):
            raw = data.get("output", data.get("result"))
            if raw is not None:
                summary["output"] = raw if isinstance(raw, str) else json.dumps(raw)
        items.append(summary)
    return items


def called_operations(items: list[dict[str, Any]]) -> list[str]:
    """Return the OpenAPI operation names that the agent called."""
    return [i.get("name", "") for i in items if i.get("type") == "openapi_call"]


def tool_output(items: list[dict[str, Any]], operation: str) -> dict[str, Any] | None:
    """Return the parsed JSON body of the first call to an operation.

    OpenAPI tool outputs arrive as a JSON envelope whose "response" field holds the API response body as a string.
    """
    for item in items:
        if item.get("type") == "openapi_call_output" and str(item.get("name", "")).endswith(operation):
            try:
                data: Any = json.loads(item.get("output", ""))
                if isinstance(data, dict) and isinstance(data.get("response"), str):
                    data = json.loads(data["response"])
                return data if isinstance(data, dict) else None
            except (TypeError, ValueError):
                return None
    return None


def ask(openai_client: Any, agent_name: str, question: str, use_agent_client: bool) -> Any:
    """Send one question to the agent, forcing a tool call."""
    if use_agent_client:
        return openai_client.responses.create(input=question, tool_choice="required")
    return openai_client.responses.create(
        input=question,
        tool_choice="required",
        extra_body={"agent": {"name": agent_name, "type": "agent_reference"}},
    )


def check_question(
    openai_client: Any,
    agent_name: str,
    use_agent_client: bool,
    test_id: str,
    question: str,
    expected: list[str],
    expected_operations: list[str],
) -> list[dict[str, Any]] | None:
    """Ask a question up to MAX_ATTEMPTS times; pass when the answer has every expected value and the agent
    called every expected OpenAPI operation. Returns the output items of the passing attempt."""
    last_detail = ""
    for attempt in range(1, MAX_ATTEMPTS + 1):
        started = time.monotonic()
        try:
            response = ask(openai_client, agent_name, question, use_agent_client)
        except Exception as error:  # noqa: BLE001 - report any service error as a test failure detail
            last_detail = f"attempt {attempt}: {type(error).__name__}: {error}"
            time.sleep(5)
            continue
        elapsed = time.monotonic() - started
        answer = (getattr(response, "output_text", "") or "").strip()
        items = describe_output(response)
        evidence = [{k: (v[:300] if isinstance(v, str) else v) for k, v in i.items()} for i in items]
        emit("EVIDENCE", test_id, json.dumps({"attempt": attempt, "seconds": round(elapsed, 1), "answer": answer[:400], "output": evidence}))
        operations = called_operations(items)
        missing_values = [e for e in expected if e.lower() not in answer.lower()]
        missing_calls = [op for op in expected_operations if not any(name.endswith(op) for name in operations)]
        if not missing_values and not missing_calls:
            emit(
                "RESULT",
                test_id,
                "PASS",
                f"answer='{answer[:160]}' via {', '.join(op.split('_')[-1] for op in operations)} ({elapsed:.1f}s, attempt {attempt})",
            )
            return items
        last_detail = f"attempt {attempt}: missing values {missing_values}, missing tool calls {missing_calls}: '{answer[:160]}'"
    emit("RESULT", test_id, "FAIL", last_detail)
    return None


def check_agent_network_path(items: list[dict[str, Any]] | None, agent_subnet: str, project_principal_id: str) -> bool:
    """Verify from APIM's own diagnostics that the agent's tool call came through the APIM private endpoint,
    from the Foundry agent subnet, authenticated as the Foundry project managed identity."""
    test_id = "AGENT-06-tool-traffic-from-agent-subnet"
    diagnostics = tool_output(items or [], "getGatewayDiagnostics")
    if not diagnostics:
        emit("RESULT", test_id, "FAIL", "No getGatewayDiagnostics output captured from the agent run")
        return False
    caller_ip = str(diagnostics.get("callerIp", ""))
    try:
        in_agent_subnet = ipaddress.ip_address(caller_ip) in ipaddress.ip_network(agent_subnet)
    except ValueError:
        in_agent_subnet = False
    via_private_endpoint = diagnostics.get("viaPrivateEndpoint") is True
    is_project_identity = diagnostics.get("callerObjectId") == project_principal_id
    detail = (
        f"APIM saw callerIp={caller_ip} (agent subnet {agent_subnet}: {in_agent_subnet}), "
        f"viaPrivateEndpoint={via_private_endpoint}, connection={diagnostics.get('privateEndpointConnection')}, "
        f"caller=project MI: {is_project_identity}"
    )
    passed = in_agent_subnet and via_private_endpoint and is_project_identity
    emit("RESULT", test_id, "PASS" if passed else "FAIL", detail)
    return passed


def run() -> int:
    """Create the agent version and run the verification questions."""
    env = require_env(
        [
            "FOUNDRY_PROJECT_ENDPOINT",
            "FOUNDRY_MODEL_DEPLOYMENT_NAME",
            "OPENAPI_CONNECTION_ID",
            "APIM_FABRIC_BASE_URL",
            "OPENAPI_SPEC_PATH",
            "EXPECTED_CANARY",
            "EXPECTED_PRODUCT_COUNT",
            "EXPECTED_TOP_CATEGORY",
            "AGENT_SUBNET_PREFIX",
            "FOUNDRY_PROJECT_PRINCIPAL_ID",
            "AZURE_CLIENT_ID",
        ]
    )

    from azure.ai.projects import AIProjectClient
    from azure.ai.projects.models import (
        OpenApiFunctionDefinition,
        OpenApiProjectConnectionAuthDetails,
        OpenApiProjectConnectionSecurityScheme,
        OpenApiTool,
        PromptAgentDefinition,
    )
    from azure.identity import ManagedIdentityCredential

    spec = load_spec(Path(env["OPENAPI_SPEC_PATH"]), env["APIM_FABRIC_BASE_URL"])
    credential = ManagedIdentityCredential(client_id=env["AZURE_CLIENT_ID"])

    with AIProjectClient(endpoint=env["FOUNDRY_PROJECT_ENDPOINT"], credential=credential) as project:
        tool = OpenApiTool(
            openapi=OpenApiFunctionDefinition(
                name="rayfin_fabric_gateway",
                spec=spec,
                description="Read-only access to the Rayfin Fabric lakehouse through a private API Management gateway.",
                auth=OpenApiProjectConnectionAuthDetails(
                    security_scheme=OpenApiProjectConnectionSecurityScheme(
                        project_connection_id=env["OPENAPI_CONNECTION_ID"],
                    )
                ),
            )
        )
        try:
            agent = project.agents.create_version(
                agent_name=AGENT_NAME,
                definition=PromptAgentDefinition(
                    model=env["FOUNDRY_MODEL_DEPLOYMENT_NAME"],
                    instructions=INSTRUCTIONS,
                    tools=[tool],
                ),
            )
        except Exception as error:  # noqa: BLE001 - surface the service error in the test report
            emit("RESULT", "AGENT-01-create-agent", "FAIL", f"{type(error).__name__}: {error}")
            return EXIT_FAILURE
        emit(
            "RESULT",
            "AGENT-01-create-agent",
            "PASS",
            f"{agent.name} version {agent.version} on {env['FOUNDRY_MODEL_DEPLOYMENT_NAME']} with OpenAPI tool via project MI connection",
        )

        try:
            openai_client = project.get_openai_client(agent_name=agent.name)
            use_agent_client = True
        except TypeError:
            openai_client = project.get_openai_client()
            use_agent_client = False

        canary = env["EXPECTED_CANARY"]
        common = (openai_client, agent.name, use_agent_client)
        results = [
            check_question(
                *common,
                "AGENT-02-sql-canary-via-apim",
                "Call getCanaryCodeFromSql and reply with only the canary code from the result.",
                [canary],
                ["getCanaryCodeFromSql"],
            ),
            check_question(
                *common,
                "AGENT-03-onelake-canary-via-apim",
                "Call readLakehouseSeedFile with name canary.json and reply with only the code value in that file.",
                [canary],
                ["readLakehouseSeedFile"],
            ),
            check_question(
                *common,
                "AGENT-04-product-and-revenue-answer",
                "How many products are in the product catalog, and which product category has the highest total "
                "sales revenue? Use listProducts and getSalesByCategory. Answer exactly as: count=<number>; top=<category>",
                [f"count={env['EXPECTED_PRODUCT_COUNT']}", env["EXPECTED_TOP_CATEGORY"]],
                ["listProducts", "getSalesByCategory"],
            ),
        ]
        diagnostics_items = check_question(
            *common,
            "AGENT-05-gateway-diagnostics-call",
            "Call getGatewayDiagnostics and reply exactly as: via=<viaPrivateEndpoint>; ip=<callerIp>",
            ["via=true"],
            ["getGatewayDiagnostics"],
        )
        results.append(diagnostics_items)
        network_ok = check_agent_network_path(diagnostics_items, env["AGENT_SUBNET_PREFIX"], env["FOUNDRY_PROJECT_PRINCIPAL_ID"])
        openai_client.close()

    return EXIT_SUCCESS if all(r is not None for r in results) and network_ok else EXIT_FAILURE


def main() -> int:
    """Main entry point with error handling."""
    try:
        return run()
    except KeyboardInterrupt:
        print("\nInterrupted by user", file=sys.stderr)
        return 130
    except Exception as error:  # noqa: BLE001 - top-level guard reports the failure to the orchestrator
        emit("RESULT", "AGENT-00-setup", "FAIL", f"{type(error).__name__}: {error}")
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
