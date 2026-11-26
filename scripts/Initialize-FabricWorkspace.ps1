#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Creates and seeds the Fabric workspace used by the private link test.
.DESCRIPTION
    Creates (or reuses) a workspace on the configured F SKU capacity, creates a lakehouse, uploads seed files
    (products, sales, and a random canary code) to Files/seed through OneLake, loads them into Delta tables,
    waits for the SQL analytics endpoint, and records the workspace private link SQL host name.
    Run this before public access to the workspace is denied.
.PARAMETER Force
    Re-uploads seed data and generates a new canary code even when the workspace was already seeded.
.EXAMPLE
    ./scripts/Initialize-FabricWorkspace.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Get-FabricCollection {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $items = @()
    $next = $Path
    while ($next) {
        $page = (Invoke-FabricRequest -Method GET -Path $next).Content
        $items += @($page.value)
        $next = $page.continuationUri
    }
    return $items
}

function Get-OrCreateWorkspace {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$Capacity)
    $workspace = Get-FabricCollection -Path 'workspaces' | Where-Object { $_.displayName -eq $Settings.fabric.workspaceName } | Select-Object -First 1
    if (-not $workspace) {
        $body = @{
            displayName = $Settings.fabric.workspaceName
            description = 'Rayfin end-to-end test: workspace-level private link with APIM and Foundry.'
            capacityId  = $Capacity.id
        }
        $workspace = (Invoke-FabricRequest -Method POST -Path 'workspaces' -Body $body).Content
        Write-Ok "Created workspace $($workspace.displayName) ($($workspace.id))"
    }
    else {
        Write-Ok "Reusing workspace $($workspace.displayName) ($($workspace.id))"
    }
    if ($workspace.capacityId -ne $Capacity.id) {
        Invoke-FabricRequest -Method POST -Path "workspaces/$($workspace.id)/assignToCapacity" -Body @{ capacityId = $Capacity.id } | Out-Null
        Write-Ok "Assigned workspace to capacity $($Capacity.displayName)"
    }
    return $workspace
}

function Get-OrCreateLakehouse {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$Name)
    $lakehouse = Get-FabricCollection -Path "workspaces/$WorkspaceId/lakehouses" | Where-Object { $_.displayName -eq $Name } | Select-Object -First 1
    if (-not $lakehouse) {
        $body = @{ displayName = $Name; description = 'Seed data for the Rayfin private link test.' }
        $lakehouse = (Invoke-FabricRequest -Method POST -Path "workspaces/$WorkspaceId/lakehouses" -Body $body).Content
        Write-Ok "Created lakehouse $Name ($($lakehouse.id))"
    }
    else {
        Write-Ok "Reusing lakehouse $Name ($($lakehouse.id))"
    }
    return $lakehouse
}

function Wait-SqlEndpoint {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$LakehouseId)
    $deadline = (Get-Date).AddMinutes(15)
    while ((Get-Date) -lt $deadline) {
        $lakehouse = (Invoke-FabricRequest -Method GET -Path "workspaces/$WorkspaceId/lakehouses/$LakehouseId").Content
        $sql = $lakehouse.properties.sqlEndpointProperties
        if ($sql -and $sql.provisioningStatus -eq 'Success' -and $sql.id) {
            return $sql
        }
        Start-Sleep -Seconds 10
    }
    throw 'Timed out waiting for the lakehouse SQL analytics endpoint.'
}

function Get-SqlEndpointHost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$SqlEndpointId,
        [string]$PrivateLinkType
    )
    $path = "workspaces/$WorkspaceId/sqlEndpoints/$SqlEndpointId/connectionString"
    if ($PrivateLinkType) { $path += "?privateLinkType=$PrivateLinkType" }
    $response = Invoke-FabricRequest -Method GET -Path $path -NoThrow
    if ($response.StatusCode -ne 200) {
        Write-Warn "connectionString ($($PrivateLinkType ?? 'default')) returned HTTP $($response.StatusCode): $($response.Raw)"
        return $null
    }
    return ($response.Content.connectionString -replace '^(tcp:)?', '' -replace ',\d+$', '').Trim()
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Initializing the Fabric workspace'
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        $repoRoot = Get-RayfinRepoRoot

        $capacity = (Invoke-FabricRequest -Method GET -Path 'capacities').Content.value |
            Where-Object { $_.displayName -eq $settings.fabric.capacityName } | Select-Object -First 1
        if (-not $capacity) { throw "Capacity $($settings.fabric.capacityName) not found." }

        $workspace = Get-OrCreateWorkspace -Settings $settings -Capacity $capacity
        $workspaceId = $workspace.id

        $policy = Invoke-FabricRequest -Method GET -Path "workspaces/$workspaceId/networking/communicationPolicy" -NoThrow
        $inbound = $policy.Content.inbound.publicAccessRules.defaultAction
        if ($inbound -eq 'Deny') {
            if ($state.fabric -and $state.fabric.workspaceId -eq $workspaceId -and $state.fabric.seededUtc -and -not $Force) {
                Write-Ok 'Workspace already denies public access and was seeded earlier; skipping Fabric data setup.'
                exit 0
            }
            throw 'The workspace already denies public access. Run Set-FabricWorkspaceAccess.ps1 -PublicAccess Allow, wait for it to take effect, then rerun.'
        }

        $lakehouse = Get-OrCreateLakehouse -WorkspaceId $workspaceId -Name $settings.fabric.lakehouseName
        $lakehouseId = $lakehouse.id

        $alreadySeeded = $state.fabric -and $state.fabric.lakehouseId -eq $lakehouseId -and $state.fabric.seededUtc -and $state.fabric.canary
        $canary = if ($alreadySeeded -and -not $Force) { $state.fabric.canary } else { "RAYFIN-PL-$(New-RayfinSecret -Length 10)".ToUpperInvariant() }
        $createdUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

        if (-not $alreadySeeded -or $Force) {
            Write-Step 'Uploading seed files to OneLake (Files/seed)'
            $files = [ordered]@{
                'products.csv' = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'data/products.csv'))
                'sales.csv'    = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'data/sales.csv'))
                'canary.csv'   = [System.Text.Encoding]::UTF8.GetBytes("check_id,code,created_utc`n1,$canary,$createdUtc`n")
                'canary.json'  = [System.Text.Encoding]::UTF8.GetBytes((@{
                            check_id    = 1
                            code        = $canary
                            created_utc = $createdUtc
                            purpose     = 'Proves a caller read this lakehouse through the Fabric workspace private link.'
                        } | ConvertTo-Json -Compress))
            }
            foreach ($name in $files.Keys) {
                Send-OneLakeFile -WorkspaceId $workspaceId -ItemId $lakehouseId -RelativePath "Files/seed/$name" -Bytes $files[$name]
                Write-Ok "Uploaded Files/seed/$name"
            }

            Write-Step 'Loading Delta tables'
            foreach ($table in 'products', 'sales', 'canary') {
                $body = @{
                    relativePath  = "Files/seed/$table.csv"
                    pathType      = 'File'
                    mode          = 'Overwrite'
                    recursive     = $false
                    formatOptions = @{ format = 'Csv'; header = $true; delimiter = ',' }
                }
                Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/lakehouses/$lakehouseId/tables/$table/load" -Body $body | Out-Null
                Write-Ok "Loaded table $table"
            }
        }
        else {
            Write-Ok 'Seed data already loaded (use -Force to reload).'
        }

        Write-Step 'Waiting for the SQL analytics endpoint'
        $sqlEndpoint = Wait-SqlEndpoint -WorkspaceId $workspaceId -LakehouseId $lakehouseId
        $refresh = Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/sqlEndpoints/$($sqlEndpoint.id)/refreshMetadata" -Body @{} -NoThrow
        Write-Info "SQL endpoint metadata refresh: HTTP $($refresh.StatusCode)"

        $publicHost = Get-SqlEndpointHost -WorkspaceId $workspaceId -SqlEndpointId $sqlEndpoint.id
        if (-not $publicHost) { $publicHost = $sqlEndpoint.connectionString }
        $privateHost = Get-SqlEndpointHost -WorkspaceId $workspaceId -SqlEndpointId $sqlEndpoint.id -PrivateLinkType 'Workspace'
        if (-not $privateHost) {
            $zone = "z$($workspaceId.Replace('-', '').Substring(0, 2))"
            $privateHost = $publicHost -replace '\.datawarehouse\.fabric\.microsoft\.com$', ".$zone.datawarehouse.fabric.microsoft.com"
            Write-Warn "Derived the private link SQL host: $privateHost"
        }
        Write-Ok "SQL endpoint (public): $publicHost"
        Write-Ok "SQL endpoint (workspace private link): $privateHost"

        $fabricState = @{
            capacityId           = $capacity.id
            capacityName         = $capacity.displayName
            capacityRegion       = $capacity.region
            workspaceId          = $workspaceId
            workspaceName        = $settings.fabric.workspaceName
            lakehouseId          = $lakehouseId
            lakehouseName        = $settings.fabric.lakehouseName
            sqlEndpointId        = $sqlEndpoint.id
            sqlServerPublic      = $publicHost
            sqlServerPrivateLink = $privateHost
            canary               = $canary
            seededUtc            = if ($alreadySeeded -and -not $Force) { $state.fabric.seededUtc } else { $createdUtc }
            hosts                = Get-FabricWorkspaceHosts -WorkspaceId $workspaceId
            expected             = Get-RayfinExpectedValues
            publicAccess         = $inbound
        }
        Update-RayfinState -Update {
            param($s)
            $s.subscriptionId = $settings.subscriptionId
            $s.tenantId = $settings.tenantId
            $s.fabric = $fabricState
        }
        Write-Host "`nFabric workspace ready: $($settings.fabric.workspaceName) ($workspaceId)" -ForegroundColor Green
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Initialize-FabricWorkspace failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
