; HermesLight-Setup-<version>.exe - single-file installer for Hermes Light.
; Extracts the MSIX bundle plus the release certificate, then runs install.ps1
; elevated. install.ps1 trusts the certificate in LocalMachine\Root and installs
; the package (the two things Windows requires for a sideloaded MSIX).
Unicode True
Name "Hermes Light"
!ifndef VERSION
  !define VERSION "0.0.0"
!endif
OutFile "HermesLight-Setup-${VERSION}.exe"
InstallDir "$PROGRAMFILES64\Hermes Light"
RequestExecutionLevel admin
SetCompressor /SOLID lzma
AutoCloseWindow false
ShowInstDetails show

Section "Install"
  SetOutPath "$TEMP\HermesLightSetup"
  SetOverwrite on
  File "HermesLight-testcert.cer"
  File "HermesLight-win.msixbundle"
  File "install.ps1"

  DetailPrint "Installing Hermes Light..."
  nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$TEMP\HermesLightSetup\install.ps1" -PackageDir "$TEMP\HermesLightSetup"'
  Pop $0
  DetailPrint "install.ps1 exit code: $0"

  StrCmp $0 "0" done
    MessageBox MB_ICONSTOP "Hermes Light installation failed (exit $0).$\r$\n$\r$\nSee $TEMP\HermesLight-install.log for details."
    Abort
  done:

  RMDir /r "$TEMP\HermesLightSetup"
SectionEnd
