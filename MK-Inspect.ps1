param(
    [string]$RunId = [guid]::NewGuid().ToString(),
    [string]$WinDir = $(if($env:windir){ $env:windir } else { 'C:\Windows' }),
    [string]$ModuleName = 'MachineKeyManagement',
    [string]$MarkerPath = 'HKLM:\SOFTWARE\MachineKeyRotation',
    [string]$BaselinePath = 'C:\ProgramData\MachineKeyRotation\baseline.json'
)
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
try {

$report = [ordered]@{
    RunId = $RunId
    Host = $env:COMPUTERNAME
    Timestamp = (Get-Date).ToUniversalTime().ToString('o')
    Mode = 'Inspect'
}
$lines = @()
function Log([string]$m){ $lines += $m; Write-Output $m }

Log "=== MK-Inspect Report: $env:COMPUTERNAME ==="
Log "RunId: $RunId"
Log "Timestamp: $($report.Timestamp)"
Log "Mode: Inspect (report-only, no mutation)"

$w3 = $null
try { $w3 = Get-CimInstance Win32_Service -Filter "Name='W3SVC'" -OperationTimeoutSec 20 -ErrorAction Stop } catch {}
$w3State = $(if($w3){ $w3.State } else { 'ABSENT' })
$report.W3SVC = $w3State
Log "W3SVC: $w3State"
if($w3State -ne 'Running'){ Log "WARNING: W3SVC is $w3State" }

$m = Get-Module -ListAvailable $ModuleName | Sort-Object Version -Descending | Select-Object -First 1
$moduleVersion = $(if($m){ $m.Version.ToString() } else { 'NOT_INSTALLED' })
$report.ModuleVersion = $moduleVersion
Log "Module: $moduleVersion"

function Get-MkState([string]$path){
    if(-not (Test-Path -LiteralPath $path)){ return 'ABSENT' }
    try{ [xml]$x = Get-Content -LiteralPath $path -Raw }catch{ return 'UNREADABLE' }
    $mk = $x.configuration.'system.web'.machineKey
    if($null -eq $mk){ return 'NONE' }
    $vk = [string]$mk.validationKey
    $dk = [string]$mk.decryptionKey
    if(($vk -and $vk -notmatch 'AutoGenerate') -or ($dk -and $dk -notmatch 'AutoGenerate')){ return 'EXPLICIT' }
    return 'AUTOGEN'
}

$configStates = @{}
foreach($f in @('Framework64','Framework')){
    foreach($clr in @('v4.0.30319','v2.0.50727')){
        $dir = Join-Path $WinDir ("Microsoft.NET\$f\$clr\Config")
        $wc = Get-MkState (Join-Path $dir 'web.config')
        $mc = Get-MkState (Join-Path $dir 'machine.config')
        $configStates["${f}_${clr}_wc"] = $wc
        $configStates["${f}_${clr}_mc"] = $mc
    }
}
$report.ConfigStates = $configStates
Log "V4 Root: Framework64=$($configStates['Framework64_v4.0.30319_wc']), Framework=$($configStates['Framework_v4.0.30319_wc'])"
Log "V2 Root: Framework64=$($configStates['Framework64_v2.0.50727_wc']), Framework=$($configStates['Framework_v2.0.50727_wc'])"

$v4wc64 = $configStates['Framework64_v4.0.30319_wc']
$v4wc32 = $configStates['Framework_v4.0.30319_wc']
$v4mc64 = $configStates['Framework64_v4.0.30319_mc']
$v4mc32 = $configStates['Framework_v4.0.30319_mc']
$v4states = @($v4wc64, $v4wc32, $v4mc64, $v4mc32)
if($v4states -contains 'UNREADABLE'){ $disposition = 'UNREADABLE' }
elseif($v4mc64 -eq 'EXPLICIT' -or $v4mc32 -eq 'EXPLICIT'){ $disposition = 'EXPLICIT' }
elseif($v4wc64 -eq $v4wc32 -and $v4wc64 -eq 'NONE'){ $disposition = 'INHERITED' }
elseif($v4wc64 -eq $v4wc32 -and $v4wc64 -eq 'AUTOGEN'){ $disposition = 'ROTATED-AUTOGEN' }
elseif($v4wc64 -ne $v4wc32){ $disposition = 'ARCH-MIXED' }
elseif($v4wc64 -eq 'EXPLICIT' -or $v4wc32 -eq 'EXPLICIT'){ $disposition = 'EXPLICIT' }
else{ $disposition = $v4wc64 }
$report.Disposition = $disposition
Log "Disposition: $disposition"

function Count-AutoGen([string]$version){
    $n = 0
    $accounts = @()
    foreach($view in @('Registry64','Registry32')){
        $base = $null
        try{ $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]$view) }catch{ continue }
        try{
            $store = $base.OpenSubKey("SOFTWARE\Microsoft\ASP.NET\$version\AutoGenKeys")
            if($null -eq $store){ continue }
            foreach($sid in $store.GetSubKeyNames()){
                $acct = $null
                try{ $acct = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value }catch{}
                $hasKey = $false
                try{
                    $idKey = $store.OpenSubKey($sid)
                    if($idKey){
                        foreach($vn in $idKey.GetValueNames()){
                            if($vn -like 'AutoGenKey*' -and $idKey.GetValueKind($vn).ToString() -eq 'Binary'){ $hasKey = $true; $n++; break }
                        }
                        $idKey.Dispose()
                    }
                }catch{}
                if($hasKey -and $acct){ $accounts += $acct }
            }
            $store.Dispose()
        }catch{}
        finally{ $base.Dispose() }
    }
    return @{ Count = $n; Accounts = ($accounts | Sort-Object -Unique) }
}
$ag4 = Count-AutoGen '4.0.30319.0'
$ag2 = Count-AutoGen '2.0.50727.0'
$report.AutoGenV4Count = $ag4.Count
$report.AutoGenV4Accounts = $ag4.Accounts
$report.AutoGenV2Count = $ag2.Count
Log "AutoGen V4: $($ag4.Count) identities with keys"
Log "AutoGen V2: $($ag2.Count) identities with keys"

$appHostPath = Join-Path $WinDir 'System32\inetsrv\config\applicationHost.config'
$poolCount = 0
$v2Pools = 0
$customPools = 0
$lupPools = 0
$overrideCount = 0
$overrideSites = @()
$appHostState = 'Absent'
if(Test-Path -LiteralPath $appHostPath){ $appHostState = $(if($w3State -eq 'Running'){ 'Running' } else { 'Stopped' }) }
if($appHostState -eq 'Running'){
    try{
        $rawAh = Get-Content -LiteralPath $appHostPath -Raw -ErrorAction Stop
        [xml]$ah = $rawAh
        $pd = $ah.SelectSingleNode('/configuration/system.applicationHost/applicationPools/applicationPoolDefaults/processModel')
        $defId = ''; $defLup = 'false'
        if($pd){ $defId = $pd.GetAttribute('identityType'); $defLup = $pd.GetAttribute('loadUserProfile') }
        foreach($pool in $ah.SelectNodes('/configuration/system.applicationHost/applicationPools/add')){
            $poolCount++
            $rt = $pool.GetAttribute('managedRuntimeVersion')
            if($rt -match '^v2\.0'){ $v2Pools++ }
            $pm = $pool.SelectSingleNode('processModel')
            $id = $defId; $l = $defLup
            if($pm){
                if($pm.HasAttribute('identityType')){ $id = $pm.GetAttribute('identityType') }
                if($pm.HasAttribute('loadUserProfile')){ $l = $pm.GetAttribute('loadUserProfile') }
            }
            if($id -and $id -ne 'ApplicationPoolIdentity'){ $customPools++ }
            if($l -eq 'true'){ $lupPools++ }
        }
        foreach($site in $ah.SelectNodes('/configuration/system.applicationHost/sites/site')){
            $sname = $site.GetAttribute('name')
            foreach($app in $site.SelectNodes('application')){
                $vd = $app.SelectSingleNode("virtualDirectory[@path='/']")
                if(-not $vd){ continue }
                $pp = [Environment]::ExpandEnvironmentVariables($vd.GetAttribute('physicalPath'))
                if(-not $pp){ continue }
                $wc = Join-Path $pp 'web.config'
                if(-not (Test-Path -LiteralPath $wc)){ continue }
                try{ [xml]$cx = Get-Content -LiteralPath $wc -Raw }catch{ continue }
                $mk = $cx.configuration.'system.web'.machineKey
                if($mk){
                    $vk = [string]$mk.validationKey
                    $dk = [string]$mk.decryptionKey
                    if(($vk -and $vk -notmatch 'AutoGenerate') -or ($dk -and $dk -notmatch 'AutoGenerate')){
                        $overrideCount++
                        $overrideSites += "$sname$($app.GetAttribute('path'))"
                    }
                }
            }
        }
    }catch{ $appHostState = 'Unreadable' }
}
if($appHostState -ne 'Running'){ $poolCount = $null; $v2Pools = $null; $customPools = $null; $lupPools = $null; $overrideCount = $null }
$report.AppHost = $appHostState
$report.PoolCount = $poolCount
$report.V2Pools = $v2Pools
$report.CustomPools = $customPools
$report.LoadedProfilePools = $lupPools
$report.AppOverrides = $overrideCount
$report.OverrideSites = $overrideSites
Log "Pools: $poolCount total, $v2Pools v2, $customPools custom-identity, $lupPools profile-loaded"
Log "App Overrides: $overrideCount$($(if($overrideSites){ ' (' + ($overrideSites -join ', ') + ')' } else { '' }))"

$marker = $null
try { $marker = Get-ItemProperty -LiteralPath $MarkerPath -ErrorAction Stop } catch {}
$report.LastRotation = $(if($marker -and $marker.LastMachineKeyRotation){ $marker.LastMachineKeyRotation } else { $null })
Log "Last Rotation Marker: $(if($report.LastRotation){ $report.LastRotation } else { 'none' })"


$previous = $null
if(Test-Path -LiteralPath $baselinePath){
    try{ $previous = Get-Content -LiteralPath $baselinePath -Raw | ConvertFrom-Json }catch{}
}

$driftDetected = @()
$driftDetail = @()
if($previous){
    Log ""
    Log "--- Drift vs previous baseline ($($previous.Timestamp)) ---"
    if($previous.ModuleVersion -ne $moduleVersion){ $driftDetected += "ModuleVersion: $($previous.ModuleVersion) -> $moduleVersion"; $driftDetail += "ModuleVersion: $($previous.ModuleVersion) -> $moduleVersion" }
    foreach($key in @('Framework64_v4.0.30319_wc','Framework_v4.0.30319_wc','Framework64_v4.0.30319_mc','Framework_v4.0.30319_mc')){
        $prev = $previous.ConfigStates.$key
        $curr = $configStates[$key]
        if($prev -ne $curr){ $driftDetected += "Config $key : $prev -> $curr"; $driftDetail += "Config $key : $prev -> $curr" }
    }
    if($previous.AutoGenV4Count -ne $ag4.Count){ $driftDetected += "AutoGenV4Count: $($previous.AutoGenV4Count) -> $($ag4.Count)"; $driftDetail += "AutoGenV4Count: $($previous.AutoGenV4Count) -> $($ag4.Count)" }
    if($appHostState -eq 'Running' -and $previous.AppOverrides -ne $overrideCount){ $driftDetected += "AppOverrides: $($previous.AppOverrides) -> $overrideCount"; $driftDetail += "AppOverrides: $($previous.AppOverrides) -> $overrideCount" }
    if($previous.Disposition -ne $disposition){ $driftDetected += "Disposition: $($previous.Disposition) -> $disposition"; $driftDetail += "Disposition: $($previous.Disposition) -> $disposition" }
    if($appHostState -eq 'Running' -and $previous.PoolCount -ne $poolCount){ $driftDetected += "PoolCount: $($previous.PoolCount) -> $poolCount"; $driftDetail += "PoolCount: $($previous.PoolCount) -> $poolCount" }
    if($driftDetected.Count -eq 0){
        Log "No changes detected"
    }
    else{
        foreach($d in $driftDetected){ Log "DRIFT: $d" }
    }
}
else{
    Log ""
    Log "--- First run: establishing baseline ---"
}
$report.DriftCount = $driftDetected.Count

$baselineDir = Split-Path $baselinePath -Parent
if(-not (Test-Path $baselineDir)){ New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null }
$report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $baselinePath -Encoding UTF8

Log ""
Log "Status: $(if($driftDetected.Count -gt 0){ 'DRIFT_DETECTED' } else { 'HEALTHY' })"
Log "=== End MK-Inspect Report ==="

$report | Add-Member -NotePropertyName DriftDetail -NotePropertyValue $driftDetail -Force
$report | Add-Member -NotePropertyName AutoGenV4Accounts -NotePropertyValue (@($ag4.Accounts) -join ',') -Force
$report | Add-Member -NotePropertyName OverrideSites -NotePropertyValue (@($overrideSites) -join ',') -Force
$report | ConvertTo-Json -Depth 5 | Write-Output
} catch {
    Write-Output "INSPECT_ERROR: $($_.Exception.Message)"
    @{ Host = $env:COMPUTERNAME; Mode = 'Inspect'; Disposition = 'ERROR'; DriftCount = -1; ModuleVersion = 'unknown'; W3SVC = 'unknown'; Timestamp = (Get-Date).ToUniversalTime().ToString('o'); RunId = $RunId; AutoGenV4Count = 0; AutoGenV2Count = 0; PoolCount = 0; V2Pools = 0; CustomPools = 0; LoadedProfilePools = 0; AppOverrides = 0; LastRotation = ''; ConfigStates = '{}' } | ConvertTo-Json | Write-Output
}
