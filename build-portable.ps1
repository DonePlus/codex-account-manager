# Run with Windows PowerShell 5.1. No third-party compiler, installer or downloads.
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw '请使用 Windows PowerShell 5.1 编译。' }
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$automation = [System.Management.Automation.PowerShell].Assembly.Location
$assets = @(
    'manager.ps1','account-core.ps1','local-model.ps1','deployment.ps1','quota.ps1','bulk.ps1','tray.ps1','board.ps1','codex-switch.ps1',
    'transfer.ps1','transfer-ui.ps1','password.xaml','window.xaml','row.xaml','meter.xaml','board.xaml',
    'icons\manager.png','icons\manager.ico','icons\tray.ico','fonts\Archivo-Italic.ttf','fonts\archivo-OFL.txt'
)
$target = Join-Path $PSScriptRoot 'Codex账号管理器-加密传输版.exe'
$flags = @('/nologo','/target:winexe','/platform:anycpu','/optimize+',"/out:$target",
    "/reference:$automation",'/reference:System.Windows.Forms.dll','/reference:System.Drawing.dll',
    "/win32icon:$PSScriptRoot\icons\manager.ico")
foreach ($asset in $assets) {
    $file = Join-Path $PSScriptRoot $asset
    if (![IO.File]::Exists($file)) { throw "缺少资源 $asset" }
    $flags += "/resource:$file,Payload.$($asset.Replace('\','__'))"
}
$meta = "$env:WINDIR\System32\WinMetadata"
$runtime = (Get-ChildItem "$env:WINDIR\Microsoft.NET\assembly\GAC_MSIL\System.Runtime" -Filter System.Runtime.dll -Recurse | Select-Object -First 1).FullName
Add-Type -AssemblyName PresentationFramework
$refs = @([Windows.Window].Assembly.Location,[Windows.Media.Visual].Assembly.Location,[Windows.Point].Assembly.Location,'System.Xaml.dll',"$meta\Windows.Security.winmd","$meta\Windows.Storage.winmd","$meta\Windows.Foundation.winmd",$runtime)
foreach ($r in $refs) { $flags += "/reference:$r" }
& $compiler @flags "$PSScriptRoot\Transfer.cs" "$PSScriptRoot\Portable.cs" "$PSScriptRoot\ManagerShell.cs"
if ($LASTEXITCODE) { throw '编译失败，请确认便携版已退出。' }
Get-Item -LiteralPath $target | Select-Object Name,Length
