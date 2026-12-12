; ttsvoice's SAPI 5 voices in a Tauri NSIS installer: the GUI's
; tauri.windows.conf.json names this file in bundle.windows.nsis.installerHooks
; and ships ttsvoice/sapi/build.ps1's output as resources in $INSTDIR\sapi\.
; SAPI lists voices from HKLM only, so the installer must run as admin:
; bundle.windows.nsis.installMode "perMachine".
;
; The installer is a 32-bit program: $SYSDIR is SysWOW64's regsvr32 on 64-bit
; Windows, and the 64-bit one is reached with file system redirection off.

!macro TTSVOICE_SAPI_REGSVR32 ARGS
    ${If} ${RunningX64}
    ${AndIf} ${FileExists} "$INSTDIR\sapi\ttsvoice-sapi-x64.dll"
        ${DisableX64FSRedirection}
        ExecWait '"$WINDIR\System32\regsvr32.exe" /s ${ARGS} "$INSTDIR\sapi\ttsvoice-sapi-x64.dll"' $0
        ${EnableX64FSRedirection}
        DetailPrint "ttsvoice SAPI x64 regsvr32 ${ARGS}: $0"
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\sapi\ttsvoice-sapi-x86.dll"
        ExecWait '"$SYSDIR\regsvr32.exe" /s ${ARGS} "$INSTDIR\sapi\ttsvoice-sapi-x86.dll"' $0
        DetailPrint "ttsvoice SAPI x86 regsvr32 ${ARGS}: $0"
    ${EndIf}
!macroend

!macro NSIS_HOOK_POSTINSTALL
    !insertmacro TTSVOICE_SAPI_REGSVR32 ""
!macroend

; before the files go: unregistering asks each DLL which tokens are its own
!macro NSIS_HOOK_PREUNINSTALL
    !insertmacro TTSVOICE_SAPI_REGSVR32 "/u"
!macroend
