#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Deploys the complete Rayfin Fabric workspace private link test environment and optionally runs the tests.
.DESCRIPTION
    Runs, in order: preflight checks, Fabric workspace setup and seeding, identity deployment, Fabric role
    assignments plus the deny-public-access policy, the main infrastructure deployment (with APIM lockdown), the SQL API
    publish, the Fabric bridge (workspace, managed private endpoint to APIM, notebook), and the Rayfin app. Every step is
    idempotent, so the script can be rerun after fixing a failure.
.PARAMETER RunTests
    Runs Invoke-EndToEndTests.ps1 after the deployment.
.EXAMPLE
    ./scripts/Deploy-All.ps1 -RunTests
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$RunTests
)

$ErrorActionPreference = 'Stop'

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    $steps = @(
        'Invoke-Preflight.ps1'
        'Initialize-FabricWorkspace.ps1'
        'Deploy-Identities.ps1'
        'Set-FabricWorkspaceAccess.ps1'
        'Deploy-Infrastructure.ps1'
        'Publish-SqlApi.ps1'
        'Deploy-FabricBridge.ps1'
        'Deploy-RayfinApp.ps1'
    )
    if ($RunTests) { $steps += 'Invoke-EndToEndTests.ps1' }

    foreach ($step in $steps) {
        Write-Host "`n=== $step ===" -ForegroundColor Magenta
        & (Join-Path $PSScriptRoot $step)
        if ($LASTEXITCODE -ne 0) {
            Write-Error -ErrorAction Continue "$step failed with exit code $LASTEXITCODE. Fix the issue and rerun Deploy-All.ps1."
            exit $LASTEXITCODE
        }
    }
    Write-Host "`nAll steps completed." -ForegroundColor Green
    exit 0
}

#endregion Main Execution
