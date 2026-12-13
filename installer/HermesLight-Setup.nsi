; HermesLight-Setup-<version>.exe - one-click installer.
; Elevates, trusts the signing cert, installs the bundled MSIX, done.
Unicode True
Name "Hermes Light"
!ifndef VERSION
  !define VERSION "0.0.0"
!endif
OutFile "HermesLight-Setup-${VERSION}.exe"
InstallDir "$PROGRAMFILES64\Hermes Light"
RequestExecutionLevel admin
SilentInstall normal
AutoCloseWindow true

Section "Install"
  SetOutPath "$TEMP\HermesLightSetup"
  File "HermesLight-testcert.cer"
  File "HermesLight-win.msixbundle"
  ; trust cert in machine root (required for sideload MSIX)
  ExecWait 'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Certificate -FilePath $\"$TEMP\HermesLightSetup\HermesLight-testcert.cer$\" -CertStoreLocation Cert:\LocalMachine\Root | Out-Null"'
  ; install bundle (arch auto-selected by Windows)
  ExecWait 'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { Get-AppxPackage -Name NousResearch.HermesLight -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction SilentlyContinue }; Add-AppxPackage -Path $\"$TEMP\HermesLightSetup\HermesLight-win.msixbundle$\" -ErrorAction Stop"'
  RMDir /r "$TEMP\HermesLightSetup"
SectionEnd
