[CmdletBinding()]
param([string]$InstallerPath)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
  $InstallerPath = (Get-ChildItem -LiteralPath (Join-Path $projectRoot 'dist') -File -Filter 'Unlimited-Agent-Setup-*.exe' | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
}
if (-not (Test-Path -LiteralPath $InstallerPath)) { throw 'Built installer EXE was not found.' }

$testRoot = Join-Path $env:TEMP ("UnlimitedAgent-ExeInstall-{0}" -f [guid]::NewGuid().ToString('N'))
$saved = @{}
$names = @('UNLIMITED_AGENT_TEST_MODE','UNLIMITED_AGENT_TEST_ROOT','UNLIMITED_AGENT_TEST_TUNNEL_ID','UNLIMITED_AGENT_TEST_RUNTIME_KEY','UNLIMITED_AGENT_TEST_ALLOWED_ROOT')
foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }

try {
  $env:UNLIMITED_AGENT_TEST_MODE = '1'
  $env:UNLIMITED_AGENT_TEST_ROOT = $testRoot
  $env:UNLIMITED_AGENT_TEST_TUNNEL_ID = 'tunnel_exetest'
  $env:UNLIMITED_AGENT_TEST_RUNTIME_KEY = 'sk-test-not-real'
  $env:UNLIMITED_AGENT_TEST_ALLOWED_ROOT = $testRoot

  $process = Start-Process -FilePath $InstallerPath -PassThru
  if (-not $process.WaitForExit(180000)) {
    $process.Kill()
    throw 'Installer EXE did not exit within three minutes.'
  }
  $deadline = (Get-Date).AddMinutes(2)
  while (-not (Test-Path -LiteralPath (Join-Path $testRoot 'config\config.json')) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
  }
  if (-not (Test-Path -LiteralPath (Join-Path $testRoot 'config\config.json'))) {
    throw "Installer EXE finished without creating the test installation (exit $($process.ExitCode))."
  }

  $config = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'config\config.json') | ConvertFrom-Json
  if ($config.tunnelId -ne 'tunnel_exetest') { throw 'Installer EXE did not preserve the synthetic Tunnel ID.' }
  if (-not (Test-Path -LiteralPath (Join-Path $testRoot 'runtime\tunnel-client.exe'))) { throw 'Installer EXE omitted tunnel-client.' }
  if (-not (Test-Path -LiteralPath (Join-Path $testRoot 'config\credential.dpapi'))) { throw 'Installer EXE omitted the encrypted credential.' }

  [ordered]@{ ok = $true; installer = $InstallerPath; exitCode = $process.ExitCode; extractedAndConfigured = $true } | ConvertTo-Json -Compress
} finally {
  foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
  if (Test-Path -LiteralPath $testRoot) {
    $resolved = [System.IO.Path]::GetFullPath($testRoot)
    $tempPrefix = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
    if (($resolved + '\').StartsWith($tempPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $resolved -like '*UnlimitedAgent-ExeInstall-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}
