[CmdletBinding()]
param(
  [string]$InstallRoot,
  [string]$TunnelId,
  [string]$RuntimeKey,
  [ValidateSet('read_only', 'balanced', 'full')]
  [string]$PermissionMode,
  [ValidateSet('never', 'dangerous', 'always')]
  [string]$ApprovalMode,
  [string[]]$AllowedRoots,
  [switch]$NonInteractive,
  [switch]$SkipRestart
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
  $InstallRoot = Split-Path -Parent $PSScriptRoot
}
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
$configDir = Join-Path $InstallRoot 'config'
$configPath = Join-Path $configDir 'config.json'
$credentialPath = Join-Path $configDir 'credential.dpapi'

function Read-CurrentConfig {
  if (-not (Test-Path -LiteralPath $configPath)) { return $null }
  try { return Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json } catch { return $null }
}

function Protect-RuntimeKey([string]$Plaintext) {
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plaintext)
  $protected = [System.Security.Cryptography.ProtectedData]::Protect(
    $bytes,
    $null,
    [System.Security.Cryptography.DataProtectionScope]::CurrentUser
  )
  return [Convert]::ToBase64String($protected)
}

function Set-PrivateFileAcl([string]$Path) {
  $acl = New-Object System.Security.AccessControl.FileSecurity
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($sid in @(
    [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
    [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
    [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
  )) {
    $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
      $sid,
      [System.Security.AccessControl.FileSystemRights]::FullControl,
      [System.Security.AccessControl.AccessControlType]::Allow
    )
    [void]$acl.AddAccessRule($rule)
  }
  $fileInfo = [System.IO.FileInfo]::new($Path)
  if ($fileInfo.PSObject.Methods.Name -contains 'SetAccessControl') {
    $fileInfo.SetAccessControl($acl)
  } else {
    [System.IO.FileSystemAclExtensions]::SetAccessControl($fileInfo, $acl)
  }
}

function Save-Settings {
  param(
    [string]$NewTunnelId,
    [string]$NewRuntimeKey,
    [string]$NewPermissionMode,
    [string]$NewApprovalMode,
    [bool]$NewApproveSensitiveReads,
    [string[]]$NewAllowedRoots
  )

  if ($NewTunnelId -notmatch '^tunnel_[A-Za-z0-9]+$') {
    throw 'Tunnel ID must start with tunnel_ and contain only letters and numbers after it.'
  }
  $hasCredential = Test-Path -LiteralPath $credentialPath
  if (-not [string]::IsNullOrWhiteSpace($NewRuntimeKey) -and $NewRuntimeKey -notmatch '^sk-[A-Za-z0-9_-]{10,}$') {
    throw 'The runtime key format is not recognized. Paste the restricted key that begins with sk-.'
  }
  if (-not $hasCredential -and [string]::IsNullOrWhiteSpace($NewRuntimeKey)) {
    throw 'A restricted tunnel runtime key is required for first-time pairing.'
  }

  $normalizedRoots = @($NewAllowedRoots |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    ForEach-Object { [Environment]::ExpandEnvironmentVariables($_.Trim()) } |
    ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') } |
    Select-Object -Unique)
  if ($normalizedRoots.Count -eq 0) { throw 'Add at least one allowed folder.' }

  New-Item -ItemType Directory -Path $configDir -Force | Out-Null
  if (-not [string]::IsNullOrWhiteSpace($NewRuntimeKey)) {
    $encrypted = Protect-RuntimeKey $NewRuntimeKey
    [System.IO.File]::WriteAllText($credentialPath, $encrypted, [System.Text.Encoding]::ASCII)
    Set-PrivateFileAcl $credentialPath
  }

  $config = [ordered]@{
    version = 1
    tunnelId = $NewTunnelId
    permissionMode = $NewPermissionMode
    approvalMode = $NewApprovalMode
    approveSensitiveReads = $NewApproveSensitiveReads
    allowedRoots = $normalizedRoots
    toolOverrides = [ordered]@{}
  }
  $tempPath = "$configPath.$([guid]::NewGuid().ToString('N')).tmp"
  [System.IO.File]::WriteAllText($tempPath, ($config | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tempPath -Destination $configPath -Force
  Set-PrivateFileAcl $configPath

  if (-not $SkipRestart) {
    $client = Join-Path $InstallRoot 'runtime\tunnel-client.exe'
    if (Test-Path -LiteralPath $client) {
      try { & $client runtimes stop 'unlimited-agent' --json *> $null } catch {}
    }
    $startScript = Join-Path $InstallRoot 'scripts\start-tunnel.ps1'
    if (Test-Path -LiteralPath $startScript) {
      Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoLogo','-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File',("`"{0}`"" -f $startScript)
    }
  }
}

$current = Read-CurrentConfig
if ([string]::IsNullOrWhiteSpace($PermissionMode)) { $PermissionMode = if ($current) { [string]$current.permissionMode } else { 'balanced' } }
if ([string]::IsNullOrWhiteSpace($ApprovalMode)) { $ApprovalMode = if ($current) { [string]$current.approvalMode } else { 'dangerous' } }
if ([string]::IsNullOrWhiteSpace($TunnelId) -and $current) { $TunnelId = [string]$current.tunnelId }
$ApproveSensitiveReads = if ($current -and $null -ne $current.approveSensitiveReads) { [bool]$current.approveSensitiveReads } else { $true }
if (-not $AllowedRoots -or $AllowedRoots.Count -eq 0) {
  $AllowedRoots = if ($current -and $current.allowedRoots) { @($current.allowedRoots) } else { @($env:USERPROFILE) }
}

if ($NonInteractive) {
  Save-Settings -NewTunnelId $TunnelId -NewRuntimeKey $RuntimeKey -NewPermissionMode $PermissionMode -NewApprovalMode $ApprovalMode -NewApproveSensitiveReads $ApproveSensitiveReads -NewAllowedRoots $AllowedRoots
  Write-Output 'SettingsSaved=True'
  exit 0
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Unlimited Agent - Pairing and permissions'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(700, 650)
$form.MinimumSize = New-Object System.Drawing.Size(700, 650)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.TopMost = $true

$title = New-Object System.Windows.Forms.Label
$title.Text = 'Connect this PC to your private ChatGPT app'
$title.Font = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)
$title.Location = New-Object System.Drawing.Point(22, 18)
$title.AutoSize = $true
$form.Controls.Add($title)

$intro = New-Object System.Windows.Forms.Label
$intro.Text = "Use your own OpenAI Secure MCP Tunnel. No model API key or Codex token is used. The restricted tunnel key is encrypted for this Windows account."
$intro.Location = New-Object System.Drawing.Point(24, 58)
$intro.Size = New-Object System.Drawing.Size(635, 45)
$form.Controls.Add($intro)

$openTunnel = New-Object System.Windows.Forms.Button
$openTunnel.Text = '1. Open Secure MCP Tunnels'
$openTunnel.Location = New-Object System.Drawing.Point(25, 105)
$openTunnel.Size = New-Object System.Drawing.Size(220, 32)
$openTunnel.Add_Click({ Start-Process 'https://platform.openai.com/settings/organization/tunnels' })
$form.Controls.Add($openTunnel)

$tunnelLabel = New-Object System.Windows.Forms.Label
$tunnelLabel.Text = 'Tunnel ID'
$tunnelLabel.Location = New-Object System.Drawing.Point(25, 151)
$tunnelLabel.AutoSize = $true
$form.Controls.Add($tunnelLabel)

$tunnelBox = New-Object System.Windows.Forms.TextBox
$tunnelBox.Location = New-Object System.Drawing.Point(25, 172)
$tunnelBox.Size = New-Object System.Drawing.Size(635, 25)
$tunnelBox.Text = $TunnelId
$form.Controls.Add($tunnelBox)

$keyLabel = New-Object System.Windows.Forms.Label
$keyLabel.Text = if (Test-Path -LiteralPath $credentialPath) { 'Restricted runtime key (leave blank to keep the saved key)' } else { 'Restricted runtime key (Tunnels: Read + Use only)' }
$keyLabel.Location = New-Object System.Drawing.Point(25, 207)
$keyLabel.AutoSize = $true
$form.Controls.Add($keyLabel)

$keyBox = New-Object System.Windows.Forms.TextBox
$keyBox.Location = New-Object System.Drawing.Point(25, 228)
$keyBox.Size = New-Object System.Drawing.Size(635, 25)
$keyBox.UseSystemPasswordChar = $true
$form.Controls.Add($keyBox)

$permissionLabel = New-Object System.Windows.Forms.Label
$permissionLabel.Text = 'Permission mode'
$permissionLabel.Location = New-Object System.Drawing.Point(25, 270)
$permissionLabel.AutoSize = $true
$form.Controls.Add($permissionLabel)

$permissionBox = New-Object System.Windows.Forms.ComboBox
$permissionBox.Location = New-Object System.Drawing.Point(25, 291)
$permissionBox.Size = New-Object System.Drawing.Size(300, 25)
$permissionBox.DropDownStyle = 'DropDownList'
[void]$permissionBox.Items.AddRange(@('read_only', 'balanced', 'full'))
$permissionBox.SelectedItem = $PermissionMode
$form.Controls.Add($permissionBox)

$approvalLabel = New-Object System.Windows.Forms.Label
$approvalLabel.Text = 'Local approval prompts'
$approvalLabel.Location = New-Object System.Drawing.Point(360, 270)
$approvalLabel.AutoSize = $true
$form.Controls.Add($approvalLabel)

$approvalBox = New-Object System.Windows.Forms.ComboBox
$approvalBox.Location = New-Object System.Drawing.Point(360, 291)
$approvalBox.Size = New-Object System.Drawing.Size(300, 25)
$approvalBox.DropDownStyle = 'DropDownList'
[void]$approvalBox.Items.AddRange(@('dangerous', 'always', 'never'))
$approvalBox.SelectedItem = $ApprovalMode
$form.Controls.Add($approvalBox)

$sensitiveReadsBox = New-Object System.Windows.Forms.CheckBox
$sensitiveReadsBox.Text = 'Ask before screenshots, window lists, or clipboard reads (recommended)'
$sensitiveReadsBox.Location = New-Object System.Drawing.Point(25, 326)
$sensitiveReadsBox.Size = New-Object System.Drawing.Size(635, 24)
$sensitiveReadsBox.Checked = $ApproveSensitiveReads
$form.Controls.Add($sensitiveReadsBox)

$rootsLabel = New-Object System.Windows.Forms.Label
$rootsLabel.Text = 'Allowed folders (one absolute path per line; ignored in full mode)'
$rootsLabel.Location = New-Object System.Drawing.Point(25, 356)
$rootsLabel.AutoSize = $true
$form.Controls.Add($rootsLabel)

$rootsBox = New-Object System.Windows.Forms.TextBox
$rootsBox.Location = New-Object System.Drawing.Point(25, 378)
$rootsBox.Size = New-Object System.Drawing.Size(635, 82)
$rootsBox.Multiline = $true
$rootsBox.ScrollBars = 'Vertical'
$rootsBox.Text = ($AllowedRoots -join [Environment]::NewLine)
$form.Controls.Add($rootsBox)

$warning = New-Object System.Windows.Forms.Label
$warning.Text = "Full + Never grants ChatGPT every capability available to your Windows account without a local prompt. Balanced + Dangerous is recommended."
$warning.ForeColor = [System.Drawing.Color]::DarkRed
$warning.Location = New-Object System.Drawing.Point(25, 466)
$warning.Size = New-Object System.Drawing.Size(635, 44)
$form.Controls.Add($warning)

$openChatGpt = New-Object System.Windows.Forms.Button
$openChatGpt.Text = 'Open ChatGPT settings'
$openChatGpt.Location = New-Object System.Drawing.Point(25, 520)
$openChatGpt.Size = New-Object System.Drawing.Size(185, 32)
$openChatGpt.Add_Click({ Start-Process 'https://chatgpt.com/#settings/Connectors' })
$form.Controls.Add($openChatGpt)

$cancel = New-Object System.Windows.Forms.Button
$cancel.Text = 'Cancel'
$cancel.Location = New-Object System.Drawing.Point(465, 555)
$cancel.Size = New-Object System.Drawing.Size(90, 32)
$cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
$form.Controls.Add($cancel)
$form.CancelButton = $cancel

$save = New-Object System.Windows.Forms.Button
$save.Text = 'Save and connect'
$save.Location = New-Object System.Drawing.Point(565, 555)
$save.Size = New-Object System.Drawing.Size(95, 32)
$form.Controls.Add($save)
$form.AcceptButton = $save

$save.Add_Click({
  try {
    $roots = @($rootsBox.Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Save-Settings -NewTunnelId $tunnelBox.Text.Trim() -NewRuntimeKey $keyBox.Text -NewPermissionMode ([string]$permissionBox.SelectedItem) -NewApprovalMode ([string]$approvalBox.SelectedItem) -NewApproveSensitiveReads $sensitiveReadsBox.Checked -NewAllowedRoots $roots
    $form.Tag = 'saved'
    $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Close()
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Unlimited Agent settings', 'OK', 'Error') | Out-Null
  }
})

$result = $form.ShowDialog()
if ($result -ne [System.Windows.Forms.DialogResult]::OK -or $form.Tag -ne 'saved') { exit 2 }

[System.Windows.Forms.MessageBox]::Show(
  "Settings saved. Unlimited Agent is connecting in the background.`r`n`r`nIn ChatGPT: Settings > Apps & Connectors > Advanced settings > Developer mode. Create a private app and select this tunnel.",
  'Unlimited Agent',
  [System.Windows.Forms.MessageBoxButtons]::OK,
  [System.Windows.Forms.MessageBoxIcon]::Information
) | Out-Null

Write-Output 'SettingsSaved=True'
