# install.ps1 - runs elevated from HermesLight-Setup.exe.
# Trusts the release certificate on this machine, then installs the MSIX bundle.
# Everything is idempotent: re-running upgrades in place.
#
# -Clean (opt-in, Setup checkbox or /CLEAN on the silent command line):
# stops the running app and removes previous Hermes Light user data,
# connections, OAuth tokens and logs BEFORE installing the bundle. This is
# destructive and never runs on a normal upgrade.
param(
  [Parameter(Mandatory = $true)][string]$PackageDir,
  [switch]$Clean
)

$ErrorActionPreference = 'Stop'
$log = Join-Path $env:TEMP 'HermesLight-install.log'
function Say($msg) {
  $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $msg
  Write-Host $line
  Add-Content -Path $log -Value $line -Encoding utf8
}

function Stop-HermesProcesses {
  foreach ($name in @('Hermes Light', 'Hermes', 'hermes-agent')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
      try { Stop-Process -Id $_.Id -Force -ErrorAction Stop; Say "stopped process $name ($($_.Id))" }
      catch { Say "WARN could not stop $name ($($_.Id)): $($_.Exception.Message)" }
    }
  }
  Start-Sleep -Milliseconds 800
}

function Remove-HermesData {
  # User-data roots for Light and the bundled variants: the Electron userData the
  # Light client actually uses is `HermesLight` (beside an empty `Hermes Light`
  # some builds created), the launcher's HERMES_HOME is `~\.hermes` on Windows,
  # and the bundled builds use `Hermes` plus the canary channels.
  $targets = @(
    (Join-Path $env:LOCALAPPDATA 'hermes'),
    (Join-Path $env:LOCALAPPDATA 'HermesLight'),
    (Join-Path $env:APPDATA 'Hermes'),
    (Join-Path $env:APPDATA 'HermesLight'),
    (Join-Path $env:APPDATA 'Hermes Light'),
    (Join-Path $env:APPDATA 'HermesBundledCanary'),
    (Join-Path $env:APPDATA 'Hermes Agent Canary'),
    (Join-Path $env:LOCALAPPDATA 'com.nousresearch.hermes.setup'),
    (Join-Path $env:USERPROFILE '.hermes')
  )

  # Residual MSIX container data for this package family, if the OS left any.
  $packagesRoot = Join-Path $env:LOCALAPPDATA 'Packages'
  if (Test-Path $packagesRoot) {
    Get-ChildItem $packagesRoot -Directory -Filter 'NousResearch.HermesLight_*' -ErrorAction SilentlyContinue |
      ForEach-Object { $targets += $_.FullName }
  }

  foreach ($t in $targets) {
    if ($t -and (Test-Path -LiteralPath $t)) {
      try {
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction Stop
        Say "removed $t"
      } catch {
        Say "WARN could not remove ${t}: $($_.Exception.Message)"
      }
    }
  }
}

try {
  $cer = Join-Path $PackageDir 'HermesLight-testcert.cer'
  $bundle = Join-Path $PackageDir 'HermesLight-win.msixbundle'

  foreach ($f in @($cer, $bundle)) {
    if (-not (Test-Path $f)) { throw "missing installer payload: $f" }
  }

  if ($Clean) {
    Say 'CLEAN install requested: stopping Hermes Light and removing previous user data.'
    Stop-HermesProcesses
    Remove-HermesData
    Say 'cleanup finished; proceeding with a fresh install.'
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

  Say "installing $bundle"
  # Add-AppxPackage on an existing package with the same identity, publisher and
  # signing certificate and a higher version is an in-place upgrade, which is
  # what re-running this Setup means. Removing first left a failed install with
  # no app at all. -ForceApplicationShutdown closes the app on upgrade.
  Add-AppxPackage -Path $bundle -ForceApplicationShutdown -ErrorAction Stop

  $pkg = Get-AppxPackage -Name 'NousResearch.HermesLight' -ErrorAction Stop
  if (-not $pkg) { throw 'Add-AppxPackage returned without a registered package' }
  Say "installed $($pkg.PackageFullName)"
  Say "version $($pkg.Version)"
  exit 0
} catch {
  Say "FAILED: $($_.Exception.Message)"
  exit 1
}
