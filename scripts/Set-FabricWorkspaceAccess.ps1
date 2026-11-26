#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Grants the test identities Fabric workspace roles and sets the workspace inbound public access policy.
.DESCRIPTION
    Adds workspace role assignments for the APIM identity (Contributor, for Fabric REST and OneLake), the SQL API
    identity (Viewer, for the SQL analytics endpoint), and the runner identity (Contributor). Then reads the
    workspace communication policy and writes it back with the requested inbound public access rule.
    Role assignments use workspace-scoped APIs, so grant them before public access is denied.
.PARAMETER PublicAccess
    Deny blocks public inbound access so only the workspace private endpoint works. Allow restores public access.
    Defaults to Deny when fabric.denyPublicAccess is true in config/settings.json.
.PARAMETER SkipRoleAssignments
    Only changes the communication policy.
.EXAMPLE
    ./scripts/Set-FabricWorkspaceAccess.ps1 -PublicAccess Deny
.EXAMPLE
    ./scripts/Set-FabricWorkspaceAccess.ps1 -PublicAccess Allow -SkipRoleAssignments
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Deny', 'Allow')]
    [string]$PublicAccess,

    [Parameter(Mandatory = $false)]
    [switch]$SkipRoleAssignments
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

#region Functions

function Add-WorkspaceRoleAssignments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)
    $workspaceId = $State.fabric.workspaceId
    $existing = Invoke-FabricRequest -Method GET -Path "workspaces/$workspaceId/roleAssignments" -NoThrow
    if ($existing.StatusCode -ne 200) {
        Write-Warn "Can't read workspace role assignments (HTTP $($existing.StatusCode)); public access may already be denied. Skipping."
        return
    }
    $assigned = @{}
    foreach ($ra in $existing.Content.value) { $assigned[$ra.principal.id] = $ra.role }

    $wanted = @(
        @{ Identity = $State.identities.apim; Role = 'Contributor'; Purpose = 'APIM -> Fabric REST and OneLake' }
        @{ Identity = $State.identities.sqlApi; Role = 'Viewer'; Purpose = 'SQL API -> SQL analytics endpoint' }
        @{ Identity = $State.identities.runner; Role = 'Contributor'; Purpose = 'in-VNet test runner' }
    )
    foreach ($item in $wanted) {
        $principalId = $item.Identity.principalId
        if ($assigned.ContainsKey($principalId)) {
            Write-Ok "$($item.Identity.name) already has $($assigned[$principalId]) ($($item.Purpose))"
            continue
        }
        $body = @{ principal = @{ id = $principalId; type = 'ServicePrincipal' }; role = $item.Role }
        $response = Invoke-FabricRequest -Method POST -Path "workspaces/$workspaceId/roleAssignments" -Body $body -NoThrow
        if ($response.StatusCode -in 200, 201) {
            Write-Ok "Granted $($item.Role) to $($item.Identity.name) ($($item.Purpose))"
        }
        elseif ($response.StatusCode -eq 409) {
            Write-Ok "$($item.Identity.name) already assigned"
        }
        else {
            throw "Role assignment for $($item.Identity.name) failed: HTTP $($response.StatusCode) $($response.Raw)"
        }
    }
}

function Set-InboundPublicAccess {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$DefaultAction)
    $path = "workspaces/$WorkspaceId/networking/communicationPolicy"
    $current = (Invoke-FabricRequest -Method GET -Path $path).Content
    $outboundAction = $current.outbound.publicAccessRules.defaultAction ?? 'Allow'
    if ($current.inbound.publicAccessRules.defaultAction -eq $DefaultAction) {
        Write-Ok "Inbound public access is already $DefaultAction"
        return $false
    }
    # PUT replaces the whole policy. A non-default outbound rule is written back explicitly; the default (Allow) is
    # omitted because some tenants restrict editing outbound networking and reject any request that includes it.
    $body = @{ inbound = @{ publicAccessRules = @{ defaultAction = $DefaultAction } } }
    if ($outboundAction -ne 'Allow') {
        $body.outbound = @{ publicAccessRules = @{ defaultAction = $outboundAction } }
    }
    Invoke-FabricRequest -Method PUT -Path $path -Body $body | Out-Null
    Write-Ok "Inbound public access set to $DefaultAction (outbound unchanged: $outboundAction). It can take up to 30 minutes to take effect."
    return $true
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        if (-not $state.fabric) { throw 'Run Initialize-FabricWorkspace.ps1 first.' }
        if (-not $PublicAccess) { $PublicAccess = if ($settings.fabric.denyPublicAccess) { 'Deny' } else { 'Allow' } }

        if (-not $SkipRoleAssignments) {
            if (-not $state.identities) { throw 'Run Deploy-Identities.ps1 first.' }
            Write-Step 'Granting Fabric workspace roles to the managed identities'
            Add-WorkspaceRoleAssignments -State $state
        }

        Write-Step "Setting workspace inbound public access to $PublicAccess"
        $changed = Set-InboundPublicAccess -WorkspaceId $state.fabric.workspaceId -DefaultAction $PublicAccess
        Update-RayfinState -Update {
            param($s)
            $s.fabric.publicAccess = $PublicAccess
            if ($changed -or -not $s.fabric.publicAccessChangedUtc) {
                $s.fabric.publicAccessChangedUtc = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        exit 0
    }
    catch {
        Write-Error -ErrorAction Continue "Set-FabricWorkspaceAccess failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
