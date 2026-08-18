$ErrorActionPreference = 'Continue'
$installRoot = Split-Path -Parent $PSScriptRoot
$client = Join-Path $installRoot 'runtime\tunnel-client.exe'
$logPath = Join-Path $installRoot 'data\logs\watchdog.log'

Write-Host ''
Write-Host 'Unlimited Agent' -ForegroundColor Cyan
Write-Host '---------------'
try {
  $raw = & $client runtimes status 'unlimited-agent' --json 2>$null | Out-String
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($raw)) {
    $status = $raw | ConvertFrom-Json
    $ready = $status.process_running -eq $true -and $status.healthy -eq $true -and $status.ready -eq $true -and $status.stale -ne $true
    Write-Host $(if ($ready) { 'Status: CONNECTED and ready' } else { 'Status: reconnecting or unavailable' }) -ForegroundColor $(if ($ready) { 'Green' } else { 'Yellow' })
    Write-Host ("Process running: {0}" -f $status.process_running)
    Write-Host ("Healthy: {0}" -f $status.healthy)
    Write-Host ("Ready: {0}" -f $status.ready)
  } else { Write-Host 'Status: not connected yet' -ForegroundColor Yellow }
} catch { Write-Host ("Status check error: {0}" -f $_.Exception.Message) -ForegroundColor Red }

if (Test-Path -LiteralPath $logPath) {
  Write-Host ''
  Write-Host 'Recent watchdog activity:'
  Get-Content -LiteralPath $logPath -Tail 10
}
Write-Host ''
Read-Host 'Press Enter to close'
