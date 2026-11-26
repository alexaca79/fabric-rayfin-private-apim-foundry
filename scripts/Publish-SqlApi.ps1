#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Packages and deploys the private SQL API (src/sql-api) to its App Service.
.DESCRIPTION
    Installs production dependencies, builds a zip that includes node_modules (no build on the server), and zip
    deploys it through the SCM site. The main site denies public traffic; APIM reaches it through its private endpoint.
.EXAMPLE
    ./scripts/Publish-SqlApi.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Write-Step 'Publishing the private SQL API'
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        if (-not $state.infra) { throw 'Run Deploy-Infrastructure.ps1 first.' }
        $appName = $state.infra.sqlApi.name
        $source = Join-Path (Get-RayfinRepoRoot) 'src/sql-api'

        Push-Location $source
        try {
            $npmCommand = if (Test-Path 'package-lock.json') { 'ci' } else { 'install' }
            & npm $npmCommand --omit=dev --no-audit --no-fund | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "npm $npmCommand failed." }
        }
        finally {
            Pop-Location
        }

        $zipPath = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'sql-api.zip'
        Remove-Item -Path $zipPath -Force -ErrorAction SilentlyContinue
        $items = @('server.js', 'package.json', 'package-lock.json', 'node_modules') | ForEach-Object { Join-Path $source $_ } | Where-Object { Test-Path $_ }
        Compress-Archive -Path $items -DestinationPath $zipPath
        Write-Ok "Packaged $([Math]::Round((Get-Item $zipPath).Length / 1MB, 1)) MB"

        Invoke-AzCli -Arguments @(
            'webapp', 'deploy', '--resource-group', $settings.resourceGroupName, '--name', $appName,
            '--src-path', $zipPath, '--type', 'zip', '--restart', 'true', '--track-status', 'false'
        ) | Out-Null
        Write-Ok "Deployed to $appName (reachable only through its private endpoint)"
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Publish-SqlApi failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
