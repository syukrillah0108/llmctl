@echo off
rem Pemasang llmctl. Jalankan dari cmd, PowerShell (.\install.cmd), atau klik dua kali.
setlocal DisableDelayedExpansion
if not exist "%~dp0install.ps1" (
  echo [FAIL] install.ps1 tidak ada. Ekstrak dulu semua isi file ZIP ke sebuah folder.
  pause
  exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
set "RC=%ERRORLEVEL%"
rem Klik dua kali: tahan jendela supaya pesannya terbaca
setlocal EnableDelayedExpansion
if "%~1"=="" if not "!CMDCMDLINE:/c=!"=="!CMDCMDLINE!" pause
exit /b %RC%
