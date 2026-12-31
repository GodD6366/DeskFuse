; DeskFuse Windows x64 installer (per-user, no elevation).
;
; Packaging only: the payload is unsigned, so Windows SmartScreen shows
; "unknown publisher" on first run. The installer never downloads anything and
; never deletes %APPDATA%\DeskFuse (user history, pairing and settings).
Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"

!define APP_NAME "DeskFuse"
!define APP_EXE "DeskFuseWin.exe"
!define APP_PUBLISHER "GodD6366"
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\DeskFuse"

!ifndef APP_VERSION
  !define APP_VERSION "0.0.0"
!endif
!ifndef STAGE_DIR
  !error "STAGE_DIR must point at the published application folder"
!endif
!ifndef OUTPUT_DIR
  !error "OUTPUT_DIR must point at the folder that receives the installer"
!endif

Name "${APP_NAME}"
OutFile "${OUTPUT_DIR}\DeskFuse-windows-x64-setup.exe"
InstallDir "$LOCALAPPDATA\Programs\DeskFuse"
InstallDirRegKey HKCU "Software\DeskFuse" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma
BrandingText "${APP_NAME} ${APP_VERSION}"

VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "FileDescription" "${APP_NAME} installer"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "LegalCopyright" "Copyright (c) 2026 ${APP_PUBLISHER}"

!define MUI_ABORTWARNING
!define MUI_ICON "${STAGE_DIR}\Assets\DeskFuse.ico"
!define MUI_UNICON "${STAGE_DIR}\Assets\DeskFuse.ico"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\${APP_EXE}"
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

; The app keeps tray icon, clipboard hooks and a session lock; close it before
; replacing binaries so no file stays locked.
!macro StopRunningApp
  nsExec::ExecToLog 'taskkill /IM ${APP_EXE} /F'
  Sleep 700
!macroend

!include "${OUTPUT_DIR}\payload.nsh"

; No destination supplied by the directory page, /D or registry may redirect
; a payload operation through an existing junction or symbolic link.
!macro CheckPlainPath path
  System::Call 'kernel32::GetFileAttributesW(w "${path}") i.r0'
  ${If} $0 != -1
    IntOp $0 $0 & 0x400
    ${If} $0 != 0
      SetErrorLevel 2
      Abort "DeskFuse cannot use a linked file or folder."
    ${EndIf}
  ${EndIf}
!macroend

!macro VerifyDestination
  ${GetRoot} "$INSTDIR" $1
  ${If} $1 == ""
  ${OrIf} $1 == "$INSTDIR"
  ${OrIf} "$1\" == "$INSTDIR"
    Abort "Choose a dedicated DeskFuse folder."
  ${EndIf}
  !insertmacro CheckPlainPath "$INSTDIR"
  FindFirst $2 $3 "$INSTDIR\*.*"
  ${Do}
    ${If} $3 != "."
    ${AndIf} $3 != ".."
      ${ExitDo}
    ${EndIf}
    FindNext $2 $3
  ${Loop}
  FindClose $2
  ${If} $3 != ""
    ReadRegStr $1 HKCU "Software\DeskFuse" "InstallDir"
    ${If} "$1" != "$INSTDIR"
    ${OrIfNot} ${FileExists} "$INSTDIR\${APP_EXE}"
    ${OrIfNot} ${FileExists} "$INSTDIR\dfw_native.dll"
    ${OrIfNot} ${FileExists} "$INSTDIR\uninstall.exe"
      Abort "Choose an empty folder or the registered DeskFuse installation."
    ${EndIf}
  ${EndIf}
!macroend

Function .onVerifyInstDir
  !insertmacro VerifyDestination
FunctionEnd

Section "Install" SecInstall
  !insertmacro VerifyDestination
  !insertmacro CheckPayload
  !insertmacro StopRunningApp
  SetOutPath "$INSTDIR"
  File /r "${STAGE_DIR}\*.*"
  WriteUninstaller "$INSTDIR\uninstall.exe"

  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortCut "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"
  CreateShortCut "$SMPROGRAMS\${APP_NAME}\卸载 ${APP_NAME}.lnk" "$INSTDIR\uninstall.exe"
  CreateShortCut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"

  WriteRegStr HKCU "Software\DeskFuse" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\${APP_EXE}"
  WriteRegStr HKCU "${UNINST_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" "$0"
SectionEnd

Section "Uninstall"
  ReadRegStr $1 HKCU "Software\DeskFuse" "InstallDir"
  ${If} "$1" != "$INSTDIR"
  ${OrIf} "$1" == ""
    Abort "DeskFuse installation location does not match."
  ${EndIf}
  !insertmacro CheckPlainPath "$INSTDIR"
  !insertmacro CheckPayload
  !insertmacro StopRunningApp
  SetOutPath "$TEMP"
  !insertmacro RemovePayload
  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR"
  Delete "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\卸载 ${APP_NAME}.lnk"
  RMDir "$SMPROGRAMS\${APP_NAME}"
  Delete "$DESKTOP\${APP_NAME}.lnk"
  DeleteRegKey HKCU "${UNINST_KEY}"
  ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DeskFuse"
  StrCmp $0 '"$INSTDIR\${APP_EXE}"' 0 +2
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DeskFuse"
  DeleteRegValue HKCU "Software\DeskFuse" "InstallDir"
  DeleteRegKey HKCU "Software\Classes\*\shell\DeskFuse"
  DeleteRegKey HKCU "Software\Classes\Directory\shell\DeskFuse"
  DeleteRegKey HKCU "Software\Classes\Directory\Background\shell\DeskFuse"
  ; %APPDATA%\DeskFuse (history, pairing, logs) is intentionally kept.
SectionEnd
