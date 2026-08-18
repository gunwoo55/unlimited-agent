$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security

$installRoot = Split-Path -Parent $PSScriptRoot
$runtimeDir = Join-Path $installRoot 'runtime'
$configPath = Join-Path $installRoot 'config\config.json'
$credentialPath = Join-Path $installRoot 'config\credential.dpapi'
$dataDir = Join-Path $installRoot 'data'
$profileDir = Join-Path $dataDir 'profiles'
$logDir = Join-Path $dataDir 'logs'
$logPath = Join-Path $logDir 'bridge.log'
$tunnelClient = Join-Path $runtimeDir 'tunnel-client.exe'
$nodePath = Join-Path $runtimeDir 'node.exe'
$serverPath = Join-Path $installRoot 'server.mjs'
$alias = 'unlimited-agent'

New-Item -ItemType Directory -Path $profileDir, $logDir -Force | Out-Null
$env:PATH = "$runtimeDir;$env:PATH"
$env:UNLIMITED_AGENT_CONFIG = $configPath
$env:UNLIMITED_AGENT_DATA_DIR = $dataDir

function Write-BridgeLog([string]$Message) {
  if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 5MB) {
    Move-Item -LiteralPath $logPath -Destination "$logPath.previous" -Force
  }
  "$(Get-Date -Format o) $Message" | Add-Content -LiteralPath $logPath -Encoding UTF8
}

function Get-BridgeStatus {
  try {
    $raw = & $tunnelClient runtimes status $alias --json 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) { return $null }
    return $raw | ConvertFrom-Json
  } catch { return $null }
}

foreach ($required in @($tunnelClient, $nodePath, $serverPath, $configPath, $credentialPath)) {
  if (-not (Test-Path -LiteralPath $required)) { throw "Unlimited Agent is not paired or is missing: $required" }
}

$config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
if ([string]$config.tunnelId -notmatch '^tunnel_[A-Za-z0-9]+$') { throw 'The saved Tunnel ID is invalid.' }

$existing = Get-BridgeStatus
if ($existing -and $existing.process_running -eq $true -and $existing.healthy -eq $true -and $existing.ready -eq $true -and $existing.stale -ne $true) {
  Write-BridgeLog 'Tunnel is already healthy and ready.'
  exit 0
}

try { & $tunnelClient runtimes stop $alias --json 2>$null | Out-Null } catch {}
try { & $tunnelClient runtimes rm $alias --json 2>$null | Out-Null } catch {}

$encrypted = [Convert]::FromBase64String(([System.IO.File]::ReadAllText($credentialPath)).Trim())
$plainBytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
  $encrypted,
  $null,
  [System.Security.Cryptography.DataProtectionScope]::CurrentUser
)
$runtimeKey = [System.Text.Encoding]::UTF8.GetString($plainBytes)
if ($runtimeKey -notmatch '^sk-[A-Za-z0-9_-]{10,}$') { throw 'The saved runtime credential could not be decrypted.' }

$env:CONTROL_PLANE_API_KEY = $runtimeKey
$nodeCommandPath = $nodePath.Replace('\', '/')
$serverCommandPath = $serverPath.Replace('\', '/')
$mcpCommand = ('"{0}" "{1}"' -f $nodeCommandPath, $serverCommandPath)

try {
  Write-BridgeLog 'Starting Secure MCP Tunnel runtime.'
  $output = & $tunnelClient runtimes connect `
    --alias $alias `
    --profile $alias `
    --profile-dir $profileDir `
    --tunnel-id ([string]$config.tunnelId) `
    --runtime-api-key 'env:CONTROL_PLANE_API_KEY' `
    --mcp-command $mcpCommand `
    --json 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) {
    $safeOutput = $output -replace 'sk-[A-Za-z0-9_-]+', '[REDACTED]'
    if (-not [string]::IsNullOrWhiteSpace($safeOutput)) { $safeOutput.TrimEnd() | Add-Content -LiteralPath $logPath -Encoding UTF8 }
    throw "tunnel-client exited with code $LASTEXITCODE"
  }
} finally {
  $runtimeKey = $null
  $plainBytes = $null
  Remove-Item Env:CONTROL_PLANE_API_KEY -ErrorAction SilentlyContinue
}

Start-Sleep -Seconds 2
$status = Get-BridgeStatus
if (-not $status -or $status.process_running -ne $true) { throw 'Tunnel runtime did not start.' }
Write-BridgeLog 'Tunnel runtime started.'
