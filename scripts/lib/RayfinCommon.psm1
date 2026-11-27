# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
# RayfinCommon.psm1
# Purpose: Shared helpers for the Rayfin Fabric workspace private link test scripts.
#Requires -Version 7.0

$script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:TokenCache = @{}

#region Output

function Write-Step {
    <#
    .SYNOPSIS
        Writes a highlighted step heading.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "`n▶ $Message" -ForegroundColor Cyan
}

function Write-Ok {
    <#
    .SYNOPSIS
        Writes a success message.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "  ✅ $Message" -ForegroundColor Green
}

function Write-Info {
    <#
    .SYNOPSIS
        Writes an informational message.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "  • $Message" -ForegroundColor Gray
}

function Write-Warn {
    <#
    .SYNOPSIS
        Writes a warning message.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "  ⚠️  $Message" -ForegroundColor Yellow
}

#endregion Output

#region Settings and state

function Get-RayfinRepoRoot {
    <#
    .SYNOPSIS
        Returns the repository root folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return $script:RepoRoot
}

function Merge-Hashtable {
    <#
    .SYNOPSIS
        Recursively merges an override hashtable into a base hashtable (override wins).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Base, [Parameter(Mandatory)][hashtable]$Override)
    foreach ($key in $Override.Keys) {
        if ($Base[$key] -is [hashtable] -and $Override[$key] -is [hashtable]) {
            $Base[$key] = Merge-Hashtable -Base $Base[$key] -Override $Override[$key]
        }
        else {
            $Base[$key] = $Override[$key]
        }
    }
    return $Base
}

function Get-RayfinSettings {
    <#
    .SYNOPSIS
        Loads config/settings.json (plus the optional, git-ignored config/settings.local.json overrides) and resolves
        the subscription and tenant from the Azure CLI context.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $path = Join-Path $script:RepoRoot 'config/settings.json'
    $settings = Get-Content -Raw -Path $path | ConvertFrom-Json -AsHashtable
    $localPath = Join-Path $script:RepoRoot 'config/settings.local.json'
    if (Test-Path $localPath) {
        $settings = Merge-Hashtable -Base $settings -Override (Get-Content -Raw -Path $localPath | ConvertFrom-Json -AsHashtable)
    }
    $account = Invoke-AzJson -Arguments @('account', 'show')
    if (-not $settings.subscriptionId) {
        $settings.subscriptionId = $account.id
    }
    elseif ($settings.subscriptionId -ne $account.id) {
        Invoke-AzCli -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null
        $account = Invoke-AzJson -Arguments @('account', 'show')
    }
    $settings.tenantId = $account.tenantId
    $settings.userName = $account.user.name
    return $settings
}

function Get-RayfinStatePath {
    <#
    .SYNOPSIS
        Returns the path of the local deployment state file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return (Join-Path $script:RepoRoot '.state/state.json')
}

function Get-RayfinState {
    <#
    .SYNOPSIS
        Loads the local deployment state, or returns an empty state.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $path = Get-RayfinStatePath
    if (Test-Path $path) {
        return (Get-Content -Raw -Path $path | ConvertFrom-Json -AsHashtable)
    }
    return @{}
}

function Save-RayfinState {
    <#
    .SYNOPSIS
        Persists the local deployment state.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)
    $path = Get-RayfinStatePath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $State | ConvertTo-Json -Depth 20 | Set-Content -Path $path -Encoding utf8NoBOM
}

function Update-RayfinState {
    <#
    .SYNOPSIS
        Re-reads the state file, applies an update, and saves it.
    .DESCRIPTION
        Long-running scripts must not save a copy of the state they read at startup, because another script may have
        changed other keys in the meantime. The update script block receives the freshly loaded state hashtable.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock]$Update)
    $state = Get-RayfinState
    & $Update $state
    Save-RayfinState -State $state
}

function Get-RayfinTags {
    <#
    .SYNOPSIS
        Returns the configured resource tags plus an expiry date.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Settings)
    $tags = @{}
    foreach ($key in $Settings.tags.Keys) { $tags[$key] = $Settings.tags[$key] }
    $tags['expires'] = (Get-Date).ToUniversalTime().AddDays([int]$Settings.expiresInDays).ToString('yyyy-MM-dd')
    return $tags
}

#endregion Settings and state

#region Azure CLI

function Invoke-AzCli {
    <#
    .SYNOPSIS
        Runs an Azure CLI command and throws when it fails.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFailure
    )
    $output = & az @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "az $($Arguments[0..([Math]::Min(3, $Arguments.Count - 1))] -join ' ') failed (exit $exitCode): $text"
    }
    return $text
}

function Invoke-AzJson {
    <#
    .SYNOPSIS
        Runs an Azure CLI command once with JSON output and returns the parsed result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFailure
    )
    $all = & az @Arguments --output json 2>&1
    $exitCode = $LASTEXITCODE
    $stdout = ($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n"
    $stderr = ($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exitCode -ne 0) {
        if ($AllowFailure) { return $null }
        throw "az $($Arguments[0..([Math]::Min(3, $Arguments.Count - 1))] -join ' ') failed (exit $exitCode): $stderr"
    }
    $json = $stdout.Trim()
    if (-not $json) { return $null }
    return ($json | ConvertFrom-Json -AsHashtable -Depth 50)
}

function Get-AzAccessToken {
    <#
    .SYNOPSIS
        Gets (and caches) an access token for a resource from the Azure CLI login.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Resource)
    $cached = $script:TokenCache[$Resource]
    if ($cached -and $cached.ExpiresOn -gt (Get-Date).AddMinutes(5)) {
        return $cached.Token
    }
    $result = Invoke-AzJson -Arguments @('account', 'get-access-token', '--resource', $Resource)
    $script:TokenCache[$Resource] = @{
        Token     = $result.accessToken
        ExpiresOn = [DateTime]::Parse($result.expiresOn)
    }
    return $result.accessToken
}

#endregion Azure CLI

#region Fabric REST

function Invoke-FabricRequest {
    <#
    .SYNOPSIS
        Calls the Fabric REST API, retrying throttled calls and waiting for long-running operations.
    .PARAMETER Path
        Path relative to https://api.fabric.microsoft.com/v1/ (or a full URL).
    .PARAMETER BaseUri
        Base URI to use instead of the public Fabric endpoint (for example a workspace-specific FQDN).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [string]$BaseUri = 'https://api.fabric.microsoft.com/v1/',
        [switch]$NoThrow,
        [switch]$NoWait
    )
    $uri = if ($Path -match '^https://') { $Path } else { $BaseUri.TrimEnd('/') + '/' + $Path.TrimStart('/') }
    $token = Get-AzAccessToken -Resource 'https://api.fabric.microsoft.com'
    $headers = @{ Authorization = "Bearer $token" }
    $params = @{
        Method             = $Method
        Uri                = $uri
        Headers            = $headers
        SkipHttpErrorCheck = $true
        TimeoutSec         = 120
    }
    if ($null -ne $Body) {
        $params.Body = ($Body | ConvertTo-Json -Depth 20 -Compress)
        $params.ContentType = 'application/json'
    }

    for ($attempt = 1; $attempt -le 8; $attempt++) {
        $response = Invoke-WebRequest @params
        if ($response.StatusCode -eq 429 -or $response.StatusCode -ge 500) {
            $retryAfter = [int]($response.Headers['Retry-After'] | Select-Object -First 1)
            Start-Sleep -Seconds ([Math]::Max($retryAfter, 5 * $attempt))
            continue
        }
        break
    }

    $content = $null
    if ($response.Content) {
        try { $content = $response.Content | ConvertFrom-Json -AsHashtable -Depth 50 } catch { $content = $response.Content }
    }

    if ($response.StatusCode -eq 202 -and -not $NoWait) {
        $location = $response.Headers['Location'] | Select-Object -First 1
        if ($location) {
            return (Wait-FabricOperation -OperationUrl $location)
        }
    }

    $result = [pscustomobject]@{
        StatusCode = [int]$response.StatusCode
        Content    = $content
        Headers    = $response.Headers
        Raw        = $response.Content
    }
    if (-not $NoThrow -and $result.StatusCode -ge 400) {
        throw "Fabric $Method $uri failed with HTTP $($result.StatusCode): $($response.Content)"
    }
    return $result
}

function Wait-FabricOperation {
    <#
    .SYNOPSIS
        Polls a Fabric long-running operation until it completes and returns its result when available.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OperationUrl,
        [int]$TimeoutMinutes = 20
    )
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $state = Invoke-FabricRequest -Method GET -Path $OperationUrl -NoThrow -NoWait
        $status = if ($state.Content -is [hashtable]) { $state.Content.status } else { $null }
        if ($status -eq 'Succeeded') {
            $resultUrl = $OperationUrl.TrimEnd('/') + '/result'
            $result = Invoke-FabricRequest -Method GET -Path $resultUrl -NoThrow -NoWait
            if ($result.StatusCode -eq 200) { return $result }
            return $state
        }
        if ($status -eq 'Failed') {
            throw "Fabric operation failed: $($state.Raw)"
        }
        # Load-table operations return their own status object without the generic 'status' field.
        if ($state.StatusCode -eq 200 -and $state.Content -is [hashtable] -and $state.Content.ContainsKey('Status')) {
            if ($state.Content.Status -eq 'Success') { return $state }
            if ($state.Content.Status -eq 'Failed') { throw "Fabric operation failed: $($state.Raw)" }
        }
    }
    throw "Timed out waiting for Fabric operation $OperationUrl"
}

function Get-FabricWorkspaceHosts {
    <#
    .SYNOPSIS
        Builds the workspace-specific FQDNs used with a workspace-level private link.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$WorkspaceId)
    $id = $WorkspaceId.Replace('-', '').ToLowerInvariant()
    $zone = "z$($id.Substring(0, 2))"
    return @{
        api     = "$id.$zone.w.api.fabric.microsoft.com"
        portal  = "$id.$zone.c.fabric.microsoft.com"
        onelake = "$id.$zone.onelake.fabric.microsoft.com"
        dfs     = "$id.$zone.dfs.fabric.microsoft.com"
        blob    = "$id.$zone.blob.fabric.microsoft.com"
    }
}

function Send-OneLakeFile {
    <#
    .SYNOPSIS
        Uploads a file to a lakehouse Files folder with the OneLake DFS API (create, append, flush).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][byte[]]$Bytes,
        [string]$DfsHost = 'onelake.dfs.fabric.microsoft.com'
    )
    $token = Get-AzAccessToken -Resource 'https://storage.azure.com/'
    $headers = @{ Authorization = "Bearer $token"; 'x-ms-version' = '2023-11-03' }
    $uri = "https://$DfsHost/$WorkspaceId/$ItemId/$($RelativePath.TrimStart('/'))"

    $create = Invoke-WebRequest -Method PUT -Uri "$($uri)?resource=file" -Headers $headers -SkipHttpErrorCheck
    if ($create.StatusCode -ge 400) { throw "OneLake create $RelativePath failed: HTTP $($create.StatusCode) $($create.Content)" }

    $append = Invoke-WebRequest -Method PATCH -Uri "$($uri)?action=append&position=0" -Headers $headers -Body $Bytes -ContentType 'application/octet-stream' -SkipHttpErrorCheck
    if ($append.StatusCode -ge 400) { throw "OneLake append $RelativePath failed: HTTP $($append.StatusCode) $($append.Content)" }

    $flush = Invoke-WebRequest -Method PATCH -Uri "$($uri)?action=flush&position=$($Bytes.Length)" -Headers $headers -SkipHttpErrorCheck
    if ($flush.StatusCode -ge 400) { throw "OneLake flush $RelativePath failed: HTTP $($flush.StatusCode) $($flush.Content)" }
}

#endregion Fabric REST

#region Bridge

function Read-OneLakeFile {
    <#
    .SYNOPSIS
        Reads a OneLake file through the public DFS endpoint. Returns $null when the file doesn't exist.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AbfssPath)
    if ($AbfssPath -notmatch '^abfss://(?<ws>[^@]+)@(?<host>[^/]+)/(?<path>.+)$') { throw "Not an abfss path: $AbfssPath" }
    $uri = "https://$($Matches.host)/$($Matches.ws)/$($Matches.path)"
    $token = Get-AzAccessToken -Resource 'https://storage.azure.com/'
    $response = Invoke-WebRequest -Uri $uri -Headers @{ Authorization = "Bearer $token"; 'x-ms-version' = '2023-11-03' } -SkipHttpErrorCheck
    if ($response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ge 400) { throw "OneLake read failed: HTTP $($response.StatusCode) $($response.Content)" }
    $text = if ($response.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
    return $text
}

function Invoke-BridgeNotebook {
    <#
    .SYNOPSIS
        Runs the bridge notebook with a prompt through the Fabric job API and returns the result written to OneLake.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Bridge,
        [Parameter(Mandatory)][string]$Prompt,
        [int]$TimeoutMinutes = 20
    )
    $requestId = [guid]::NewGuid().ToString()
    $body = @{
        executionData = @{
            parameters = @{
                prompt            = @{ value = $Prompt; type = 'string' }
                request_id        = @{ value = $requestId; type = 'string' }
                apim_foundry_base = @{ value = $Bridge.apimFoundryBaseUrl; type = 'string' }
                result_root       = @{ value = $Bridge.resultRoot; type = 'string' }
            }
        }
    }
    $started = Get-Date
    $response = Invoke-FabricRequest -Method POST -Path "workspaces/$($Bridge.workspaceId)/items/$($Bridge.notebookId)/jobs/instances?jobType=RunNotebook" -Body $body -NoWait
    if ($response.StatusCode -ne 202) { throw "Notebook job submission failed: HTTP $($response.StatusCode) $($response.Raw)" }
    $location = $response.Headers['Location'] | Select-Object -First 1
    $jobInstanceId = ($location -split '/')[-1]
    Write-Info "Notebook job $jobInstanceId submitted"

    $deadline = $started.AddMinutes($TimeoutMinutes)
    $status = 'NotStarted'
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 15
        $job = (Invoke-FabricRequest -Method GET -Path $location -NoThrow -NoWait).Content
        if ($job.status -ne $status) { $status = $job.status; Write-Info "Notebook job status: $status ($([int]((Get-Date) - $started).TotalSeconds) s)" }
        if ($status -in 'Completed', 'Failed', 'Cancelled', 'Deduped') { break }
    }
    $text = Read-OneLakeFile -AbfssPath "$($Bridge.resultRoot)/$requestId.json"
    return [pscustomobject]@{
        requestId      = $requestId
        jobInstanceId  = $jobInstanceId
        jobStatus      = $status
        failureReason  = $job.failureReason
        elapsedSeconds = ((Get-Date) - $started).TotalSeconds
        result         = if ($text) { $text | ConvertFrom-Json -AsHashtable -Depth 30 } else { @{ status = 'NoResult' } }
    }
}

function Stop-BridgeServer {
    <#
    .SYNOPSIS
        Cancels any queued or running warm bridge server notebook run and waits until none is active.
    .DESCRIPTION
        Cancelling skips the server's final heartbeat, so the app sees the stale heartbeat and treats the bridge as
        stopped. For a graceful stop, set the dbo.BridgeServers row to state 'Stopped' with reason 'stop-requested'
        in the app's SQL database instead; the server finishes in-flight prompts and exits within a few seconds.
    .OUTPUTS
        The number of runs that were cancelled.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][hashtable]$Bridge, [int]$TimeoutSeconds = 300)
    $path = "workspaces/$($Bridge.workspaceId)/items/$($Bridge.serverNotebookId)/jobs/instances"
    # The job instance list is paginated; follow continuation links only when they point back at the Fabric API.
    $getActive = {
        $runs = [System.Collections.Generic.List[object]]::new()
        $next = $path
        for ($page = 0; $next -and $page -lt 20; $page++) {
            $content = (Invoke-FabricRequest -Method GET -Path $next -NoThrow).Content
            foreach ($run in @($content.value)) { if ($run) { $runs.Add($run) } }
            $next = if ([string]$content.continuationUri -like 'https://api.fabric.microsoft.com/v1/*') { $content.continuationUri } else { $null }
        }
        @($runs | Where-Object { $_.status -in 'NotStarted', 'InProgress' })
    }
    $active = @(& $getActive)
    $cancelled = $active.Count
    foreach ($run in $active) {
        Invoke-FabricRequest -Method POST -Path "$path/$($run.id)/cancel" -NoThrow -NoWait | Out-Null
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($active.Count -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10
        $active = @(& $getActive)
    }
    if ($active.Count) { throw "Bridge server run $($active[0].id) is still $($active[0].status) after cancellation." }
    return $cancelled
}

#endregion Bridge

#region Test data

function Get-RayfinExpectedValues {
    <#
    .SYNOPSIS
        Computes the expected answers (product count, revenue by category) from the seed CSV files.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $products = Import-Csv -Path (Join-Path $script:RepoRoot 'data/products.csv')
    $sales = Import-Csv -Path (Join-Path $script:RepoRoot 'data/sales.csv')
    $priceById = @{}
    $categoryById = @{}
    foreach ($p in $products) {
        $priceById[$p.product_id] = [decimal]$p.unit_price
        $categoryById[$p.product_id] = $p.category
    }
    $revenue = @{}
    foreach ($s in $sales) {
        $category = $categoryById[$s.product_id]
        $revenue[$category] = [decimal]($revenue[$category] ?? 0) + ([decimal]$s.quantity * $priceById[$s.product_id])
    }
    $ranked = $revenue.GetEnumerator() | Sort-Object -Property Value -Descending
    return @{
        productCount     = @($products).Count
        topCategory      = $ranked[0].Key
        topRevenue       = $ranked[0].Value
        revenueByCategory = $revenue
    }
}

function New-RayfinSecret {
    <#
    .SYNOPSIS
        Generates a random alphanumeric secret.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([int]$Length = 40)
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'.ToCharArray()
    $bytes = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes($Length)
    return -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

#endregion Test data

Export-ModuleMember -Function @(
    'Write-Step', 'Write-Ok', 'Write-Info', 'Write-Warn',
    'Get-RayfinRepoRoot', 'Get-RayfinSettings', 'Get-RayfinStatePath', 'Get-RayfinState', 'Save-RayfinState', 'Update-RayfinState', 'Get-RayfinTags',
    'Invoke-AzCli', 'Invoke-AzJson', 'Get-AzAccessToken',
    'Invoke-FabricRequest', 'Wait-FabricOperation', 'Get-FabricWorkspaceHosts', 'Send-OneLakeFile',
    'Read-OneLakeFile', 'Invoke-BridgeNotebook', 'Stop-BridgeServer',
    'Get-RayfinExpectedValues', 'New-RayfinSecret'
)
