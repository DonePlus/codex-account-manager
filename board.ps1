function Set-BoardSurface([bool]$Hovered) {
    $glass = $board.FindName('Glass')
    $glass.Opacity = if ($Hovered) { 1.0 } else { $ui.OpacitySlider.Value / 100 }
    $glass.BorderBrush = if ($Hovered) { '#161A1C' } else { '#60161A1C' }
    $board.FindName('Tint').Background = if ($Hovered) { '#FFFFFFFF' } else { '#C8FFFFFF' }
    $board.FindName('Toolbar').Visibility = if ($Hovered -and !$boardPinned) { 'Visible' } else { 'Collapsed' }
}
function Set-BoardLock([bool]$Locked) {
    $ui.LockBoard.IsChecked = $Locked
    $board.ContextMenu.Items[3].IsChecked = $Locked
    $boardPager.Locked = $boardPinned -and $Locked
    $border = if ($boardPinned -and !$Locked) { '4' } else { '0' }
    [Windows.Shell.WindowChrome]::GetWindowChrome($board).ResizeBorderThickness = $border
}
function Start-BoardSwitch($Button) {
    if ($pending -or $importJob -or !$window.IsEnabled -or !$window.Content.IsEnabled) { return }
    $ui.SettingsPopup.IsOpen = $false
    if (![object]::ReferenceEquals($boardRows,$displayRows)) {
        $key = $Button.Tag
        Update-Board
        $index = [array]::IndexOf(@($displayRows.Key),$key)
        if ($index -lt 0 -or $key -eq $live.Key) { return }
        $Button = $board.FindName('Cards').Children[$index].FindName('Action')
    }
    Hide-Board
    Start-Switch $Button.Tag -FromBoard
    if ($pending) { $Button.Content = '切换中'; $board.FindName('Cards').IsEnabled = $false }
}
function Initialize-Board {
    $script:board = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$PSScriptRoot\board.xaml"))
    # Provide edge hit testing inside the transparent client area, with no system title strip.
    $chrome = [Windows.Shell.WindowChrome]::new()
    $chrome.CaptionHeight = 0
    $chrome.GlassFrameThickness = '0'
    $chrome.CornerRadius = '0'
    $chrome.ResizeBorderThickness = '0'
    [Windows.Shell.WindowChrome]::SetWindowChrome($board,$chrome)
    $script:boardPinned = $false
    $script:boardStep = 108
    $script:boardPager = [CardPager]::new($board,$board.FindName('Cards'),$boardStep)
    $script:boardCards = @()
    $script:boardBounds = $null
    $script:boardAnchor = $null
    $script:boardFile = Join-Path ([IO.Path]::GetDirectoryName($cacheDir)) 'board.json'
    $script:hoverWidth = $board.Width
    $script:hoverMaxHeight = $board.FindName('Viewport').MaxHeight
    $board.FindName('Mark').Source = $window.FindName('AppMark').Source
    $board.Add_IsVisibleChanged({
        if ($board.IsVisible -and $board.Opacity -gt 0 -and ('ManagerShell' -as [type])) {
            $handle = [Windows.Interop.WindowInteropHelper]::new($board).Handle
            [void][ManagerShell]::EnableBoardBlur($handle)
        }
    })
    $script:boardSaveTimer = [Windows.Threading.DispatcherTimer]::new()
    $boardSaveTimer.Interval = [TimeSpan]::FromMilliseconds(350)
    $boardSaveTimer.Add_Tick({ $boardSaveTimer.Stop(); Save-BoardSettings })
    $board.Add_MouseEnter({ Set-BoardSurface $true })
    $board.Add_MouseLeave({ Set-BoardSurface $false })
    $ui.OpacitySlider.Add_ValueChanged({
        param($sender,$e)
        Set-BoardSurface $board.IsMouseOver
        $ui.Level.Text = "$([int]$sender.Value)%"
        $boardSaveTimer.Stop()
        if (!$restoringBoard) { $boardSaveTimer.Start() }
    })
    $ui.LockBoard.Add_Click({ Set-BoardLock $ui.LockBoard.IsChecked; Save-BoardSettings })
    $board.FindName('Pin').Add_Click({ Set-BoardPinned (!$boardPinned) })
    $board.FindName('Restore').Add_Click({ Hide-Board; Show-ManagerWindow })
    $board.ContextMenu.Items[0].Add_Click({ $boardPager.Move(-1) })
    $board.ContextMenu.Items[1].Add_Click({ $boardPager.Move(1) })
    $board.ContextMenu.Items[3].Add_Click({ Set-BoardLock (!$ui.LockBoard.IsChecked); Save-BoardSettings })
    $board.ContextMenu.Items[4].Add_Click({ Set-BoardPinned (!$boardPinned) })
    $board.ContextMenu.Items[5].Add_Click({ Show-ManagerWindow })
    $board.ContextMenu.Add_Opened({
        $items = $board.ContextMenu.Items
        $items[0].IsEnabled = $boardPager.First -gt 0
        $items[1].IsEnabled = ($boardPager.First+$boardPager.Capacity) -lt $boardCards.Count
        $items[3].IsEnabled = $boardPinned
        $items[4].Header = if ($boardPinned) { '取消置顶' } else { '悬浮置顶' }
    })
    # ButtonBase handles its own press before this bubbling event reaches the window.
    $board.Add_MouseLeftButtonDown({
        param($sender,$e)
        if ($boardPinned -and !$boardPager.Locked -and $e.LeftButton -eq 'Pressed') {
            $e.Handled = $true
            $board.DragMove()
            Save-BoardSettings
        }
    })
    $script:board.Add_Closing({ param($sender,$eventArgs)
        if ($notifyIcon -and $notifyIcon.Visible) {
            $eventArgs.Cancel=$true
            if ($boardPinned) { Set-BoardPinned $false } else { Hide-Board }
        }
    })
    $board.Add_SizeChanged({
        if ($board.IsVisible -and $boardAnchor) { Move-Board $boardAnchor }
        elseif ($board.IsVisible -and $boardPinned) { $boardSaveTimer.Stop(); $boardSaveTimer.Start() }
    })
    $script:boardRows = $null
    $script:hoverTimer = [Windows.Threading.DispatcherTimer]::new()
    $hoverTimer.Interval = [TimeSpan]::FromMilliseconds(100)
    $hoverTimer.Add_Tick({
        try { Watch-BoardHover }
        catch { Hide-Board; Set-Status '无法显示托盘看板，请重新打开管理器。' $true }
    })
    $ui.PinBoard.IsEnabled = $true
}
function Save-BoardSettings {
    if ($boardPinned) { Remember-BoardBounds }
    try {
        $json = @{ Pinned=$boardPinned; Bounds=$boardBounds; Locked=[bool]$ui.LockBoard.IsChecked; Opacity=[int]$ui.OpacitySlider.Value } | ConvertTo-Json -Compress
        Write-AtomicFile $boardFile ([Text.Encoding]::UTF8.GetBytes($json))
    } catch { Set-Status '无法保存看板位置和置顶设置，请检查程序目录写入权限。' $true }
}
function Remember-BoardBounds {
    $script:boardBounds = @{ Left=$board.Left; Top=$board.Top; Width=$board.Width; Height=$board.Height }
}
function Restore-BoardSettings {
    if (![IO.File]::Exists($boardFile)) { return }
    try {
        $prefs = [IO.File]::ReadAllText($boardFile) | ConvertFrom-Json
        $restoringBoard = $true
        if ($prefs.Opacity -ge 30 -and $prefs.Opacity -le 100) { $ui.OpacitySlider.Value = $prefs.Opacity }
        Set-BoardLock ($prefs.Locked -eq $true)
        $script:boardBounds = $prefs.Bounds
        if ($prefs.Pinned -eq $true) { Set-BoardPinned $true -Restore }
    } catch {
        $script:boardBounds = $null
        Set-Status '无法读取看板设置，已使用默认位置。' $true
    }
}
function Show-FloatingBoard {
    $handle = [Windows.Interop.WindowInteropHelper]::new($board).EnsureHandle()
    $scale = [Windows.Interop.HwndSource]::FromHwnd($handle).CompositionTarget.TransformFromDevice
    $point = [Windows.Forms.Cursor]::Position
    if ($boardBounds) {
        $point = [Drawing.Point]::new([int]($boardBounds.Left/$scale.M11),[int]($boardBounds.Top/$scale.M22))
    }
    # Keep the board reachable after a monitor or DPI change.
    $work = [Windows.Forms.Screen]::FromPoint($point).WorkingArea
    $left = $work.Left*$scale.M11
    $top = $work.Top*$scale.M22
    $width = $work.Width*$scale.M11
    $height = $work.Height*$scale.M22
    $board.SizeToContent = 'Manual'
    Set-BoardLock $ui.LockBoard.IsChecked
    $board.ResizeMode = 'CanResize'
    $board.MinWidth = 320
    $board.MinHeight = 4 + $boardStep
    $board.FindName('Viewport').MaxHeight = [double]::PositiveInfinity
    $w = if ($boardBounds) { [double]$boardBounds.Width } else { $hoverWidth }
    Update-Board
    $h = if ($boardBounds) { [double]$boardBounds.Height } else { 4.0 + $boardStep * [math]::Min(5,$displayRows.Count) }
    $board.Width = [Math]::Min($width,$w)
    $board.Height = $boardPager.Snap([int]([Math]::Min($height,$h)/$scale.M22),[int](4/$scale.M22),1/$scale.M22)*$scale.M22
    $x = if ($boardBounds) { [double]$boardBounds.Left } else { $left+$width-$board.Width-20 }
    $y = if ($boardBounds) { [double]$boardBounds.Top } else { $top+20 }
    $board.Left = [Math]::Max($left,[Math]::Min($x,$left+$width-$board.Width))
    $board.Top = [Math]::Max($top,[Math]::Min($y,$top+$height-$board.Height))
    $board.Show()
    $boardPager.Refresh()
}
function Set-BoardPinned([bool]$Enabled,[switch]$Restore) {
    if (!$board -or $Enabled -eq $boardPinned) { return }
    $hoverTimer.Stop()
    $script:boardAnchor = $null
    if ($boardPinned) { Remember-BoardBounds }
    $board.Hide()
    $script:boardPinned = $Enabled
    Set-BoardSurface $false
    if ($Enabled) {
        try { Show-FloatingBoard }
        catch {
            if ($TestOnly) { Write-Warning "$_ $($_.ScriptStackTrace)" }
            Set-BoardPinned $false -Restore
            $script:boardBounds = $null
            Set-Status '无法打开悬浮看板，请重试。' $true
            return
        }
    } else {
        $board.ResizeMode = 'NoResize'
        Set-BoardLock $ui.LockBoard.IsChecked
        $board.FindName('Viewport').MaxHeight = $hoverMaxHeight
        $board.MinWidth = 0
        $board.MinHeight = 0
        $board.Width = $hoverWidth
        $board.Height = [double]::NaN
        $board.SizeToContent = 'Height'
    }
    $ui.PinBoard.IsChecked = $Enabled
    if ($pinItem) { $pinItem.Text = if ($Enabled) { '关闭悬浮看板' } else { '悬浮置顶看板' } }
    $board.FindName('Pin').Content = if ($Enabled) { '取消置顶' } else { '置顶' }
    if (!$Restore) { Save-BoardSettings }
}
# Compact meters use the same cached data and time as the main window.
function Update-Board {
    $list = $board.FindName('Cards')
    if (![object]::ReferenceEquals($boardRows,$displayRows)) {
        $list.Children.Clear()
        $script:boardCards = @(foreach ($r in $displayRows) {
            $current = $r.Key -eq $live.Key
            $label = $r.Who.Email
            if ($label -match '^(.{1,3})[^@]*@(.{1,3})') { $label = $Matches[1] + '***@' + $Matches[2] + '…' }
            else { $label = '账号' }
            if ($r.Who.External) { $label = $r.Who.Label }
            $graphs = [Windows.Controls.StackPanel]::new()
            $a = New-Meter -Compact
            $b = New-Meter -Compact
            Add-MeterPair $graphs $a $b
            $model = [pscustomobject]@{
                Label=$label; Detail=$r.Key.Substring(0,6)
                Stripe=$(if ($current) { '#FFDF18' } else { '#818A88' })
                Note=$r.Note; Plan=$r.Plan; More=$r.More
                Origin=$r.Source; Stamp=$r.Stamp
                Summary=$r.Summary; SummaryTitle=$r.SummaryTitle; Balance=$r.Balance
                A=$a; B=$b; Graphs=$graphs; Empty=$r.Empty
            }
            $line = $board.Resources['Line'].LoadContent()
            $line.DataContext = $model
            $line.FindName('More').Tag=$r.Key
            $line.FindName('More').Add_Click({ param($sender,$e) Show-QuotaDetails $sender })
            $button = $line.FindName('Action')
            if ($current) {
                $line.FindName('Active').Visibility = 'Visible'
                $button.Visibility = 'Collapsed'
            } else {
                $button.Tag = $r.Key
                $button.Add_Click({ param($sender,$e) Start-BoardSwitch $sender })
            }
            [void]$list.Children.Add($line)
            $model
        })
        $boardPager.Refresh()
        $script:boardRows = $displayRows
        $board.FindName('Blank').Visibility = if ($boardCards.Count) { 'Collapsed' } else { 'Visible' }
    }
    $list.IsEnabled = !$pending -and !$importJob -and $window.Content.IsEnabled -and $window.IsEnabled
    for ($i=0; $i -lt $displayRows.Count; $i++) {
        $card = $boardCards[$i]
        $row = $displayRows[$i]
        Update-MeterPair $card.A $card.B $row.Limits $row.MeterTime
    }
}
function Get-BoardPosition($Icon,$Work,[double]$Width,[double]$Height,[double]$ScaleX,[double]$ScaleY) {
    # All screen coordinates are pixels. Convert to WPF units once, including negative monitor origins.
    $x = ($Icon.Left + $Icon.Width / 2.0) * $ScaleX - $Width / 2.0
    $y = $Icon.Top * $ScaleY - $Height - 8
    if ($y -lt $Work.Top * $ScaleY + 4) { $y = $Icon.Bottom * $ScaleY + 8 }
    [Windows.Point]::new(
        [Math]::Max($Work.Left*$ScaleX+4,[Math]::Min($x,$Work.Right*$ScaleX-$Width-4)),
        [Math]::Max($Work.Top*$ScaleY+4,[Math]::Min($y,$Work.Bottom*$ScaleY-$Height-4))
    )
}
function Move-Board($Icon) {
    $work = [Windows.Forms.Screen]::FromRectangle($Icon).WorkingArea
    $handle = [Windows.Interop.WindowInteropHelper]::new($board).EnsureHandle()
    $transform = [Windows.Interop.HwndSource]::FromHwnd($handle).CompositionTarget.TransformFromDevice
    $board.Width = [Math]::Min($hoverWidth,$work.Width*$transform.M11-8)
    $limit = [Math]::Min($hoverMaxHeight,$work.Height*$transform.M22-120)
    $board.FindName('Viewport').MaxHeight = $boardStep * [Math]::Max(1.0,[Math]::Floor($limit/$boardStep))
    $boardPager.Refresh()
    $board.Content.Measure([Windows.Size]::new($board.Width,[double]::PositiveInfinity))
    $height = $board.Content.DesiredSize.Height
    $position = Get-BoardPosition $Icon $work $board.Width $height $transform.M11 $transform.M22
    $board.Left = $position.X
    $board.Top = $position.Y
}
function Show-Board($Point) {
    if ($boardPinned) { return }
    Update-Board
    $rect = [Drawing.Rectangle]::Empty
    if ('ManagerShell' -as [type]) { $rect = [ManagerShell]::IconBounds($notifyIcon) }
    # Explorer may provide the overflow arrow instead of the icon while its flyout is open.
    if ($rect.IsEmpty -or ![Drawing.Rectangle]::Inflate($rect,12,12).Contains($Point)) {
        $rect = [Drawing.Rectangle]::new($Point.X-8,$Point.Y-8,16,16)
    }
    $script:boardAnchor = $rect
    Move-Board $rect
    $board.Show()
}
function Hide-Board {
    if ($boardPinned) { return }
    if ($hoverTimer) { $hoverTimer.Stop() }
    if ($board -and $board.IsVisible) { $board.Hide() }
}
function Start-BoardHover {
    if ($boardPinned -or $trayMenu.Visible -or $pending -or $importJob) { return }
    $script:anchor = [Windows.Forms.Cursor]::Position
    if (!$hoverTimer.IsEnabled) {
        $script:hoverStart = [DateTime]::UtcNow
        $script:lastInside = $hoverStart
        $hoverTimer.Start()
    }
}
function Watch-BoardHover {
    if ($boardPinned) { $hoverTimer.Stop(); return }
    $now = [DateTime]::UtcNow
    $point = [Windows.Forms.Cursor]::Position
    $near = [Math]::Abs($point.X-$anchor.X) -le 10 -and [Math]::Abs($point.Y-$anchor.Y) -le 10
    if ($board.ContextMenu.IsOpen) { $script:lastInside = $now; return }
    if ($pending -or $importJob -or $trayMenu.Visible) { Hide-Board; return }
    if ($near -or $board.IsMouseOver -or $board.IsMouseCaptureWithin) { $script:lastInside = $now }
    if (!$board.IsVisible) {
        if (!$near) { Hide-Board; return }
        if (($now-$hoverStart).TotalMilliseconds -ge 300) { Show-Board $point }
    } elseif (($now-$lastInside).TotalMilliseconds -ge 450) { Hide-Board }
}
