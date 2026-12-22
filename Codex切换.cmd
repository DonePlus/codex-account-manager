@echo off
if not "%~1"=="" goto cli
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0manager.ps1"
exit /b
:cli
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0codex-switch.ps1" %*
