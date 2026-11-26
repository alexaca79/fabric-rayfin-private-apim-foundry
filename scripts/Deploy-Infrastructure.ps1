#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Deploys the main infrastructure (infra/main.bicep) and disables public access to the APIM gateway.
.DESCRIPTION
    Deploys the VNet, private DNS zones, the Fabric workspace private link service and private endpoint, the private
    SQL API, the network-injected Foundry environment, and APIM Standard v2. APIM public network access can only be
    disabled after its inbound private endpoint exists, so the first deployment keeps it enabled and this script then
    disables it. Later runs detect the approved private endpoint and deploy with public access disabled.
.PARAMETER SkipApimLockdown
    Leaves APIM public network access enabled after the deployment.
.EXAMPLE
    ./scripts/Deploy-Infrastructure.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$SkipApimLockdown
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Get-ApimState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ResourceGroup)
    $apim = Invoke-AzJson -Arguments @('resource', 'list', '--resource-group', $ResourceGroup, '--resource-type', 'Microsoft.ApiManagement/service', '--query', '[0]')
    if (-not $apim) { return $null }
    $full = Invoke-AzJson -Arguments @('resource', 'show', '--ids', $apim.id, '--api-version', '2024-05-01')
    $approved = @($full.properties.privateEndpointConnections | Where-Object {
            $_.properties.privateLinkServiceConnectionState.status -eq 'Approved'
        }).Count -gt 0
    return @{ id = $full.id; publicNetworkAccess = $full.properties.publicNetworkAccess; privateEndpointApproved = $approved }
}

function Show-DeploymentFailure {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ResourceGroup, [Parameter(Mandatory)][string]$DeploymentName)
    $operations = Invoke-AzJson -Arguments @(
        'deployment', 'operation', 'group', 'list', '--resource-group', $ResourceGroup, '--name', $DeploymentName,
        '--query', "[?properties.provisioningState=='Failed'].{resource:properties.targetResource.resourceName, type:properties.targetResource.resourceType, status:properties.statusMessage}"
    ) -AllowFailure
    foreach ($op in @($operations)) {
        if ($op) { Write-Warn "$($op.type)/$($op.resource): $($op.status | ConvertTo-Json -Depth 10 -Compress)" }
    }
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Deploying the main infrastructure'
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        foreach ($required in 'fabric', 'gateway', 'identities') {
            if (-not $state[$required]) { throw "Missing '$required' in the local state. Run Deploy-All.ps1 or the earlier steps first." }
        }
        $rg = $settings.resourceGroupName
        $tags = Get-RayfinTags -Settings $settings

        $apimState = Get-ApimState -ResourceGroup $rg
        $apimPublicNetworkAccess = if ($apimState -and $apimState.privateEndpointApproved -and $apimState.publicNetworkAccess -eq 'Disabled') { 'Disabled' } else { 'Enabled' }
        Write-Info "APIM public network access for this deployment: $apimPublicNetworkAccess"

        # Capability hosts can't be updated in place, so skip the module when the host already exists.
        $deployCapabilityHost = $true
        if ($state.infra -and $state.infra.foundry.projectId) {
            $capHostUrl = "https://management.azure.com$($state.infra.foundry.projectId)/capabilityHosts/$($state.infra.foundry.capabilityHostName)?api-version=2025-04-01-preview"
            $capHost = Invoke-AzJson -Arguments @('rest', '--method', 'get', '--url', $capHostUrl) -AllowFailure
            if ($capHost -and $capHost.properties.provisioningState -eq 'Succeeded') { $deployCapabilityHost = $false }
        }
        Write-Info "Deploy Foundry capability host: $deployCapabilityHost"

        # The deploying user owns the Rayfin app and runs the bridge notebook, so allow it on the Foundry gateway.
        $fabricCallers = @($settings.fabric.bridgeCallerObjectIds | Where-Object { $_ })
        if ($fabricCallers.Count -eq 0) {
            $fabricCallers = @((Invoke-AzCli -Arguments @('ad', 'signed-in-user', 'show', '--query', 'id', '--output', 'tsv')).Trim())
        }
        Write-Info "Fabric bridge callers allowed on the Foundry gateway: $($fabricCallers.Count)"

        $parameters = @{
            location                   = $settings.location
            namePrefix                 = $settings.namePrefix
            tags                       = $tags
            gatewayAudience            = $state.gateway.audience
            gatewayAppId               = $state.gateway.appId
            vnetAddressPrefix          = $settings.network.vnetAddressPrefix
            fabricWorkspaceId          = $state.fabric.workspaceId
            fabricLakehouseId          = $state.fabric.lakehouseId
            fabricLakehouseName        = $state.fabric.lakehouseName
            fabricSqlServerHost        = $state.fabric.sqlServerPrivateLink
            apimPublisherEmail         = $settings.userName
            apimPublisherName          = $settings.apim.publisherName
            apimPublicNetworkAccess    = $apimPublicNetworkAccess
            sqlApiKey                  = New-RayfinSecret -Length 40
            foundryPublicNetworkAccess = $settings.foundry.publicNetworkAccess
            foundryModelName           = $settings.foundry.modelName
            foundryModelVersion        = $settings.foundry.modelVersion
            foundryModelSkuName        = $settings.foundry.modelSkuName
            foundryModelCapacity       = [int]$settings.foundry.modelCapacity
            deployCapabilityHost       = $deployCapabilityHost
            fabricCallerObjectIds      = $fabricCallers
        }
        $paramsPath = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'main.parameters.json'
        $paramFile = @{
            '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters     = @{}
        }
        foreach ($key in $parameters.Keys) { $paramFile.parameters[$key] = @{ value = $parameters[$key] } }
        $paramFile | ConvertTo-Json -Depth 10 | Set-Content -Path $paramsPath -Encoding utf8NoBOM

        $deploymentName = "rayfin-main-$((Get-Date).ToUniversalTime().ToString('yyyyMMddHHmm'))"
        Write-Info "Deployment $deploymentName started $((Get-Date).ToString('T')) (typically 30-45 minutes)"
        try {
            $deployment = Invoke-AzJson -Arguments @(
                'deployment', 'group', 'create',
                '--resource-group', $rg,
                '--name', $deploymentName,
                '--template-file', (Join-Path (Get-RayfinRepoRoot) 'infra/main.bicep'),
                '--parameters', "@$paramsPath"
            )
        }
        catch {
            Show-DeploymentFailure -ResourceGroup $rg -DeploymentName $deploymentName
            throw
        }
        finally {
            Remove-Item -Path $paramsPath -Force -ErrorAction SilentlyContinue
        }

        $outputs = $deployment.properties.outputs
        $infraState = @{
            deploymentName             = $deploymentName
            names                      = $outputs.names.value
            network                    = $outputs.network.value
            fabric                     = $outputs.fabric.value
            apim                       = $outputs.apim.value
            sqlApi                     = $outputs.sqlApi.value
            foundry                    = $outputs.foundry.value
            dependencyPrivateEndpoints = $outputs.dependencyPrivateEndpoints.value
        }
        Update-RayfinState -Update { param($s) $s.infra = $infraState }
        Write-Ok "Deployment $deploymentName succeeded"

        if (-not $SkipApimLockdown) {
            $apimState = Get-ApimState -ResourceGroup $rg
            if ($apimState.publicNetworkAccess -ne 'Disabled') {
                if (-not $apimState.privateEndpointApproved) { throw 'The APIM private endpoint isn''t approved; public access stays enabled.' }
                Write-Step 'Disabling APIM public network access (private endpoint only)'
                Invoke-AzJson -Arguments @(
                    'resource', 'update', '--ids', $apimState.id, '--api-version', '2024-05-01',
                    '--set', 'properties.publicNetworkAccess=Disabled'
                ) | Out-Null
                Write-Ok 'APIM gateway public network access disabled'
            }
            else {
                Write-Ok 'APIM gateway public network access already disabled'
            }
        }
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Deploy-Infrastructure failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
