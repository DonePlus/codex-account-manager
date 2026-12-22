$ErrorActionPreference = 'Stop'
# Shortcuts contain machine-specific paths. Run again after moving the project.
$path = Join-Path $PSScriptRoot 'Codex 账号管理器.lnk'
$link = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
$link.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$link.Arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'manager.ps1') + '"'
$link.WorkingDirectory = $PSScriptRoot
$link.IconLocation = (Join-Path $PSScriptRoot 'icons\manager.ico') + ',0'
$link.Description = 'Codex 多账号管理器'
$link.Save()