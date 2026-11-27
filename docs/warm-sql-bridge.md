---
title: Warm SQL bridge from a Rayfin app to a private APIM gateway and Foundry
description: Recommended path for a Microsoft Fabric app (Project Rayfin) to reach Azure API Management and Microsoft Foundry over private endpoints in seconds, by writing prompts directly to the app's SQL database and answering them from an always-on Fabric notebook
ms.date: 2026-11-27
ms.topic: concept
keywords:
  - microsoft fabric
  - fabric apps
  - rayfin
  - managed private endpoint
  - sql database in fabric
  - api management
  - microsoft foundry
---

## Why this path exists

Rayfin functions run as Fabric User Data Functions on Microsoft-managed compute with public egress. They can't reach a private endpoint, so a Rayfin app can't call a private Azure API Management (APIM) gateway directly. Fabric notebooks can: a workspace managed private endpoint gives Spark and Python notebooks a private route to APIM.

Running one notebook per request works, but every request then waits for a notebook session. Workspaces with a managed virtual network can't use Fabric's prewarmed starter pools, so each session needs an on-demand cluster, which took 2 to 3 minutes in testing.

The warm SQL bridge pays that start-up cost once instead of per request:

* The app writes each prompt directly to its own SQL database through the Rayfin data API.
* An always-on Python notebook in the bridge workspace claims new prompts, calls APIM through the managed private endpoint, and writes each answer back to the same row.
* The app reads the answer from SQL. Once the bridge is warm, a prompt is answered in about 3 to 5 seconds.
* When no prompts arrive for 15 minutes, the notebook stops itself. The next prompt starts it again.

## Architecture

```text
Browser: Rayfin app (signed-in user, Fabric brokered sign-in)
  1. client.data.FoundryRequest.create(prompt)  -> Rayfin data API -> app SQL database: dbo.FoundryRequests (Pending)
  2. client.functions.ensureBridgeServer()      -> Fabric job API: start the server notebook unless it's queued or running
  3. client.data.FoundryRequest.select(...)     <- polls the row every second until it's Completed or Failed

Bridge workspace (managed virtual network)
  nb_rayfin_foundry_bridge_server (Python notebook, 2 vCores, runs as the Rayfin app owner)
    a. claims Pending rows       -> app SQL database (TDS, ODBC Driver 18, Entra token for the notebook identity)
    b. POST /foundry/chat        -> Fabric managed private endpoint -> APIM (public access disabled)
                                    -> APIM outbound VNet integration -> Foundry private endpoint -> gpt-5.4-nano
    c. writes the answer         -> same row: status, answer, gateway evidence, completedAt
    d. heartbeat every 5 seconds -> app SQL database: dbo.BridgeServers
```

Prompts and answers never travel over a public route to APIM or Foundry. The SQL connection from the notebook uses the Fabric SQL database's TDS endpoint with TLS and Microsoft Entra authentication, like any other client of that database.

## Components

| Component | Location | Role |
| --- | --- | --- |
| `FoundryRequest` entity | [rayfin/data/FoundryRequest.ts](../src/rayfin-app/rayfin/data/FoundryRequest.ts) | Table `dbo.FoundryRequests`: one row per prompt with status, answer, gateway evidence, and timestamps |
| `BridgeServer` entity | [rayfin/data/BridgeServer.ts](../src/rayfin-app/rayfin/data/BridgeServer.ts) | Table `dbo.BridgeServers`: the server's heartbeat, readable by signed-in users |
| Data service | [rayfin.yml](../src/rayfin-app/rayfin/rayfin.yml) | `services.data` with `dialect: mssql`; `rayfin up` creates the SQL database child item and applies the schema |
| `ensureBridgeServer` function | [function_app.ts](../src/rayfin-app/rayfin/functions/src/function_app.ts) | Starts the server notebook through the Fabric job API unless a run is queued or in progress |
| Server notebook | [rayfin_foundry_bridge_server.ipynb](../src/fabric-bridge/rayfin_foundry_bridge_server.ipynb) | Python notebook loop: claim, call APIM, write back, heartbeat, stop when idle |
| Frontend | [main.ts](../src/rayfin-app/src/main.ts) | **Ask through the warm bridge (SQL)**: writes the row, calls `ensureBridgeServer`, polls the row, and shows the bridge status |
| Test client | [invoke-bridge.mjs](../src/rayfin-app/scripts/invoke-bridge.mjs) | Drives the same flow from Node.js for the end-to-end tests |
| Settings | [config/settings.json](../config/settings.json) | `bridge.serverNotebookName`, `serverIdleExitMinutes`, `serverMaxMinutes`, `serverMaxWorkers` |

## Request lifecycle

1. The app creates a `FoundryRequest` row with the prompt, `status = 'Pending'`, `createdAt`, and `owner_id` set to the signed-in user's ID (`client.auth.getSession().user.id`). The Rayfin data API (Data API Builder) checks the row policy and writes the row to the app's SQL database.
2. The app calls `ensureBridgeServer`. The function lists the server notebook's job runs, following every page of the list, and starts a new run only when none is queued or in progress. It returns `Starting` or `Running` with the run's job instance ID.
3. The server claims up to `max_workers` Pending rows in one statement and marks them `Processing`:

    ```sql
    WITH next AS (
        SELECT TOP (?) id, prompt, status, pickedUpAt
        FROM dbo.FoundryRequests WITH (READPAST, UPDLOCK, ROWLOCK)
        WHERE status = N'Pending'
        ORDER BY createdAt
    )
    UPDATE next SET status = N'Processing', pickedUpAt = SYSUTCDATETIME()
    OUTPUT CONVERT(nvarchar(36), inserted.id), inserted.prompt;
    ```

    `READPAST` and `UPDLOCK` let more than one server instance claim different rows without blocking each other, so an accidental double start can't process a prompt twice.
4. A worker thread posts the prompt to the APIM Foundry gateway with a Power BI audience token (`notebookutils.credentials.getToken('pbi')`). APIM accepts the call only through a private endpoint connection and only for allow-listed object IDs, then calls Foundry with its managed identity.
5. The server writes `status`, `answer`, `gateway` (JSON evidence from APIM: the private endpoint connection, caller IP, token audience, model, and timings), `error`, and `completedAt` to the row.
6. The app polls the row through the data API every second. While the row stays Pending, it calls `ensureBridgeServer` again every 20 seconds, in case the server stopped for idleness as the prompt arrived.

## Data model and permissions

Rayfin creates one table per entity, named with the pluralized entity name, in the `dbo` schema.

| Column | Type | Written by |
| --- | --- | --- |
| `id` | `uniqueidentifier` | App (client-generated UUID) |
| `prompt` | `nvarchar(2000)` | App |
| `status` | `nvarchar(10)`: `Pending`, `Processing`, `Completed`, `Failed` | App (`Pending`), then the server |
| `answer` | `nvarchar(4000)` | Server |
| `gateway` | `nvarchar(4000)`, JSON | Server |
| `error` | `nvarchar(1000)` | Server |
| `createdAt` | `datetime2` | App (client clock) |
| `pickedUpAt`, `completedAt` | `datetime2` | Server (SQL clock, UTC) |
| `owner_id` | `nvarchar(128)` | App: the signed-in user's Rayfin user ID |

The entity declares two rules for signed-in users:

* **Create:** allowed only when `owner_id` equals the caller's `sub` claim, and only for the `id`, `prompt`, `status`, `createdAt`, and `owner_id` fields. An attempt to create a row with an answer fails with `Unauthorized due to one or more fields in this mutation`.
* **Read:** only rows whose `owner_id` equals the caller's `sub` claim.

Users can't update or delete rows. The server writes answers directly over TDS as the app owner, which bypasses the data API rules by design. `BridgeServer` is readable by every signed-in user and written only by the server.

The heartbeat table `dbo.BridgeServers` has one row per `server_id`:

| Column | Meaning |
| --- | --- |
| `id` | The `server_id` parameter |
| `state` | `Running` or `Stopped` |
| `jobInstanceId` | Fabric job instance of the server run. `notebookutils.runtime.context` has no documented key for it, so the notebook finds its own `InProgress` run through the job API. |
| `startedAt` | When the notebook code started (UTC), after the session start-up |
| `lastBeatAt` | Last heartbeat (SQL clock, UTC) |
| `processed` | Prompts this run answered |
| `reason` | Why the run stopped: `idle`, `max-lifetime`, or `stopped-by-request`; `stop-requested` while a stop request is pending |
| `runtime` | Python version and vCores of the session |

> [!NOTE]
> `createdAt` comes from the client's clock and only orders the queue. Use `pickedUpAt` and `completedAt`, which come from the SQL clock, for latency measurements. A workstation clock that was 9 seconds fast made `pickedUpAt - createdAt` negative during testing.

## Bridge server lifecycle

| Phase | Behavior |
| --- | --- |
| Start | `ensureBridgeServer` submits a `RunNotebook` job with the parameters below. The Python session starts on demand inside the managed virtual network, which took 65 to 135 seconds in testing. |
| Startup | The notebook resolves the app's SQL database through the Fabric REST API (display name = Rayfin item name), looks up its own job instance through the job API, connects with ODBC Driver 18 and `notebookutils.credentials.getToken('sql')`, returns stale `Processing` rows to the queue, and writes its first heartbeat. |
| Running | Every `poll_seconds` (1 second) it claims free work, and it writes finished answers as soon as a worker completes. Every 5 seconds it writes a heartbeat and checks for a stop request. Rows stuck in `Processing` for 5 minutes return to `Pending`. |
| Idle stop | With no work for `idle_exit_minutes` (15), the loop exits and writes `state = 'Stopped'`, `reason = 'idle'`. |
| Maximum lifetime | After `max_minutes` (1440) it exits with `reason = 'max-lifetime'`. Fabric notebook jobs run at most 7 days. |
| Requested stop | Setting the heartbeat row to `state = 'Stopped'` and `reason = 'stop-requested'` makes the server finish in-flight prompts and exit within about 5 seconds, with `reason = 'stopped-by-request'`. |
| Cancel | `Stop-BridgeServer` in [RayfinCommon.psm1](../scripts/lib/RayfinCommon.psm1) cancels the job. The heartbeat then goes stale, and the app treats the bridge as stopped. |

Server notebook parameters, set by `ensureBridgeServer` from [bridge-config.ts](../src/rayfin-app/rayfin/functions/src/bridge-config.example.ts):

| Parameter | Default | Meaning |
| --- | --- | --- |
| `workspace_id` | Bridge workspace | Workspace with the app and its SQL database |
| `sql_database_name` | Rayfin item name | Display name of the app's SQL database item |
| `apim_foundry_base` | `https://<apim>.azure-api.net/foundry` | APIM Foundry gateway API, reachable only through private endpoints |
| `server_id` | `00000000-0000-0000-0000-000000000001` | Heartbeat row ID |
| `poll_seconds` | `1.0` | Queue polling interval |
| `idle_exit_minutes` | `15` | Minutes without prompts before the server stops; `0` disables the idle stop |
| `max_minutes` | `1440` | Maximum minutes per run |
| `max_workers` | `4` | Prompts processed in parallel |

To stop the server gracefully, run this against the app's SQL database:

```sql
UPDATE dbo.BridgeServers
SET state = N'Stopped', reason = N'stop-requested'
WHERE id = '00000000-0000-0000-0000-000000000001';
```

To check it:

```sql
SELECT state, reason, jobInstanceId, processed, runtime, startedAt, lastBeatAt FROM dbo.BridgeServers;
SELECT status, COUNT(*) AS requests FROM dbo.FoundryRequests GROUP BY status;
```

## Security

* **Network:** APIM has public network access disabled. The notebook reaches it only through the bridge workspace's managed private endpoint, and APIM reports the private endpoint connection, caller IP, and token on every answer. APIM calls Foundry through Foundry's private endpoint.
* **Identity:** Rayfin functions use the app identity, which is the owner of the Fabric app item. `ensureBridgeServer` starts the notebook as that owner, and the notebook calls APIM and SQL as the owner. Any user who can run the app can make the owner's notebook call Foundry, so grant app access deliberately and keep the APIM allow list (`fabric.bridgeCallerObjectIds`) to the app owner.
* **Data:** users can create prompts only for themselves, read only their own rows, and can't write answers. Prompts and answers stay in the app's SQL database until you delete them, so add retention if prompts may contain sensitive data.
* **Workspace roles:** workspace Admins, Members, and Contributors can open the SQL database directly and see every row. Keep the bridge workspace membership small.
* **Outbound protection:** the notebook reaches the app's SQL database over the Fabric SQL database's TDS endpoint. Turning on workspace outbound access protection wasn't tested with this path and may block that connection.

## Performance

Measured on an F64 capacity in West US 3 with `gpt-5.4-nano` across four test runs on 2026-11-27 (45 prompts on the warm path), driving the deployed app through the Rayfin backend from a workstation. See [test-results.md](test-results.md) for the per-test report of the last run.

| Measurement | Result |
| --- | --- |
| First prompt with the server stopped (cold start) | 78 to 141 seconds, mostly the notebook session start |
| Sequential prompts with the server warm | 2.6 to 4.6 seconds each |
| Parallel prompts with the server warm | 5 prompts answered within 5.9 to 6.8 seconds; 3.4 to 6.8 seconds each |
| Server time per prompt (claim to answer written) | 2.1 to 3.3 seconds, average 2.6 |
| APIM plus Foundry time per prompt | 2.1 to 3.3 seconds, average 2.6; writing the answer to SQL added about 10 milliseconds |
| One notebook run per request (for comparison) | 172 to 192 seconds |

Most of the warm time is the model call. The rest is the data API write, the `ensureBridgeServer` call, and up to one second of polling on each side.

## Cost

While the server runs it uses capacity units (CUs) on the Fabric capacity:

* **Python notebook:** 2 vCores. Fabric bills Spark at 2 vCores per CU, so this is about 1 CU, or about USD 0.18 per hour at the West US 3 pay-as-you-go rate. A separate Python notebook rate wasn't documented.
* **SQL database:** the server queries the app's SQL database every second, which keeps the database's compute active while the bridge runs. One CU equals 0.383 SQL database vCores; check the Capacity Metrics app for actual usage.
* **Data API:** each GraphQL read and write consumes CUs at 10 CUs per hour of processing time.

The idle stop turns all three off 15 minutes after the last prompt. Raise `serverIdleExitMinutes` for steadier latency, or lower it to save capacity.

## Operations

| Task | How |
| --- | --- |
| Deploy | `./scripts/Deploy-FabricBridge.ps1` (server notebook) and `./scripts/Deploy-RayfinApp.ps1` (data service, function, frontend) |
| Change the idle timeout, lifetime, or parallelism | Edit `bridge.serverIdleExitMinutes`, `serverMaxMinutes`, or `serverMaxWorkers` in `config/settings.local.json`, then rerun `Deploy-RayfinApp.ps1` |
| Test | `./scripts/Invoke-EndToEndTests.ps1` runs tests `RAYFIN-07` through `RAYFIN-14` |
| Watch runs | Monitoring hub in the Fabric portal, item `nb_rayfin_foundry_bridge_server` |
| Stop | The graceful SQL stop above, or `Stop-BridgeServer -Bridge (Get-RayfinState).bridge` after importing `scripts/lib/RayfinCommon.psm1` |

## Findings

* **`connect_to_artifact` fails for this database:** `notebookutils.data.connect_to_artifact(<database>, <workspace>, 'SQLDatabase')` failed inside the managed virtual network with `SSL Provider: certificate verify failed: subject name does not match host name`. A direct ODBC Driver 18 connection to `<server>.database.fabric.microsoft.com` with full certificate validation worked, using a token from `notebookutils.credentials.getToken('sql')`. The `sql` audience key isn't in the documented key list, but the token has audience `https://database.windows.net`, and `https://database.windows.net/` works as a key too.
* **Python notebooks use the managed private endpoint:** Python (non-Spark) notebooks run inside the workspace managed virtual network and reach APIM through its managed private endpoint, like Spark notebooks. They started in 65 to 135 seconds with 2 vCores, compared with about 3 minutes for the default PySpark session with 16 vCores.
* **Pluralized table names:** Rayfin entity `FoundryRequest` becomes table `dbo.FoundryRequests`, with property names as column names. Workspace Admins are `db_owner` in the app's SQL database.
* **Optional entity fields:** in `@microsoft/rayfin-core` 2.1.0, optional fields must be typed `T | undefined`. `| null` fails the decorator type check, although the guide suggests it. Always set `max` on `@text` fields to avoid `NVARCHAR(MAX)` columns.
* **Field-restricted create:** a create rule with an `include` list rejects any other field in the mutation instead of ignoring it.
* **`rayfin up` edits `rayfin.yml`:** each deploy adds the environment's hosting URL to `allowedRedirectUris`. `Deploy-RayfinApp.ps1` restores the committed file afterward; the backend keeps the URL.
* **Non-atomic OneLake writes:** `notebookutils.fs.put` creates, appends, and flushes in separate steps, so a fast reader can see an empty file. SQL rows avoid the problem. The one-notebook-per-request path now writes a `.part` file and renames it.
* **No job instance ID in the runtime context:** `notebookutils.runtime.context` has no documented key for the Fabric job instance. In a job run, `currentRunId` (documented for reference runs only) held an ID that didn't match the job instance, so the server notebook looks up its own `InProgress` run through the job API instead.
* **Paginated job instance list:** the List Item Job Instances API is paginated, keeps up to 100 recent completed runs, and doesn't document its sort order; in testing it returned the newest run first. `ensureBridgeServer`, `Stop-BridgeServer`, and the server notebook follow every page, so they can't miss an active run and start a second server by mistake.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| The prompt stays `Pending` | The server is starting (allow up to about 2.5 minutes) or failed to start. Check the run in the Monitoring hub. The app calls `ensureBridgeServer` again every 20 seconds. |
| The server run fails at startup | Check that the app's SQL database exists (`services.data` in `rayfin.yml`) and that its display name matches `bridge.rayfinItemName`. |
| `Unauthorized due to one or more fields in this mutation` | The client sent a field that the create rule doesn't include. Send only `id`, `prompt`, `status`, `createdAt`, and `owner_id`. |
| Rows show `Failed` with HTTP 401 or 403 in `gateway` | APIM rejected the token. The app owner's object ID must be in `fabric.bridgeCallerObjectIds`. |
| The app shows the bridge as stopped while it answers | The heartbeat is older than 30 seconds. Check the clock on the client and the server's heartbeat errors in the notebook output. |
| Rows stay `Processing` | A server stopped mid-request. Rows return to `Pending` after 5 minutes when a server is running. |

## Alternatives considered

| Option | Outcome |
| --- | --- |
| One notebook per request | Works, about 3 minutes per prompt. Kept as the comparison path and the simplest option for rare requests. |
| Always-on notebook with a OneLake folder queue | Worked in testing (about 5 seconds warm), but needed atomic file writes and has no transactions. The SQL table gives atomic claims, row-level permissions, and a direct write from the app. |
| Custom live pools | Prehydrated clusters that start in about 5 to 10 seconds during a scheduled window. They can only be configured in the Fabric portal, and the documentation doesn't say whether they work with a managed virtual network. Not tested. |
| Livy API sessions | Keep a Spark session and submit statements, but the token needs the Lakehouse and Code scopes, which neither Azure CLI nor the Rayfin CLI can get, and sessions expire after 20 idle minutes. Not tested. |
