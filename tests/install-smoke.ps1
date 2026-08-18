[CmdletBinding()]
param([switch]$SkipBuild)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$buildScript = Join-Path $projectRoot 'installer\build-installer.ps1'
$bundleRoot = Join-Path $projectRoot 'installer\build\bundle'
$testRoot = Join-Path $env:TEMP ("UnlimitedAgent-FreshInstall-{0}" -f [guid]::NewGuid().ToString('N'))
$testKey = 'sk-test-not-real'
$testTunnel = 'tunnel_testonly'

try {
  if (-not $SkipBuild -or -not (Test-Path -LiteralPath (Join-Path $bundleRoot 'payload.zip'))) {
    & $buildScript -KeepWork
    if ($LASTEXITCODE -ne 0) { throw "Installer build failed with exit code $LASTEXITCODE" }
  }

  $installScript = Join-Path $bundleRoot 'install.ps1'
  & $installScript -AcceptConsent -TestMode -NoScheduledTask -NoStart -InstallRoot $testRoot -TunnelId $testTunnel -RuntimeKey $testKey -PermissionMode full -ApprovalMode never -AllowedRoots @($testRoot)
  if ($LASTEXITCODE -ne 0) { throw "Fresh install returned exit code $LASTEXITCODE" }

  foreach ($required in @(
    'server.mjs', 'policy.mjs', 'runtime\node.exe', 'runtime\tunnel-client.exe', 'runtime\rg.exe',
    'config\config.json', 'config\credential.dpapi', 'scripts\watch-tunnel.ps1', 'tests\verify.mjs'
  )) {
    if (-not (Test-Path -LiteralPath (Join-Path $testRoot $required))) { throw "Installed payload is missing $required" }
  }

  $config = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'config\config.json') | ConvertFrom-Json
  if ($config.tunnelId -ne $testTunnel -or $config.permissionMode -ne 'full' -or $config.approvalMode -ne 'never') {
    throw 'Installed configuration did not match the fresh-user choices.'
  }

  Add-Type -AssemblyName System.Security
  $encrypted = [Convert]::FromBase64String(([System.IO.File]::ReadAllText((Join-Path $testRoot 'config\credential.dpapi'))).Trim())
  $plain = [System.Text.Encoding]::UTF8.GetString([System.Security.Cryptography.ProtectedData]::Unprotect(
    $encrypted, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
  ))
  if ($plain -ne $testKey) { throw 'DPAPI credential round trip failed.' }

  Push-Location $testRoot
  try {
    $env:UNLIMITED_AGENT_TEST_MODE = '1'
    $env:UNLIMITED_AGENT_TEST_APPROVAL = 'allow'
    & (Join-Path $testRoot 'runtime\node.exe') (Join-Path $testRoot 'tests\verify.mjs')
    if ($LASTEXITCODE -ne 0) { throw "Installed MCP verification failed with exit code $LASTEXITCODE" }
  } finally {
    Remove-Item Env:UNLIMITED_AGENT_TEST_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:UNLIMITED_AGENT_TEST_APPROVAL -ErrorAction SilentlyContinue
    Pop-Location
  }

  [ordered]@{ ok = $true; installRoot = $testRoot; credentialEncrypted = $true; majorToolsVerified = $true } | ConvertTo-Json -Compress
} finally {
  if (Test-Path -LiteralPath $testRoot) {
    $resolved = [System.IO.Path]::GetFullPath($testRoot)
    $tempPrefix = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
    if (($resolved + '\').StartsWith($tempPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $resolved -like '*UnlimitedAgent-FreshInstall-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}
