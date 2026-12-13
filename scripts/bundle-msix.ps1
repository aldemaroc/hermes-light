# bundle-msix.ps1 - bundle per-arch MSIX into a universal .msixbundle and sign it.
# Replaces upstream's stage-msixbundle.mjs, which assumes Azure Trusted Signing.
# Usage: powershell -File bundle-msix.ps1 -ReleaseDir <dir> -PfxPath <pfx> -PfxPassword <pw> -Version <quad>
param(
  [Parameter(Mandatory=$true)][string]$ReleaseDir,
  [Parameter(Mandatory=$true)][string]$PfxPath,
  [Parameter(Mandatory=$true)][string]$PfxPassword,
  [Parameter(Mandatory=$true)][string]$Version,
  [string]$Name = 'HermesLight'
)
$ErrorActionPreference = 'Stop'

function Find-KitTool([string]$tool) {
  $roots = @(
    "${env:ProgramFiles(x86)}\Windows Kits\10\bin",
    "$env:ProgramFiles\Windows Kits\10\bin"
  )
  foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    $found = Get-ChildItem -Path $r -Recurse -Filter $tool -ErrorAction SilentlyContinue |
             Where-Object { $_.FullName -match '\\x64\\' } |
             Sort-Object FullName -Descending | Select-Object -First 1
    if ($found) { return $found.FullName }
  }
  throw "Could not find $tool in the Windows SDK."
}

$makeappx = Find-KitTool 'makeappx.exe'
$signtool = Find-KitTool 'signtool.exe'
Write-Host "makeappx: $makeappx"
Write-Host "signtool: $signtool"

# 1. sign every per-arch .msix first: makeappx bundle refuses unsigned children,
#    and Windows validates each child's signature on install.
$msixFiles = Get-ChildItem -Path $ReleaseDir -Filter '*.msix' | Sort-Object Name
if (-not $msixFiles) { throw "No .msix files in $ReleaseDir" }
foreach ($f in $msixFiles) {
  Write-Host "signing $($f.Name)"
  & $signtool sign /fd SHA256 /f $PfxPath /p $PfxPassword $f.FullName
  if ($LASTEXITCODE -ne 0) { throw "signtool failed on $($f.Name) (exit $LASTEXITCODE)" }
}

# 2. bundle into a single universal package
$bundleName = "$Name-$Version-win.msixbundle"
$bundlePath = Join-Path $ReleaseDir $bundleName
if (Test-Path $bundlePath) { Remove-Item $bundlePath -Force }
Write-Host "bundling into $bundleName"
& $makeappx bundle /o /d $ReleaseDir /p $bundlePath /bv $Version
if ($LASTEXITCODE -ne 0) { throw "makeappx bundle failed (exit $LASTEXITCODE)" }

# 3. sign the bundle itself: this is the file Setup.exe installs.
Write-Host "signing $bundleName"
& $signtool sign /fd SHA256 /f $PfxPath /p $PfxPassword $bundlePath
if ($LASTEXITCODE -ne 0) { throw "signtool failed on bundle (exit $LASTEXITCODE)" }

# 4. prove it: verify is what Windows checks before installing.
& $signtool verify /pa $bundlePath
if ($LASTEXITCODE -ne 0) { throw "signature verification failed on $bundleName" }

Write-Host "OK $bundlePath"
Get-Item $bundlePath | Select-Object Name, Length
