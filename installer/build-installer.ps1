[CmdletBinding()]
param(
  [string]$OutputDirectory,
  [string]$NodeExe,
  [string]$TunnelClientExe,
  [string]$RipgrepExe,
  [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$installerRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = Join-Path $projectRoot 'dist' }
$OutputDirectory = [System.IO.Path]::GetFullPath($OutputDirectory)
$workRoot = Join-Path $installerRoot 'build'
$cacheRoot = Join-Path $installerRoot 'cache'
$payloadRoot = Join-Path $workRoot 'payload'
$bundleRoot = Join-Path $workRoot 'bundle'
$dependencyRoot = Join-Path $workRoot 'dependencies'
$sourceRoot = Join-Path $installerRoot 'src'
$version = (Get-Content -Raw -LiteralPath (Join-Path $projectRoot 'package.json') | ConvertFrom-Json).version
$exeName = "Unlimited-Agent-Setup-v$version.exe"
$exePath = Join-Path $OutputDirectory $exeName

$nodeVersion = '22.23.2'
$tunnelVersion = '0.0.11'
$ripgrepVersion = '15.2.0'
$nodeArchiveSha256 = '1177b4137ba5adaa56354ae40f1080c7450e8ae09cecb47da459d1c52ac99f97'
$tunnelArchiveSha256 = 'eb912c86c6ccde90cda805cb17009507176a656725cf86c36fabe1901a12e29b'
$ripgrepArchiveSha256 = '71b2fef860abe467217a538ff31de02f5258807c0129f771846f87bd029aafc5'

function Assert-ChildPath([string]$Path, [string]$Parent) {
  $resolvedPath = [System.IO.Path]::GetFullPath($Path)
  $resolvedParent = [System.IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\'
  if (-not ($resolvedPath + '\').StartsWith($resolvedParent, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to modify path outside expected parent: $resolvedPath"
  }
}

function Get-CachedFile([string]$Url, [string]$FileName) {
  $target = Join-Path $cacheRoot $FileName
  if (-not (Test-Path -LiteralPath $target)) {
    Write-Host "Downloading $FileName"
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $target
  }
  return $target
}

function Assert-PinnedHash([string]$File, [string]$Expected, [string]$ExpectedName) {
  $actual = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $Expected.ToLowerInvariant()) { throw "Pinned SHA256 mismatch for $ExpectedName" }
}

Assert-ChildPath $workRoot $installerRoot
if (Test-Path -LiteralPath $workRoot) { Remove-Item -LiteralPath $workRoot -Recurse -Force }
New-Item -ItemType Directory -Path $payloadRoot, $bundleRoot, $dependencyRoot, $cacheRoot, $OutputDirectory -Force | Out-Null

if ([string]::IsNullOrWhiteSpace($NodeExe)) {
  $nodeArchiveName = "node-v$nodeVersion-win-x64.zip"
  $nodeArchive = Get-CachedFile "https://nodejs.org/dist/v$nodeVersion/$nodeArchiveName" $nodeArchiveName
  Assert-PinnedHash $nodeArchive $nodeArchiveSha256 $nodeArchiveName
  $nodeExtract = Join-Path $dependencyRoot 'node'
  Expand-Archive -LiteralPath $nodeArchive -DestinationPath $nodeExtract -Force
  $NodeExe = Join-Path $nodeExtract "$($nodeArchiveName.Replace('.zip',''))\node.exe"
}

if ([string]::IsNullOrWhiteSpace($TunnelClientExe)) {
  $tunnelArchiveName = "tunnel-client-v$tunnelVersion-windows-amd64.zip"
  $tunnelBase = "https://github.com/openai/tunnel-client/releases/download/v$tunnelVersion"
  $tunnelArchive = Get-CachedFile "$tunnelBase/$tunnelArchiveName" $tunnelArchiveName
  Assert-PinnedHash $tunnelArchive $tunnelArchiveSha256 $tunnelArchiveName
  $tunnelExtract = Join-Path $dependencyRoot 'tunnel-client'
  Expand-Archive -LiteralPath $tunnelArchive -DestinationPath $tunnelExtract -Force
  $TunnelClientExe = (Get-ChildItem -Recurse -File -Filter 'tunnel-client.exe' -LiteralPath $tunnelExtract | Select-Object -First 1).FullName
}

if ([string]::IsNullOrWhiteSpace($RipgrepExe)) {
  $rgArchiveName = "ripgrep-$ripgrepVersion-x86_64-pc-windows-msvc.zip"
  $rgBase = "https://github.com/BurntSushi/ripgrep/releases/download/$ripgrepVersion"
  $rgArchive = Get-CachedFile "$rgBase/$rgArchiveName" $rgArchiveName
  Assert-PinnedHash $rgArchive $ripgrepArchiveSha256 $rgArchiveName
  $rgExtract = Join-Path $dependencyRoot 'ripgrep'
  Expand-Archive -LiteralPath $rgArchive -DestinationPath $rgExtract -Force
  $RipgrepExe = (Get-ChildItem -Recurse -File -Filter 'rg.exe' -LiteralPath $rgExtract | Select-Object -First 1).FullName
}

foreach ($required in @(
  $NodeExe, $TunnelClientExe, $RipgrepExe,
  (Join-Path $projectRoot 'server.mjs'), (Join-Path $projectRoot 'policy.mjs'),
  (Join-Path $projectRoot 'package-lock.json'), (Join-Path $projectRoot 'scripts\windows-ui.ps1')
)) {
  if (-not (Test-Path -LiteralPath $required)) { throw "Missing build input: $required" }
}

$npmRoot = Join-Path $workRoot 'npm'
New-Item -ItemType Directory -Path $npmRoot -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $projectRoot 'package.json'), (Join-Path $projectRoot 'package-lock.json') -Destination $npmRoot
Push-Location $npmRoot
try {
  & npm.cmd ci --omit=dev --ignore-scripts --no-audit
  if ($LASTEXITCODE -ne 0) { throw "npm ci failed with exit code $LASTEXITCODE" }
} finally { Pop-Location }

New-Item -ItemType Directory -Path (Join-Path $payloadRoot 'runtime'), (Join-Path $payloadRoot 'scripts'), (Join-Path $payloadRoot 'tests') -Force | Out-Null
Copy-Item -LiteralPath $NodeExe -Destination (Join-Path $payloadRoot 'runtime\node.exe')
Copy-Item -LiteralPath $TunnelClientExe -Destination (Join-Path $payloadRoot 'runtime\tunnel-client.exe')
Copy-Item -LiteralPath $RipgrepExe -Destination (Join-Path $payloadRoot 'runtime\rg.exe')
$thirdPartyLicenseRoot = Join-Path $payloadRoot 'third_party_licenses'
New-Item -ItemType Directory -Path $thirdPartyLicenseRoot -Force | Out-Null
$nodeLicense = Join-Path (Split-Path -Parent $NodeExe) 'LICENSE'
$tunnelLicense = Get-ChildItem -LiteralPath (Split-Path -Parent $TunnelClientExe) -File -Filter 'LICENSE*' -ErrorAction SilentlyContinue | Select-Object -First 1
$ripgrepCopying = Join-Path (Split-Path -Parent $RipgrepExe) 'COPYING'
$ripgrepUnlicense = Join-Path (Split-Path -Parent $RipgrepExe) 'UNLICENSE'
if (Test-Path -LiteralPath $nodeLicense) { Copy-Item -LiteralPath $nodeLicense -Destination (Join-Path $thirdPartyLicenseRoot 'Node.js-LICENSE.txt') }
if ($tunnelLicense) { Copy-Item -LiteralPath $tunnelLicense.FullName -Destination (Join-Path $thirdPartyLicenseRoot 'OpenAI-tunnel-client-LICENSE.txt') }
if (Test-Path -LiteralPath $ripgrepCopying) { Copy-Item -LiteralPath $ripgrepCopying -Destination (Join-Path $thirdPartyLicenseRoot 'ripgrep-COPYING.txt') }
if (Test-Path -LiteralPath $ripgrepUnlicense) { Copy-Item -LiteralPath $ripgrepUnlicense -Destination (Join-Path $thirdPartyLicenseRoot 'ripgrep-UNLICENSE.txt') }
Copy-Item -LiteralPath (Join-Path $npmRoot 'node_modules') -Destination (Join-Path $payloadRoot 'node_modules') -Recurse
foreach ($file in @('server.mjs', 'policy.mjs', 'package.json', 'LICENSE', 'README.md', 'SECURITY.md', 'THIRD_PARTY_NOTICES.md')) {
  Copy-Item -LiteralPath (Join-Path $projectRoot $file) -Destination (Join-Path $payloadRoot $file)
}
foreach ($file in @('windows-ui.ps1', 'approve.ps1', 'settings.ps1', 'start-tunnel.ps1', 'watch-tunnel.ps1', 'status.ps1', 'uninstall.ps1')) {
  Copy-Item -LiteralPath (Join-Path $projectRoot "scripts\$file") -Destination (Join-Path $payloadRoot "scripts\$file")
}
Copy-Item -LiteralPath (Join-Path $projectRoot 'tests\verify.mjs') -Destination (Join-Path $payloadRoot 'tests\verify.mjs')

$secretPattern = 'sk-[A-Za-z0-9_-]{20,}|tunnel_[A-Za-z0-9]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|CONTROL_PLANE_API_KEY\s*=\s*["''][^"'']+|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|tmfwjr12|C:\\Users\\PC'
$secretFindings = & $RipgrepExe -n --hidden --glob '!**/node_modules/**' --glob '!**/runtime/**' $secretPattern $payloadRoot 2>$null
if ($LASTEXITCODE -eq 0 -and $secretFindings) { throw "Potential credential found in payload:`n$secretFindings" }
if ($LASTEXITCODE -notin @(0, 1)) { throw "Payload secret scan failed with exit code $LASTEXITCODE" }

$payloadZip = Join-Path $bundleRoot 'payload.zip'
Compress-Archive -Path (Join-Path $payloadRoot '*') -DestinationPath $payloadZip -CompressionLevel Optimal
foreach ($file in @('install.ps1', 'bootstrap.ps1', 'install.cmd')) {
  Copy-Item -LiteralPath (Join-Path $sourceRoot $file) -Destination (Join-Path $bundleRoot $file)
}
$bundleSecretFindings = & $RipgrepExe -n --hidden $secretPattern $bundleRoot 2>$null
if ($LASTEXITCODE -eq 0 -and $bundleSecretFindings) { throw "Potential credential found in installer bundle:`n$bundleSecretFindings" }
if ($LASTEXITCODE -notin @(0, 1)) { throw "Installer bundle secret scan failed with exit code $LASTEXITCODE" }

$sedPath = Join-Path $workRoot 'package.sed'
$sed = @"
[Version]
Class=IEXPRESS
SEDVersion=3

[Options]
PackagePurpose=InstallApp
ShowInstallProgramWindow=0
HideExtractAnimation=1
UseLongFileName=1
InsideCompressed=0
CAB_FixedSize=0
CAB_ResvCodeSigning=0
RebootMode=N
InstallPrompt=
DisplayLicense=
FinishMessage=
TargetName=$exePath
FriendlyName=Unlimited Agent Setup
AppLaunched=install.cmd
PostInstallCmd=<None>
AdminQuietInstCmd=install.cmd
UserQuietInstCmd=install.cmd
SourceFiles=SourceFiles

[Strings]
FILE0="payload.zip"
FILE1="install.ps1"
FILE2="install.cmd"
FILE3="bootstrap.ps1"

[SourceFiles]
SourceFiles0=$bundleRoot\

[SourceFiles0]
%FILE0%=
%FILE1%=
%FILE2%=
%FILE3%=
"@
[System.IO.File]::WriteAllText($sedPath, $sed, [System.Text.Encoding]::ASCII)

if (Test-Path -LiteralPath $exePath) { Remove-Item -LiteralPath $exePath -Force }
$temporaryBase = "~$([System.IO.Path]::GetFileNameWithoutExtension($exeName))"
foreach ($extension in @('.CAB', '.DDF', '.RPT', '_LAYOUT.INF')) {
  $temporaryPath = Join-Path $OutputDirectory ($temporaryBase + $extension)
  if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
}
$global:LASTEXITCODE = 0
& "$env:WINDIR\System32\iexpress.exe" /N /Q $sedPath
$deadline = (Get-Date).AddMinutes(5)
do {
  Start-Sleep -Milliseconds 500
  $exeInfo = Get-Item -LiteralPath $exePath -ErrorAction SilentlyContinue
  $pendingCab = Test-Path -LiteralPath (Join-Path $OutputDirectory ($temporaryBase + '.CAB'))
  $pendingTemp = @(Get-ChildItem -LiteralPath $OutputDirectory -File -Filter 'RCX*.tmp' -ErrorAction SilentlyContinue).Count -gt 0
  $complete = $exeInfo -and $exeInfo.Length -gt 1MB -and -not $pendingCab -and -not $pendingTemp
} while (-not $complete -and (Get-Date) -lt $deadline)
if (-not $complete) { throw 'IExpress did not finish creating the installer within five minutes.' }
foreach ($extension in @('.CAB', '.DDF', '.RPT', '_LAYOUT.INF')) {
  $temporaryPath = Join-Path $OutputDirectory ($temporaryBase + $extension)
  if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
}

$hash = Get-FileHash -LiteralPath $exePath -Algorithm SHA256
$hashLine = "$($hash.Hash.ToLowerInvariant())  $exeName"
[System.IO.File]::WriteAllText((Join-Path $OutputDirectory 'SHA256SUMS.txt'), $hashLine + [Environment]::NewLine, [System.Text.Encoding]::ASCII)

[ordered]@{
  ok = $true
  output = $exePath
  bytes = (Get-Item -LiteralPath $exePath).Length
  sha256 = $hash.Hash.ToLowerInvariant()
  packagedCredential = $false
  versions = [ordered]@{ node = $nodeVersion; tunnelClient = $tunnelVersion; ripgrep = $ripgrepVersion }
} | ConvertTo-Json -Compress

if (-not $KeepWork) {
  Assert-ChildPath $workRoot $installerRoot
  Remove-Item -LiteralPath $workRoot -Recurse -Force
}
