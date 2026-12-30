param([string]$Dispatcher = (Join-Path (Join-Path $PSScriptRoot '..') 'MK-Report-Fleet.ps1'))
$ErrorActionPreference = 'Stop'
$script:pass = 0
$script:fail = 0
function Check([string]$name, [bool]$cond) { if ($cond) { $script:pass++; Write-Output ('PASS|' + $name) } else { $script:fail++; Write-Output ('FAIL|' + $name) } }
$py = Get-Command python3 -ErrorAction SilentlyContinue
if(-not $py){ $py = Get-Command python -ErrorAction SilentlyContinue }
if(-not $py){ Write-Output 'SKIP|no python for the local HTTP fixture'; Write-Output ('RESULT|pass=' + $script:pass + '|fail=' + $script:fail); exit 0 }

# Load only the REST helper from the dispatcher.
$src = (Get-Content -Raw -LiteralPath $Dispatcher) -replace "`r`n", "`n"
$start = $src.IndexOf('function Invoke-ArmRest')
$end = $src.IndexOf("`n}`n", $start) + 3
Invoke-Expression $src.Substring($start, $end - $start)
$script:armToken = 'fixture-token'

# A local server that answers 429 with Retry-After, then 403 with a JSON body.
$srv = Join-Path ([IO.Path]::GetTempPath()) ('mk429-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.py')
[IO.File]::WriteAllText($srv, @'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == '/retry':
            self.send_response(429); self.send_header('Retry-After', '7'); self.send_header('Content-Type', 'application/json'); self.end_headers()
            self.wfile.write(b'{"error":{"code":"TooManyRequests","message":"slow down"}}')
        elif self.path == '/forbidden':
            self.send_response(403); self.send_header('Content-Type', 'application/json'); self.end_headers()
            self.wfile.write(b'{"error":{"code":"Forbidden","message":"not associated with the data collection rule"}}')
        else:
            self.send_response(200); self.end_headers(); self.wfile.write(b'{}')
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
'@)
$port = 18080 + (Get-Random -Maximum 200)
$proc = if($IsWindows -eq $true -or $PSVersionTable.PSEdition -eq 'Desktop'){ Start-Process -FilePath $py.Source -ArgumentList @($srv, $port) -PassThru -WindowStyle Hidden } else { Start-Process -FilePath $py.Source -ArgumentList @($srv, $port) -PassThru -NoNewWindow }
Start-Sleep -Seconds 2
try {
  $r429 = Invoke-ArmRest 'GET' "http://127.0.0.1:$port/retry"
  Check 'rest-429-status' ($r429.__status -eq 429)
  Check 'rest-429-retry-after' ([string]$r429.__retryAfter -eq '7')
  Check 'rest-429-body' ([string]$r429.__body -match 'TooManyRequests')
  $r403 = Invoke-ArmRest 'GET' "http://127.0.0.1:$port/forbidden"
  Check 'rest-403-status' ($r403.__status -eq 403)
  Check 'rest-403-body' ([string]$r403.__body -match 'not associated')
  $r200 = Invoke-ArmRest 'GET' "http://127.0.0.1:$port/ok"
  Check 'rest-200-no-error' (-not $r200.__error)
} finally {
  if(-not $proc.HasExited){ $proc.Kill() }
  Remove-Item -LiteralPath $srv -Force -ErrorAction SilentlyContinue
}
Write-Output ('RESULT|pass=' + $script:pass + '|fail=' + $script:fail + '|ps=' + $PSVersionTable.PSVersion.Major)
if ($script:fail -gt 0) { exit 1 }
