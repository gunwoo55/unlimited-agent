$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms

$installRoot = Split-Path -Parent $PSScriptRoot
$localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
if ([string]::IsNullOrWhiteSpace($localAppData)) {
  [System.Windows.Forms.MessageBox]::Show('Windows did not return the Local Application Data folder, so nothing was removed.', 'Unlimited Agent') | Out-Null
  exit 1
}
$expectedRoot = Join-Path $localAppData 'UnlimitedAgent'
$resolvedInstall = [System.IO.Path]::GetFullPath($installRoot).TrimEnd('\')
$resolvedExpected = [System.IO.Path]::GetFullPath($expectedRoot).TrimEnd('\')
if (-not $resolvedInstall.Equals($resolvedExpected, [System.StringComparison]::OrdinalIgnoreCase)) {
  [System.Windows.Forms.MessageBox]::Show('The install location is unexpected, so nothing was removed.', 'Unlimited Agent') | Out-Null
  exit 1
}

$answer = [System.Windows.Forms.MessageBox]::Show(
  "Remove Unlimited Agent from this Windows account?`r`n`r`nThis stops remote access, removes the encrypted tunnel credential, and disables automatic startup.",
  'Uninstall Unlimited Agent',
  [System.Windows.Forms.MessageBoxButtons]::YesNo,
  [System.Windows.Forms.MessageBoxIcon]::Warning
)
if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { exit 2 }

Unregister-ScheduledTask -TaskName 'Unlimited Agent' -Confirm:$false -ErrorAction SilentlyContinue
$client = Join-Path $installRoot 'runtime\tunnel-client.exe'
if (Test-Path -LiteralPath $client) {
  try { & $client runtimes stop 'unlimited-agent' --json *> $null } catch {}
  try { & $client runtimes rm 'unlimited-agent' --json *> $null } catch {}
}

$watchPath = Join-Path $installRoot 'scripts\watch-tunnel.ps1'
Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($watchPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

$startup = [Environment]::GetFolderPath('Startup')
Remove-Item -LiteralPath (Join-Path $startup 'Unlimited Agent.vbs') -Force -ErrorAction SilentlyContinue
$desktop = [Environment]::GetFolderPath('Desktop')
foreach ($name in @('Unlimited Agent Status.lnk', 'Unlimited Agent Settings.lnk', 'Uninstall Unlimited Agent.lnk')) {
  Remove-Item -LiteralPath (Join-Path $desktop $name) -Force -ErrorAction SilentlyContinue
}

$cleanupScript = Join-Path $env:TEMP ("remove-unlimited-agent-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
$escapedRoot = $resolvedInstall.Replace("'", "''")
$escapedSelf = $cleanupScript.Replace("'", "''")
@"
Start-Sleep -Seconds 2
Remove-Item -LiteralPath '$escapedRoot' -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath '$escapedSelf' -Force -ErrorAction SilentlyContinue
"@ | Set-Content -LiteralPath $cleanupScript -Encoding UTF8
Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',("`"{0}`"" -f $cleanupScript)

[System.Windows.Forms.MessageBox]::Show('Unlimited Agent is disconnected and will be removed.', 'Unlimited Agent') | Out-Null
