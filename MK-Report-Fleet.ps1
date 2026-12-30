param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$AccountName,
    [int]$ExpectedServers = 0,
    [int]$TimeoutMinutes = 90,
    [int]$BatchSize = 20,
    [int]$BatchPauseSeconds = 30,
    [string]$GroupPrefix = 'group-',
    [string]$InspectRunbook = 'MK-Inspect',
    [string]$DceEndpoint = '',
    [string]$DcrImmutableId = '',
    [string]$Stream = 'Custom-MachineKeys',
    [switch]$SkipLogIngestion
)
$ErrorActionPreference = 'Continue'

$baseUri = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Automation/automationAccounts/$AccountName"

function Get-MiToken([string]$resource) {
    try {
        $response = Invoke-RestMethod -Uri "$($env:IDENTITY_ENDPOINT)?resource=$resource&api-version=2019-08-01" -Method GET -Headers @{'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER} -TimeoutSec 30
        return $response.access_token
    } catch { return $null }
}

function Invoke-ArmRest([string]$Method, [string]$Uri, $Body = $null, $Token = $script:armToken) {
    $headers = @{ Authorization = "Bearer $Token"; 'Content-Type' = 'application/json' }
    $bodyJson = if($Body -is [string]){ $Body } elseif($Body){ $Body | ConvertTo-Json -Depth 6 } else { $null }
    try {
        if($bodyJson){
            return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $headers -Body $bodyJson -TimeoutSec 60
        } else {
            return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $headers -TimeoutSec 60
        }
    } catch {
        $statusCode = 0
        $errorBody = ''
        $retryAfter = ''
        try {
            $resp = $_.Exception.Response
            if($resp -is [System.Net.HttpWebResponse]){
                $statusCode = [int]$resp.StatusCode
                $stream = $resp.GetResponseStream()
                if($stream){
                    $reader = New-Object System.IO.StreamReader($stream)
                    $errorBody = $reader.ReadToEnd()
                    $reader.Close()
                }
                $retryAfter = [string]$resp.Headers['Retry-After']
            } elseif($resp -is [System.Net.Http.HttpResponseMessage]){
                $statusCode = [int]$resp.StatusCode
                if($resp.Headers.RetryAfter){ if($resp.Headers.RetryAfter.Delta){ $retryAfter = [string][int]$resp.Headers.RetryAfter.Delta.TotalSeconds } else { $retryAfter = $resp.Headers.RetryAfter.Date.ToString('r') } }
                if($_.ErrorDetails -and $_.ErrorDetails.Message){ $errorBody = [string]$_.ErrorDetails.Message }
            } else {
                $statusCode = -1
                $errorBody = $_.Exception.Message
            }
        } catch {
            $statusCode = -1
            $errorBody = $_.Exception.Message
        }
        return @{ __error = $true; __status = $statusCode; __body = $errorBody; __retryAfter = $retryAfter }
    }
}

$script:armToken = Get-MiToken 'https://management.azure.com/'
if(-not $script:armToken){ Write-Output 'FATAL: cannot acquire ARM token'; exit 1 }

Write-Output "=== MK-Report Fleet Dispatcher v2 ==="
Write-Output "Timestamp: $((Get-Date).ToUniversalTime().ToString('o'))"

$runningJobs = @()
$jobsUri = "$baseUri/jobs?api-version=2023-11-01&status=Running"
while($jobsUri){
    $jobsPage = Invoke-ArmRest 'GET' $jobsUri
    if($jobsPage.__error){ break }
    $runningJobs += @($jobsPage.value)
    $jobsUri = $jobsPage.nextLink
}
$conflict = @($runningJobs | Where-Object { $_.properties.runbook.name -eq $myInvocation.MyCommand.Name -and (-not $env:AUTOMATION_JOB_ID -or $_.id -notlike "*$env:AUTOMATION_JOB_ID*") })
if($conflict.Count -gt 0){ Write-Output "OVERLAP: another dispatcher run is running. Exiting."; return }

$allGroups = @()
$listUri = "$baseUri/hybridRunbookWorkerGroups?api-version=2022-08-08"
while($listUri){
    $page = Invoke-ArmRest 'GET' $listUri
    if($page.__error){ Write-Output "FATAL: group listing failed: $($page.__status) $($page.__body.Substring(0, [Math]::Min(100, $page.__body.Length)))"; exit 1 }
    $allGroups += @($page.value | Where-Object { $_.name -like "$GroupPrefix*" })
    $listUri = $page.nextLink
    if($listUri){ Write-Output "  pagination: fetching next page..." }
}
Write-Output "Hybrid worker groups found: $($allGroups.Count) (expected: $expectedServers)"
if($allGroups.Count -ne $expectedServers){
    Write-Output "WARNING: group count ($($allGroups.Count)) != expected ($expectedServers). $($expectedServers - $allGroups.Count) servers will be missed."
}
if($allGroups.Count -eq 0){ Write-Output "No $GroupPrefix* groups. Nothing to inspect."; return }

$runId = [guid]::NewGuid().ToString()
$jobs = @()
$notStarted = @()
$batchNum = 0
for($i = 0; $i -lt $allGroups.Count; $i += $BatchSize){
    $batchNum++
    $batch = @($allGroups[$i..([Math]::Min($i + $BatchSize - 1, $allGroups.Count - 1))])
    foreach($group in $batch){
        $jobGuid = [guid]::NewGuid().ToString()
        $body = @{ properties = @{ runbook = @{ name = $InspectRunbook }; runOn = $group.name; parameters = @{ RunId = $runId } } } | ConvertTo-Json -Depth 4
        $result = Invoke-ArmRest 'PUT' "$baseUri/jobs/$jobGuid`?api-version=2023-11-01" $body
        if($result.__error){
            if($result.__status -eq 429){
                $retryAfter = if($result.__retryAfter){ [int]$result.__retryAfter } else { 30 }
                Write-Output "  429 on $($group.name). Waiting ${retryAfter}s..."
                Start-Sleep -Seconds $retryAfter
                $result = Invoke-ArmRest 'PUT' "$baseUri/jobs/$jobGuid`?api-version=2023-11-01" $body
                if($result.__error){
                    $notStarted += @{ Group = $group.name; Reason = "429-retry-failed" }
                    continue
                }
            } else {
                $notStarted += @{ Group = $group.name; Reason = "HTTP-$($result.__status)" }
                continue
            }
        }
        $jobs += @{ JobId = $jobGuid; Group = $group.name }
    }
    if($i + $BatchSize -lt $allGroups.Count){
        Start-Sleep -Seconds $BatchPauseSeconds
    }
}
Write-Output "Started $($jobs.Count) Inspect jobs ($($notStarted.Count) not started)"
foreach($ns in $notStarted){ Write-Output "  NOT_STARTED: $($ns.Group): $($ns.Reason)" }

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$completed = @{}
$pollErrors = @{}
while($jobs.Count -gt $completed.Count -and (Get-Date) -lt $deadline){
    Start-Sleep -Seconds 25
    foreach($j in $jobs){
        if($completed.ContainsKey($j.JobId)){ continue }
        $status = Invoke-ArmRest 'GET' "$baseUri/jobs/$($j.JobId)`?api-version=2023-11-01"
        if($status.__error){
            $pollErrors[$j.JobId] = $pollErrors[$j.JobId] + 1
            if($pollErrors[$j.JobId] -lt 5){ continue }
            $completed[$j.JobId] = 'POLL_ERROR'
            continue
        }
        if($status.properties.status -in @('Completed','Failed','Suspended','Stopped')){
            $completed[$j.JobId] = $status.properties.status
        }
    }
}
foreach($j in $jobs){
    if(-not $completed.ContainsKey($j.JobId)){ $completed[$j.JobId] = 'TIMEOUT' }
}

$allRecords = @()
$healthy = 0; $drift = 0; $failed = 0; $timeout = 0; $pollErr = 0; $unparsed = 0
foreach($j in $jobs){
    $status = $completed[$j.JobId]
    if($status -eq 'POLL_ERROR'){ $pollErr++; continue }
    if($status -eq 'TIMEOUT'){ $timeout++; continue }
    if($status -ne 'Completed'){ $failed++; continue }
    $output = Invoke-ArmRest 'GET' "$baseUri/jobs/$($j.JobId)/output?api-version=2023-11-01"
    if($output.__error){ $unparsed++; continue }
    $outputText = if($output -is [string]){ $output } else { $output | Out-String }
    $allLines = $outputText -split "`n"
    $jsonStart = ($allLines | Select-String -Pattern '^\{' | Select-Object -Last 1).LineNumber
    if($jsonStart){
        $jsonText = ($allLines[($jsonStart - 1)..($allLines.Count - 1)] -join "`n").Trim()
        try {
            $record = $jsonText | ConvertFrom-Json
            if($record -and $record.Host){
                $allRecords += $record
                if($record.DriftCount -gt 0){ $drift++ } else { $healthy++ }
            } else { $unparsed++ }
        } catch { $unparsed++ }
    } else { $unparsed++ }
}

Write-Output ""
Write-Output "=== Fleet Summary ==="
Write-Output "Expected: $ExpectedServers"
Write-Output "Groups found: $($allGroups.Count)"
Write-Output "Jobs started: $($jobs.Count) ($($notStarted.Count) not started)"
Write-Output "Healthy: $healthy"
Write-Output "Drift detected: $drift"
Write-Output "Failed: $failed"
Write-Output "Timed out: $timeout"
Write-Output "Poll errors: $pollErr"
Write-Output "Unparsed output: $unparsed"
Write-Output "Coverage: $([Math]::Round(100.0 * $healthy / $expectedServers, 1))% ($healthy of $expectedServers)"

if($drift -gt 0){
    Write-Output ""
    Write-Output "--- Servers with drift ---"
    foreach($r in $allRecords | Where-Object { $_.DriftCount -gt 0 }){
        Write-Output "  $($r.Host): $($r.Disposition) (drift=$($r.DriftCount))"
    }
}

$dispositions = $allRecords | Group-Object Disposition | Sort-Object Count -Descending
Write-Output ""
Write-Output "--- Key Dispositions ---"
foreach($d in $dispositions){ Write-Output "  $($d.Name): $($d.Count)" }

if($notStarted.Count -gt 0){
    Write-Output ""
    Write-Output "--- Not Started ---"
    foreach($ns in $notStarted){ Write-Output "  $($ns.Group): $($ns.Reason)" }
}

$fleetSummary = @{
    Timestamp = (Get-Date).ToUniversalTime().ToString('o')
    RunId = $runId
    Host = 'FLEET-SUMMARY'
    Mode = 'FleetSummary'
    W3SVC = 'N/A'
    ModuleVersion = 'N/A'
    Disposition = "Groups=$($allGroups.Count);Started=$($jobs.Count);Healthy=$healthy;Drift=$drift;Failed=$failed;Timeout=$timeout;PollErr=$pollErr;Unparsed=$unparsed;NotStarted=$($notStarted.Count)"
    AutoGenV4Count = $healthy
    AutoGenV2Count = 0
    PoolCount = $allGroups.Count
    V2Pools = 0
    CustomPools = 0
    LoadedProfilePools = 0
    AppOverrides = 0
    DriftCount = $drift
    LastRotation = ''
    ConfigStates = '{}'
}
$allRecords += $fleetSummary

# One FleetStatus row per group that produced no inspection record, so a missing
# server carries its job state into the table instead of vanishing.
$postedGroups = @{}
foreach($j in $jobs){ if($allRecords | Where-Object { $_.RunId -eq $runId -and $_.Host -eq ($j.Group -replace ('^' + [regex]::Escape($GroupPrefix)), '') }){ $postedGroups[$j.Group] = $true } }
$statusStamp = (Get-Date).ToUniversalTime().ToString('o')
function New-FleetStatus([string]$group, [string]$disposition){
    return @{ RunId = $runId; Host = ($group -replace ('^' + [regex]::Escape($GroupPrefix)), ''); Timestamp = $statusStamp; Mode = 'FleetStatus'; Disposition = $disposition; DriftCount = -1; ModuleVersion = 'unknown'; W3SVC = 'unknown'; AutoGenV4Count = 0; AutoGenV2Count = 0; PoolCount = $null; V2Pools = $null; CustomPools = $null; LoadedProfilePools = $null; AppOverrides = $null; LastRotation = ''; ConfigStates = '{}'; DriftDetail = @(); AutoGenV4Accounts = ''; OverrideSites = '' }
}
foreach($ns in $notStarted){ $allRecords += New-FleetStatus $ns.Group ('NOT_STARTED-' + $ns.Reason) }
foreach($j in $jobs){
    if($postedGroups.ContainsKey($j.Group)){ continue }
    $st = $completed[$j.JobId]
    $disp = switch($st){ 'Completed' { 'UNPARSED' } 'TIMEOUT' { 'TIMEOUT' } 'POLL_ERROR' { 'POLL_ERROR' } default { 'FAILED' } }
    $allRecords += New-FleetStatus $j.Group $disp
}

if(-not $SkipLogIngestion -and $allRecords.Count -gt 0){
    Write-Output ""
    Write-Output "Posting $($allRecords.Count) records to Log Analytics..."
    $logToken = Get-MiToken 'https://monitor.azure.com'
    if(-not $logToken){
        Write-Output "LA ingestion FAILED: cannot acquire monitor token"
    } else {
        $logHeaders = @{ Authorization = "Bearer $logToken"; 'Content-Type' = 'application/json' }
        $ingestUri = "$dceEndpoint/dataCollectionRules/$dcrImmutableId/streams/$Stream?api-version=2023-01-01"
        $chunkSize = 40
        $posted = 0; $ingestFailures = 0
        for($i = 0; $i -lt $allRecords.Count; $i += $chunkSize){
            $chunk = @($allRecords[$i..([Math]::Min($i + $chunkSize - 1, $allRecords.Count - 1))])
            $laRecords = @()
            foreach($r in $chunk){
                $laRecords += @{
                    Timestamp = $r.Timestamp
                    RunId = $r.RunId
                    Host = $r.Host
                    Mode = $r.Mode
                    W3SVC = $r.W3SVC
                    ModuleVersion = $r.ModuleVersion
                    Disposition = $r.Disposition
                    AutoGenV4Count = $r.AutoGenV4Count
                    AutoGenV2Count = $r.AutoGenV2Count
                    PoolCount = $r.PoolCount
                    V2Pools = $r.V2Pools
                    CustomPools = $r.CustomPools
                    LoadedProfilePools = $r.LoadedProfilePools
                    AppOverrides = $r.AppOverrides
                    DriftCount = $r.DriftCount
                    LastRotation = $r.LastRotation
                    ConfigStates = ($r.ConfigStates | ConvertTo-Json -Compress)
                }
            }
            $ingestBody = $laRecords | ConvertTo-Json -Depth 4
            if($laRecords.Count -eq 1){ $ingestBody = "[$ingestBody]" }
            try {
                Invoke-RestMethod -Uri $ingestUri -Method POST -Headers $logHeaders -Body $ingestBody -TimeoutSec 60 | Out-Null
                $posted += $chunk.Count
            } catch {
                $ingestFailures++
                $statusCode = 0
                $errorDetail = ''
                try {
                    $statusCode = [int]$_.Exception.Response.StatusCode
                    $stream = $_.Exception.Response.GetResponseStream()
                    if($stream){
                        $reader = New-Object System.IO.StreamReader($stream)
                        $errorDetail = $reader.ReadToEnd()
                        $reader.Close()
                    }
                } catch { $errorDetail = $_.Exception.Message }
                Write-Output "  LA chunk $($i / $chunkSize + 1) FAILED: HTTP $statusCode"
                if($errorDetail){ Write-Output "  detail: $($errorDetail.Substring(0, [Math]::Min(200, $errorDetail.Length)))" }
            }
        }
        Write-Output "LA ingestion: $posted records posted, $ingestFailures chunk failures"
    }
}

Write-Output ""
Write-Output "=== End MK-Report Fleet v2 ==="
