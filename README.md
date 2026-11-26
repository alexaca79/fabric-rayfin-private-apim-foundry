---
title: Fabric Rayfin app to a private APIM gateway and Microsoft Foundry
description: Tested infrastructure, test suite, and findings for reaching Azure API Management and Microsoft Foundry over private endpoints from a Microsoft Fabric app (Project Rayfin), plus a Foundry agent that reads a Fabric workspace protected by workspace-level private link
ms.date: 2026-11-26
ms.topic: how-to
keywords:
  - microsoft fabric
  - fabric apps
  - rayfin
  - workspace private link
  - managed private endpoint
  - api management
  - microsoft foundry
---

## Summary

Can a Fabric app built with Project Rayfin (Fabric Apps, preview) call Azure API Management (APIM) through a private endpoint when APIM fronts a private Microsoft Foundry model? This repository deploys every piece into a real tenant and answers the question with a repeatable test suite.

| Path | Result |
| --- | --- |
| Rayfin function calling the APIM private endpoint directly | **Not possible today.** Rayfin functions run as Fabric User Data Functions on Microsoft-managed Azure Functions (Flex Consumption) with public egress. They have no virtual network integration and no Fabric managed private endpoint support. Inside the function, the APIM host resolves to its public IP, APIM rejects the call because public network access is disabled, and a TCP connection to the private endpoint IP times out. |
| Rayfin function, Fabric notebook, managed private endpoint, APIM, Foundry | **Works.** A Rayfin function starts a notebook in the app's workspace. The workspace has a Fabric managed private endpoint to the APIM gateway, and APIM calls Foundry through Foundry's private endpoint with its managed identity. Each request takes about 3 to 3.5 minutes, mostly Spark session start-up in the Fabric managed virtual network. |
| Foundry agent, APIM private endpoint, Fabric workspace private link | **Works.** A Foundry agent's OpenAPI tool calls a private APIM, which reaches the Fabric REST API, OneLake, and the SQL analytics endpoint of a workspace that denies public inbound access. |

The environment was deployed into a test tenant on an existing F64 capacity in West US 3 and verified with [Invoke-EndToEndTests.ps1](scripts/Invoke-EndToEndTests.ps1). See [Results](#results) and [docs/test-results.md](docs/test-results.md).

> [!IMPORTANT]
> Fabric Apps (Rayfin), Fabric workspace-level private link, and Foundry agent network injection are new or in preview, and their behavior can change. Treat this repository as a test harness and a reference design, not a production template.

## Architecture

### Rayfin app to Foundry through the Fabric bridge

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

The app and its functions live in the bridge workspace, which keeps public inbound access because the functions call the public Fabric REST API and OneLake endpoints. APIM accepts the bridge call only when it arrives through a private endpoint connection and carries an Entra token for an allowed object ID.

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
| Workspace `rayfin-apim-foundry-bridge` with lakehouse `lh_rayfin_bridge` | Bridge workspace, public inbound allowed | Hosts the Rayfin app, the bridge notebook, and the bridge results |
| Managed private endpoint `mpe-apim-foundry-gateway` | Bridge workspace | Private route from Spark to the APIM gateway |
| Notebook `nb_rayfin_foundry_bridge` ([source](src/fabric-bridge/rayfin_foundry_bridge.ipynb)) | Bridge workspace | Calls APIM privately and writes the answer to OneLake |
| Fabric app `rayfin-apim-foundry-bridge` (`AppBackend`) and its User Data Functions item ([source](src/rayfin-app)) | Bridge workspace | The Rayfin app under test |

## Prerequisites

* Azure CLI 2.70 or later with Bicep, PowerShell 7, Node.js 22 with npm, and Python 3.11 or later
* go-sqlcmd (optional, for the public TDS rejection test)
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
| 7 | [Deploy-FabricBridge.ps1](scripts/Deploy-FabricBridge.ps1) creates the bridge workspace, lakehouse, managed private endpoint (approved on APIM), and notebook | 3 minutes, plus 4 with `-SmokeTest` |
| 8 | [Deploy-RayfinApp.ps1](scripts/Deploy-RayfinApp.ps1) builds the Rayfin app and deploys it with `rayfin up` | 3 minutes |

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
| Rayfin app (`RAYFIN-*`) | Your machine, through the Rayfin backend | The Rayfin function can't reach APIM directly, and the bridge returns Foundry's answer through the Fabric managed private endpoint |

The Rayfin tests drive the deployed app the same way its frontend does:

| Test | What it proves |
| --- | --- |
| `RAYFIN-01-rayfin-session` | A delegated Entra token with `Item.Execute.All` is exchanged for a Rayfin session (direct Entra token sign-in) |
| `RAYFIN-02-direct-call-blocked` | Inside a Rayfin function, the APIM host resolves to a public IP, APIM rejects the call as public traffic, and the APIM private endpoint IP is unreachable |
| `RAYFIN-03-start-bridge` | `startFoundryBridge` starts the bridge notebook through the Fabric job API |
| `RAYFIN-04-bridge-answer` | `getFoundryBridgeResult` returns Foundry's answer, which must echo a random nonce |
| `RAYFIN-05-bridge-used-fabric-managed-private-endpoint` | The notebook resolved APIM to a private address, and APIM recorded the bridge workspace's managed private endpoint connection from outside the customer VNet |
| `RAYFIN-06-bridge-identity` | APIM validated a token for the app identity (the app item owner) and called Foundry with its own managed identity |

[invoke-bridge.mjs](src/rayfin-app/scripts/invoke-bridge.mjs) uses the same `RayfinClient` as the frontend. It signs in with `signInWithEntraToken`, which requires `externalEntraExchange: true` in [rayfin.yml](src/rayfin-app/rayfin/rayfin.yml) and a delegated token that contains `Item.Execute.All`. Azure CLI can't request that scope, so the script takes the token from the Rayfin CLI sign-in cache through the CLI's `_internal/auth` export, which isn't a public API. To use your own app registration instead, set `ENTRA_TOKEN` to a delegated token for `https://analysis.windows.net/powerbi/api/Item.Execute.All`.

## Results

Last full run: 2026-11-26, on an existing F64 capacity in West US 3. The run had **62 passed and 0 failed**, plus 3 informational results. The sanitized per-test report is in [docs/test-results.md](docs/test-results.md).

| Group | Passed | Highlights |
| --- | --- | --- |
| Control plane | 10 of 10 | Fabric private link service and private endpoint approved with six private DNS records; APIM Standard v2 with private inbound and VNet-integrated outbound; Foundry network injection, capability host, and the `gpt-5.4-nano` deployment; the bridge workspace's managed private endpoint (`Gateway`) approved on APIM |
| Public internet | 9 of 9 | Fabric REST `403 RequestDeniedByInboundPolicy`, OneLake `403 DeniedByPolicy`, and a refused TDS login; APIM (Fabric and Foundry APIs), the SQL API, and Foundry reject public traffic |
| Private VNet | 31 of 31 | Workspace host names resolve to `10.70.1.x`; direct Fabric REST, OneLake, and TDS succeed; public Fabric endpoints are denied even from inside the VNet; every APIM operation succeeds through the private endpoint, including APIM to Foundry |
| Foundry agent | 6 of 6 | The agent returns the lakehouse canary through SQL and OneLake and answers `count=12; top=Watercraft`; APIM recorded the tool calls from the agent subnet through its private endpoint, authenticated as the project identity |
| Rayfin app | 6 of 6 | The function's direct call to APIM was rejected as public traffic and the private endpoint IP was unreachable; the bridge returned Foundry's answer to a random nonce after 191 seconds, the notebook resolved APIM to a private address in the Fabric managed virtual network, and APIM recorded the bridge workspace's managed private endpoint connection and the app owner's token |

Most of the bridge time is Spark start-up. The notebook job waited about 150 seconds before it started running, and the private call from the notebook through APIM to Foundry took about 3 seconds. On the agent path, an APIM to SQL API to Fabric SQL query took about 0.7 seconds, and an agent turn with one or two tool calls took 4 to 6 seconds.

## Findings

### Rayfin (Fabric Apps)

* Rayfin functions are deployed as a Fabric User Data Functions item next to the `AppBackend` item. They ran on Azure Functions Flex Consumption in the capacity region with public egress, and the egress IP changed between runs, so IP allow lists aren't a stable workaround.
* The functions runtime has no virtual network integration and doesn't use Fabric managed private endpoints, so it can't reach any private endpoint. Fabric managed private endpoints apply to Spark-based items (notebooks, Spark job definitions, lakehouses) and Eventstream.
* External calls from functions (`ctx.Tokens.*`) run as the app identity, which is the owner of the Fabric app item, not the user who invokes the function. APIM therefore sees the app owner. Anyone allowed to execute the app can run the bridge notebook with the owner's permissions, so restrict app access accordingly. Enabled functions require `services.functions.auth.type: application` in `rayfin.yml`.
* The functions host times out after about 250 seconds, and a notebook in a managed virtual network needs about 150 seconds to start a Spark session. The bridge therefore uses an asynchronous pattern: one function starts the notebook job and another polls the job and reads the result from OneLake.
* Functions that take a `RayfinContext` need the `x-ms-rayfin-info` header that the Rayfin backend adds. Calling them through the User Data Functions invoke API returns HTTP 400 with `Missing required header 'x-ms-rayfin-info'`. Call them through the Rayfin client instead.
* Direct Entra token sign-in (`signInWithEntraToken`) works from Node.js. It returns `EXCHANGE_NOT_ENABLED` until `services.auth.fabric.externalEntraExchange` is `true`, and `AUTH_FAILED` for tokens without the `Item.Execute.All` scope, which includes Azure CLI tokens (Azure CLI gets `AADSTS65002` when it requests that scope).
* `rayfin up` runs non-interactively with `RAYFIN_TOKEN`, `--workspace-id`, `--item-name`, `--yes`, and `--output json`. It adds the hosted app URL to `allowedRedirectUris` in `rayfin.yml` and regenerates `types.ts`.

### Fabric managed private endpoint to APIM

* Create the managed private endpoint with the Fabric REST API, with `targetPrivateLinkResourceId` set to the APIM resource ID, `targetSubresourceType` set to `Gateway`, and `targetFQDNs` set to the APIM host name. A lowercase `gateway` failed with `UnsupportedGroupIdsForPrivateEndpoint` in the APIM activity log, and the managed private endpoint showed `Failed` without further detail.
* The pending connection appears on APIM as `{workspaceId}.{mpeName}-conn` and must be approved there. [Deploy-FabricBridge.ps1](scripts/Deploy-FabricBridge.ps1) approves it.
* After a managed private endpoint is deleted, Fabric asks you to wait about 15 minutes before creating another one to the same target. Using a new name avoided the wait.
* Inside the notebook, the APIM host resolved to an address in the Fabric managed virtual network. APIM recorded the call through the managed private endpoint connection from a source IP in that network, outside the customer VNet.
* `notebookutils.credentials.getToken` only issues tokens for a fixed set of audiences (`storage`, `pbi`, `keyvault`, and `kusto`). The Foundry gateway API therefore accepts the Power BI audience, but only together with a private endpoint connection and an allow list of object IDs.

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

The bridge proves the private path works, but a Spark session per request is slow. These options weren't tested here unless stated otherwise:

* Keep the tested bridge for low-volume, latency-tolerant work, and add queueing if many requests can arrive at once.
* Reuse a warm Spark session (for example through the Fabric Livy API) or a long-running Spark job that processes queued requests, so only the first request pays the session start-up cost.
* Call APIM from the browser when users are on a network with private DNS and routing to the APIM private endpoint (VPN or ExpressRoute). The frontend runs in the user's browser, so this needs CORS on APIM and a token for the gateway audience.
* Revisit the direct path when Fabric User Data Functions or Fabric Apps support private networking.

## Cost and cleanup

While the environment runs, the Azure resources cost roughly USD 1.50 per hour, mostly APIM Standard v2, AI Search Basic, App Service B1, and private endpoints. The Fabric capacity is reused and isn't counted, but each bridge request runs a notebook on it. Resources carry an `expires` tag.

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
| `npm ci` fails with 404 for `@microsoft/rayfin-*` packages | Your npm registry proxy doesn't carry the pinned preview packages. [Deploy-RayfinApp.ps1](scripts/Deploy-RayfinApp.ps1) retries with `npm install --package-lock=false`, which resolves the same pinned versions through your configured registries. |
| Public calls still succeed after the deny | Propagation can take up to 30 minutes. The test waits up to `fabric.publicAccessPropagationTimeoutMinutes`. |
| `RequestDeniedByInboundPolicy` from inside the VNet | The client used `api.fabric.microsoft.com` or `onelake.dfs.fabric.microsoft.com`. Use the workspace host names (`{ws}.z{xy}.w.api...`, `{ws}.z{xy}.dfs...`). |
| `AADSTS65001` for the gateway audience from your workstation | Azure CLI isn't consented for the custom app. Only managed identities need gateway tokens. |
| SQL API returns 502 or times out on the first call | Cold start. Retry after a minute. |
| Capability host provisioning fails | Check the Cosmos DB, Storage, and Search role assignments for the project identity, and that their private endpoints exist before the project is created. |

## Repository layout

```text
.github/workflows/validate.yml    Build and syntax checks (npm ci, TypeScript, Bicep, PowerShell, Python); no Azure access
config/settings.json              Environment settings (region, capacity, names, model, tags)
config/settings.local.example.json  Template for the git-ignored local overlay
data/                             Seed CSV files (products, sales)
docs/test-results.md              Per-test report from the last full run
infra/identities.bicep            User-assigned identities (deployed first)
infra/main.bicep                  Network, DNS, Fabric private link, APIM, SQL API, Foundry
infra/modules/                    Bicep modules
infra/policies/                   APIM policies (Entra token validation, private endpoint only, backends)
infra/runner/aci-runner.bicep     In-VNet ACI test runner
scripts/                          PowerShell orchestration (deploy, test, teardown)
src/agent/                        Foundry agent test and OpenAPI tool definition
src/fabric-bridge/                Bridge notebook (Fabric managed private endpoint to APIM to Foundry)
src/rayfin-app/                   Rayfin app: frontend, functions, rayfin.yml, and the test client
src/sql-api/                      Private SQL API (Node.js, tedious, managed identity)
tests/runner/                     In-VNet test bootstrap and network and data-plane tests
.state/                           Local state, generated parameters, and test results (git-ignored)
```

## License

[MIT](LICENSE)
