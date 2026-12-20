# Launches Hermes Light when the elevated Setup reaches its Finish page.
#
# The installer runs as administrator, so a plain CreateProcess/Start-Process of
# the app would hand Hermes the elevated (High IL) token. Packaged apps must be
# started through the shell activation broker instead: ActivateApplication runs
# the package at its normal medium IL in the interactive session, focuses it if
# it is already running, and is the supported way for an elevated process to
# launch a Store/MSIX app non-elevated.
$ErrorActionPreference = 'Continue'

function Find-HermesAumid {
    $pkg = Get-AppxPackage -Name 'NousResearch.HermesLight' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pkg) { return $null }
    $appId = $null
    try {
        $manifest = Get-AppxPackageManifest -Package $pkg.PackageFullName -ErrorAction Stop
        $appId = [string]$manifest.Package.Applications.Application.Id
    } catch { }
    if (-not $appId) { $appId = 'App' }
    return "$($pkg.PackageFamilyName)!$appId"
}

$aumid = Find-HermesAumid
if (-not $aumid) { exit 0 }

$activated = $false
try {
    if (-not ('HermesAppActivator' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IApplicationActivationManager {
    IntPtr ActivateApplication([In] string appUserModelId, [In] string arguments, [In] uint options, [Out] out uint processId);
}

[ComImport, Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C"), ClassInterface(ClassInterfaceType.None)]
class ApplicationActivationManager : IApplicationActivationManager {
    [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.InternalCall, MethodCodeType = System.Runtime.CompilerServices.MethodCodeType.Runtime)]
    public extern IntPtr ActivateApplication([In] string appUserModelId, [In] string arguments, [In] uint options, [Out] out uint processId);
}
'@
    }
    $mgr = New-Object ApplicationActivationManager
    $procId = [uint32]0
    [void]$mgr.ActivateApplication($aumid, $null, 0, [ref]$procId)
    $activated = $true
} catch {
    $activated = $false
}

if (-not $activated) {
    # Best-effort last resort. explorer forwards shell:AppsFolder activation to
    # the medium shell; the COM broker above is the reliable path.
    try { Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "shell:AppsFolder\$aumid" } catch { }
}
