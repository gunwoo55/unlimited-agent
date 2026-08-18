[CmdletBinding()]
param(
  [switch]$AcceptConsent,
  [switch]$NoScheduledTask,
  [switch]$NoStart,
  [switch]$TestMode,
  [string]$InstallRoot,
  [string]$TunnelId,
  [string]$RuntimeKey,
  [ValidateSet('read_only', 'balanced', 'full')]
  [string]$PermissionMode = 'balanced',
  [ValidateSet('never', 'dangerous', 'always')]
  [string]$ApprovalMode = 'dangerous',
  [string[]]$AllowedRoots
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
if ([string]::IsNullOrWhiteSpace($localAppData)) { throw 'Windows did not return the Local Application Data folder.' }

if ($env:UNLIMITED_AGENT_TEST_MODE -eq '1') {
  $AcceptConsent = $true
  $NoScheduledTask = $true
  $NoStart = $true
  $TestMode = $true
  if ($env:UNLIMITED_AGENT_TEST_ROOT) { $InstallRoot = $env:UNLIMITED_AGENT_TEST_ROOT }
  if ($env:UNLIMITED_AGENT_TEST_TUNNEL_ID) { $TunnelId = $env:UNLIMITED_AGENT_TEST_TUNNEL_ID }
  if ($env:UNLIMITED_AGENT_TEST_RUNTIME_KEY) { $RuntimeKey = $env:UNLIMITED_AGENT_TEST_RUNTIME_KEY }
  if ($env:UNLIMITED_AGENT_TEST_ALLOWED_ROOT) { $AllowedRoots = @($env:UNLIMITED_AGENT_TEST_ALLOWED_ROOT) }
}

if (-not $AcceptConsent) {
  $notice = @"
Unlimited Agent connects this Windows account to a private ChatGPT app.

Install location: $([System.IO.Path]::GetFullPath((Join-Path $localAppData 'UnlimitedAgent')))

Depending on the permissions you choose, ChatGPT can:
- Read, create, edit, move, and delete accessible files
- Run PowerShell commands and programs
- Make network requests and control Chrome
- Capture the screen and send mouse/keyboard input
- Read or replace clipboard text

It starts at Windows sign-in and uses an outbound OpenAI Secure MCP Tunnel. It does not install a model API key, open an inbound firewall port, or use Codex tokens.

Continue only if this computer's owner understands and permits this access.
"@
  $choice = [System.Windows.Forms.MessageBox]::Show(
    $notice,
    'Install Unlimited Agent?',
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Warning,
    [System.Windows.Forms.MessageBoxDefaultButton]::Button2
  )
  if ($choice -ne [System.Windows.Forms.DialogResult]::Yes) { exit 2 }
}

if ([string]::IsNullOrWhiteSpace($InstallRoot)) { $InstallRoot = Join-Path $localAppData 'UnlimitedAgent' }
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
$payloadZip = Join-Path $PSScriptRoot 'payload.zip'
if (-not (Test-Path -LiteralPath $payloadZip)) { throw 'Installer payload.zip is missing.' }

if ($TestMode) {
  $tempBase = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
  $leaf = Split-Path -Leaf $InstallRoot
  $validTestLeaf = $leaf -match '^UnlimitedAgent-(FreshInstall|ExeInstall)-[a-f0-9]{32}$'
  $validTestTunnel = $TunnelId -in @('tunnel_testonly', 'tunnel_exetest')
  $validTestKey = $RuntimeKey -eq 'sk-test-not-real'
  $validTestRoot = ($InstallRoot + '\').StartsWith($tempBase, [System.StringComparison]::OrdinalIgnoreCase)
  $validAllowedRoot = $AllowedRoots -and $AllowedRoots.Count -eq 1 -and [System.IO.Path]::GetFullPath($AllowedRoots[0]).TrimEnd('\').Equals($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase)
  if (-not ($validTestLeaf -and $validTestTunnel -and $validTestKey -and $validTestRoot -and $validAllowedRoot)) {
    throw 'The test harness is restricted to a fresh synthetic installation under the Windows temporary directory.'
  }
  if (Test-Path -LiteralPath $InstallRoot) { throw 'The test harness refuses to replace an existing directory.' }
} else {
  $expectedRoot = [System.IO.Path]::GetFullPath((Join-Path $localAppData 'UnlimitedAgent')).TrimEnd('\')
  if (-not $InstallRoot.Equals($expectedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'The production install location must be the current Windows account Local Application Data folder.'
  }
}

$parent = Split-Path -Parent $InstallRoot
New-Item -ItemType Directory -Path $parent -Force | Out-Null
$stageRoot = Join-Path $parent ('.UnlimitedAgent.installing-' + [guid]::NewGuid().ToString('N'))
$backupRoot = "$InstallRoot.previous"
$hadExisting = Test-Path -LiteralPath $InstallRoot
if ($hadExisting -and ((Get-Item -Force -LiteralPath $InstallRoot).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
  throw 'The existing install location is a reparse point. Remove it manually before installing.'
}
if ((Test-Path -LiteralPath $backupRoot) -and ((Get-Item -Force -LiteralPath $backupRoot).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
  throw 'The installer backup location is a reparse point. Remove it manually before installing.'
}
New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null

function Stop-InstalledProcesses([string]$Root) {
  $watchPath = Join-Path $Root 'scripts\watch-tunnel.ps1'
  Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object {
      ($_.CommandLine -and $_.CommandLine.IndexOf($Root, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
      ($_.CommandLine -and $_.CommandLine.IndexOf($watchPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
    } |
    ForEach-Object {
      if ($_.ProcessId -ne $PID) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    }
}

try {
  Expand-Archive -LiteralPath $payloadZip -DestinationPath $stageRoot -Force
  foreach ($required in @(
    'server.mjs', 'policy.mjs', 'runtime\node.exe', 'runtime\tunnel-client.exe', 'runtime\rg.exe',
    'scripts\watch-tunnel.ps1', 'scripts\settings.ps1', 'node_modules\@modelcontextprotocol\sdk'
  )) {
    if (-not (Test-Path -LiteralPath (Join-Path $stageRoot $required))) { throw "Payload is missing $required" }
  }

  if ($hadExisting) {
    Unregister-ScheduledTask -TaskName 'Unlimited Agent' -Confirm:$false -ErrorAction SilentlyContinue
    $oldClient = Join-Path $InstallRoot 'runtime\tunnel-client.exe'
    if (Test-Path -LiteralPath $oldClient) {
      try { & $oldClient runtimes stop 'unlimited-agent' --json *> $null } catch {}
      try { & $oldClient runtimes rm 'unlimited-agent' --json *> $null } catch {}
    }
    Stop-InstalledProcesses $InstallRoot
    Start-Sleep -Milliseconds 700
    if (Test-Path -LiteralPath $backupRoot) { Remove-Item -LiteralPath $backupRoot -Recurse -Force }
    Move-Item -LiteralPath $InstallRoot -Destination $backupRoot
    $oldConfig = Join-Path $backupRoot 'config'
    if (Test-Path -LiteralPath $oldConfig) {
      Copy-Item -LiteralPath $oldConfig -Destination (Join-Path $stageRoot 'config') -Recurse -Force
    }
  }

  Move-Item -LiteralPath $stageRoot -Destination $InstallRoot

  $settingsScript = Join-Path $InstallRoot 'scripts\settings.ps1'
  if ($TestMode) {
    if (-not $AllowedRoots -or $AllowedRoots.Count -eq 0) { $AllowedRoots = @($InstallRoot) }
    & $settingsScript -InstallRoot $InstallRoot -TunnelId $TunnelId -RuntimeKey $RuntimeKey -PermissionMode $PermissionMode -ApprovalMode $ApprovalMode -AllowedRoots $AllowedRoots -NonInteractive -SkipRestart
    if ($LASTEXITCODE -ne 0) { throw "Settings returned exit code $LASTEXITCODE" }
  } else {
    & $settingsScript -InstallRoot $InstallRoot -SkipRestart
    if ($LASTEXITCODE -eq 2) { throw 'Pairing was cancelled. Unlimited Agent was not installed.' }
    if ($LASTEXITCODE -ne 0) { throw "Settings returned exit code $LASTEXITCODE" }
  }

  if (-not $TestMode) {
    $watchScript = Join-Path $InstallRoot 'scripts\watch-tunnel.ps1'
    if (-not $NoScheduledTask) {
      try {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`"" -f $watchScript)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
        $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        $taskSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName 'Unlimited Agent' -Action $action -Trigger $trigger -Principal $principal -Settings $taskSettings -Force | Out-Null
      } catch {
        # The Startup launcher below is the no-admin fallback.
      }
    }

    $startup = [Environment]::GetFolderPath('Startup')
    $startupLauncher = Join-Path $startup 'Unlimited Agent.vbs'
    $escapedWatch = $watchScript.Replace('"','""')
    @"
Set shell = CreateObject("WScript.Shell")
shell.Run "powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""$escapedWatch""", 0, False
"@ | Set-Content -LiteralPath $startupLauncher -Encoding Unicode

    $shell = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')
    foreach ($shortcut in @(
      @{ Name = 'Unlimited Agent Status.lnk'; Script = 'status.ps1'; Description = 'Check the Unlimited Agent connection' },
      @{ Name = 'Unlimited Agent Settings.lnk'; Script = 'settings.ps1'; Description = 'Change pairing and permissions' },
      @{ Name = 'Uninstall Unlimited Agent.lnk'; Script = 'uninstall.ps1'; Description = 'Disconnect and remove Unlimited Agent' }
    )) {
      $item = $shell.CreateShortcut((Join-Path $desktop $shortcut.Name))
      $item.TargetPath = 'powershell.exe'
      $item.Arguments = ("-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"{0}`"" -f (Join-Path $InstallRoot ("scripts\{0}" -f $shortcut.Script)))
      $item.WorkingDirectory = $InstallRoot
      $item.Description = $shortcut.Description
      $item.Save()
    }

    if (-not $NoStart) {
      Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoLogo','-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File',("`"{0}`"" -f $watchScript)
    }
  }

  if (Test-Path -LiteralPath $backupRoot) { Remove-Item -LiteralPath $backupRoot -Recurse -Force }
} catch {
  if (Test-Path -LiteralPath $InstallRoot) {
    Stop-InstalledProcesses $InstallRoot
    Remove-Item -LiteralPath $InstallRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  if (Test-Path -LiteralPath $backupRoot) { Move-Item -LiteralPath $backupRoot -Destination $InstallRoot -ErrorAction SilentlyContinue }
  throw
} finally {
  if (Test-Path -LiteralPath $stageRoot) { Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

if (-not $TestMode) {
  [System.Windows.Forms.MessageBox]::Show(
    "Installation is complete. Unlimited Agent will reconnect automatically after Windows sign-in.`r`n`r`nFinish the private app step in ChatGPT if you have not already: Settings > Apps & Connectors > Advanced settings > Developer mode.",
    'Unlimited Agent',
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Information
  ) | Out-Null
}

Write-Output "InstalledRoot=$InstallRoot"
