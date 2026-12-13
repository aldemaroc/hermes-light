# install.ps1 - runs elevated from HermesLight-Setup.exe.
# Trusts the release certificate on this machine, then installs the MSIX bundle.
# Everything is idempotent: re-running upgrades in place.
param(
  [Parameter(Mandatory = $true)][string]$PackageDir
)

$ErrorActionPreference = 'Stop'
$log = Join-Path $env:TEMP 'HermesLight-install.log'
function Say($msg) {
  $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $msg
  Write-Host $line
  Add-Content -Path $log -Value $line -Encoding utf8
}

try {
  $cer = Join-Path $PackageDir 'HermesLight-testcert.cer'
  $bundle = Join-Path $PackageDir 'HermesLight-win.msixbundle'

  foreach ($f in @($cer, $bundle)) {
    if (-not (Test-Path $f)) { throw "missing installer payload: $f" }
  }

  Say "trusting release certificate"
  $existing = Get-ChildItem Cert:\LocalMachine\Root |
              Where-Object { $_.Subject -eq 'CN=Nous Research Inc., O=Nous Research Inc., L=Austin, S=Texas, C=US' }
  if ($existing) {
    Say "certificate already trusted ($($existing[0].Thumbprint))"
  } else {
    Import-Certificate -FilePath $cer -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
    Say "certificate imported"
  }

  Say "removing previous Hermes Light package (if any)"
  try {
    Get-AppxPackage -Name 'NousResearch.HermesLight' -ErrorAction SilentlyContinue |
      Remove-AppxPackage -ErrorAction SilentlyContinue
  } catch {
    Say "previous package removal skipped: $($_.Exception.Message)"
  }

  Say "installing $bundle"
  Add-AppxPackage -Path $bundle -ErrorAction Stop

  $pkg = Get-AppxPackage -Name 'NousResearch.HermesLight' -ErrorAction Stop
  if (-not $pkg) { throw 'Add-AppxPackage returned without a registered package' }
  Say "installed $($pkg.PackageFullName)"
  Say "version $($pkg.Version)"
  exit 0
} catch {
  Say "FAILED: $($_.Exception.Message)"
  exit 1
}
