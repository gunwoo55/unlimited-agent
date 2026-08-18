$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
if ([string]::IsNullOrWhiteSpace($localAppData)) { throw 'Windows did not return the Local Application Data folder.' }

$logRoot = if ($env:UNLIMITED_AGENT_TEST_MODE -eq '1' -and $env:UNLIMITED_AGENT_TEST_ROOT) {
  Join-Path $env:TEMP 'UnlimitedAgent-Installer-Test-Logs'
} else {
  Join-Path $localAppData 'UnlimitedAgent'
}
New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
$logPath = Join-Path $logRoot 'install.log'
$installScript = Join-Path $PSScriptRoot 'install.ps1'

try {
  "$(Get-Date -Format o) Installer started." | Set-Content -LiteralPath $logPath -Encoding UTF8
  & $installScript 2>&1 | Tee-Object -FilePath $logPath -Append
  "$(Get-Date -Format o) Installer completed successfully." | Add-Content -LiteralPath $logPath -Encoding UTF8
} catch {
  $details = $_ | Out-String
  "$(Get-Date -Format o) INSTALLATION FAILED" | Add-Content -LiteralPath $logPath -Encoding UTF8
  ($details -replace 'sk-[A-Za-z0-9_-]+', '[REDACTED]') | Add-Content -LiteralPath $logPath -Encoding UTF8
  [System.Windows.Forms.MessageBox]::Show(
    "Installation failed and no new remote connection was enabled.`r`n`r`n$($_.Exception.Message -replace 'sk-[A-Za-z0-9_-]+', '[REDACTED]')`r`n`r`nThe full error was saved to:`r`n$logPath",
    'Unlimited Agent - Installation failed',
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Error
  ) | Out-Null
  Start-Process notepad.exe -ArgumentList ("`"{0}`"" -f $logPath)
  exit 1
}
