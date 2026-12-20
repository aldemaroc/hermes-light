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
; /NOCUA to skip one. /FORCEGIT and /FORCECUA reinstall a component even when the
; same version is already on the machine, which is how an administrator pins a
; version up or down. The version defines come from components.nsi, generated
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

; Finish page: opt-out "Start Hermes Light", checked by default. MUI only shows
; the run checkbox when MUI_FINISHPAGE_RUN is defined; the RUN_FUNCTION overrides
; its Exec action so the app is activated through the shell broker (medium IL),
; never launched elevated. Do NOT define MUI_FINISHPAGE_RUN_NOTCHECKED.
!define MUI_FINISHPAGE_RUN "powershell.exe"
!define MUI_FINISHPAGE_RUN_FUNCTION "LaunchHermesAfterFinish"
!define MUI_FINISHPAGE_RUN_TEXT "Start Hermes Light"
!insertmacro MUI_PAGE_FINISH

Var GitCheckbox
Var CuaCheckbox
Var GitForce
Var CuaForce
Var GitPinRadio
Var GitLatestRadio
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
  ; Force is never the default: it exists so an administrator can pin a
  ; component up or down on purpose, past the same-version guard.
  StrCpy $GitForce "0"
  StrCpy $CuaForce "0"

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
  ClearErrors
  ${GetOptions} $CMDLINE "/FORCEGIT" $0
  ${IfNot} ${Errors}
    StrCpy $GitForce "1"
  ${EndIf}
  ClearErrors
  ${GetOptions} $CMDLINE "/FORCECUA" $0
  ${IfNot} ${Errors}
    StrCpy $CuaForce "1"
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
    EnableWindow $GitForce 1
  ${Else}
    EnableWindow $GitPinRadio 0
    EnableWindow $GitLatestRadio 0
    EnableWindow $GitForce 0
  ${EndIf}
FunctionEnd

Function CuaToggle
  ${NSD_GetState} $CuaCheckbox $0
  ${If} $0 == ${BST_CHECKED}
    EnableWindow $CuaPinRadio 1
    EnableWindow $CuaLatestRadio 1
    EnableWindow $CuaForce 1
  ${Else}
    EnableWindow $CuaPinRadio 0
    EnableWindow $CuaLatestRadio 0
    EnableWindow $CuaForce 0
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

  ${NSD_CreateCheckbox} 0 28u 52% 12u "Git for Windows ${GIT_VERSION}"
  Pop $GitCheckbox
  ${NSD_Check} $GitCheckbox
  ${NSD_OnClick} $GitCheckbox GitToggle

  ; Force is opt-in, off by default, and sits on the component's own row so it
  ; cannot push the page past its body.
  ${NSD_CreateCheckbox} 54% 28u 46% 12u "Force install"
  Pop $GitForce

  ${NSD_CreateRadioButton} 12u 42u 100% 11u "Bundled ${GIT_VERSION} (offline, verified at build time)"
  Pop $GitPinRadio
  ${NSD_Check} $GitPinRadio
  ${NSD_OnClick} $GitPinRadio GitRadioClick

  ${NSD_CreateRadioButton} 12u 54u 100% 11u "Latest release (downloads during setup)"
  Pop $GitLatestRadio
  ${NSD_OnClick} $GitLatestRadio GitRadioClick

  ${NSD_CreateCheckbox} 0 74u 52% 12u "cua-driver ${CUA_VERSION}"
  Pop $CuaCheckbox
  ${NSD_Check} $CuaCheckbox
  ${NSD_OnClick} $CuaCheckbox CuaToggle

  ${NSD_CreateCheckbox} 54% 74u 46% 12u "Force install"
  Pop $CuaForce

  ${NSD_CreateRadioButton} 12u 88u 100% 11u "Bundled ${CUA_VERSION} (offline, verified at build time)"
  Pop $CuaPinRadio
  ${NSD_Check} $CuaPinRadio
  ${NSD_OnClick} $CuaPinRadio CuaRadioClick

  ${NSD_CreateRadioButton} 12u 100u 100% 11u "Latest release (downloads during setup)"
  Pop $CuaLatestRadio
  ${NSD_OnClick} $CuaLatestRadio CuaRadioClick

  ; The page body is ~140u tall, so the whole stack has to end before that or
  ; the last line is drawn over the bottom rule. This note is kept to one line
  ; on purpose: a wrapping label needs a second line's height it does not have.
  ${NSD_CreateLabel} 0 118u 100% 16u "Installs for the signed-in user, not for an administrator account."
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
  ; The handles are done once the page is left, so these slots now hold the
  ; answer the sections read.
  ${NSD_GetState} $GitForce $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $GitForce "1"
  ${Else}
    StrCpy $GitForce "0"
  ${EndIf}
  ${NSD_GetState} $CuaForce $0
  ${If} $0 == ${BST_CHECKED}
    StrCpy $CuaForce "1"
  ${Else}
    StrCpy $CuaForce "0"
  ${EndIf}
FunctionEnd

Function LaunchHermesAfterFinish
  ; MUI Finish-page run callback. $PLUGINSDIR still exists while the Finish page
  ; is up and is removed after the window closes. The PowerShell helper activates
  ; the MSIX through its shell broker so Hermes starts non-elevated in the
  ; interactive session, after the driver and daemon are fully installed.
  nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\launch-app.ps1"'
  Pop $0
FunctionEnd

Section "Hermes Light" SEC_APP
  SetOutPath "$PLUGINSDIR"
  SetOverwrite on
  File "HermesLight-testcert.cer"
  File "HermesLight-win.msixbundle"
  File "install.ps1"
  File "install-components.ps1"
  File "launch-app.ps1"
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
    nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install-components.ps1" -Component git -PayloadDir "$PLUGINSDIR\components" -LogPath "$ComponentLog" -Version "${GIT_VERSION}" -Sha256 "${GIT_SHA256}" -AssetName "${GIT_ASSET}" -ContractPath "$PLUGINSDIR\contract.json" -Mode $GitMode -Force $GitForce'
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
    nsExec::ExecToLog 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\install-components.ps1" -Component cua -PayloadDir "$PLUGINSDIR\components" -LogPath "$ComponentLog" -Version "${CUA_VERSION}" -Sha256 "${CUA_SHA256}" -AssetName "${CUA_ASSET}" -ContractPath "$PLUGINSDIR\contract.json" -Mode $CuaMode -Force $CuaForce'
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
