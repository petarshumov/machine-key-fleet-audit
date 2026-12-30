param([string[]]$Only)
$ErrorActionPreference = 'Stop'
$tests = @('test-probe', 'test-dispatcher')
if ($Only) { $tests = $Only }
$psExe = if (Get-Command powershell.exe -ErrorAction SilentlyContinue) { 'powershell.exe' } else { 'pwsh' }
$totalPass = 0
$totalFail = 0
foreach ($t in $tests) {
  $out = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot ($t + '.ps1')) 2>&1 | Out-String
  $m = [regex]::Match($out, 'RESULT\|pass=(\d+)\|fail=(\d+)')
  if (-not $m.Success) { Write-Output ($t + '|NO-RESULT'); $totalFail++; continue }
  $totalPass += [int]$m.Groups[1].Value
  $totalFail += [int]$m.Groups[2].Value
  Write-Output ($t + '|pass=' + $m.Groups[1].Value + '|fail=' + $m.Groups[2].Value)
  foreach ($line in ($out -split "`r?`n")) { if ($line -like 'FAIL|*') { Write-Output ('  ' + $line) } }
}
Write-Output ('TOTAL|pass=' + $totalPass + '|fail=' + $totalFail + '|suites=' + $tests.Count)
if ($totalFail -gt 0) { exit 1 }
