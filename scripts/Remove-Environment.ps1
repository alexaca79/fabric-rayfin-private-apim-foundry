#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Removes the Rayfin Fabric workspace private link test environment.
.DESCRIPTION
    1. Sets the Fabric workspace inbound public access back to Allow (a workspace that denies public access can only
       be managed through its private endpoint, and the workspace can't be deleted while its private link service exists).
    2. Deletes the Foundry project capability host, then deletes and purges the Foundry account so the injected agent
       subnet is released.
    3. Deletes the resource group (private link service, private endpoints, APIM, App Service, VNet, DNS zones).
    4. Deletes the Fabric workspace, retrying while the public access change propagates, and the bridge workspace
       (Rayfin app, notebook, managed private endpoint).
    5. Deletes the gateway app registration and the local state.
    Tenant-level Fabric governance policies can block step 1 (WorkspaceSettingsEditingRestrictedByPolicy). In that case,
    set the workspace inbound networking to allow public access in the Fabric portal and rerun this script.
.PARAMETER Force
    Skips the confirmation prompt.
.PARAMETER KeepFabricWorkspace
    Keeps the Fabric workspace and its data.
.PARAMETER WorkspaceDeleteTimeoutMinutes
    Maximum minutes to retry deleting the Fabric workspace.
.EXAMPLE
    ./scripts/Remove-Environment.ps1 -Force
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$Force,

    [Parameter(Mandatory = $false)]
    [switch]$KeepFabricWorkspace,

    [Parameter(Mandatory = $false)]
    [int]$WorkspaceDeleteTimeoutMinutes = 40
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Remove-FoundryAccount {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Settings)
    $foundry = $State.infra.foundry
    if (-not $foundry) { return }
    $capHostUrl = "https://management.azure.com$($foundry.projectId)/capabilityHosts/$($foundry.capabilityHostName)?api-version=2025-04-01-preview"
    Invoke-AzCli -Arguments @('rest', '--method', 'delete', '--url', $capHostUrl) -AllowFailure | Out-Null
    Write-Ok 'Deleted the project capability host'
    Invoke-AzCli -Arguments @('cognitiveservices', 'account', 'delete', '--resource-group', $Settings.resourceGroupName, '--name', $foundry.accountName) -AllowFailure | Out-Null
    Invoke-AzCli -Arguments @('cognitiveservices', 'account', 'purge', '--resource-group', $Settings.resourceGroupName, '--name', $foundry.accountName, '--location', $Settings.location) -AllowFailure | Out-Null
    Write-Ok "Deleted and purged Foundry account $($foundry.accountName)"
}

function Remove-ResourceGroupWithRetry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ResourceGroup)
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $exists = (Invoke-AzCli -Arguments @('group', 'exists', '--name', $ResourceGroup)).Trim()
        if ($exists -ne 'true') { Write-Ok "Resource group $ResourceGroup removed"; return }
        $output = Invoke-AzCli -Arguments @('group', 'delete', '--name', $ResourceGroup, '--yes') -AllowFailure
        if ($LASTEXITCODE -eq 0) { Write-Ok "Resource group $ResourceGroup removed"; return }
        # The agent subnet stays in use for a while after the Foundry account is purged.
        Write-Warn "Resource group deletion attempt $attempt failed (often the injected agent subnet is still in use); retrying in 10 minutes. $($output.Substring(0, [Math]::Min(200, $output.Length)))"
        Start-Sleep -Seconds 600
    }
    throw "Resource group $ResourceGroup couldn't be deleted. Check remaining resources in the portal."
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        if (-not $Force) {
            $answer = Read-Host "Delete resource group $($settings.resourceGroupName)$(if (-not $KeepFabricWorkspace) { " and Fabric workspace $($settings.fabric.workspaceName)" })? Type 'yes' to continue"
            if ($answer -ne 'yes') { Write-Warn 'Cancelled.'; exit 0 }
        }

        if ($state.fabric -and -not $KeepFabricWorkspace) {
            Write-Step 'Allowing public access on the Fabric workspace'
            & (Join-Path $PSScriptRoot 'Set-FabricWorkspaceAccess.ps1') -PublicAccess Allow -SkipRoleAssignments
            if ($LASTEXITCODE -ne 0) {
                Write-Warn 'Could not change the workspace policy. Allow public access in the Fabric portal (Workspace settings > Inbound networking) before the workspace can be deleted.'
            }
        }

        Write-Step 'Removing Foundry and the Azure resource group'
        Remove-FoundryAccount -State $state -Settings $settings
        Remove-ResourceGroupWithRetry -ResourceGroup $settings.resourceGroupName

        if ($state.fabric -and -not $KeepFabricWorkspace) {
            Write-Step "Deleting Fabric workspace $($state.fabric.workspaceName)"
            $deadline = (Get-Date).AddMinutes($WorkspaceDeleteTimeoutMinutes)
            do {
                $response = Invoke-FabricRequest -Method DELETE -Path "workspaces/$($state.fabric.workspaceId)" -NoThrow
                if ($response.StatusCode -in 200, 204, 404) { Write-Ok 'Fabric workspace deleted'; break }
                Write-Info "Workspace delete returned HTTP $($response.StatusCode) ($($response.Content.errorCode)); retrying in 60 s while access changes propagate."
                Start-Sleep -Seconds 60
            } while ((Get-Date) -lt $deadline)
        }

        if ($state.bridge -and -not $KeepFabricWorkspace) {
            Write-Step "Deleting the bridge workspace $($state.bridge.workspaceName) (Rayfin app, notebook, managed private endpoint)"
            $response = Invoke-FabricRequest -Method DELETE -Path "workspaces/$($state.bridge.workspaceId)" -NoThrow
            if ($response.StatusCode -in 200, 204, 404) { Write-Ok 'Bridge workspace deleted' }
            else { Write-Warn "Bridge workspace delete returned HTTP $($response.StatusCode): $($response.Raw)" }
        }

        if ($state.gateway.appId) {
            Invoke-AzCli -Arguments @('ad', 'app', 'delete', '--id', $state.gateway.appId) -AllowFailure | Out-Null
            Write-Ok "Deleted app registration $($state.gateway.displayName)"
        }

        $statePath = Get-RayfinStatePath
        if (Test-Path $statePath) {
            Move-Item -Path $statePath -Destination "$statePath.removed-$((Get-Date).ToString('yyyyMMddHHmmss'))" -Force
        }
        Write-Host "`nEnvironment removed." -ForegroundColor Green
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Remove-Environment failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
