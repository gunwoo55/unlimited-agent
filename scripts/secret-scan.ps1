$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$pattern = 'sk-[A-Za-z0-9_-]{20,}|tunnel_[A-Za-z0-9]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|CONTROL_PLANE_API_KEY\s*=\s*["''][^"'']+|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|tmfwjr12|C:\\Users\\PC|[A-Za-z0-9._%+-]+@gmail\.com'

$findings = & rg.exe -n --hidden `
  --glob '!.git/**' `
  --glob '!node_modules/**' `
  --glob '!installer/build/**' `
  --glob '!installer/cache/**' `
  --glob '!dist/**' `
  --glob '!scripts/secret-scan.ps1' `
  --glob '!installer/build-installer.ps1' `
  --glob '!.acl-test/**' `
  --glob '!.e2e/**' `
  $pattern $projectRoot 2>$null
if ($LASTEXITCODE -eq 0 -and $findings) {
  throw "Potential credential or personal marker found:`n$findings"
}
if ($LASTEXITCODE -notin @(0, 1)) { throw "Secret scan failed with exit code $LASTEXITCODE" }
Write-Output 'SecretScan=True'
