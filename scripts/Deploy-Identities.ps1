#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Creates the resource group, the gateway app registration, and the user-assigned identities.
.DESCRIPTION
    The identities must exist before the Fabric workspace role assignments are granted and public access to the
    workspace is denied. The gateway app registration provides the token audience that APIM validates for callers
    (the Foundry project managed identity and the in-VNet test runner).
.EXAMPLE
    ./scripts/Deploy-Identities.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Get-OrCreateGatewayApp {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DisplayName)
    $app = Invoke-AzJson -Arguments @('ad', 'app', 'list', '--display-name', $DisplayName, '--query', '[0]')
    if (-not $app) {
        $app = Invoke-AzJson -Arguments @('ad', 'app', 'create', '--display-name', $DisplayName, '--sign-in-audience', 'AzureADMyOrg')
        Write-Ok "Created app registration $DisplayName ($($app.appId))"
    }
    else {
        Write-Ok "Reusing app registration $DisplayName ($($app.appId))"
    }
    $audience = "api://$($app.appId)"
    if (-not ($app.identifierUris -contains $audience)) {
        Invoke-AzCli -Arguments @('ad', 'app', 'update', '--id', $app.appId, '--identifier-uris', $audience) | Out-Null
        Write-Ok "Set identifier URI $audience"
    }
    $sp = Invoke-AzJson -Arguments @('ad', 'sp', 'show', '--id', $app.appId) -AllowFailure
    if (-not $sp) {
        Invoke-AzJson -Arguments @('ad', 'sp', 'create', '--id', $app.appId) | Out-Null
        Write-Ok 'Created service principal for the gateway audience'
    }
    return @{ appId = $app.appId; audience = $audience; displayName = $DisplayName }
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Deploying the resource group, gateway audience, and managed identities'
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        $tags = Get-RayfinTags -Settings $settings
        $rg = $settings.resourceGroupName

        $tagArgs = $tags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
        Invoke-AzJson -Arguments (@('group', 'create', '--name', $rg, '--location', $settings.location, '--tags') + $tagArgs) | Out-Null
        Write-Ok "Resource group $rg ($($settings.location))"

        $gateway = Get-OrCreateGatewayApp -DisplayName "rayfin-fabric-gateway-$($settings.namePrefix)"

        $paramsPath = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'identities.parameters.json'
        @{
            '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters     = @{
                location   = @{ value = $settings.location }
                namePrefix = @{ value = $settings.namePrefix }
                tags       = @{ value = $tags }
            }
        } | ConvertTo-Json -Depth 10 | Set-Content -Path $paramsPath -Encoding utf8NoBOM

        $deployment = Invoke-AzJson -Arguments @(
            'deployment', 'group', 'create',
            '--resource-group', $rg,
            '--name', 'rayfin-identities',
            '--template-file', (Join-Path (Get-RayfinRepoRoot) 'infra/identities.bicep'),
            '--parameters', "@$paramsPath"
        )
        $outputs = $deployment.properties.outputs
        $identities = @{
            apim   = $outputs.apimIdentity.value
            sqlApi = $outputs.sqlApiIdentity.value
            runner = $outputs.runnerIdentity.value
        }
        Update-RayfinState -Update {
            param($s)
            $s.gateway = $gateway
            $s.identities = $identities
            $s.resourceGroupName = $rg
            $s.location = $settings.location
        }
        foreach ($key in 'apim', 'sqlApi', 'runner') {
            Write-Ok "$($identities[$key].name): principal $($identities[$key].principalId)"
        }
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Deploy-Identities failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
