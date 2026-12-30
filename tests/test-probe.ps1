param([string]$Probe = (Join-Path (Join-Path $PSScriptRoot '..') 'MachineKeyProbe.ps1'))
$ErrorActionPreference = 'Stop'
$fx = Join-Path $PSScriptRoot 'fixtures'
$cfgRoot = Join-Path $fx 'Microsoft.NET'
$script:pass = 0
$script:fail = 0
function Check([string]$name, [bool]$cond) { if ($cond) { $script:pass++; Write-Output ('PASS|' + $name) } else { $script:fail++; Write-Output ('FAIL|' + $name) } }
$exp = @{}
foreach ($l in (Get-Content (Join-Path $fx 'expected-hashes.txt'))) { $kv = $l -split '=', 2; $exp[$kv[0]] = $kv[1] }
$VK = '0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF'
$DK = 'FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210'

# Load only the functions from the probe (everything before the first executable statement).
$src = Get-Content -Raw -LiteralPath $Probe
$cut = $src.IndexOf('$w3 = $null')
$funcs = $src.Substring(0, $cut)
$funcs = $funcs.Substring($funcs.IndexOf('function Get-KeyHash'))
Invoke-Expression $funcs

Check 'hash-uppercase' ((Get-KeyHash $VK.ToLower()) -eq $exp['vk'])
Check 'hash-empty' ((Get-KeyHash '') -eq '')
Check 'hash-known-vector' ((Get-KeyHash 'abc') -eq 'b5d4045c3f466fa91fe2cc6abe79232a1a57cdf104f7a26e716e0a1e2789df78')

Check 'readmk-nokey' ((Read-Mk (Join-Path $cfgRoot 'Framework64\v4.0.30319\Config\web.config')) -eq 'NOKEY')
Check 'readmk-absent' ((Read-Mk (Join-Path $cfgRoot 'Framework64\missing.config')) -eq 'ABSENT')
Check 'readmk-autogen' ((Read-Mk (Join-Path $cfgRoot 'Framework\v4.0.30319\Config\web.config')) -eq 'AUTOGEN')
Check 'readmk-parsefail' ((Read-Mk (Join-Path $cfgRoot 'Framework64\v4.0.30319\Config\broken.config')) -eq 'PARSEFAIL')
$ex = Read-Mk (Join-Path $cfgRoot 'Framework64\v4.0.30319\Config\machine.config')
Check 'readmk-explicit-prefix' ($ex.StartsWith('EXPLICIT|HMACSHA256/AES|'))
Check 'readmk-explicit-hashes' ($ex.Contains('vk=' + $exp['vk']) -and $ex.Contains('dk=' + $exp['dk']))

# End to end: the probe against the fixture tree.
$ah = Join-Path $fx 'System32\inetsrv\config\applicationHost.config'
$ahText = [IO.File]::ReadAllText($ah).Replace('%PROBE_TEST_ROOT%', $fx)
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('mkprobe-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path (Join-Path $tmp 'System32\inetsrv\config') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $tmp 'Microsoft.NET') -Force | Out-Null
Copy-Item -Path (Join-Path $cfgRoot '*') -Destination (Join-Path $tmp 'Microsoft.NET') -Recurse -Force
[IO.File]::WriteAllText((Join-Path $tmp 'System32\inetsrv\config\applicationHost.config'), $ahText)
$out = & (Join-Path (Join-Path $PSScriptRoot '..') 'MachineKeyProbe.ps1') -WinDir $tmp -MarkerPath 'HKLM:\SOFTWARE\MachineKeyRotation' 2>&1 | Out-String
Check 'probe-done' ($out -match 'DONE')
Check 'probe-root-nokey' ($out -match 'ROOTFramework64\|NOKEY')
Check 'probe-root-autogen' ($out -match 'ROOTFramework\|AUTOGEN')
Check 'probe-mcfg-explicit' ($out -match ('MCFGFramework64\|EXPLICIT\|.*vk=' + $exp['vk']))
Check 'probe-pools' ($out -match 'POOLS\|3\|lup=1\|customid=1')
Check 'probe-ovr-count' (([regex]::Matches($out, 'OVR\|')).Count -eq 1)
Check 'probe-child-dir-not-read' ($out -notmatch 'site-two\\|/child')
Check 'probe-ovr-site-sub' ($out -match "OVR\|FixtureSite\|/sub\|vk=$($exp['vk'])\|dk=$($exp['dk'])")
Check 'probe-ovr-root-none' ($out -notmatch 'OVR\|FixtureSite\|/\|')
Check 'probe-marker-none' ($out -match 'MARKER\|NONE')
Check 'probe-w3svc-word' ($out -match 'W3SVC\|(Running|Stopped|ABSENT)')
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

$tmp2 = Join-Path ([IO.Path]::GetTempPath()) ('mkprobe2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$NOKEYTEXT = [IO.File]::ReadAllText((Join-Path $cfgRoot 'Framework64\v4.0.30319\Config\web.config'))
# --- fixes locked by tests ---
$isWin = ($PSVersionTable.PSEdition -eq 'Desktop') -or ($IsWindows -eq $true)
if(-not $isWin){
  $locked = Join-Path $tmp2 'locked.config'
  New-Item -ItemType Directory -Path $tmp2 -Force | Out-Null
  [IO.File]::WriteAllText($locked, $NOKEYTEXT)
  chmod 000 $locked 2>$null
  Check 'readmk-unreadable' ((Read-Mk $locked) -eq 'UNREADABLE')
  chmod 644 $locked 2>$null
} else { Write-Output 'SKIP|readmk-unreadable (permission model differs on Windows)' }

# Unresolved and UNC application roots are reported, never skipped silently.
$tmp3 = Join-Path ([IO.Path]::GetTempPath()) ('mkprobe3-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path (Join-Path $tmp3 'System32\inetsrv\config') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $tmp3 'Microsoft.NET') -Force | Out-Null
Copy-Item -Path (Join-Path $cfgRoot '*') -Destination (Join-Path $tmp3 'Microsoft.NET') -Recurse -Force
$ahUnresolved = [IO.File]::ReadAllText($ah).Replace('%PROBE_TEST_ROOT%/site-root', '%PROBE_UNSET_VARIABLE%/site-root').Replace('%PROBE_TEST_ROOT%/site-sub', '\\server\share\site-sub').Replace('%PROBE_TEST_ROOT%', $fx)
[IO.File]::WriteAllText((Join-Path $tmp3 'System32\inetsrv\config\applicationHost.config'), $ahUnresolved)
$out3 = & (Join-Path (Join-Path $PSScriptRoot '..') 'MachineKeyProbe.ps1') -WinDir $tmp3 -MarkerPath 'HKLM:\SOFTWARE\MachineKeyRotation' 2>&1 | Out-String
Check 'probe-unresolved-root-reported' ($out3 -match 'OVRSKIP\|FixtureSite\|/\|UNRESOLVED')
Check 'probe-unc-root-reported' ($out3 -match 'OVRSKIP\|FixtureSite\|/sub\|UNC')
Check 'probe-roots-count' ($out3 -match 'ROOTS\|3\|read=1\|skipped=2')
Check 'probe-roots-still-done' ($out3 -match 'DONE')
Remove-Item -LiteralPath $tmp3 -Recurse -Force -ErrorAction SilentlyContinue

# More than 40 overrides produce a truncation marker.
$tmp4 = Join-Path ([IO.Path]::GetTempPath()) ('mkprobe4-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path (Join-Path $tmp4 'System32\inetsrv\config') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $tmp4 'Microsoft.NET') -Force | Out-Null
$apps = ''
for($n = 1; $n -le 45; $n++){
  $d = Join-Path $tmp4 ('app' + $n)
  New-Item -ItemType Directory -Path $d -Force | Out-Null
  [IO.File]::WriteAllText((Join-Path $d 'web.config'), [IO.File]::ReadAllText((Join-Path $fx 'site-sub\web.config')))
  $apps += "<application path=`"/a$n`" applicationPool=`"DefaultAppPool`"><virtualDirectory path=`"/`" physicalPath=`"$d`" /></application>"
}
$ahMany = '<?xml version="1.0"?><configuration><system.applicationHost><applicationPools><add name="DefaultAppPool" /></applicationPools><sites><site name="Many" id="1"><application path="/"><virtualDirectory path="/" physicalPath="' + (Join-Path $fx 'site-root') + '" /></application>' + $apps + '</site></sites></system.applicationHost></configuration>'
[IO.File]::WriteAllText((Join-Path $tmp4 'System32\inetsrv\config\applicationHost.config'), $ahMany)
$out4 = & (Join-Path (Join-Path $PSScriptRoot '..') 'MachineKeyProbe.ps1') -WinDir $tmp4 -MarkerPath 'HKLM:\SOFTWARE\MachineKeyRotation' 2>&1 | Out-String
Check 'probe-ovr-truncated-marker' ($out4 -match 'OVR\|TRUNCATED\|total=45')
Check 'probe-ovr-capped-at-40' (([regex]::Matches($out4, 'OVR\|Many\|')).Count -eq 40)
Remove-Item -LiteralPath $tmp4 -Recurse -Force -ErrorAction SilentlyContinue

Write-Output ('RESULT|pass=' + $script:pass + '|fail=' + $script:fail)
if ($script:fail -gt 0) { exit 1 }
