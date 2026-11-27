#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Creates the Fabric side of the Rayfin bridge: workspace, lakehouse, managed private endpoint to APIM, and notebook.
.DESCRIPTION
    Rayfin functions run on Microsoft-managed compute with public egress and can't reach private endpoints. Fabric
    notebooks can, through a workspace managed private endpoint (MPE). This script:
      1. Creates (or reuses) the bridge workspace on the configured capacity and a lakehouse for results.
      2. Creates an MPE to the APIM gateway (REST API only; the portal doesn't support APIM targets) with the APIM
         host as its FQDN, approves the pending connection on APIM, and waits for it to be usable.
      3. Creates (or updates) the PySpark bridge notebook from src/fabric-bridge/rayfin_foundry_bridge.ipynb (one
         notebook run per request) and the Python warm bridge server notebook from
         src/fabric-bridge/rayfin_foundry_bridge_server.ipynb (always on while in use, reads the app SQL database).
      4. Optionally runs the one-shot notebook once to prove Fabric -> MPE -> APIM -> Foundry works.
    The bridge workspace keeps public inbound access, because the Rayfin function calls the Fabric REST API publicly.
.PARAMETER SmokeTest
    Runs the notebook once and verifies the answer and the gateway evidence.
.EXAMPLE
    ./scripts/Deploy-FabricBridge.ps1 -SmokeTest
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$SmokeTest
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Get-OrCreateBridgeWorkspace {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$Capacity)
    $name = $Settings.bridge.workspaceName
    $workspace = (Invoke-FabricRequest -Method GET -Path 'workspaces').Content.value | Where-Object { $_.displayName -eq $name } | Select-Object -First 1
    if (-not $workspace) {
        $body = @{ displayName = $name; description = 'Rayfin app + notebook bridge to a private APIM gateway in front of Foundry.'; capacityId = $Capacity.id }
        $workspace = (Invoke-FabricRequest -Method POST -Path 'workspaces' -Body $body).Content
        Write-Ok "Created workspace $name ($($workspace.id))"
    }
    else {
        Write-Ok "Reusing workspace $name ($($workspace.id))"
    }
    return $workspace
}

function Get-OrCreateItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$Collection,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][hashtable]$Body
    )
    $item = (Invoke-FabricRequest -Method GET -Path "workspaces/$WorkspaceId/$Collection").Content.value | Where-Object { $_.displayName -eq $Name } | Select-Object -First 1
    if ($item) { Write-Ok "Reusing $Collection item $Name ($($item.id))"; return @{ item = $item; created = $false } }
    $result = Invoke-FabricRequest -Method POST -Path "workspaces/$WorkspaceId/$Collection" -Body $Body
    $item = if ($result.Content.id) { $result.Content } else { (Invoke-FabricRequest -Method GET -Path "workspaces/$WorkspaceId/$Collection").Content.value | Where-Object { $_.displayName -eq $Name } | Select-Object -First 1 }
    Write-Ok "Created $Collection item $Name ($($item.id))"
    return @{ item = $item; created = $true }
}

function Get-NotebookDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FileName,
        [string]$WorkspaceId,
        [string]$LakehouseId,
        [string]$LakehouseName
    )
    $notebook = Get-Content -Raw -Path (Join-Path (Get-RayfinRepoRoot) "src/fabric-bridge/$FileName") | ConvertFrom-Json -AsHashtable
    if ($LakehouseId) {
        $notebook.metadata.dependencies = @{
            lakehouse = @{
                default_lakehouse              = $LakehouseId
                default_lakehouse_name         = $LakehouseName
                default_lakehouse_workspace_id = $WorkspaceId
            }
        }
    }
    $json = $notebook | ConvertTo-Json -Depth 30
    return @{
        format = 'ipynb'
        parts  = @(
            @{
                path        = 'notebook-content.ipynb'
                payload     = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
                payloadType = 'InlineBase64'
            }
        )
    }
}

function Approve-ApimPrivateEndpointConnection {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ApimId, [Parameter(Mandatory)][string]$RequestMessage)
    $deadline = (Get-Date).AddMinutes(20)
    while ((Get-Date) -lt $deadline) {
        $connections = @(Invoke-AzJson -Arguments @('network', 'private-endpoint-connection', 'list', '--id', $ApimId))
        # Wrap in @() so a single (hashtable) match is still indexed as an array element.
        $approved = @($connections | Where-Object { $_.properties.privateLinkServiceConnectionState.status -eq 'Approved' -and $_.properties.privateLinkServiceConnectionState.description -eq $RequestMessage })
        if ($approved.Count -gt 0) { Write-Ok "APIM private endpoint connection $($approved[0].name) is approved"; return $approved[0] }
        $pending = $connections | Where-Object { $_.properties.privateLinkServiceConnectionState.status -eq 'Pending' } | Select-Object -First 1
        if ($pending) {
            Invoke-AzJson -Arguments @(
                'network', 'private-endpoint-connection', 'approve', '--id', $pending.id,
                '--description', $RequestMessage
            ) | Out-Null
            Write-Ok "Approved APIM private endpoint connection $($pending.name) (Fabric managed private endpoint)"
            return $pending
        }
        Write-Info 'Waiting for the Fabric managed private endpoint connection request to reach APIM...'
        Start-Sleep -Seconds 20
    }
    throw 'Timed out waiting for the Fabric managed private endpoint connection on APIM.'
}

function Wait-ManagedPrivateEndpoint {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$MpeId)
    $deadline = (Get-Date).AddMinutes(30)
    while ((Get-Date) -lt $deadline) {
        $mpe = (Invoke-FabricRequest -Method GET -Path "workspaces/$WorkspaceId/managedPrivateEndpoints/$MpeId").Content
        Write-Info "Managed private endpoint: provisioning=$($mpe.provisioningState) connection=$($mpe.connectionState.status)"
        if ($mpe.provisioningState -eq 'Succeeded' -and $mpe.connectionState.status -eq 'Approved') { return $mpe }
        if ($mpe.provisioningState -eq 'Failed') { throw "Managed private endpoint failed: $($mpe | ConvertTo-Json -Depth 5 -Compress)" }
        Start-Sleep -Seconds 30
    }
    throw 'Timed out waiting for the managed private endpoint to be approved and provisioned.'
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Deploying the Fabric bridge (workspace, lakehouse, managed private endpoint, notebook)'
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        if (-not $state.infra) { throw 'Deploy the Azure infrastructure first (Deploy-Infrastructure.ps1).' }

        $capacity = (Invoke-FabricRequest -Method GET -Path 'capacities').Content.value |
            Where-Object { $_.displayName -eq $settings.fabric.capacityName } | Select-Object -First 1
        if (-not $capacity) { throw "Capacity $($settings.fabric.capacityName) not found." }

        $workspace = Get-OrCreateBridgeWorkspace -Settings $settings -Capacity $capacity
        $workspaceId = $workspace.id

        $lakehouse = (Get-OrCreateItem -WorkspaceId $workspaceId -Collection 'lakehouses' -Name $settings.bridge.lakehouseName -Body @{
                displayName = $settings.bridge.lakehouseName
                description = 'Results written by the Rayfin bridge notebook.'
            }).item

        Write-Step 'Creating the managed private endpoint to the APIM gateway'
        $mpeName = $settings.bridge.managedPrivateEndpointName
        $requestMessage = "Fabric workspace $($settings.bridge.workspaceName) bridge to the APIM Foundry gateway"
        $mpe = (Invoke-FabricRequest -Method GET -Path "workspaces/$workspaceId/managedPrivateEndpoints").Content.value | Where-Object { $_.name -eq $mpeName } | Select-Object -First 1
        if ($mpe -and $mpe.provisioningState -eq 'Failed') {
            throw "Managed private endpoint $mpeName is in the Failed state. Delete it, wait 15 minutes (Fabric requirement), and rerun, or set bridge.managedPrivateEndpointName to a new name."
        }
        if (-not $mpe) {
            # APIM's private link group ID is case-sensitive: 'gateway' (as shown in some docs) fails with UnsupportedGroupIdsForPrivateEndpoint.
            $body = @{
                name                        = $mpeName
                targetPrivateLinkResourceId = $state.infra.apim.id
                targetSubresourceType       = 'Gateway'
                requestMessage              = $requestMessage
                targetFQDNs                 = @($state.infra.apim.gatewayHost)
            }
            $mpe = (Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/managedPrivateEndpoints" -Body $body).Content
            Write-Ok "Requested managed private endpoint $mpeName -> $($state.infra.apim.name) (gateway, FQDN $($state.infra.apim.gatewayHost))"
        }
        else {
            Write-Ok "Reusing managed private endpoint $mpeName ($($mpe.id))"
        }
        $connection = Approve-ApimPrivateEndpointConnection -ApimId $state.infra.apim.id -RequestMessage $requestMessage
        $mpe = Wait-ManagedPrivateEndpoint -WorkspaceId $workspaceId -MpeId $mpe.id
        Write-Ok "Managed private endpoint approved and provisioned"

        Write-Step 'Creating the bridge notebook'
        $definition = Get-NotebookDefinition -FileName 'rayfin_foundry_bridge.ipynb' -WorkspaceId $workspaceId -LakehouseId $lakehouse.id -LakehouseName $settings.bridge.lakehouseName
        $notebookResult = Get-OrCreateItem -WorkspaceId $workspaceId -Collection 'notebooks' -Name $settings.bridge.notebookName -Body @{
            displayName = $settings.bridge.notebookName
            description = 'Calls the private APIM Foundry gateway through the managed private endpoint for the Rayfin app.'
            definition  = $definition
        }
        $notebook = $notebookResult.item
        if (-not $notebookResult.created) {
            Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/notebooks/$($notebook.id)/updateDefinition" -Body @{ definition = $definition } | Out-Null
            Write-Ok 'Updated the notebook definition'
        }

        Write-Step 'Creating the warm bridge server notebook (Python)'
        $serverDefinition = Get-NotebookDefinition -FileName 'rayfin_foundry_bridge_server.ipynb'
        $serverResult = Get-OrCreateItem -WorkspaceId $workspaceId -Collection 'notebooks' -Name $settings.bridge.serverNotebookName -Body @{
            displayName = $settings.bridge.serverNotebookName
            description = 'Always-on bridge: claims prompts from the Rayfin app SQL database and calls the private APIM Foundry gateway.'
            definition  = $serverDefinition
        }
        $serverNotebook = $serverResult.item
        if (-not $serverResult.created) {
            Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/notebooks/$($serverNotebook.id)/updateDefinition" -Body @{ definition = $serverDefinition } | Out-Null
            Write-Ok 'Updated the server notebook definition'
        }

        $bridge = @{
            workspaceId                = $workspaceId
            workspaceName              = $settings.bridge.workspaceName
            lakehouseId                = $lakehouse.id
            lakehouseName              = $settings.bridge.lakehouseName
            notebookId                 = $notebook.id
            notebookName               = $settings.bridge.notebookName
            serverNotebookId           = $serverNotebook.id
            serverNotebookName         = $settings.bridge.serverNotebookName
            managedPrivateEndpointId   = $mpe.id
            managedPrivateEndpointName = $mpeName
            apimConnectionName         = $connection.name
            resultRoot                 = "abfss://$workspaceId@onelake.dfs.fabric.microsoft.com/$($lakehouse.id)/Files/rayfin-bridge/results"
            apimFoundryBaseUrl         = $state.infra.apim.foundryGatewayBaseUrl
        }
        Update-RayfinState -Update { param($s) $s.bridge = $bridge }

        if ($SmokeTest) {
            Write-Step 'Smoke test: running the notebook (Fabric -> managed private endpoint -> APIM -> Foundry)'
            $nonce = "RAYFIN-BRIDGE-$(New-RayfinSecret -Length 8)".ToUpperInvariant()
            $run = Invoke-BridgeNotebook -Bridge $bridge -Prompt "Reply with exactly this text and nothing else: $nonce"
            $answer = $run.result.response.answer
            $gateway = $run.result.response.gateway
            Write-Info "Answer: $answer"
            Write-Info "Gateway: viaPrivateEndpoint=$($gateway.viaPrivateEndpoint) connection=$($gateway.privateEndpointConnection) callerIp=$($gateway.callerIp) aud=$($gateway.tokenAudience)"
            if ($run.result.status -ne 'Succeeded' -or $answer -notmatch [regex]::Escape($nonce)) { throw "Bridge smoke test failed: $($run.result | ConvertTo-Json -Depth 10 -Compress)" }
            Write-Ok "Bridge smoke test passed in $([int]$run.elapsedSeconds) s (notebook job $($run.jobInstanceId))"
        }
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Deploy-FabricBridge failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
