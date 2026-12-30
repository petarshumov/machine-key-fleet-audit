param(
    [string]$WinDir = $(if($env:windir){ $env:windir } else { 'C:\Windows' }),
    [string]$MarkerPath = 'HKLM:\SOFTWARE\MachineKeyRotation',
    [string]$MarkerValue = 'LastMachineKeyRotation'
)
$ErrorActionPreference = 'Continue'
$WarningPreference = 'SilentlyContinue'
function Get-KeyHash([string]$val){
    if([string]::IsNullOrWhiteSpace($val)){ return '' }
    return ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($val.ToUpper()))) -replace '-','').ToLower()
}
function Read-Mk([string]$path){
    if(-not (Test-Path -LiteralPath $path)){ return 'ABSENT' }
    try{ [xml]$x = Get-Content -LiteralPath $path -Raw }catch{ return 'PARSEFAIL' }
    $mk = $x.configuration.'system.web'.machineKey
    if($null -eq $mk){ return 'NOKEY' }
    $vk = [string]$mk.validationKey
    $dk = [string]$mk.decryptionKey
    $vh = ''
    $dh = ''
    if($vk -and $vk -notmatch 'AutoGenerate'){ $vh = Get-KeyHash $vk }
    if($dk -and $dk -notmatch 'AutoGenerate'){ $dh = Get-KeyHash $dk }
    if(-not $vh -and -not $dh){ return 'AUTOGEN' }
    return 'EXPLICIT|' + [string]$mk.validation + '/' + [string]$mk.decryption + '|vk=' + $vh + '|dk=' + $dh
}
$w3 = $null
try { $w3 = Get-CimInstance Win32_Service -Filter "Name='W3SVC'" -OperationTimeoutSec 20 -ErrorAction Stop } catch {}
'W3SVC|' + $(if($w3){ $w3.State } else { 'ABSENT' })
foreach($f in @('Framework64','Framework')){
    $dir = Join-Path $WinDir ('Microsoft.NET\' + $f + '\v4.0.30319\Config')
    'ROOT' + $f + '|' + (Read-Mk (Join-Path $dir 'web.config'))
    'MCFG' + $f + '|' + (Read-Mk (Join-Path $dir 'machine.config'))
}
$mk2 = $null
try { $mk2 = Get-ItemProperty -LiteralPath $MarkerPath -ErrorAction Stop } catch {}
'MARKER|' + $(if($mk2 -and $mk2.$MarkerValue){ $mk2.$MarkerValue } else { 'NONE' })
$appHostPath = Join-Path $WinDir 'System32\inetsrv\config\applicationHost.config'
$ovr = New-Object System.Collections.Generic.List[string]
$poolsTotal = 0
$poolsLup = 0
$poolsCustom = 0
if(Test-Path -LiteralPath $appHostPath){
    try{
        [xml]$ah = Get-Content -LiteralPath $appHostPath -Raw
        $pd = $ah.SelectSingleNode('/configuration/system.applicationHost/applicationPools/applicationPoolDefaults/processModel')
        $defId = ''
        $defLup = 'false'
        if($pd){
            $defId = $pd.GetAttribute('identityType')
            $defLup = $pd.GetAttribute('loadUserProfile')
        }
        foreach($pool in $ah.SelectNodes('/configuration/system.applicationHost/applicationPools/add')){
            $poolsTotal++
            $pm = $pool.SelectSingleNode('processModel')
            $id = $defId
            $lup = $defLup
            if($pm){
                if($pm.HasAttribute('identityType')){ $id = $pm.GetAttribute('identityType') }
                if($pm.HasAttribute('loadUserProfile')){ $lup = $pm.GetAttribute('loadUserProfile') }
            }
            if($lup -eq 'true'){ $poolsLup++ }
            if($id -and $id -ne 'ApplicationPoolIdentity'){ $poolsCustom++ }
        }
        $paths = @{}
        foreach($site in $ah.SelectNodes('/configuration/system.applicationHost/sites/site')){
            $sname = $site.GetAttribute('name')
            foreach($app in $site.SelectNodes('application')){
                $vd = $app.SelectSingleNode("virtualDirectory[@path='/']")
                if($vd){
                    $pp = [Environment]::ExpandEnvironmentVariables($vd.GetAttribute('physicalPath'))
                    if($pp){ $paths[$sname + '|' + $app.GetAttribute('path')] = $pp }
                }
            }
        }
        foreach($k in @($paths.Keys)){
            $wc = Join-Path $paths[$k] 'web.config'
            if(Test-Path -LiteralPath $wc){
                try{ [xml]$cx = Get-Content -LiteralPath $wc -Raw }catch{ continue }
                $m2 = $cx.configuration.'system.web'.machineKey
                if($m2){
                    $vk2 = [string]$m2.validationKey
                    $dk2 = [string]$m2.decryptionKey
                    $vh2 = ''
                    $dh2 = ''
                    if($vk2 -and $vk2 -notmatch 'AutoGenerate'){ $vh2 = Get-KeyHash $vk2 }
                    if($dk2 -and $dk2 -notmatch 'AutoGenerate'){ $dh2 = Get-KeyHash $dk2 }
                    if($vh2 -or $dh2){
                        $ovr.Add('OVR|' + $k + '|vk=' + $vh2 + '|dk=' + $dh2)
                    }
                }
            }
        }
    }catch{}
}
'POOLS|' + $poolsTotal + '|lup=' + $poolsLup + '|customid=' + $poolsCustom
if($ovr.Count -eq 0){ 'OVR|NONE' } else { $ovr | Select-Object -First 40 }
'DONE'
