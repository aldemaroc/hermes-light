; HermesLight-Setup-<version>.exe - single-file installer for Hermes Light.
;
; Sections, in order:
;   1. Hermes Light (always) - trusts the release certificate in
;      LocalMachine\Root and installs the MSIX bundle. The optional components
;      only run after the app is on the machine, so a component failure never
;      leaves the user without Hermes.
;   2. Git for Windows (optional) - the device shell needs bash.exe from Git.
;      It installs silently; this Setup token is already elevated, which is the
;      only moment a machine-wide install costs no extra UAC prompt.
;   3. cua-driver (optional) - per-user by design; install-components.ps1
;      dispatches it into the interactive session.
;
; Each optional component offers the build's pinned payload (offline, the
; default) or the latest release fetched during setup.
;
; Silent install (/S) takes the pinned payload for both and honours /NOGIT and
; /NOCUA to skip one. The version defines come from components.nsi, generated
; by scripts/resolve-components.py at build time.

Unicode True
!include "MUI2.nsh"
!include "nsDialogs.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"

!ifndef VERSION
  !define VERSION "0.0.0"
!endif
!include "components.nsi"

Name "Hermes Light"
OutFile "HermesLight-Setup-${VERSION}.exe"
InstallDir "$PROGRAMFILES64\Hermes Light"
RequestExecutionLevel admin
SetCompressor lzma
AutoCloseWindow false
ShowInstDetails show

!insertmacro MUI_PAGE_WELCOME
Page custom ComponentsPage ComponentsPageLeave
!insertmacro MUI_PAGE_INSTFILES

Var GitCheckbox
Var GitPinRadio
Var GitLatestRadio
Var CuaCheckbox
Var CuaPinRadio
Var CuaLatestRadio
Var GitEnabled
Var GitMode
Var CuaEnabled
Var CuaMode
Var ComponentLog

Function .onInit
  InitPluginsDir
  StrCpy $ComponentLog "$TEMP\HermesLight-install.log"
  StrCpy $GitEnabled "1"
  StrCpy $GitMode "embedded"
  StrCpy $CuaEnabled "1"
  StrCpy $CuaMode "embedded"

  ClearErrors
  ${GetOptions} $CMDLINE "/NOGIT" $0
  ${IfNot} ${Errors}
    StrCpy $GitEnabled "0"
  ${EndIf}
  ClearErrors
  ${GetOptions} $CMDLINE "/NOCUA" $0
  ${IfNot} ${Errors}
    StrCpy $CuaEnabled "0"
  ${EndIf}
FunctionEnd

Function GitRadioClick
  ${NSD_GetState} $GitPinRadio $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $GitMode "embedded"
  ${Else}
    StrCpy $GitMode "latest"
  ${EndIf}
FunctionEnd

Function CuaRadioClick
  ${NSD_GetState} $CuaPinRadio $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $CuaMode "embedded"
  ${Else}
    StrCpy $CuaMode "latest"
  ${EndIf}
FunctionEnd

Function GitToggle
  ${NSD_GetState} $GitCheckbox $0
  ${If} $0 == ${BST_CHECKED}
    EnableWindow $GitPinRadio 1
    EnableWindow $GitLatestRadio 1
  ${Else}
    EnableWindow $GitPinRadio 0
    EnableWindow $GitLatestRadio 0
  ${EndIf}
FunctionEnd

Function CuaToggle
  ${NSD_GetState} $CuaCheckbox $0
  ${If} $0 == ${BST_CHECKED}
    EnableWindow $CuaPinRadio 1
    EnableWindow $CuaLatestRadio 1
  ${Else}
    EnableWindow $CuaPinRadio 0
    EnableWindow $CuaLatestRadio 0
  ${EndIf}
FunctionEnd

Function ComponentsPage
  ; No interactive user in /S: the flags from .onInit decide.
  ${If} ${Silent}
    Abort
  ${EndIf}

  !insertmacro MUI_HEADER_TEXT "Prerequisites" "Hermes installs first. Choose which optional tools to add."

  nsDialogs::Create 1018
  Pop $0
  ${If} $0 == error
    Abort
  ${EndIf}

  ${NSD_CreateLabel} 0 0 100% 24u "Hermes Light works without these. Git is required to run commands on this computer; the cua-driver enables desktop control. Both install silently."
  Pop $0

  ${NSD_CreateCheckbox} 0 30u 70% 12u "Git for Windows ${GIT_VERSION}"
  Pop $GitCheckbox
  ${NSD_Check} $GitCheckbox
  ${NSD_OnClick} $GitCheckbox GitToggle

  ${NSD_CreateRadioButton} 12u 46u 100% 11u "Bundled ${GIT_VERSION} (offline, verified at build time)"
  Pop $GitPinRadio
  ${NSD_Check} $GitPinRadio
  ${NSD_OnClick} $GitPinRadio GitRadioClick

  ${NSD_CreateRadioButton} 12u 60u 100% 11u "Latest release (downloads during setup)"
  Pop $GitLatestRadio
  ${NSD_OnClick} $GitLatestRadio GitRadioClick

  ${NSD_CreateCheckbox} 0 84u 70% 12u "cua-driver ${CUA_VERSION}"
  Pop $CuaCheckbox
  ${NSD_Check} $CuaCheckbox
  ${NSD_OnClick} $CuaCheckbox CuaToggle

  ${NSD_CreateRadioButton} 12u 100u 100% 11u "Bundled ${CUA_VERSION} (offline, verified at build time)"
  Pop $CuaPinRadio
  ${NSD_Check} $CuaPinRadio
  ${NSD_OnClick} $CuaPinRadio CuaRadioClick

  ${NSD_CreateRadioButton} 12u 114u 100% 11u "Latest release (downloads during setup)"
  Pop $CuaLatestRadio
  ${NSD_OnClick} $CuaLatestRadio CuaRadioClick

  ${NSD_CreateLabel} 0 136u 100% 22u "cua-driver installs for the signed-in user, not for the administrator account."
  Pop $0

  nsDialogs::Show
FunctionEnd

Function ComponentsPageLeave
  ${NSD_GetState} $GitCheckbox $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $GitEnabled "1"
  ${Else}
    StrCpy $GitEnabled "0"
  ${EndIf}
  ${NSD_GetState} $CuaCheckbox $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $CuaEnabled "1"
  ${Else}
    StrCpy $CuaEnabled "0"
  ${EndIf}
FunctionEnd

Section "Hermes Light" SEC_APP
  SetOutPath "$PLUGINSDIR"
  SetOverwrite on
  File "HermesLight-testcert.cer"
  File "HermesLight-win.msixbundle"
  File "install.ps1"
  File "install-components.ps1"
  File "contract.json"

  SetOutPath "$PLUGINSDIR\components"
  File "components.lock.json"
  ; The two binaries are already compressed; recompressing them buys ~2% and
  ; costs minutes of Setup compile time.
  SetCompress off
  File "git\${GIT_ASSET}"
  File "cua\${CUA_ASSET}"
  File "cua\${CUA_ASSET}.sigstore.json"
  File "cua\SHA256SUMS"
  File "cua\cua-install.ps1"
  File "cua\_install-common.psm1"
  SetCompress auto

  ; Leave the provenance on disk so a support call can read what was installed.
  CreateDirectory "$INSTDIR"
  SetOutPath "$INSTDIR"
  File /oname=components.lock.json "components.lock.json"
  SetOutPath "$PLUGINSDIR"

  DetailPrint "Installing Hermes Light..."
  nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install.ps1" -PackageDir "$PLUGINSDIR"'
  Pop $0
  DetailPrint "install.ps1 exit code: $0"

  StrCmp $0 "0" app_done
    MessageBox MB_ICONSTOP "Hermes Light installation failed (exit $0).$\r$\n$\r$\nSee $TEMP\HermesLight-install.log for details."
    Abort
  app_done:
SectionEnd

Section "Git for Windows" SEC_GIT
  ${If} $GitEnabled != "1"
    DetailPrint "Git for Windows not selected; skipping."
  ${Else}
    DetailPrint "Installing Git for Windows ($GitMode)..."
    nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install-components.ps1" -Component git -PayloadDir "$PLUGINSDIR\components" -LogPath "$ComponentLog" -Version "${GIT_VERSION}" -Sha256 "${GIT_SHA256}" -AssetName "${GIT_ASSET}" -ContractPath "$PLUGINSDIR\contract.json" -Mode $GitMode'
    Pop $0
    DetailPrint "Git component exit code: $0"
    ${If} $0 != "0"
      DetailPrint "Git for Windows did not install. Hermes still works, but commands on this computer will not until it is installed."
    ${EndIf}
  ${EndIf}
SectionEnd

Section "cua-driver" SEC_CUA
  ${If} $CuaEnabled != "1"
    DetailPrint "cua-driver not selected; skipping."
  ${Else}
    DetailPrint "Installing cua-driver ($CuaMode)..."
    nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install-components.ps1" -Component cua -PayloadDir "$PLUGINSDIR\components" -LogPath "$ComponentLog" -Version "${CUA_VERSION}" -Sha256 "${CUA_SHA256}" -AssetName "${CUA_ASSET}" -ContractPath "$PLUGINSDIR\contract.json" -Mode $CuaMode'
    Pop $0
    DetailPrint "cua-driver component exit code: $0"
    ${If} $0 != "0"
      DetailPrint "cua-driver did not install. Desktop control will need a manual install."
    ${EndIf}
  ${EndIf}
SectionEnd

Section -Cleanup
  DetailPrint "Install log: $ComponentLog"
SectionEnd

!insertmacro MUI_LANGUAGE "English"
