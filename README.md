---
title: Fabric Rayfin app to a private APIM gateway and Microsoft Foundry
description: Tested infrastructure, test suite, and findings for reaching Azure API Management and Microsoft Foundry over private endpoints from a Microsoft Fabric app (Project Rayfin), including a warm SQL bridge that answers in seconds, plus a Foundry agent that reads a Fabric workspace protected by workspace-level private link
ms.date: 2026-11-27
ms.topic: how-to
keywords:
  - microsoft fabric
  - fabric apps
  - rayfin
  - workspace private link
  - managed private endpoint
  - sql database in fabric
  - api management
  - microsoft foundry
---

## Summary

Can a Fabric app built with Project Rayfin (Fabric Apps, preview) call Azure API Management (APIM) through a private endpoint when APIM fronts a private Microsoft Foundry model? This repository deploys every piece into a real tenant and answers the question with a repeatable test suite.

| Path | Result |
| --- | --- |
| Rayfin function calling the APIM private endpoint directly | **Not possible today.** Rayfin functions run as Fabric User Data Functions on Microsoft-managed Azure Functions (Flex Consumption) with public egress. They have no virtual network integration and no Fabric managed private endpoint support. Inside the function, the APIM host resolves to its public IP, APIM rejects the call because public network access is disabled, and a TCP connection to the private endpoint IP times out. |
| **Warm SQL bridge (recommended):** app SQL database, always-on Python notebook, managed private endpoint, APIM, Foundry | **Works, in seconds.** The app writes each prompt directly to its own SQL database through the Rayfin data API. An always-on Python notebook in the app's workspace claims the row, calls APIM through a Fabric managed private endpoint, and writes the answer back to the same row. Once warm, a prompt is answered in about 3 to 5 seconds end to end; the first prompt after the bridge stops waits up to about 2.5 minutes while the notebook starts. See [docs/warm-sql-bridge.md](docs/warm-sql-bridge.md). |
| One Fabric notebook run per request, managed private endpoint, APIM, Foundry | **Works, slowly.** A Rayfin function starts a notebook for each prompt. Each request takes about 3 minutes, mostly Spark session start-up in the Fabric managed virtual network. |
| Foundry agent, APIM private endpoint, Fabric workspace private link | **Works.** A Foundry agent's OpenAPI tool calls a private APIM, which reaches the Fabric REST API, OneLake, and the SQL analytics endpoint of a workspace that denies public inbound access. |

The environment was deployed into a test tenant on an existing F64 capacity in West US 3 and verified with [Invoke-EndToEndTests.ps1](scripts/Invoke-EndToEndTests.ps1). See [Results](#results) and [docs/test-results.md](docs/test-results.md).

> [!IMPORTANT]
> Fabric Apps (Rayfin), Fabric workspace-level private link, and Foundry agent network injection are new or in preview, and their behavior can change. Treat this repository as a test harness and a reference design, not a production template.

## Architecture

### Rayfin app to Foundry through the warm SQL bridge

```text
User's browser: Fabric-hosted Rayfin app (static frontend, Fabric brokered sign-in)
  1. client.data.FoundryRequest.create(prompt)  -> Rayfin data API -> app SQL database: dbo.FoundryRequests (Pending)
  2. client.functions.ensureBridgeServer()      -> Rayfin function -> Fabric job API: start the server notebook if needed
  3. client.data.FoundryRequest.select(...)     <- polls the row until the answer is written

nb_rayfin_foundry_bridge_server (Python notebook in the bridge workspace's managed virtual network, always on while in use)
  -> claims Pending rows from the app SQL database (ODBC Driver 18, Entra token)
  -> Fabric managed private endpoint (Microsoft.ApiManagement/service, subresource Gateway)
    -> APIM Standard v2 (public access disabled): POST /foundry/chat
      -> APIM outbound VNet integration -> Foundry private endpoint -> gpt-5.4-nano
  -> writes the answer and APIM's private-path evidence to the same row; heartbeat in dbo.BridgeServers
  -> stops itself after 15 minutes without prompts; the next prompt starts it again
```

The full design, including the data model and row permissions, server lifecycle, security, cost, and operations, is in [docs/warm-sql-bridge.md](docs/warm-sql-bridge.md).

### Rayfin app to Foundry with one notebook run per request

```text
User's browser
  -> Fabric-hosted Rayfin app (static frontend, Fabric brokered sign-in)
    -> Rayfin backend (Fabric)
      -> Rayfin functions (Fabric User Data Functions, Flex Consumption, public egress)
           probeDirectApim      HTTPS to the APIM host ----X  APIM: public network access is disabled
           startFoundryBridge   Fabric job API, RunNotebook (token of the app identity)
             -> nb_rayfin_foundry_bridge (Spark in the Fabric managed virtual network)
                  -> Fabric managed private endpoint (Microsoft.ApiManagement/service, subresource Gateway)
                    -> APIM Standard v2 (public access disabled): POST /foundry/chat
                      -> APIM outbound VNet integration -> Foundry private endpoint -> gpt-5.4-nano
                  -> writes the answer to Files/rayfin-bridge/results/{requestId}.json (OneLake)
           getFoundryBridgeResult   notebook job status and the result file from OneLake
```

The app and its functions live in the bridge workspace, which keeps public inbound access because the functions call the public Fabric REST API and OneLake endpoints. APIM accepts a bridge call only when it arrives through a private endpoint connection and carries an Entra token for an allowed object ID.

### Foundry agent to the private Fabric workspace

```text
Foundry prompt agent (gpt-5.4-nano, OpenAPI tool, project managed identity)
  -> Foundry project data proxy in the delegated agent subnet
    -> APIM Standard v2 inbound private endpoint
      -> APIM outbound VNet integration
        -> Fabric workspace private endpoint (REST API and OneLake)
        -> private SQL API (App Service) -> Fabric workspace private endpoint (SQL analytics endpoint, TDS)
```

The target workspace denies public inbound access, and APIM, the SQL API, and Foundry have public network access disabled. The agent can only answer correctly when every hop stays private: it reads a random canary code that exists only in the lakehouse, and APIM reports that each tool call arrived through its private endpoint from the agent subnet.

> [!NOTE]
> Fabric documents that data agent private links don't support external integrations such as Foundry, so the Foundry built-in Fabric data agent tool isn't used. The agent calls Fabric through APIM with an OpenAPI tool instead.

### Network layout

```text
                                        VNet 10.70.0.0/16
 +--------------------------------------------------------------------------------------------------+
 | snet-agent 10.70.4.0/24          snet-pe 10.70.1.0/24 (private endpoints)                        |
 | (Microsoft.App/environments)     +------------------------------------------------------------+  |
 |  Foundry project data proxy ---->| pe-apim (Gateway) ------> APIM Standard v2                 |  |
 |                                  |                            | outbound VNet integration     |  |
 | snet-apim 10.70.2.0/24 <---------|----------------------------+ (snet-apim)                   |  |
 |  APIM egress ------------------->| pe-fabric-ws (workspace) -> Fabric workspace (deny public) |  |
 |  APIM egress ------------------->| pe-sqlapi (sites) -------> SQL API (App Service B1)        |  |
 |  APIM egress ------------------->| pe-foundry (account) ----> Foundry (gpt-5.4-nano)          |  |
 | snet-app 10.70.3.0/24 <----------|----------------------------+                               |  |
 |  SQL API egress (TDS) ---------->| pe-fabric-ws (c and sqldw records)                         |  |
 |                                  | pe-cosmos, pe-search, pe-storage (agent dependencies)      |  |
 | snet-runner 10.70.5.0/24         +------------------------------------------------------------+  |
 |  ACI test runner (DNS, direct Fabric, APIM, and agent tests)                                     |
 +--------------------------------------------------------------------------------------------------+
   Fabric managed virtual network (bridge workspace) -> Fabric managed private endpoint -> APIM gateway
```

## What gets deployed

Azure resources (one resource group, Bicep in [infra/](infra)):

| Component | Configuration | Purpose |
| --- | --- | --- |
| Virtual network | Subnets for private endpoints, APIM, App Service, the Foundry agent, and the test runner, plus nine private DNS zones | Private connectivity and name resolution |
| `Microsoft.Fabric/privateLinkServicesForFabric` | One per target workspace, private endpoint group `workspace` | Registers the `w.api`, `c`, `onelake`, `dfs`, `blob`, and `sqldw` records |
| APIM Standard v2 | Inbound private endpoint, public access disabled, outbound VNet integration, user-assigned identity | Private front door for Fabric (agent path) and Foundry (Rayfin path) |
| SQL API | App Service B1, Node.js with tedious, VNet integration with route-all, private endpoint | APIM can't proxy TDS, so this API runs fixed SQL queries privately |
| Foundry | AIServices account with agent network injection, public access disabled, `gpt-5.4-nano` GlobalStandard, project with capability host | The model behind both paths and the agent under test |
| Foundry dependencies | Cosmos DB (serverless), AI Search (Basic), Storage, all private | Bring-your-own resources for network-secured standard agents |
| Gateway app registration | `api://<appId>` audience | APIM validates tokens for this audience on the Fabric gateway API |
| Test runner | Azure Container Instances in `snet-runner` with a user-assigned identity | Runs the private-path and agent tests from inside the VNet |

Fabric items:

| Item | Workspace | Purpose |
| --- | --- | --- |
| Workspace `rayfin-fabric-pl-e2e` with lakehouse `lh_rayfin_pl` | Target workspace, public inbound denied, workspace private link | Seed data and a random canary for the agent path |
| Workspace `rayfin-apim-foundry-bridge` with lakehouse `lh_rayfin_bridge` | Bridge workspace, public inbound allowed | Hosts the Rayfin app, the bridge notebooks, and the one-shot bridge results |
| Managed private endpoint `mpe-apim-foundry-gateway` | Bridge workspace | Private route from Spark and Python notebooks to the APIM gateway |
| Notebook `nb_rayfin_foundry_bridge_server` ([source](src/fabric-bridge/rayfin_foundry_bridge_server.ipynb)) | Bridge workspace, Python (2 vCores) | Warm SQL bridge server: claims prompts from the app's SQL database, calls APIM privately, and writes the answers back |
| Notebook `nb_rayfin_foundry_bridge` ([source](src/fabric-bridge/rayfin_foundry_bridge.ipynb)) | Bridge workspace, PySpark | One notebook run per request: calls APIM privately and writes the answer to OneLake |
| Fabric app `rayfin-apim-foundry-bridge` (`AppBackend`), its User Data Functions item, and its SQL database ([source](src/rayfin-app)) | Bridge workspace | The Rayfin app under test; the data service holds the `FoundryRequest` and `BridgeServer` tables |

## Prerequisites

* Azure CLI 2.70 or later with Bicep, PowerShell 7, Node.js 22 with npm, and Python 3.11 or later
* go-sqlcmd (optional, for the public TDS rejection test and the warm bridge graceful-stop test)
* An active Fabric F SKU capacity; trial and P SKUs don't support workspace-level private link
* Fabric Apps (preview) available in your tenant and in the capacity region
* Fabric tenant settings enabled: **Configure workspace-level inbound network rules**, **Service principals can call Fabric public APIs**, **Users can access data stored in OneLake with apps external to Fabric**, and **Users can create Fabric items**
* Rights to create an Entra app registration, Azure resources, and role assignments in the subscription
* Quota for the model in [config/settings.json](config/settings.json) (default `gpt-5.4-nano`, 50K TPM) in the deployment region
* A Rayfin CLI sign-in (`npx rayfin login`) for the Rayfin app tests, as the same user that deploys the environment

> [!NOTE]
> Deploy Foundry in a region that supports agent network injection. West US 3 works. Keep the VNet in the same region as the Fabric capacity when you can.

> [!WARNING]
> An active Fabric **Workspace settings editing** (`WorkspaceSettingsEditing`) tenant policy can block denying public access on the target workspace and creating the managed private endpoint on the bridge workspace. A Fabric administrator must allow those edits for the two workspaces. In the test tenant, a temporary rule scoped to each workspace ID unblocked the change, and the rule was removed afterward.

## Quick start

1. Copy [config/settings.local.example.json](config/settings.local.example.json) to `config/settings.local.json` and set your capacity name and tags. The local file overlays [config/settings.json](config/settings.json) and is git-ignored.
2. Deploy everything:

   ```powershell
   ./scripts/Deploy-All.ps1
   ```

3. Sign in to the Rayfin CLI once. The Rayfin tests reuse this sign-in to get a delegated token for the app:

   ```powershell
   cd src/rayfin-app
   npx rayfin login
   cd ../..
   ```

4. Run the tests:

   ```powershell
   ./scripts/Invoke-EndToEndTests.ps1
   ```

[Deploy-All.ps1](scripts/Deploy-All.ps1) runs these steps in order. Each step is idempotent, so you can rerun any of them on its own.

| Step | Script | Duration |
| --- | --- | --- |
| 1 | [Invoke-Preflight.ps1](scripts/Invoke-Preflight.ps1) checks providers, capacity, tenant settings, quota, and the Rayfin CLI sign-in | 1 minute |
| 2 | [Initialize-FabricWorkspace.ps1](scripts/Initialize-FabricWorkspace.ps1) creates the target workspace and lakehouse, uploads seed files with a random canary, and loads Delta tables | 3 minutes |
| 3 | [Deploy-Identities.ps1](scripts/Deploy-Identities.ps1) creates the resource group, the gateway app registration, and user-assigned identities | 1 minute |
| 4 | [Set-FabricWorkspaceAccess.ps1](scripts/Set-FabricWorkspaceAccess.ps1) grants workspace roles to the identities and denies public inbound access | 1 minute |
| 5 | [Deploy-Infrastructure.ps1](scripts/Deploy-Infrastructure.ps1) deploys [infra/main.bicep](infra/main.bicep) and disables APIM public access | 25 to 40 minutes |
| 6 | [Publish-SqlApi.ps1](scripts/Publish-SqlApi.ps1) zip deploys [src/sql-api](src/sql-api) | 2 minutes |
| 7 | [Deploy-FabricBridge.ps1](scripts/Deploy-FabricBridge.ps1) creates the bridge workspace, lakehouse, managed private endpoint (approved on APIM), and both bridge notebooks | 3 minutes, plus 4 with `-SmokeTest` |
| 8 | [Deploy-RayfinApp.ps1](scripts/Deploy-RayfinApp.ps1) builds the Rayfin app and deploys it with `rayfin up`, which also creates the app's SQL database and applies the data model | 3 to 5 minutes |

Fabric role assignments run before the deny on purpose. After public access is denied, workspace-scoped Fabric APIs only work through the workspace private endpoint, so the identities get their roles first and the slow Azure deployment overlaps the deny propagation (documented as up to 30 minutes).

The Foundry gateway API only accepts the object IDs in `fabric.bridgeCallerObjectIds`. When the list is empty, the deploying user is allowed, because that user owns the Rayfin app and its functions run the notebook as the owner.

## Tests

[Invoke-EndToEndTests.ps1](scripts/Invoke-EndToEndTests.ps1) runs the groups below, prints a table, writes `.state/results/latest.md`, and exits nonzero when any test fails. Use `-SkipPrivateRunner`, `-SkipAgentTests`, or `-SkipRayfin` to run a subset.

| Group | Runs from | What it proves |
| --- | --- | --- |
| Control plane (`CP-*`) | Your machine (ARM and Fabric APIs) | Private endpoints approved, public access disabled, APIM VNet integration, Foundry network injection, capability host, model deployment, and the approved Fabric managed private endpoint to APIM |
| Public path (`PUB-*`) | Your machine (public internet) | Fabric REST, OneLake, SQL TDS, APIM (including the Foundry gateway), the SQL API, and Foundry reject public traffic |
| Private path (`DNS-*`, `FABRIC-*`, `ONELAKE-*`, `SQL-*`, `APIM-*`) | ACI runner in `snet-runner` | Private DNS answers, direct Fabric REST, OneLake, and TDS through the workspace private endpoint, every APIM operation, and APIM calling Foundry through Foundry's private endpoint |
| Agent (`AGENT-*`) | ACI runner, calling the private Foundry endpoint | The agent answers canary and catalog questions only by calling APIM, which confirms the calls came from the agent subnet as the project identity |
| Rayfin app (`RAYFIN-*`) | Your machine, through the Rayfin backend | The Rayfin function can't reach APIM directly; one notebook per request and the warm SQL bridge both return Foundry's answer through the Fabric managed private endpoint |

The Rayfin tests drive the deployed app the same way its frontend does. They first stop any running bridge server, so the first warm-bridge prompt measures a cold start:

| Test | What it proves |
| --- | --- |
| `RAYFIN-01-rayfin-session` | A delegated Entra token with `Item.Execute.All` is exchanged for a Rayfin session (direct Entra token sign-in) |
| `RAYFIN-02-direct-call-blocked` | Inside a Rayfin function, the APIM host resolves to a public IP, APIM rejects the call as public traffic, and the APIM private endpoint IP is unreachable |
| `RAYFIN-03-start-bridge` | `startFoundryBridge` starts the one-shot bridge notebook through the Fabric job API |
| `RAYFIN-04-bridge-answer` | `getFoundryBridgeResult` returns Foundry's answer, which must echo a random nonce |
| `RAYFIN-05-bridge-used-fabric-managed-private-endpoint` | The notebook resolved APIM to a private address, and APIM recorded the bridge workspace's managed private endpoint connection from outside the customer VNet |
| `RAYFIN-06-bridge-identity` | APIM validated a token for the app identity (the app item owner) and called Foundry with its own managed identity |
| `RAYFIN-07-sql-direct-write` | The app writes the prompt straight to its SQL database through the Rayfin data API and reads it back under the owner-only row policy |
| `RAYFIN-08-sql-bridge-cold-start` | `ensureBridgeServer` starts the server notebook, and the first prompt is answered with the nonce |
| `RAYFIN-09-sql-bridge-private-path` | The answer row carries APIM's evidence: private DNS, the bridge workspace's managed private endpoint connection, and a caller outside the customer VNet |
| `RAYFIN-10-sql-bridge-warm-latency` | Sequential prompts on a warm bridge are each answered in under 20 seconds end to end |
| `RAYFIN-11-sql-bridge-parallel` | Prompts sent at the same time are all answered |
| `RAYFIN-12-sql-answer-fields-protected` | A signed-in user can't create a row that already contains an answer |
| `RAYFIN-13-sql-bridge-heartbeat` | The app reads a fresh server heartbeat through the data API, and the heartbeat names the job instance that `ensureBridgeServer` started |
| `RAYFIN-14-sql-bridge-graceful-stop` | A stop request written to SQL makes the server stop cleanly (needs go-sqlcmd) |

[invoke-bridge.mjs](src/rayfin-app/scripts/invoke-bridge.mjs) uses the same `RayfinClient` as the frontend. It signs in with `signInWithEntraToken`, which requires `externalEntraExchange: true` in [rayfin.yml](src/rayfin-app/rayfin/rayfin.yml) and a delegated token that contains `Item.Execute.All`. Azure CLI can't request that scope, so the script takes the token from the Rayfin CLI sign-in cache through the CLI's `_internal/auth` export, which isn't a public API. To use your own app registration instead, set `ENTRA_TOKEN` to a delegated token for `https://analysis.windows.net/powerbi/api/Item.Execute.All`.

## Results

Last full run: 2026-11-27, on an existing F64 capacity in West US 3. The run had **70 passed and 0 failed**, plus 3 informational results. The sanitized per-test report is in [docs/test-results.md](docs/test-results.md).

| Group | Passed | Highlights |
| --- | --- | --- |
| Control plane | 10 of 10 | Fabric private link service and private endpoint approved with six private DNS records; APIM Standard v2 with private inbound and VNet-integrated outbound; Foundry network injection, capability host, and the `gpt-5.4-nano` deployment; the bridge workspace's managed private endpoint (`Gateway`) approved on APIM |
| Public internet | 9 of 9 | Fabric REST `403 RequestDeniedByInboundPolicy`, OneLake `403 DeniedByPolicy`, and a refused TDS login; APIM (Fabric and Foundry APIs), the SQL API, and Foundry reject public traffic |
| Private VNet | 31 of 31 | Workspace host names resolve to `10.70.1.x`; direct Fabric REST, OneLake, and TDS succeed; public Fabric endpoints are denied even from inside the VNet; every APIM operation succeeds through the private endpoint, including APIM to Foundry |
| Foundry agent | 6 of 6 | The agent returns the lakehouse canary through SQL and OneLake and answers `count=12; top=Watercraft`; APIM recorded the tool calls from the agent subnet through its private endpoint, authenticated as the project identity |
| Rayfin app | 14 of 14 | The function's direct call to APIM was rejected as public traffic and the private endpoint IP was unreachable. One notebook run per request returned Foundry's answer to a random nonce after 190 seconds. The warm SQL bridge wrote each prompt straight to the app's SQL database, answered the first prompt 141 seconds after a cold start, then answered sequential prompts in 3.7 to 4.5 seconds and five parallel prompts within 5.9 seconds. On both paths the notebook resolved APIM to a private address in the Fabric managed virtual network, and APIM recorded the bridge workspace's managed private endpoint connection and the app owner's token. Users couldn't write answers into their own rows, the heartbeat named the running job instance, and a stop request written to SQL stopped the server in 10 seconds |

On the warm path, the server spent 2.1 to 3.3 seconds per prompt (average 2.6 over 45 prompts in four runs that day), almost all of it the call through APIM to Foundry; writing the answer to SQL took about 10 milliseconds. Cold starts took 78 to 141 seconds and the one-notebook-per-request path took 172 to 192 seconds, mostly notebook session start-up. On the agent path, an APIM to SQL API to Fabric SQL query took about 0.5 seconds, and an agent turn with one or two tool calls took 4.5 to 6.5 seconds.

An earlier run the same day failed 28 tests in the ACI runner, every one that needed name resolution, because Azure Container Instances started the runner on a host where DNS didn't resolve any name, public or private. The runner now checks DNS before it runs the tests, and the tests retry once in a new container group before reporting `VNET-00-runner-dns`.

## Findings

### Rayfin (Fabric Apps)

* Rayfin functions are deployed as a Fabric User Data Functions item next to the `AppBackend` item. They ran on Azure Functions Flex Consumption in the capacity region with public egress, and the egress IP changed between runs, so IP allow lists aren't a stable workaround.
* The functions runtime has no virtual network integration and doesn't use Fabric managed private endpoints, so it can't reach any private endpoint. Fabric managed private endpoints apply to Spark-based items (notebooks, Spark job definitions, lakehouses) and Eventstream.
* External calls from functions (`ctx.Tokens.*`) run as the app identity, which is the owner of the Fabric app item, not the user who invokes the function. APIM therefore sees the app owner. Anyone allowed to execute the app can run the bridge notebook with the owner's permissions, so restrict app access accordingly. Enabled functions require `services.functions.auth.type: application` in `rayfin.yml`.
* The functions host times out after about 250 seconds, and a notebook in a managed virtual network needs about 150 seconds to start a Spark session. The one-notebook-per-request path therefore uses an asynchronous pattern: one function starts the notebook job and another polls the job and reads the result from OneLake. The warm SQL bridge avoids the wait altogether once the server notebook runs.
* Functions that take a `RayfinContext` need the `x-ms-rayfin-info` header that the Rayfin backend adds. Calling them through the User Data Functions invoke API returns HTTP 400 with `Missing required header 'x-ms-rayfin-info'`. Call them through the Rayfin client instead.
* Direct Entra token sign-in (`signInWithEntraToken`) works from Node.js. It returns `EXCHANGE_NOT_ENABLED` until `services.auth.fabric.externalEntraExchange` is `true`, and `AUTH_FAILED` for tokens without the `Item.Execute.All` scope, which includes Azure CLI tokens (Azure CLI gets `AADSTS65002` when it requests that scope).
* `rayfin up` runs non-interactively with `RAYFIN_TOKEN`, `--workspace-id`, `--item-name`, `--yes`, and `--output json`. It adds the hosted app URL to `allowedRedirectUris` in `rayfin.yml` on every deploy and regenerates `types.ts`; [Deploy-RayfinApp.ps1](scripts/Deploy-RayfinApp.ps1) restores the committed `rayfin.yml` afterward.

### Warm SQL bridge

* Fabric workspaces with a managed virtual network can't use the prewarmed starter pools, so every notebook session starts an on-demand cluster (2 to 5 minutes, per the Fabric documentation). Keeping one notebook running is the way to avoid that wait per request.
* Python (non-Spark) notebooks run inside the workspace managed virtual network and use its managed private endpoints. They started in 65 to 135 seconds with 2 vCores, compared with about 3 minutes for the default PySpark session with 16 vCores.
* The Rayfin data service creates a SQL database in Fabric as a child item of the app. Entities become tables named with the pluralized entity name (`FoundryRequest` becomes `dbo.FoundryRequests`), and workspace Admins are `db_owner`.
* `notebookutils.data.connect_to_artifact` failed certificate validation (`subject name does not match host name`) for the app's SQL database from inside the managed virtual network. A direct ODBC Driver 18 connection with full certificate validation and a token from `notebookutils.credentials.getToken('sql')` worked.
* A create rule with an `include` list rejects any other field (`Unauthorized due to one or more fields in this mutation`), so users can't write answers into their own rows.
* `notebookutils.fs.put` isn't atomic: a reader polling OneLake saw an empty file once in ten requests. The one-notebook-per-request path now writes a `.part` file and renames it; the SQL bridge doesn't use files.
* `notebookutils.runtime.context` has no documented key for the Fabric job instance, and the job instance list API is paginated without a documented sort order. The server notebook finds its own run through the job API, and `ensureBridgeServer` and `Stop-BridgeServer` follow every page so they can't miss an active run.

See [docs/warm-sql-bridge.md](docs/warm-sql-bridge.md) for the full list.

### Fabric managed private endpoint to APIM

* Create the managed private endpoint with the Fabric REST API, with `targetPrivateLinkResourceId` set to the APIM resource ID, `targetSubresourceType` set to `Gateway`, and `targetFQDNs` set to the APIM host name. A lowercase `gateway` failed with `UnsupportedGroupIdsForPrivateEndpoint` in the APIM activity log, and the managed private endpoint showed `Failed` without further detail.
* The pending connection appears on APIM as `{workspaceId}.{mpeName}-conn` and must be approved there. [Deploy-FabricBridge.ps1](scripts/Deploy-FabricBridge.ps1) approves it.
* After a managed private endpoint is deleted, Fabric asks you to wait about 15 minutes before creating another one to the same target. Using a new name avoided the wait.
* Inside the notebook, the APIM host resolved to an address in the Fabric managed virtual network. APIM recorded the call through the managed private endpoint connection from a source IP in that network, outside the customer VNet.
* `notebookutils.credentials.getToken` documents a fixed set of audience keys (`storage`, `pbi`, `keyvault`, and `kusto`). The Foundry gateway API therefore accepts the Power BI audience, but only together with a private endpoint connection and an allow list of object IDs. The undocumented `sql` key also works and returns a token for `https://database.windows.net`, which the warm SQL bridge uses.

### Workspace private link, APIM, and Foundry

* Workspace-level private link registers six private DNS records for one workspace: `{ws}.z{xy}.w.api`, `.c`, `.onelake`, `.dfs`, `.blob`, and `{region}-sqldw-{ws}.z{xy}.ext`. Use the connection string API with `privateLinkType=Workspace` to get the private SQL host.
* Denying public access took effect in about 15 minutes, inside the documented 30-minute window. Public calls then fail with `RequestDeniedByInboundPolicy` (Fabric REST), `DeniedByPolicy` (OneLake), and a TDS login error.
* Public endpoints are denied even from inside the VNet. Only the workspace-specific host names that resolve to the private endpoint work.
* The workspace communication policy API is governed by the `WorkspaceSettingsEditing` tenant policy and is evaluated as an outbound networking edit, even when the body only sets the inbound rule. Omit `outbound` from the request when it's `Allow`. Rules that target a security group didn't match Azure CLI tokens, which carry no `groups` claim, while rules scoped to `workspace.id` matched immediately.
* APIM Standard v2 supports an inbound private endpoint together with outbound VNet integration. Public access can only be disabled after the private endpoint exists, so the deployment enables it first and the script disables it afterward. With public access disabled, the gateway answers public requests with HTTP 404 and a body that says public network access is disabled.
* Foundry prompt agents send OpenAPI tool calls through a per-project data proxy in the delegated agent subnet, which uses the VNet's DNS. A private DNS zone for `privatelink.azure-api.net` is all the agent needs to reach a private APIM.
* APIM's `validate-azure-ad-token` with `required-claims` on `oid` restricts the gateway to specific identities without listing client application IDs.
* Zip deploy to App Service on Linux packs `node_modules` into `node_modules.tar.zst`. A custom startup command skips the extraction step, so leave the startup command empty.
* A private App Service starts on its first private request. The first call through APIM took about 65 seconds, so the tests warm up the SQL API first.
* Foundry capability hosts can't be updated in place. Redeployments skip the capability host module when one already exists.

## Production options

* Use the warm SQL bridge for interactive use. It answers in seconds while warm, keeps prompts and answers in the app's own database under per-user row permissions, and stops itself when idle. Tune `serverIdleExitMinutes` to trade first-prompt latency against capacity use, and add retention for the `FoundryRequests` table.
* Keep one notebook per request for rare, latency-tolerant work that shouldn't keep any compute running.
* Custom live pools keep prehydrated Spark clusters warm during a schedule window and start sessions in about 5 to 10 seconds. They're configured only in the Fabric portal, and their documentation doesn't say whether they work with a managed virtual network. Not tested here.
* The Livy API can keep a Spark session open and run statements in it, but it needs a token with the Lakehouse and Code scopes, which needs its own app registration. Not tested here.
* Call APIM from the browser when users are on a network with private DNS and routing to the APIM private endpoint (VPN or ExpressRoute). The frontend runs in the user's browser, so this needs CORS on APIM and a token for the gateway audience. Not tested here.
* Revisit the direct path when Fabric User Data Functions or Fabric Apps support private networking.

## Cost and cleanup

While the environment runs, the Azure resources cost roughly USD 1.50 per hour, mostly APIM Standard v2, AI Search Basic, App Service B1, and private endpoints. The Fabric capacity is reused and isn't counted, but the bridges run on it: each one-shot request runs a notebook, and the warm SQL bridge uses about 1 CU for its Python notebook plus the app SQL database's compute while it runs (see [cost](docs/warm-sql-bridge.md#cost)). Resources carry an `expires` tag.

To remove everything, including both Fabric workspaces (Foundry is deleted and purged first so the injected subnet is released):

```powershell
./scripts/Remove-Environment.ps1
```

> [!CAUTION]
> The target workspace must allow public access again before it can be deleted, and it can't be deleted while its private link service exists. If a `WorkspaceSettingsEditing` tenant policy blocks the change, allow public access in the Fabric portal under **Workspace settings** > **Inbound networking**, then rerun the script.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `WorkspaceSettingsEditingRestrictedByPolicy` when denying public access or creating the managed private endpoint | A `WorkspaceSettingsEditing` tenant policy is active. Have a Fabric administrator add a rule for the workspace ID, or make the change as an allowed user. |
| Managed private endpoint shows `Failed` | Use `targetSubresourceType` `Gateway` (capital G), then check the APIM activity log for the rejected private endpoint connection. |
| `Missing required header 'x-ms-rayfin-info'` | The function was called through the User Data Functions invoke API. Call it through the Rayfin client. |
| `EXCHANGE_NOT_ENABLED` or `AUTH_FAILED` in `RAYFIN-01` | Set `externalEntraExchange: true` and redeploy, then sign in with `npx rayfin login`. Azure CLI tokens lack `Item.Execute.All`. |
| `RAYFIN-04` fails with HTTP 401 or 403 from APIM | The app owner's object ID isn't in `fabric.bridgeCallerObjectIds`. Add it and rerun `Deploy-Infrastructure.ps1`. |
| Warm-bridge prompts stay `Pending` | The server notebook is starting (allow up to about 2.5 minutes) or failed to start; check `nb_rayfin_foundry_bridge_server` in the Monitoring hub. See [warm SQL bridge troubleshooting](docs/warm-sql-bridge.md#troubleshooting). |
| `subject name does not match host name` from `notebookutils.data.connect_to_artifact` | Connect to the app's SQL database with ODBC Driver 18 and `notebookutils.credentials.getToken('sql')`, as the bridge server notebook does. |
| `npm ci` fails with 404 for `@microsoft/rayfin-*` packages | Your npm registry proxy doesn't carry the pinned preview packages. [Deploy-RayfinApp.ps1](scripts/Deploy-RayfinApp.ps1) retries with `npm install --package-lock=false`, which resolves the same pinned versions through your configured registries. |
| Public calls still succeed after the deny | Propagation can take up to 30 minutes. The test waits up to `fabric.publicAccessPropagationTimeoutMinutes`. |
| `RequestDeniedByInboundPolicy` from inside the VNet | The client used `api.fabric.microsoft.com` or `onelake.dfs.fabric.microsoft.com`. Use the workspace host names (`{ws}.z{xy}.w.api...`, `{ws}.z{xy}.dfs...`). |
| `AADSTS65001` for the gateway audience from your workstation | Azure CLI isn't consented for the custom app. Only managed identities need gateway tokens. |
| SQL API returns 502 or times out on the first call | Cold start. Retry after a minute. |
| `VNET-00-runner-dns` fails | Azure Container Instances placed the runner on a host where DNS didn't resolve any name. The tests already retried once in a new container group; rerun the tests. |
| Capability host provisioning fails | Check the Cosmos DB, Storage, and Search role assignments for the project identity, and that their private endpoints exist before the project is created. |

## Repository layout

```text
.github/workflows/validate.yml    Build and syntax checks (npm ci, TypeScript, Bicep, PowerShell, Python, notebooks); no Azure access
config/settings.json              Environment settings (region, capacity, names, model, tags)
config/settings.local.example.json  Template for the git-ignored local overlay
data/                             Seed CSV files (products, sales)
docs/test-results.md              Per-test report from the last full run
docs/warm-sql-bridge.md           Design and operations guide for the warm SQL bridge (recommended Rayfin path)
infra/identities.bicep            User-assigned identities (deployed first)
infra/main.bicep                  Network, DNS, Fabric private link, APIM, SQL API, Foundry
infra/modules/                    Bicep modules
infra/policies/                   APIM policies (Entra token validation, private endpoint only, backends)
infra/runner/aci-runner.bicep     In-VNet ACI test runner
scripts/                          PowerShell orchestration (deploy, test, teardown)
src/agent/                        Foundry agent test and OpenAPI tool definition
src/fabric-bridge/                Bridge notebooks: warm SQL bridge server (Python) and one run per request (PySpark)
src/rayfin-app/                   Rayfin app: frontend, functions, data model (rayfin/data), rayfin.yml, and the test client
src/sql-api/                      Private SQL API (Node.js, tedious, managed identity)
tests/runner/                     In-VNet test bootstrap and network and data-plane tests
.state/                           Local state, generated parameters, and test results (git-ignored)
```

## License

[MIT](LICENSE)
