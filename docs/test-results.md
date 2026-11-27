---
title: End-to-end test results
description: Sanitized per-test results from the last full run (70 passed, 0 failed, 3 informational)
ms.date: 2026-11-27
ms.topic: reference
---

## Run 2026-11-27 16:04:27Z

Workspace: rayfin-fabric-pl-e2e ({id}); resource group: rg-rayfin-fabric-pl-e2e. Totals: 3 info, 70 pass.

| Path | Test | Result | Detail |
| --- | --- | --- | --- |
| control-plane | CP-01-fabric-workspace-on-f-sku | PASS | rayfin-fabric-pl-e2e on {capacity} (F64, West US 3) |
| control-plane | CP-02-fabric-inbound-public-access-deny | PASS | inbound=Deny outbound=Allow |
| control-plane | CP-03-fabric-private-link-and-endpoint | PASS | PLS for workspace, PE Approved, privatelink.fabric.microsoft.com: w.api=10.70.1.4, blob=10.70.1.8, c=10.70.1.5, dfs=10.70.1.7, ext=10.70.1.9, onelake=10.70.1.6 |
| control-plane | CP-04-apim-private-inbound-vnet-outbound | PASS | StandardV2, VNet integration=External (snet-apim), publicNetworkAccess=Disabled, PE Approved |
| control-plane | CP-05-sql-api-private | PASS | VNet integration snet-app (route all=True), main site public default action=Deny, PE Approved |
| control-plane | CP-06-foundry-network-injected-private | PASS | publicNetworkAccess=Disabled, networkInjections=agent->snet-agent, PE Approved |
| control-plane | CP-07-foundry-small-model-deployment | PASS | gpt-5.4-nano 2026-03-17 GlobalStandard capacity 50 (Succeeded) |
| control-plane | CP-08-foundry-capability-host | PASS | caphostproj: Succeeded (BYO Cosmos DB, Storage, AI Search) |
| control-plane | CP-09-foundry-dependencies-private | PASS | cosmos PE Approved, search PE Approved, storage PE Approved |
| control-plane | CP-10-fabric-managed-private-endpoint-to-apim | PASS | MPE mpe-apim-foundry-gateway (Gateway) Succeeded/Approved; APIM connection {id}.mpe-apim-foundry-gateway-conn Approved |
| public-internet | PUB-01-fabric-rest-public-endpoint | PASS | GET api.fabric.microsoft.com/.../items -> HTTP 403 (RequestDeniedByInboundPolicy) |
| public-internet | PUB-00-workspace-fqdn-public-dns | INFO | {workspace-id}.z{xy}.w.api.fabric.microsoft.com resolves to public {public-ip} from the internet |
| public-internet | PUB-02-fabric-rest-workspace-fqdn | PASS | GET {workspace-id}.z{xy}.w.api.fabric.microsoft.com/.../items from the internet -> HTTP 403 (RequestDeniedByInboundPolicy) |
| public-internet | PUB-03-onelake-public-endpoint | PASS | GET onelake.dfs.fabric.microsoft.com canary.json -> HTTP 403 (DeniedByPolicy) |
| public-internet | PUB-04-onelake-workspace-fqdn | PASS | GET {workspace-id}.z{xy}.dfs.fabric.microsoft.com canary.json from the internet -> HTTP 403 (DeniedByPolicy) |
| public-internet | PUB-05-sql-endpoint-public-tds | PASS | Public TDS rejected: mssql: login error: While private links are enabled, you cannot connect from this IP address |
| public-internet | PUB-06-apim-gateway-public | PASS | GET `https://apim-rayfinpl-xxxxx.azure-api.net/fabric/whoami` from the internet -> HTTP 404 (public network access is disabled) |
| public-internet | PUB-07-sql-api-public | PASS | GET `https://app-rayfinpl-sql-xxxxx.azurewebsites.net/api/health` from the internet -> HTTP 403 |
| public-internet | PUB-08-foundry-project-public | PASS | GET Foundry project agents from the internet -> HTTP 403 (403) |
| public-internet | PUB-09-apim-foundry-gateway-public | PASS | POST `https://apim-rayfinpl-xxxxx.azure-api.net/foundry/chat` from the internet -> HTTP 404 (public network access is disabled) |
| private-vnet | DNS-01-fabric-api | PASS | {workspace-id}.z{xy}.w.api.fabric.microsoft.com -> 10.70.1.4 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-02-fabric-dfs | PASS | {workspace-id}.z{xy}.dfs.fabric.microsoft.com -> 10.70.1.7 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-03-fabric-onelake | PASS | {workspace-id}.z{xy}.onelake.fabric.microsoft.com -> 10.70.1.6 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-04-fabric-blob | PASS | {workspace-id}.z{xy}.blob.fabric.microsoft.com -> 10.70.1.8 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-05-fabric-sql | PASS | {sql-endpoint}.z{xy}.datawarehouse.fabric.microsoft.com -> 10.70.1.5 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-06-apim-gateway | PASS | apim-rayfinpl-xxxxx.azure-api.net -> 10.70.1.18 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-07-sql-api | PASS | app-rayfinpl-sql-xxxxx.azurewebsites.net -> 10.70.1.10 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-08-foundry-services | PASS | aif-rayfinpl-xxxxx.services.ai.azure.com -> 10.70.1.13 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-09-foundry-openai | PASS | aif-rayfinpl-xxxxx.openai.azure.com -> 10.70.1.12 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-10-foundry-cognitiveservices | PASS | aif-rayfinpl-xxxxx.cognitiveservices.azure.com -> 10.70.1.11 (private endpoint in 10.70.0.0/16) |
| private-vnet | DNS-99-public-fabric-api | INFO | api.fabric.microsoft.com -> {public-ip} (public endpoint, not the workspace FQDN) |
| private-vnet | TOKEN-01-fabric | PASS | aud=`https://api.fabric.microsoft.com` oid={id} |
| private-vnet | TOKEN-02-storage | PASS | aud=`https://storage.azure.com/` oid={id} |
| private-vnet | TOKEN-03-gateway | PASS | aud=api://{id} oid={id} |
| private-vnet | FABRIC-01-private-api-workspace | PASS | GET workspace via {workspace-id}.z{xy}.w.api.fabric.microsoft.com: rayfin-fabric-pl-e2e |
| private-vnet | FABRIC-02-private-api-items | PASS | 2 items: lh_rayfin_pl (Lakehouse), lh_rayfin_pl (SQLEndpoint) |
| private-vnet | FABRIC-03-public-api-denied-from-vnet | PASS | Public api.fabric.microsoft.com rejected with HTTP 403 (RequestDeniedByInboundPolicy) |
| private-vnet | ONELAKE-01-private-dfs-read | PASS | Read Files/seed/canary.json via {workspace-id}.z{xy}.dfs.fabric.microsoft.com (canary matched) |
| private-vnet | ONELAKE-02-public-dfs-denied-from-vnet | PASS | Public onelake.dfs.fabric.microsoft.com rejected with HTTP 403 (DeniedByPolicy) |
| private-vnet | SQL-01-private-tds-query | PASS | sqlcmd -S {sql-endpoint}.z{xy}.datawarehouse.fabric.microsoft.com returned the canary over TDS |
| private-vnet | APIM-01-rejects-missing-token | PASS | Request without a token returned 401 |
| private-vnet | APIM-02-whoami-private-endpoint | PASS | viaPrivateEndpoint=true connection=pe-apim-xxxxx-connection callerIp=10.70.5.75 |
| private-vnet | APIM-03-fabric-rest-workspace | PASS | APIM -> Fabric REST private endpoint: rayfin-fabric-pl-e2e |
| private-vnet | APIM-04-fabric-rest-items | PASS | APIM listed items including lh_rayfin_pl |
| private-vnet | APIM-05-onelake-file | PASS | APIM -> OneLake private endpoint returned canary.json |
| private-vnet | APIM-00-sql-api-warmup | INFO | SQL API warm-up returned HTTP 200 after 0s |
| private-vnet | APIM-06-sql-canary | PASS | APIM -> SQL API -> Fabric SQL private endpoint (487 ms) |
| private-vnet | APIM-07-sql-products | PASS | 12 products |
| private-vnet | APIM-08-sql-sales-by-category | PASS | top=Watercraft revenue=8792 |
| private-vnet | APIM-09-sql-api-private-dns | PASS | {sql-endpoint}.z{xy}.datawarehouse.fabric.microsoft.com=10.70.1.5; {workspace-id}.z{xy}.w.api.fabric.microsoft.com=10.70.1.4; {workspace-id}.z{xy}.dfs.fabric.microsoft.com=10.70.1.7; {workspace-id}.z{xy}.onelake.fabric.microsoft.com=10.70.1.6; {workspace-id}.z{xy}.blob.fabric.microsoft.com=10.70.1.8; {sql-endpoint}.z{xy}.datawarehouse.fabric.microsoft.com=10.70.1.5 |
| private-vnet | APIM-10-rejects-path-traversal | PASS | Seed file name validation returned 400 |
| private-vnet | APIM-11-foundry-rejects-missing-token | PASS | POST /foundry/chat without a token returned 401 |
| private-vnet | APIM-12-foundry-chat-via-private-endpoints | PASS | answer='RAYFIN-VNET-XFDDFJXI' model=gpt-5.4-nano-2026-03-17 via pe-apim-xxxxx-connection -> aif-rayfinpl-xxxxx.openai.azure.com |
| foundry-agent | AGENT-01-create-agent | PASS | rayfin-fabric-private-link-agent version 2 on gpt-5.4-nano with OpenAPI tool via project MI connection |
| foundry-agent | AGENT-02-sql-canary-via-apim | PASS | answer='RAYFIN-PL-MLVJNYPJYB' via getCanaryCodeFromSql (5.2s, attempt 1) |
| foundry-agent | AGENT-03-onelake-canary-via-apim | PASS | answer='RAYFIN-PL-MLVJNYPJYB' via readLakehouseSeedFile (4.6s, attempt 1) |
| foundry-agent | AGENT-04-product-and-revenue-answer | PASS | answer='count=12; top=Watercraft' via listProducts, getSalesByCategory (6.5s, attempt 1) |
| foundry-agent | AGENT-05-gateway-diagnostics-call | PASS | answer='via=true; ip=10.70.4.90' via getGatewayDiagnostics (4.5s, attempt 1) |
| foundry-agent | AGENT-06-tool-traffic-from-agent-subnet | PASS | APIM saw callerIp=10.70.4.90 (agent subnet 10.70.4.0/24: True), viaPrivateEndpoint=True, connection=pe-apim-xxxxx-connection, caller=project MI: True |
| rayfin-app | RAYFIN-01-rayfin-session | PASS | Exchanged a delegated Entra token (rayfin-cli-cache, aud `https://analysis.windows.net/powerbi/api`, Item.Execute.All=True) for a Rayfin session; functions and data are called through the Rayfin backend like the app frontend |
| rayfin-app | RAYFIN-02-direct-call-blocked | PASS | Rayfin function runtime (FlexConsumption, westus3) resolved APIM to {public-ip}, APIM rejected it as public traffic from {public-ip}, and TCP to the APIM private endpoint 10.70.1.18:443 failed (No TCP connection within 6000 ms) |
| rayfin-app | RAYFIN-03-start-bridge | PASS | startFoundryBridge ran notebook job {id} as the Rayfin app identity, the app item owner (request {id}) |
| rayfin-app | RAYFIN-04-bridge-answer | PASS | getFoundryBridgeResult returned Foundry's answer 'RAYFIN-APP-FDN7NUJX-NB' after 190 s (model gpt-5.4-nano-2026-03-17) |
| rayfin-app | RAYFIN-05-bridge-used-fabric-managed-private-endpoint | PASS | Notebook resolved APIM to 10.250.0.7; APIM saw connection {id}.mpe-apim-foundry-gateway-conn from 10.0.0.4, viaPrivateEndpoint=True |
| rayfin-app | RAYFIN-06-bridge-identity | PASS | APIM validated a token for the Rayfin app identity (app item owner match=True, aud `https://analysis.windows.net/powerbi/api`); signed-in user is the owner=True; APIM called Foundry aif-rayfinpl-xxxxx.openai.azure.com with its managed identity |
| rayfin-app | RAYFIN-07-sql-direct-write | PASS | The app wrote the prompt straight to its SQL database (FoundryRequest create through the Rayfin data API, 190 ms) and read the row back under the owner-only row policy |
| rayfin-app | RAYFIN-08-sql-bridge-cold-start | PASS | ensureBridgeServer started the bridge server notebook (run {id}); the first answer 'RAYFIN-APP-FDN7NUJX-SQL1' arrived after 141.4 s, including the notebook start (7 ensureBridgeServer call(s)) |
| rayfin-app | RAYFIN-09-sql-bridge-private-path | PASS | Bridge server resolved APIM to 10.250.0.7; APIM saw connection {id}.mpe-apim-foundry-gateway-conn from 10.0.64.4, viaPrivateEndpoint=True; token aud `https://analysis.windows.net/powerbi/api`, model gpt-5.4-nano-2026-03-17, APIM and Foundry took 2.747 s |
| rayfin-app | RAYFIN-10-sql-bridge-warm-latency | PASS | 3 sequential prompts answered in 4.5, 3.8, 3.7 s end to end (create row, ensureBridgeServer, poll the row every second) |
| rayfin-app | RAYFIN-11-sql-bridge-parallel | PASS | 5 prompts sent at once were all answered; the batch took 5.9 s (3.7, 4.6, 4.5, 4.7, 5.9 s each) |
| rayfin-app | RAYFIN-12-sql-answer-fields-protected | PASS | Creating a row with status Completed and an answer as the signed-in user was rejected by the data API (GraphQL errors: Unauthorized due to one or more fields in this mutation.) |
| rayfin-app | RAYFIN-13-sql-bridge-heartbeat | PASS | The app read the BridgeServer heartbeat through the data API: state Running, job instance {id} (the run ensureBridgeServer reported: True), 4 processed, last heartbeat 15 s ago, runtime python 3.12.12, 2 vCores |
| rayfin-app | RAYFIN-14-sql-bridge-graceful-stop | PASS | A stop request written to dbo.BridgeServers stopped the server in 10 s (final heartbeat: Stopped/stopped-by-request/9) |
