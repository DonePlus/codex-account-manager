# Windows notification area and application identity.
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$script:iconDir = Join-Path $PSScriptRoot 'icons'
function Read-IconBitmap($Name) {
    $bmp = [Windows.Media.Imaging.BitmapImage]::new()
    $bmp.BeginInit()
    $bmp.CacheOption = 'OnLoad'
    $bmp.UriSource = [Uri]::new((Join-Path $iconDir $Name))
    $bmp.EndInit()
    $bmp.Freeze()
    return $bmp
}
function Set-ManagerBrand {
    $stream = [IO.File]::OpenRead((Join-Path $iconDir 'manager.ico'))
    try {
        $decoder = [Windows.Media.Imaging.IconBitmapDecoder]::new($stream,'PreservePixelFormat','OnLoad')
        $window.Icon = $decoder.Frames[0]
    } finally { $stream.Dispose() }
    $window.FindName('AppMark').Source = Read-IconBitmap 'manager.png'
}
function Show-ManagerWindow {
    Hide-Board
    if (!$window.IsVisible) { $window.Show() }
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = $script:lastState }
    [void]$window.Activate()
}
function Start-ManagerTray {
    $script:lastState = 'Normal'
    $script:trayMenu = [Windows.Forms.ContextMenuStrip]::new()
    $trayMenu.ShowImageMargin = $false
    $showItem = $trayMenu.Items.Add('打开账号管理器')
    $showItem.Add_Click({ Show-ManagerWindow })
    $script:refreshItem = $trayMenu.Items.Add('刷新全部额度')
    $refreshItem.Add_Click({ if (!$pending -and !$importJob) { Refresh-Accounts -Manual } })
    $script:pinItem = $trayMenu.Items.Add('悬浮置顶看板')
    $pinItem.Add_Click({ Set-BoardPinned (!$boardPinned) })
    [void]$trayMenu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
    $script:exitItem = $trayMenu.Items.Add('退出管理器')
    $exitItem.Add_Click({ if (!$pending) { $window.Close() } })
    $trayMenu.Add_Opening({
        Hide-Board
        $refreshItem.Enabled = !$pending -and !$importJob -and $window.IsEnabled
        $exitItem.Enabled = !$pending -and !$importJob -and $window.IsEnabled
    })
    $small = [Windows.Forms.SystemInformation]::SmallIconSize
    $script:trayIcon = [Drawing.Icon]::new((Join-Path $iconDir 'tray.ico'),$small)
    $script:notifyIcon = [Windows.Forms.NotifyIcon]::new()
    Initialize-Board
    $notifyIcon.Text = ''
    $notifyIcon.Add_MouseMove({ Start-BoardHover })
    $notifyIcon.Add_MouseDown({ Hide-Board })
    $notifyIcon.Icon = $trayIcon
    $notifyIcon.ContextMenuStrip = $trayMenu
    $notifyIcon.Add_MouseClick({
        param($sender,$mouse)
        if ($mouse.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-ManagerWindow }
    })
    $notifyIcon.Visible = $true
    Restore-BoardSettings
    $window.Add_StateChanged({
        if ($window.WindowState -eq 'Minimized') { $window.Hide() }
        else { $script:lastState = $window.WindowState }
    })
}
function Stop-ManagerTray {
    if ($boardPinned -or ($boardSaveTimer -and $boardSaveTimer.IsEnabled)) {
        $boardSaveTimer.Stop()
        Save-BoardSettings
    }
    if ($notifyIcon) {
        $notifyIcon.Visible = $false
        $notifyIcon.Dispose()
        $script:notifyIcon = $null
    }
    Hide-Board
    if ($board) { $board.Close(); $script:board = $null }
    if ($trayMenu) { $trayMenu.Dispose(); $script:trayMenu = $null }
    if ($trayIcon) { $trayIcon.Dispose(); $script:trayIcon = $null }
}
if (!('ManagerShell' -as [type])) {
    Add-Type -Path "$PSScriptRoot\ManagerShell.cs" -ReferencedAssemblies @(
        'System.Drawing','System.Windows.Forms','System.Xaml',
        [Windows.Window].Assembly.Location,[Windows.Media.Visual].Assembly.Location,[Windows.Point].Assembly.Location
    )
}
function Set-ManagerAppId {
    [void][ManagerShell]::SetCurrentProcessExplicitAppUserModelID('Waymark.Codex.AccountManager')
}
