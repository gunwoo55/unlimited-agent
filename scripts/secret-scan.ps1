$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$pattern = 'sk-[A-Za-z0-9_-]{20,}|tunnel_[A-Za-z0-9]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|CONTROL_PLANE_API_KEY\s*=\s*["''][^"'']+|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|tmfwjr12|C:\\Users\\PC|[A-Za-z0-9._%+-]+@gmail\.com'

$excluded = @('scripts/secret-scan.ps1', 'installer/build-installer.ps1')
$tracked = & git.exe -C $projectRoot ls-files
if ($LASTEXITCODE -ne 0) { throw 'Secret scan could not enumerate tracked source files.' }
$findings = foreach ($relativePath in $tracked) {
  $normalized = $relativePath.Replace('\', '/')
  if ($excluded -contains $normalized) { continue }
  $fullPath = Join-Path $projectRoot $relativePath
  if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }
  Select-String -LiteralPath $fullPath -Pattern $pattern -AllMatches -ErrorAction Stop |
    ForEach-Object { '{0}:{1}:{2}' -f $normalized, $_.LineNumber, $_.Line.Trim() }
}
if ($findings) {
  throw "Potential credential or personal marker found:`n$findings"
}
Write-Output 'SecretScan=True'
