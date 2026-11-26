#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Checks prerequisites for the Rayfin Fabric workspace private link test.
.DESCRIPTION
    Verifies the Azure CLI login, resource providers, Fabric capacity (F SKU, active), Fabric tenant settings
    required for workspace-level private links and managed identity access, model quota, local tooling, and the
    Rayfin CLI sign-in used by the Rayfin app tests.
.EXAMPLE
    ./scripts/Invoke-Preflight.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Test-ResourceProviders {
    [CmdletBinding()]
    param()
    $required = @(
        'Microsoft.Fabric', 'Microsoft.Network', 'Microsoft.ApiManagement', 'Microsoft.Web', 'Microsoft.CognitiveServices',
        'Microsoft.MachineLearningServices', 'Microsoft.App', 'Microsoft.ContainerService', 'Microsoft.DocumentDB',
        'Microsoft.Search', 'Microsoft.Storage', 'Microsoft.ContainerInstance', 'Microsoft.ManagedIdentity'
    )
    foreach ($namespace in $required) {
        $state = (Invoke-AzCli -Arguments @('provider', 'show', '--namespace', $namespace, '--query', 'registrationState', '--output', 'tsv')).Trim()
        if ($state -ne 'Registered') {
            Write-Warn "$namespace is '$state'; registering"
            Invoke-AzCli -Arguments @('provider', 'register', '--namespace', $namespace, '--wait') | Out-Null
        }
    }
    Write-Ok "Resource providers registered ($($required.Count))"
}

function Test-FabricCapacity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)
    $capacities = (Invoke-FabricRequest -Method GET -Path 'capacities').Content.value
    $capacity = $capacities | Where-Object { $_.displayName -eq $Settings.fabric.capacityName } | Select-Object -First 1
    if (-not $capacity) { throw "Fabric capacity '$($Settings.fabric.capacityName)' wasn't found." }
    if ($capacity.sku -notmatch '^F\d+') { throw "Capacity '$($capacity.displayName)' is $($capacity.sku); workspace-level private links require an F SKU." }
    if ($capacity.state -ne 'Active') { throw "Capacity '$($capacity.displayName)' is $($capacity.state). Resume it first." }
    Write-Ok "Fabric capacity $($capacity.displayName): $($capacity.sku), $($capacity.state), $($capacity.region)"
    return $capacity
}

function Test-FabricTenantSettings {
    [CmdletBinding()]
    param()
    $response = Invoke-FabricRequest -Method GET -Path 'admin/tenantsettings' -NoThrow
    if ($response.StatusCode -ne 200) {
        Write-Warn "Can't read Fabric tenant settings (HTTP $($response.StatusCode)); a Fabric admin must confirm the required settings."
        return
    }
    $required = @{
        WorkspaceBlockInboundAccess          = 'Configure workspace-level inbound network rules'
        ServicePrincipalAccessPermissionAPIs = 'Service principals can call Fabric public APIs'
        OneLakeForThirdParty                 = 'Users can access data stored in OneLake with apps external to Fabric'
        FabricGAWorkloads                    = 'Users can create Fabric items'
    }
    foreach ($name in $required.Keys) {
        $setting = $response.Content.tenantSettings | Where-Object { $_.settingName -eq $name } | Select-Object -First 1
        if (-not $setting -or -not $setting.enabled) {
            throw "Fabric tenant setting '$($required[$name])' ($name) must be enabled."
        }
        $scope = if ($setting.enabledSecurityGroups) { "groups: $(($setting.enabledSecurityGroups | ForEach-Object { $_.name }) -join ', ')" } else { 'entire organization' }
        Write-Ok "Tenant setting '$($required[$name])' enabled ($scope)"
    }
}

function Test-ModelQuota {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)
    $usageName = "OpenAI.$($Settings.foundry.modelSkuName).$($Settings.foundry.modelName)"
    $usages = Invoke-AzJson -Arguments @('cognitiveservices', 'usage', 'list', '--location', $Settings.location)
    $usage = $usages | Where-Object { $_.name.value -eq $usageName } | Select-Object -First 1
    if (-not $usage) {
        Write-Warn "No quota entry named $usageName in $($Settings.location); the model deployment may fail."
        return
    }
    $available = [int]$usage.limit - [int]$usage.currentValue
    if ($available -lt [int]$Settings.foundry.modelCapacity) {
        throw "Quota for $usageName has $available available; $($Settings.foundry.modelCapacity) is required."
    }
    Write-Ok "Model quota $usageName available: $available (need $($Settings.foundry.modelCapacity))"
}

function Test-RayfinCliLogin {
    [CmdletBinding()]
    param()
    $cli = Join-Path (Get-RayfinRepoRoot) 'src/rayfin-app/node_modules/@microsoft/rayfin-cli/scripts/main'
    if (-not (Test-Path $cli)) {
        Write-Warn 'Rayfin CLI not installed yet (Deploy-RayfinApp.ps1 installs it). Before the Rayfin tests, run: cd src/rayfin-app; npx rayfin login'
        return
    }
    $status = (& node $cli login status 2>&1 | Out-String)
    if ($status -match 'Signed in') {
        $user = (($status -split "`n") | Where-Object { $_ -match 'User:' } | Select-Object -First 1) -replace '^\s*User:\s*', ''
        Write-Ok "Rayfin CLI signed in as $($user.Trim()) (used for the Rayfin app tests)"
    }
    else {
        Write-Warn "The Rayfin CLI isn't signed in; the Rayfin app tests will fail. Run: cd src/rayfin-app; npx rayfin login"
    }
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Preflight checks'
        $settings = Get-RayfinSettings
        Write-Ok "Azure CLI signed in as $($settings.userName); subscription $($settings.subscriptionId), tenant $($settings.tenantId)"

        foreach ($tool in 'node', 'npm') {
            if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool is required to package the SQL API." }
        }
        Invoke-AzCli -Arguments @('bicep', 'version') | Out-Null
        Write-Ok 'Local tooling available (az, bicep, node, npm)'

        Test-ResourceProviders
        Test-FabricCapacity -Settings $settings | Out-Null
        Test-FabricTenantSettings
        Test-ModelQuota -Settings $settings
        Test-RayfinCliLogin
        Write-Host "`nPreflight passed." -ForegroundColor Green
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Preflight failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
