$ErrorActionPreference = 'Continue'

$installRoot = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $installRoot 'data\logs'
$watchLog = Join-Path $logDir 'watchdog.log'
$startScript = Join-Path $PSScriptRoot 'start-tunnel.ps1'
$tunnelClient = Join-Path $installRoot 'runtime\tunnel-client.exe'
$alias = 'unlimited-agent'

New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$mutex = New-Object System.Threading.Mutex($false, 'Local\UnlimitedAgent-Watchdog')
$ownsMutex = $false

function Write-WatchLog([string]$Message) {
  if ((Test-Path -LiteralPath $watchLog) -and (Get-Item -LiteralPath $watchLog).Length -gt 5MB) {
    Move-Item -LiteralPath $watchLog -Destination "$watchLog.previous" -Force
  }
  "$(Get-Date -Format o) $Message" | Add-Content -LiteralPath $watchLog -Encoding UTF8
}

function Test-TunnelReady {
  try {
    $raw = & $tunnelClient runtimes status $alias --json 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) { return $false }
    $status = $raw | ConvertFrom-Json
    return $status.process_running -eq $true -and $status.healthy -eq $true -and $status.ready -eq $true -and $status.stale -ne $true
  } catch { return $false }
}

try {
  $ownsMutex = $mutex.WaitOne(0, $false)
  if (-not $ownsMutex) { exit 0 }
  Write-WatchLog 'Watchdog started.'
  while ($true) {
    try {
      if (-not (Test-TunnelReady)) {
        Write-WatchLog 'Tunnel unavailable; attempting recovery.'
        & $startScript *> $null
        Start-Sleep -Seconds 5
        Write-WatchLog $(if (Test-TunnelReady) { 'Recovery succeeded.' } else { 'Recovery is not ready; another attempt will follow.' })
      }
    } catch {
      Write-WatchLog "Watchdog error: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds 30
  }
} finally {
  if ($ownsMutex) { $mutex.ReleaseMutex() }
  $mutex.Dispose()
}
