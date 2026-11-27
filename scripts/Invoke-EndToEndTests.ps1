#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Runs the end-to-end tests for the Fabric workspace private link chain.
.DESCRIPTION
    1. Control plane: verifies the deployed configuration (private endpoints approved, public access disabled,
       APIM VNet integration, Foundry network injection, capability host, model deployment).
    2. Public path (from this machine): verifies Fabric REST, OneLake, SQL, APIM, the SQL API, and Foundry reject
       public traffic. Waits for the workspace deny policy to take effect (it can take up to 30 minutes).
    3. Private path (from an ACI runner inside the VNet): DNS, direct Fabric REST/OneLake/SQL through the
       workspace private endpoint, every APIM operation, and the Foundry agent calling APIM through its OpenAPI tool.
    4. Rayfin app: signs in to the deployed Fabric app (direct Entra token exchange), proves its functions can't reach
       the APIM private endpoint directly, runs one Fabric notebook per request through the managed private endpoint,
       and runs the warm SQL bridge: the app writes prompts straight to its SQL database, the always-on bridge
       notebook answers them privately, and the test checks cold start, warm latency, parallel prompts, protected
       answer fields, the heartbeat, and a graceful stop requested through SQL.
    Results are printed as a table and written to .state/results.
.PARAMETER SkipPrivateRunner
    Skips the in-VNet runner (private path and agent tests).
.PARAMETER SkipAgentTests
    Runs the in-VNet runner without the Foundry agent test.
.PARAMETER PublicDenyWaitMinutes
    Maximum minutes to wait for the workspace public-access deny to take effect. Defaults to the configured value.
.PARAMETER KeepRunner
    Keeps the ACI container group after the run for troubleshooting.
.PARAMETER SkipRayfin
    Skips the Rayfin app tests. They need a Rayfin CLI sign-in (rayfin login) for the direct Entra token exchange, and
    go-sqlcmd for the graceful-stop test.
.EXAMPLE
    ./scripts/Invoke-EndToEndTests.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$SkipPrivateRunner,

    [Parameter(Mandatory = $false)]
    [switch]$SkipAgentTests,

    [Parameter(Mandatory = $false)]
    [int]$PublicDenyWaitMinutes = -1,

    [Parameter(Mandatory = $false)]
    [switch]$KeepRunner,

    [Parameter(Mandatory = $false)]
    [switch]$SkipRayfin
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/RayfinCommon.psm1') -Force

$script:Results = [System.Collections.Generic.List[object]]::new()

#region Functions

function Add-Result {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('PASS', 'FAIL', 'SKIP', 'INFO')][string]$Status,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Detail,
        [Parameter(Mandatory)][string]$Path
    )
    $script:Results.Add([pscustomobject]@{ Path = $Path; Id = $Id; Status = $Status; Detail = $Detail })
    $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'Yellow'; INFO = 'Gray' }[$Status]
    Write-Host ("  {0,-5} {1,-44} {2}" -f $Status, $Id, ($Detail.Length -gt 150 ? $Detail.Substring(0, 150) + '…' : $Detail)) -ForegroundColor $color
}

function Test-Condition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Detail,
        [string]$Path = 'control-plane'
    )
    Add-Result -Id $Id -Status ($Condition ? 'PASS' : 'FAIL') -Detail $Detail -Path $Path
}

function Get-PrivateEndpointStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PrivateEndpointId)
    $pe = Invoke-AzJson -Arguments @('network', 'private-endpoint', 'show', '--ids', $PrivateEndpointId) -AllowFailure
    if (-not $pe) { return 'Missing' }
    $connection = @($pe.privateLinkServiceConnections) + @($pe.manualPrivateLinkServiceConnections) | Where-Object { $_ } | Select-Object -First 1
    return $connection.privateLinkServiceConnectionState.status
}

function Invoke-ControlPlaneTests {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$State)
    Write-Step 'Control plane (Azure Resource Manager and Fabric admin APIs)'
    $rg = $Settings.resourceGroupName
    $infra = $State.infra
    $fabric = $State.fabric

    $workspace = Invoke-FabricRequest -Method GET -Path "admin/workspaces/$($fabric.workspaceId)" -NoThrow
    $capacity = (Invoke-FabricRequest -Method GET -Path 'capacities').Content.value | Where-Object { $_.id -eq $fabric.capacityId } | Select-Object -First 1
    Test-Condition -Id 'CP-01-fabric-workspace-on-f-sku' -Condition ($workspace.StatusCode -eq 200 -and $workspace.Content.capacityId -eq $fabric.capacityId -and $capacity.sku -match '^F') `
        -Detail "$($fabric.workspaceName) on $($capacity.displayName) ($($capacity.sku), $($capacity.region))"

    $policy = Invoke-FabricRequest -Method GET -Path "workspaces/$($fabric.workspaceId)/networking/communicationPolicy" -NoThrow
    $inbound = $policy.Content.inbound.publicAccessRules.defaultAction
    Test-Condition -Id 'CP-02-fabric-inbound-public-access-deny' -Condition ($inbound -eq 'Deny') -Detail "inbound=$inbound outbound=$($policy.Content.outbound.publicAccessRules.defaultAction)"

    $pls = Invoke-AzJson -Arguments @('resource', 'show', '--ids', $infra.fabric.privateLinkServiceId, '--api-version', '2024-06-01') -AllowFailure
    $peStatus = Get-PrivateEndpointStatus -PrivateEndpointId $infra.fabric.privateEndpointId
    $records = Invoke-AzJson -Arguments @('network', 'private-dns', 'record-set', 'a', 'list', '--resource-group', $rg, '--zone-name', 'privatelink.fabric.microsoft.com')
    $recordSummary = ($records | ForEach-Object { "$($_.name.Split('.')[-1] -eq 'api' ? 'w.api' : ($_.name -replace '^.*\.z[0-9a-f]{2}\.', ''))=$($_.aRecords[0].ipv4Address)" }) -join ', '
    Test-Condition -Id 'CP-03-fabric-private-link-and-endpoint' -Condition ($pls -and $pls.properties.workspaceId -eq $fabric.workspaceId -and $peStatus -eq 'Approved' -and @($records).Count -ge 5) `
        -Detail "PLS for workspace, PE $peStatus, privatelink.fabric.microsoft.com: $recordSummary"

    $apim = Invoke-AzJson -Arguments @('resource', 'show', '--ids', $infra.apim.id, '--api-version', '2024-05-01')
    $apimPe = Get-PrivateEndpointStatus -PrivateEndpointId $infra.apim.privateEndpointId
    Test-Condition -Id 'CP-04-apim-private-inbound-vnet-outbound' -Condition (
        $apim.sku.name -eq 'StandardV2' -and $apim.properties.virtualNetworkType -eq 'External' -and
        $apim.properties.virtualNetworkConfiguration.subnetResourceId -like '*/snet-apim' -and
        $apim.properties.publicNetworkAccess -eq 'Disabled' -and $apimPe -eq 'Approved') `
        -Detail "$($apim.sku.name), VNet integration=$($apim.properties.virtualNetworkType) (snet-apim), publicNetworkAccess=$($apim.properties.publicNetworkAccess), PE $apimPe"

    $site = Invoke-AzJson -Arguments @('webapp', 'show', '--resource-group', $rg, '--name', $infra.sqlApi.name)
    $siteConfig = Invoke-AzJson -Arguments @('webapp', 'config', 'show', '--resource-group', $rg, '--name', $infra.sqlApi.name)
    $sitePe = Get-PrivateEndpointStatus -PrivateEndpointId $infra.sqlApi.privateEndpointId
    Test-Condition -Id 'CP-05-sql-api-private' -Condition (
        $site.virtualNetworkSubnetId -like '*/snet-app' -and $siteConfig.ipSecurityRestrictionsDefaultAction -eq 'Deny' -and $sitePe -eq 'Approved') `
        -Detail "VNet integration snet-app (route all=$($siteConfig.vnetRouteAllEnabled)), main site public default action=$($siteConfig.ipSecurityRestrictionsDefaultAction), PE $sitePe"

    $account = Invoke-AzJson -Arguments @('resource', 'show', '--ids', $infra.foundry.accountId, '--api-version', '2025-04-01-preview')
    $injection = @($account.properties.networkInjections)[0]
    $accountPe = Get-PrivateEndpointStatus -PrivateEndpointId $infra.foundry.privateEndpointId
    Test-Condition -Id 'CP-06-foundry-network-injected-private' -Condition (
        $account.properties.publicNetworkAccess -eq 'Disabled' -and $injection.scenario -eq 'agent' -and
        $injection.subnetArmId -like '*/snet-agent' -and $accountPe -eq 'Approved') `
        -Detail "publicNetworkAccess=$($account.properties.publicNetworkAccess), networkInjections=$($injection.scenario)->snet-agent, PE $accountPe"

    $deploymentUrl = "https://management.azure.com$($infra.foundry.accountId)/deployments/$($infra.foundry.modelDeploymentName)?api-version=2025-04-01-preview"
    $model = Invoke-AzJson -Arguments @('rest', '--method', 'get', '--url', $deploymentUrl) -AllowFailure
    Test-Condition -Id 'CP-07-foundry-small-model-deployment' -Condition ($model.properties.provisioningState -eq 'Succeeded') `
        -Detail "$($model.properties.model.name) $($model.properties.model.version) $($model.sku.name) capacity $($model.sku.capacity) ($($model.properties.provisioningState))"

    $capHostUrl = "https://management.azure.com$($infra.foundry.projectId)/capabilityHosts/$($infra.foundry.capabilityHostName)?api-version=2025-04-01-preview"
    $capHost = Invoke-AzJson -Arguments @('rest', '--method', 'get', '--url', $capHostUrl) -AllowFailure
    Test-Condition -Id 'CP-08-foundry-capability-host' -Condition ($capHost.properties.provisioningState -eq 'Succeeded') `
        -Detail "$($infra.foundry.capabilityHostName): $($capHost.properties.provisioningState) (BYO Cosmos DB, Storage, AI Search)"

    $dependencyStatus = foreach ($key in 'cosmos', 'search', 'storage') {
        "$key PE $(Get-PrivateEndpointStatus -PrivateEndpointId $infra.dependencyPrivateEndpoints[$key])"
    }
    Test-Condition -Id 'CP-09-foundry-dependencies-private' -Condition (-not ($dependencyStatus -notmatch 'Approved')) -Detail ($dependencyStatus -join ', ')

    if ($State.bridge) {
        $mpe = (Invoke-FabricRequest -Method GET -Path "workspaces/$($State.bridge.workspaceId)/managedPrivateEndpoints/$($State.bridge.managedPrivateEndpointId)" -NoThrow).Content
        $connections = @(Invoke-AzJson -Arguments @('network', 'private-endpoint-connection', 'list', '--id', $infra.apim.id))
        $fabricConnection = $connections | Where-Object { $_.name -eq $State.bridge.apimConnectionName } | Select-Object -First 1
        Test-Condition -Id 'CP-10-fabric-managed-private-endpoint-to-apim' -Condition (
            $mpe.provisioningState -eq 'Succeeded' -and $mpe.connectionState.status -eq 'Approved' -and
            $fabricConnection.properties.privateLinkServiceConnectionState.status -eq 'Approved') `
            -Detail "MPE $($mpe.name) ($($mpe.targetSubresourceType)) $($mpe.provisioningState)/$($mpe.connectionState.status); APIM connection $($State.bridge.apimConnectionName) $($fabricConnection.properties.privateLinkServiceConnectionState.status)"
    }
}

function Invoke-PublicHttp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Token,
        [hashtable]$Headers = @{},
        [ValidateSet('GET', 'POST')][string]$Method = 'GET',
        [string]$Body
    )
    if ($Token) { $Headers['Authorization'] = "Bearer $Token" }
    $params = @{ Uri = $Uri; Method = $Method; Headers = $Headers; SkipHttpErrorCheck = $true; TimeoutSec = 60 }
    if ($Body) { $params.Body = $Body; $params.ContentType = 'application/json' }
    try {
        $response = Invoke-WebRequest @params
        $code = ''
        try { $json = $response.Content | ConvertFrom-Json -AsHashtable; $code = $json.errorCode ?? $json.error.code ?? $json.code ?? '' } catch { $code = '' }
        return @{ Status = [int]$response.StatusCode; Code = $code; Body = [string]$response.Content }
    }
    catch {
        return @{ Status = 0; Code = $_.Exception.GetType().Name; Body = $_.Exception.Message }
    }
}

function Test-PublicDenied {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Description, [Parameter(Mandatory)][hashtable]$Result)
    # APIM v2 rejects public traffic with HTTP 404 and a JSON body that says public network access is disabled.
    $platformRejection = $Result.Body -match 'public network access on this .+ is disabled'
    $denied = $Result.Status -in 0, 401, 403 -or $platformRejection
    $detail = "$Description -> HTTP $($Result.Status)$(if ($Result.Code) { " ($($Result.Code))" })$(if ($platformRejection) { ' (public network access is disabled)' })"
    Add-Result -Id $Id -Status ($denied ? 'PASS' : 'FAIL') -Detail $detail -Path 'public-internet'
}

function Invoke-PublicPathTests {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][int]$WaitMinutes)
    Write-Step 'Public internet path (this machine) must be rejected'
    $fabric = $State.fabric
    $infra = $State.infra
    $fabricToken = Get-AzAccessToken -Resource 'https://api.fabric.microsoft.com'
    $storageToken = Get-AzAccessToken -Resource 'https://storage.azure.com/'
    $publicItems = "https://api.fabric.microsoft.com/v1/workspaces/$($fabric.workspaceId)/items"

    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    $result = Invoke-PublicHttp -Uri $publicItems -Token $fabricToken
    while ($result.Status -eq 200 -and (Get-Date) -lt $deadline) {
        $since = if ($fabric.publicAccessChangedUtc) { [int]((Get-Date).ToUniversalTime() - [DateTime]::Parse($fabric.publicAccessChangedUtc).ToUniversalTime()).TotalMinutes } else { '?' }
        Write-Info "Public Fabric API still allowed; the deny policy is propagating ($since min since it was set). Rechecking in 60 s."
        Start-Sleep -Seconds 60
        $result = Invoke-PublicHttp -Uri $publicItems -Token $fabricToken
    }
    Test-PublicDenied -Id 'PUB-01-fabric-rest-public-endpoint' -Description 'GET api.fabric.microsoft.com/.../items' -Result $result

    $hosts = $fabric.hosts
    $publicDns = (Resolve-DnsName -Name $hosts.api -Type A -ErrorAction SilentlyContinue | Where-Object Type -eq 'A' | Select-Object -First 1).IPAddress
    Add-Result -Id 'PUB-00-workspace-fqdn-public-dns' -Status 'INFO' -Detail "$($hosts.api) resolves to public $publicDns from the internet" -Path 'public-internet'
    Test-PublicDenied -Id 'PUB-02-fabric-rest-workspace-fqdn' -Description "GET $($hosts.api)/.../items from the internet" `
        -Result (Invoke-PublicHttp -Uri "https://$($hosts.api)/v1/workspaces/$($fabric.workspaceId)/items" -Token $fabricToken)

    $canaryPath = "$($fabric.workspaceId)/$($fabric.lakehouseId)/Files/seed/canary.json"
    Test-PublicDenied -Id 'PUB-03-onelake-public-endpoint' -Description 'GET onelake.dfs.fabric.microsoft.com canary.json' `
        -Result (Invoke-PublicHttp -Uri "https://onelake.dfs.fabric.microsoft.com/$canaryPath" -Token $storageToken -Headers @{ 'x-ms-version' = '2023-11-03' })
    Test-PublicDenied -Id 'PUB-04-onelake-workspace-fqdn' -Description "GET $($hosts.dfs) canary.json from the internet" `
        -Result (Invoke-PublicHttp -Uri "https://$($hosts.dfs)/$canaryPath" -Token $storageToken -Headers @{ 'x-ms-version' = '2023-11-03' })

    if (Get-Command sqlcmd -ErrorAction SilentlyContinue) {
        $sqlOutput = & sqlcmd -S $fabric.sqlServerPublic -d $fabric.lakehouseName --authentication-method ActiveDirectoryAzCli -Q 'SET NOCOUNT ON; SELECT TOP 1 code FROM dbo.canary' -h -1 -W -l 30 2>&1 | Out-String
        $leaked = $sqlOutput -match [regex]::Escape($fabric.canary)
        $reason = (($sqlOutput -split "`n" | Where-Object { $_ -match 'Msg|denied|error|Login' } | Select-Object -First 1) ?? $sqlOutput).Trim()
        Add-Result -Id 'PUB-05-sql-endpoint-public-tds' -Status ($leaked ? 'FAIL' : 'PASS') -Path 'public-internet' `
            -Detail ($leaked ? 'Public TDS query returned data' : "Public TDS rejected: $($reason.Substring(0, [Math]::Min(160, $reason.Length)))")
    }
    else {
        Add-Result -Id 'PUB-05-sql-endpoint-public-tds' -Status 'SKIP' -Detail 'go-sqlcmd is not installed locally' -Path 'public-internet'
    }

    # No caller token: with public network access disabled, APIM must reject the request before any policy runs.
    Test-PublicDenied -Id 'PUB-06-apim-gateway-public' -Description "GET $($infra.apim.fabricGatewayBaseUrl)/whoami from the internet" `
        -Result (Invoke-PublicHttp -Uri "$($infra.apim.fabricGatewayBaseUrl)/whoami")
    Test-PublicDenied -Id 'PUB-07-sql-api-public' -Description "GET https://$($infra.sqlApi.host)/api/health from the internet" `
        -Result (Invoke-PublicHttp -Uri "https://$($infra.sqlApi.host)/api/health")
    $aiToken = try { Get-AzAccessToken -Resource 'https://ai.azure.com' } catch { $null }
    Test-PublicDenied -Id 'PUB-08-foundry-project-public' -Description 'GET Foundry project agents from the internet' `
        -Result (Invoke-PublicHttp -Uri "$($infra.foundry.projectEndpoint)/agents?api-version=v1" -Token $aiToken)
    Test-PublicDenied -Id 'PUB-09-apim-foundry-gateway-public' -Description "POST $($infra.apim.foundryGatewayBaseUrl)/chat from the internet" `
        -Result (Invoke-PublicHttp -Uri "$($infra.apim.foundryGatewayBaseUrl)/chat" -Method POST -Body '{"prompt":"hello"}')
}

function Test-IpInCidr {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Ip, [Parameter(Mandatory)][string]$Cidr)
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$parsed)) { return $false }
    $network, $bits = $Cidr.Split('/')
    $toUInt = { param($address) $b = ([System.Net.IPAddress]::Parse($address)).GetAddressBytes(); [Array]::Reverse($b); [uint64][BitConverter]::ToUInt32($b, 0) }
    $all = [uint64]4294967295
    $mask = if ([int]$bits -eq 0) { [uint64]0 } else { ($all -shl (32 - [int]$bits)) -band $all }
    return ((& $toUInt $Ip) -band $mask) -eq ((& $toUInt $network) -band $mask)
}

function Test-IsPrivateIp {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Ip)
    foreach ($cidr in '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10') {
        if (Test-IpInCidr -Ip $Ip -Cidr $cidr) { return $true }
    }
    return $false
}

function Invoke-RayfinClient {
    <#
    .SYNOPSIS
        Drives the deployed Rayfin app through the Rayfin backend, the same path the app frontend uses.
    .DESCRIPTION
        Runs src/rayfin-app/scripts/invoke-bridge.mjs, which exchanges a delegated Entra token (Item.Execute.All, taken
        from the Rayfin CLI sign-in cache) for a Rayfin session, probes APIM directly, runs one notebook per request
        (startFoundryBridge and getFoundryBridgeResult), and runs the warm SQL bridge (FoundryRequest rows written
        directly through the Rayfin data API plus ensureBridgeServer). Returns the JSON events: poll and sql-result
        events are collected in lists, sql-state events are keyed by when (before or after), and the rest by type.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Nonce,
        [int]$TimeoutSeconds = 1500,
        [int]$WarmRequests = 3,
        [int]$ParallelRequests = 5
    )
    $appRoot = Join-Path (Get-RayfinRepoRoot) 'src/rayfin-app'
    $variables = @{
        RAYFIN_API_URL         = $State.rayfin.apiUrl
        RAYFIN_PUBLISHABLE_KEY = $State.rayfin.publishableKey
        BRIDGE_NONCE           = $Nonce
        BRIDGE_MODE            = 'all'
        BRIDGE_TIMEOUT_SECONDS = [string]$TimeoutSeconds
        SQL_WARM_REQUESTS      = [string]$WarmRequests
        SQL_PARALLEL_REQUESTS  = [string]$ParallelRequests
    }
    $events = @{
        poll      = [System.Collections.Generic.List[object]]::new()
        sqlResult = [System.Collections.Generic.List[object]]::new()
        sqlState  = @{}
        log       = [System.Collections.Generic.List[string]]::new()
    }
    try {
        foreach ($name in $variables.Keys) { Set-Item -Path "Env:$name" -Value $variables[$name] }
        Push-Location $appRoot
        $output = & node scripts/invoke-bridge.mjs 2>&1
        $events.exitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
        foreach ($name in $variables.Keys) { Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue }
    }
    foreach ($line in @($output | ForEach-Object { [string]$_ })) {
        $parsed = $null
        if ($line.StartsWith('{')) { try { $parsed = $line | ConvertFrom-Json -AsHashtable -Depth 40 } catch { $parsed = $null } }
        if (-not $parsed -or -not $parsed.type) { $events.log.Add($line); continue }
        switch ($parsed.type) {
            'poll' { $events.poll.Add($parsed); Write-Info "Bridge job: $($parsed.jobStatus) ($($parsed.elapsedSeconds) s)" }
            'sql-result' { $events.sqlResult.Add($parsed); Write-Info "SQL bridge $($parsed.phase): $($parsed.row.status) in $([math]::Round($parsed.elapsedMs / 1000, 1)) s" }
            'sql-state' { $events.sqlState[$parsed.when] = $parsed.server }
            default { $events[$parsed.type] = $parsed }
        }
    }
    return $events
}

function Invoke-AppSql {
    <#
    .SYNOPSIS
        Runs T-SQL against the Rayfin app's SQL database with go-sqlcmd and the Azure CLI sign-in.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Query)
    $database = $State.rayfin.sqlDatabase
    $output = & sqlcmd -S "$($database.serverFqdn),1433" -d $database.databaseName --authentication-method ActiveDirectoryAzCli -Q "SET NOCOUNT ON; $Query" -h -1 -W -l 60 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed: $output" }
    return $output.Trim()
}

function Test-GatewayEvidence {
    <#
    .SYNOPSIS
        Checks that a bridge call stayed private: APIM resolved to a private address, the call arrived through the
        bridge workspace's managed private endpoint, and the caller IP is outside the customer VNet.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)]$Addresses, [Parameter(Mandatory)]$Gateway)
    $dnsPrivate = @($Addresses).Count -gt 0 -and -not (@($Addresses) | Where-Object { -not (Test-IsPrivateIp -Ip $_) })
    $callerOutsideVnet = -not (Test-IpInCidr -Ip ([string]$Gateway.callerIp) -Cidr $State.infra.network.vnetAddressPrefix)
    $viaFabricMpe = $Gateway.viaPrivateEndpoint -eq $true -and $Gateway.privateEndpointConnection -eq $State.bridge.apimConnectionName
    return @{
        ok     = $dnsPrivate -and $viaFabricMpe -and $callerOutsideVnet
        detail = "resolved APIM to $(@($Addresses) -join ','); APIM saw connection $($Gateway.privateEndpointConnection) from $($Gateway.callerIp), viaPrivateEndpoint=$($Gateway.viaPrivateEndpoint)"
    }
}

function ConvertTo-UtcDate {
    <#
    .SYNOPSIS
        Converts a timestamp from the Rayfin data API (SQL datetime2, stored in UTC) to a UTC DateTime.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param($Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc)
    }
    if ($Value) {
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        return [datetime]::Parse([string]$Value, [cultureinfo]::InvariantCulture, $styles)
    }
    return $null
}

function Invoke-RayfinTests {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$State)
    Write-Step 'Rayfin app (Fabric Apps functions) to the private APIM Foundry gateway'
    if (-not $State.rayfin -or -not $State.bridge -or -not $State.rayfin.apiUrl -or -not $State.bridge.serverNotebookId) {
        Add-Result -Id 'RAYFIN-00-deployed' -Status 'SKIP' -Detail 'Rayfin bridge app is not deployed (Deploy-FabricBridge.ps1, Deploy-RayfinApp.ps1)' -Path 'rayfin-app'
        return
    }
    # Start from a stopped bridge server, so the first warm-bridge request measures a cold start.
    $cancelled = Stop-BridgeServer -Bridge $State.bridge
    if ($cancelled) { Write-Info "Stopped $cancelled running bridge server run(s) before the test" }

    $nonce = "RAYFIN-APP-$(New-RayfinSecret -Length 8)".ToUpperInvariant()
    $run = Invoke-RayfinClient -State $State -Nonce $nonce

    $signin = $run.signin
    if (-not $signin -or -not $signin.authenticated) {
        $why = if ($run.error) { "$($run.error.code): $($run.error.message)" } else { ($run.log | Select-Object -Last 5) -join ' ' }
        Add-Result -Id 'RAYFIN-01-rayfin-session' -Status 'FAIL' -Path 'rayfin-app' `
            -Detail "Direct Entra sign-in to the Rayfin backend failed ($why). Run 'rayfin login' from src/rayfin-app and confirm externalEntraExchange is enabled in rayfin.yml."
        return
    }
    Add-Result -Id 'RAYFIN-01-rayfin-session' -Status 'PASS' -Path 'rayfin-app' `
        -Detail "Exchanged a delegated Entra token ($($signin.tokenSource), aud $($signin.token.aud), Item.Execute.All=$($signin.token.hasItemExecuteAll)) for a Rayfin session; functions and data are called through the Rayfin backend like the app frontend"

    $o = $run.probe.output
    if ($o) {
        $publicIp = if ([string]$o.bodySnippet -match 'client public IP address ([0-9.]+)') { $Matches[1] } else { 'unknown' }
        $blocked = -not $o.reachedGatewayPrivately -and $o.rejectedAsPublicTraffic -and -not $o.tcpToPrivateEndpoint.connected
        Add-Result -Id 'RAYFIN-02-direct-call-blocked' -Status ($blocked ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
            -Detail "Rayfin function runtime ($($o.sku), $($o.region)) resolved APIM to $(@($o.dns.addresses) -join ','), APIM rejected it as public traffic from $publicIp, and TCP to the APIM private endpoint $($o.tcpToPrivateEndpoint.host):443 failed ($($o.tcpToPrivateEndpoint.error))"
    }
    else {
        Add-Result -Id 'RAYFIN-02-direct-call-blocked' -Status 'FAIL' -Detail "probeDirectApim returned no output: $($run.error | ConvertTo-Json -Depth 5 -Compress)" -Path 'rayfin-app'
    }

    # One notebook run per request.
    $notebookNonce = "$nonce-NB"
    $s = $run.start.output
    if (-not $s.jobInstanceId) {
        $startDetail = if ($run.start) { $run.start } else { $run.error }
        Add-Result -Id 'RAYFIN-03-start-bridge' -Status 'FAIL' -Detail "startFoundryBridge failed: $($startDetail | ConvertTo-Json -Depth 5 -Compress)" -Path 'rayfin-app'
    }
    else {
        Add-Result -Id 'RAYFIN-03-start-bridge' -Status 'PASS' -Path 'rayfin-app' `
            -Detail "startFoundryBridge ran notebook job $($s.jobInstanceId) as the Rayfin app identity, the app item owner (request $($s.requestId))"

        $poll = $run.result.output
        $elapsed = if ($run.result) { $run.result.elapsedSeconds } elseif ($run.timeout) { $run.timeout.elapsedSeconds } else { 'unknown' }
        $result = $poll.result
        $answer = [string]$result.response.answer
        if (-not $run.result -or $poll.status -ne 'Completed' -or $result.status -ne 'Succeeded' -or $answer -notmatch [regex]::Escape($notebookNonce)) {
            $failure = if ($run.result) { $poll } elseif ($run.timeout) { $run.timeout } else { $run.error }
            Add-Result -Id 'RAYFIN-04-bridge-answer' -Status 'FAIL' -Detail "After $elapsed s: $($failure | ConvertTo-Json -Depth 8 -Compress)" -Path 'rayfin-app'
        }
        else {
            Add-Result -Id 'RAYFIN-04-bridge-answer' -Status 'PASS' -Path 'rayfin-app' `
                -Detail "getFoundryBridgeResult returned Foundry's answer '$answer' after $elapsed s (model $($result.response.model))"

            $gateway = $result.response.gateway
            $evidence = Test-GatewayEvidence -State $State -Addresses $result.dns.addresses -Gateway $gateway
            Add-Result -Id 'RAYFIN-05-bridge-used-fabric-managed-private-endpoint' -Status ($evidence.ok ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
                -Detail "Notebook $($evidence.detail)"

            # Rayfin functions call external resources as the app identity (the app item owner), not the signed-in user.
            $owner = if ($State.rayfin.ownerObjectId) { $State.rayfin.ownerObjectId } else { (Invoke-AzCli -Arguments @('ad', 'signed-in-user', 'show', '--query', 'id', '--output', 'tsv')).Trim() }
            $identityOk = $gateway.callerObjectId -eq $owner -and $gateway.tokenAudience -match 'analysis.windows.net/powerbi/api|00000009-0000-0000-c000-000000000000'
            Add-Result -Id 'RAYFIN-06-bridge-identity' -Status ($identityOk ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
                -Detail "APIM validated a token for the Rayfin app identity (app item owner match=$($gateway.callerObjectId -eq $owner), aud $($gateway.tokenAudience)); signed-in user is the owner=$($signin.token.oid -eq $owner); APIM called Foundry $($gateway.foundryHost) with its managed identity"
        }
    }

    # Warm SQL bridge: the app writes prompts straight to its SQL database; the always-on notebook answers them.
    $sqlResults = @($run.sqlResult)
    $answered = { param($r) $r.row -and $r.row.status -eq 'Completed' -and [string]$r.row.answer -match [regex]::Escape([string]$r.expected) }
    $seconds = { param($r) [math]::Round($r.elapsedMs / 1000, 1) }
    $first = $sqlResults | Where-Object phase -eq 'first' | Select-Object -First 1
    if (-not $first) {
        Add-Result -Id 'RAYFIN-07-sql-direct-write' -Status 'FAIL' -Path 'rayfin-app' -Detail "The warm SQL bridge didn't run: $(($run.error ?? @{ log = ($run.log | Select-Object -Last 5) }) | ConvertTo-Json -Depth 5 -Compress)"
        return
    }
    Add-Result -Id 'RAYFIN-07-sql-direct-write' -Status ($first.row ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "The app wrote the prompt straight to its SQL database (FoundryRequest create through the Rayfin data API, $($first.createMs) ms) and read the row back under the owner-only row policy"

    $coldOk = & $answered $first
    $startedServer = if ($first.startedServer) { "started the bridge server notebook (run $($first.firstEnsure.jobInstanceId))" } else { "found the bridge server $($first.firstEnsure.state)" }
    Add-Result -Id 'RAYFIN-08-sql-bridge-cold-start' -Status ($coldOk ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "ensureBridgeServer $startedServer; the first answer '$($first.row.answer)' arrived after $(& $seconds $first) s, including the notebook start ($($first.ensureCalls) ensureBridgeServer call(s))"

    if ($first.row.gateway) {
        $gateway = $first.row.gateway | ConvertFrom-Json -AsHashtable -Depth 20
        $evidence = Test-GatewayEvidence -State $State -Addresses $gateway.dns -Gateway $gateway
        Add-Result -Id 'RAYFIN-09-sql-bridge-private-path' -Status ($evidence.ok ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
            -Detail "Bridge server $($evidence.detail); token aud $($gateway.tokenAudience), model $($gateway.model), APIM and Foundry took $($gateway.gatewaySeconds) s"
    }
    else {
        Add-Result -Id 'RAYFIN-09-sql-bridge-private-path' -Status 'FAIL' -Path 'rayfin-app' -Detail "No gateway evidence on the row: $($first.row | ConvertTo-Json -Depth 5 -Compress)"
    }

    $warm = @($sqlResults | Where-Object phase -eq 'warm')
    $warmOk = $warm.Count -gt 0 -and -not ($warm | Where-Object { -not (& $answered $_) })
    $warmTimes = $warm | ForEach-Object { & $seconds $_ }
    $warmMax = ($warmTimes | Measure-Object -Maximum).Maximum
    Add-Result -Id 'RAYFIN-10-sql-bridge-warm-latency' -Status (($warmOk -and $warmMax -lt 20) ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "$($warm.Count) sequential prompts answered in $($warmTimes -join ', ') s end to end (create row, ensureBridgeServer, poll the row every second)"

    $parallel = @($sqlResults | Where-Object phase -eq 'parallel')
    $parallelOk = $parallel.Count -gt 0 -and -not ($parallel | Where-Object { -not (& $answered $_) })
    Add-Result -Id 'RAYFIN-11-sql-bridge-parallel' -Status ($parallelOk ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "$($parallel.Count) prompts sent at once were all answered; the batch took $([math]::Round($run.'sql-parallel'.batchMs / 1000, 1)) s ($(($parallel | ForEach-Object { & $seconds $_ }) -join ', ') s each)"

    $spoof = $run.'sql-spoof'
    $protected = $spoof -and ($spoof.rejected -or $spoof.storedAnswer -ne 'SPOOFED-ANSWER')
    Add-Result -Id 'RAYFIN-12-sql-answer-fields-protected' -Status ($protected ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "Creating a row with status Completed and an answer as the signed-in user was $($spoof.rejected ? "rejected by the data API ($($spoof.message))" : "accepted with stored answer '$($spoof.storedAnswer)'")"

    $server = $run.sqlState.after
    $lastBeat = ConvertTo-UtcDate -Value $server.lastBeatAt
    $beatAge = if ($lastBeat) { [int]((Get-Date).ToUniversalTime() - $lastBeat).TotalSeconds } else { $null }
    $expectedRun = [string]$first.firstEnsure.jobInstanceId
    $sameRun = $expectedRun -and [string]$server.jobInstanceId -eq $expectedRun
    Add-Result -Id 'RAYFIN-13-sql-bridge-heartbeat' -Status (($server.state -eq 'Running' -and $null -ne $beatAge -and $beatAge -lt 60 -and $sameRun) ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
        -Detail "The app read the BridgeServer heartbeat through the data API: state $($server.state), job instance $($server.jobInstanceId) (the run ensureBridgeServer reported: $sameRun), $($server.processed) processed, last heartbeat $beatAge s ago, runtime $($server.runtime)"

    # Graceful stop: write the stop request straight to SQL; the server finishes in-flight prompts and exits.
    if (Get-Command sqlcmd -ErrorAction SilentlyContinue) {
        Invoke-AppSql -State $State -Query "UPDATE dbo.BridgeServers SET state = N'Stopped', reason = N'stop-requested' WHERE id = '00000000-0000-0000-0000-000000000001';" | Out-Null
        $stopStarted = Get-Date
        $final = ''
        while (((Get-Date) - $stopStarted).TotalSeconds -lt 120) {
            Start-Sleep -Seconds 5
            $final = Invoke-AppSql -State $State -Query "SELECT state + '|' + ISNULL(reason, '') + '|' + CAST(processed AS nvarchar(10)) FROM dbo.BridgeServers WHERE id = '00000000-0000-0000-0000-000000000001';"
            if ($final -match '^Stopped\|stopped-by-request') { break }
        }
        $stopped = $final -match '^Stopped\|stopped-by-request'
        Add-Result -Id 'RAYFIN-14-sql-bridge-graceful-stop' -Status ($stopped ? 'PASS' : 'FAIL') -Path 'rayfin-app' `
            -Detail "A stop request written to dbo.BridgeServers stopped the server in $([int]((Get-Date) - $stopStarted).TotalSeconds) s (final heartbeat: $final)"
    }
    else {
        Add-Result -Id 'RAYFIN-14-sql-bridge-graceful-stop' -Status 'SKIP' -Path 'rayfin-app' -Detail 'go-sqlcmd is not installed locally; the bridge server was cancelled through the job API instead'
    }
    Stop-BridgeServer -Bridge $State.bridge | Out-Null
}

function Invoke-PrivateRunner {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings, [Parameter(Mandatory)][hashtable]$State, [switch]$NoAgent, [switch]$Keep)
    Write-Step 'Private path (ACI runner inside the VNet)'
    $repoRoot = Get-RayfinRepoRoot
    $rg = $Settings.resourceGroupName
    $infra = $State.infra
    $fabric = $State.fabric

    $fileMap = [ordered]@{
        'run.sh'                     = 'tests/runner/run.sh'
        'vnet_tests.py'              = 'tests/runner/vnet_tests.py'
        'agent_test.py'              = 'src/agent/agent_test.py'
        'fabric-gateway.openapi.json' = 'src/agent/fabric-gateway.openapi.json'
        'requirements.txt'           = 'src/agent/requirements.txt'
    }
    $files = @{}
    foreach ($key in $fileMap.Keys) {
        $text = (Get-Content -Raw -Path (Join-Path $repoRoot $fileMap[$key])) -replace "`r`n", "`n"
        $files[$key] = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text))
    }

    $environment = [ordered]@{
        AZURE_CLIENT_ID               = $State.identities.runner.clientId
        RUNNER_PRINCIPAL_ID           = $State.identities.runner.principalId
        VNET_ADDRESS_PREFIX           = $infra.network.vnetAddressPrefix
        FABRIC_WORKSPACE_ID           = $fabric.workspaceId
        FABRIC_LAKEHOUSE_ID           = $fabric.lakehouseId
        FABRIC_LAKEHOUSE_NAME         = $fabric.lakehouseName
        FABRIC_API_HOST               = $infra.fabric.hosts.api
        FABRIC_DFS_HOST               = $infra.fabric.hosts.dfs
        FABRIC_ONELAKE_HOST           = $infra.fabric.hosts.onelake
        FABRIC_BLOB_HOST              = $infra.fabric.hosts.blob
        FABRIC_SQL_SERVER             = $fabric.sqlServerPrivateLink
        APIM_HOST                     = $infra.apim.gatewayHost
        APIM_FABRIC_BASE_URL          = $infra.apim.fabricGatewayBaseUrl
        APIM_FOUNDRY_BASE_URL         = $infra.apim.foundryGatewayBaseUrl
        FOUNDRY_NONCE                 = "RAYFIN-VNET-$(New-RayfinSecret -Length 8)".ToUpperInvariant()
        GATEWAY_AUDIENCE              = $State.gateway.audience
        SQLAPI_HOST                   = $infra.sqlApi.host
        FOUNDRY_HOSTS                 = ($infra.foundry.hosts -join ',')
        FOUNDRY_PROJECT_ENDPOINT      = $infra.foundry.projectEndpoint
        FOUNDRY_MODEL_DEPLOYMENT_NAME = $infra.foundry.modelDeploymentName
        OPENAPI_CONNECTION_ID         = $infra.foundry.gatewayConnectionId
        EXPECTED_CANARY               = $fabric.canary
        EXPECTED_PRODUCT_COUNT        = [string]$fabric.expected.productCount
        EXPECTED_TOP_CATEGORY         = $fabric.expected.topCategory
        AGENT_SUBNET_PREFIX           = $infra.network.subnetPrefixes.agent
        FOUNDRY_PROJECT_PRINCIPAL_ID  = $infra.foundry.projectPrincipalId
        EXPECT_PUBLIC_DENIED          = ($fabric.publicAccess -eq 'Deny').ToString().ToLowerInvariant()
        RUN_AGENT_TESTS               = (-not $NoAgent).ToString().ToLowerInvariant()
    }

    $resultsDir = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'results'
    New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null
    $maxAttempts = 2
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
        $name = "aci-rayfin-runner-$stamp"
        $paramsPath = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'runner.parameters.json'
        @{
            '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters     = @{
                name        = @{ value = $name }
                location    = @{ value = $Settings.location }
                tags        = @{ value = (Get-RayfinTags -Settings $Settings) }
                identityId  = @{ value = $State.identities.runner.id }
                subnetId    = @{ value = $infra.network.subnetIds.runner }
                files       = @{ value = $files }
                environment = @{ value = $environment }
            }
        } | ConvertTo-Json -Depth 10 | Set-Content -Path $paramsPath -Encoding utf8NoBOM

        Write-Info "Starting $name in snet-runner"
        try {
            Invoke-AzJson -Arguments @(
                'deployment', 'group', 'create', '--resource-group', $rg, '--name', "rayfin-runner-$stamp",
                '--template-file', (Join-Path $repoRoot 'infra/runner/aci-runner.bicep'), '--parameters', "@$paramsPath"
            ) | Out-Null
        }
        finally {
            Remove-Item -Path $paramsPath -Force -ErrorAction SilentlyContinue
        }

        $deadline = (Get-Date).AddMinutes(25)
        do {
            Start-Sleep -Seconds 20
            $container = Invoke-AzJson -Arguments @('container', 'show', '--resource-group', $rg, '--name', $name)
            $current = $container.containers[0].instanceView.currentState
            Write-Info "Runner state: $($current.state) $($current.detailStatus)"
        } while ($current.state -ne 'Terminated' -and (Get-Date) -lt $deadline)

        $logs = Invoke-AzCli -Arguments @('container', 'logs', '--resource-group', $rg, '--name', $name)
        $logPath = Join-Path $resultsDir "runner-$stamp.log"
        $logs | Set-Content -Path $logPath -Encoding utf8NoBOM
        Write-Info "Runner log: $logPath"
        if (-not $Keep) {
            Invoke-AzCli -Arguments @('container', 'delete', '--resource-group', $rg, '--name', $name, '--yes') -AllowFailure | Out-Null
        }

        $runnerResults = @(foreach ($line in ($logs -split "`n")) {
                if ($line -match '^RESULT\|([^|]+)\|(PASS|FAIL|SKIP|INFO)\|(.*)$') {
                    [pscustomobject]@{ Id = $Matches[1]; Status = $Matches[2]; Detail = $Matches[3].Trim() }
                }
            })
        $dnsFailed = @($runnerResults | Where-Object { $_.Id -eq 'VNET-00-runner-dns' -and $_.Status -eq 'FAIL' }).Count -gt 0
        if ($dnsFailed -and $attempt -lt $maxAttempts) {
            Write-Info "DNS didn't work in $name; retrying in a new container group"
            continue
        }

        foreach ($r in $runnerResults) {
            $path = if ($r.Id -like 'AGENT-*') { 'foundry-agent' } else { 'private-vnet' }
            Add-Result -Id $r.Id -Status $r.Status -Detail $r.Detail -Path $path
        }
        if ($runnerResults.Count -eq 0) {
            Add-Result -Id 'VNET-00-runner' -Status 'FAIL' -Detail "No results parsed; container state $($current.state). See $logPath" -Path 'private-vnet'
        }
        if ($current.state -ne 'Terminated') {
            Add-Result -Id 'VNET-00-runner-timeout' -Status 'FAIL' -Detail 'Runner didn''t finish within 25 minutes' -Path 'private-vnet'
        }
        break
    }
}

function Write-TestReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)
    $resultsDir = Join-Path (Split-Path -Parent (Get-RayfinStatePath)) 'results'
    New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $script:Results | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $resultsDir "results-$stamp.json") -Encoding utf8NoBOM

    $generated = (Get-Date).ToUniversalTime()
    $counts = ($script:Results | Group-Object Status | ForEach-Object { "$($_.Count) $($_.Name.ToLowerInvariant())" }) -join ', '
    $lines = @(
        '---'
        'title: Rayfin Fabric private link test results'
        "description: End-to-end private link test results for Fabric workspace $($State.fabric.workspaceName) ($counts)"
        "ms.date: $($generated.ToString('yyyy-MM-dd'))"
        'ms.topic: reference'
        '---'
        ''
        "## Run $($generated.ToString('u'))"
        ''
        "Workspace: $($State.fabric.workspaceName) ($($State.fabric.workspaceId)); resource group: $($State.resourceGroupName). Totals: $counts."
        ''
        '| Path | Test | Result | Detail |'
        '| --- | --- | --- | --- |'
    )
    foreach ($r in $script:Results) {
        $lines += "| $($r.Path) | $($r.Id) | $($r.Status) | $(($r.Detail -replace '\|', '/') -replace '\s+', ' ') |"
    }
    $markdownPath = Join-Path $resultsDir "results-$stamp.md"
    $lines | Set-Content -Path $markdownPath -Encoding utf8NoBOM
    Copy-Item -Path $markdownPath -Destination (Join-Path $resultsDir 'latest.md') -Force
    return $markdownPath
}

#endregion Functions

#region Main Execution

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $settings = Get-RayfinSettings
        $state = Get-RayfinState
        foreach ($required in 'fabric', 'gateway', 'identities', 'infra') {
            if (-not $state[$required]) { throw "Missing '$required' in the local state. Deploy first." }
        }
        if ($PublicDenyWaitMinutes -lt 0) { $PublicDenyWaitMinutes = [int]$settings.fabric.publicAccessPropagationTimeoutMinutes }

        Invoke-ControlPlaneTests -Settings $settings -State $state
        Invoke-PublicPathTests -Settings $settings -State $state -WaitMinutes $PublicDenyWaitMinutes
        if (-not $SkipPrivateRunner) {
            Invoke-PrivateRunner -Settings $settings -State $state -NoAgent:$SkipAgentTests -Keep:$KeepRunner
        }
        if (-not $SkipRayfin) {
            Invoke-RayfinTests -Settings $settings -State $state
        }

        $report = Write-TestReport -State $state
        $summary = $script:Results | Group-Object Status | ForEach-Object { "$($_.Name)=$($_.Count)" }
        $failed = @($script:Results | Where-Object Status -eq 'FAIL')
        Write-Host "`nSummary: $($summary -join ', ')  Report: $report" -ForegroundColor ($failed.Count ? 'Red' : 'Green')
        exit ($failed.Count ? 1 : 0)
    }
    catch {
        Write-Error -ErrorAction Continue "Invoke-EndToEndTests failed: $($_.Exception.Message)"
        exit 1
    }
}

#endregion Main Execution
