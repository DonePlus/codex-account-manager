param([switch]$TestOnly,[string]$PortableRoot)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
. "$PSScriptRoot\account-core.ps1"
if ($PortableRoot) {
    $script:vault = Join-Path $PortableRoot 'data\accounts'
    $script:cacheDir = Join-Path $PortableRoot 'data\limits'
}
. "$PSScriptRoot\quota.ps1"
. "$PSScriptRoot\tray.ps1"
. "$PSScriptRoot\bulk.ps1"
. "$PSScriptRoot\board.ps1"
. "$PSScriptRoot\local-model.ps1"
. "$PSScriptRoot\deployment.ps1"
. "$PSScriptRoot\transfer.ps1"
. "$PSScriptRoot\transfer-ui.ps1"

function Set-Status($Text,[bool]$Bad=$false) {
    $ui.Status.Text = $Text
    $ui.Status.Foreground = if ($Bad) { '#AD3323' } else { '#161A1C' }
}
function Get-Message($Failure) {
    if ($Failure.Exception -is [Management.Automation.RuntimeException] -and $Failure.FullyQualifiedErrorId -eq $Failure.Exception.Message) { return $Failure.Exception.Message }
    return '操作未完成，请检查文件权限、备份完整性和客户端状态。'
}
function New-Meter([switch]$Compact) {
    $panel = if ($Compact) { $board.Resources['CompactMeter'].LoadContent() } else { [Windows.Markup.XamlReader]::Parse($meterTemplate) }
    $m = @{ Panel=$panel; Compact=[bool]$Compact }
    foreach ($part in 'Period','Value','Low','Fill','Countdown','DayPart','Caption','Track','TimeLeft','Ticks','Unit','CursorMark','StartTime','EndTime') {
        $m[$part] = $panel.FindName($part)
    }
    for ($i=0; $i -lt $m.Fill.Columns; $i++) {
        $cell = [Windows.Controls.Border]::new()
        $cell.Margin = '1,0'
        [void]$m.Fill.Children.Add($cell)
    }
    return $m
}
function Add-MeterPair($HostPanel,$A,$B) {
    $grid = [Windows.Controls.Grid]::new()
    $grid.Width = if ($A.Compact) { 332 } else { 624 }
    $line = [Windows.Controls.Border]::new()
    $line.Width=1
    $line.Margin='0,4'
    $line.Background='#DCE1E0'
    $A.Divider=$line
    [void]$grid.Children.Add($line)
    foreach ($meter in $A,$B) {
        if (!$meter.Compact) { $meter.Panel.Margin='28,0' }
        [void]$grid.Children.Add($meter.Panel)
    }
    [void]$HostPanel.Children.Add($grid)
}
function Set-MeterStyle($M,$Minutes) {
    if ($M.Minutes -eq $Minutes) { return }
    $M.Minutes=$Minutes
    $weekly=$Minutes -eq 10080
    $M.Ink=if ($weekly) { '#687270' } else { '#161A1C' }
    $M.Accent=if ($weekly) { '#FFEB85' } else { '#FFDF18' }
    $M.TimerColor=if ($weekly) { '#828B89' } else { '#161A1C' }
    foreach ($part in $M.Period,$M.Countdown,$M.DayPart,$M.Caption) { $part.Foreground=$M.Ink }
    if (!$M.Compact) {
        $M.Unit.Text=if ($weekly) {'每格 1 天'} elseif ($Minutes -eq 300) {'每格 1 小时'} else {'恢复时间'}
        foreach ($label in $M.StartTime.Parent,$M.EndTime.Parent) {
            foreach ($child in $label.Children) { $child.Foreground=if ($weekly) {'#687270'} else {'#555F63'} }
        }
    }
    $slots=if ($weekly) {7} elseif ($Minutes -eq 300) {5} else {4}
    $top=if ($M.Compact) {4} else {5}
    $bottom=$top+$M.TimeLeft.Height
    $lines=for ($i=1;$i -lt $slots;$i++) {
        $pos=($M.Track.Width*$i/$slots).ToString('0.##',[Globalization.CultureInfo]::InvariantCulture)
        "M$pos $top V$bottom"
    }
    $M.Ticks.Data=[Windows.Media.Geometry]::Parse(($lines -join ' '))
}
function Set-Countdown($M,[TimeSpan]$Span) {
    $M.DayPart.Text = if ($Span.Days) { "$($Span.Days) 天" } else { '' }
    $M.Countdown.Text = '{0:00}:{1:00}:{2:00}' -f $Span.Hours,$Span.Minutes,$Span.Seconds
}
function Update-Meter($M,$Bucket,[long]$Now) {
    if ($null -eq $Bucket.usedPercent) { $M.Panel.Visibility='Collapsed'; return }
    $M.Panel.Visibility = 'Visible'
    $minutes = [int]$Bucket.windowDurationMins
    $M.Period.Text = if ($minutes -le 0) { '额度' } elseif ($minutes % 1440 -eq 0) { "$($minutes/1440)天额度" } elseif ($minutes % 60 -eq 0) { "$($minutes/60)小时额度" } else { "${minutes}分钟额度" }
    Set-MeterStyle $M $minutes
    $remaining = [Math]::Min(100.0,[Math]::Max(0.0,100.0-[double]$Bucket.usedPercent))
    $unused = $remaining -eq 100
    $end = if ($unused) { 0L } else { [long]$Bucket.resetsAt }
    $seconds = $end - $Now
    $expired = $end -gt 0 -and $seconds -le 0
    $color = if ($expired) { '#555F63' } elseif ($remaining -lt 10) { '#AD3323' } else { $M.Ink }
    $M.Low.Text = if ($expired) { '待更新' } elseif ($remaining -lt 10) { '额度不足' } else { '' }
    $M.Low.Foreground = $color
    $M.Value.Foreground = $color
    $M.Value.Text = if ($expired) { '—' } else { "$remaining%" }
    $color = $M.Accent
    $count = $M.Fill.Columns
    $filled = if ($expired) { 0 } else { [Math]::Floor($remaining * $count / 100) }
    if ($M.Filled -ne $filled -or $M.CellColor -ne $color) {
        for ($i=0; $i -lt $count; $i++) {
            $M.Fill.Children[$i].Background = if ($i -lt $filled) { $color } else { '#E3E7E6' }
        }
        $M.Filled = $filled
        $M.CellColor = $color
    }
    $M.Track.Visibility = 'Hidden'
    $M.StartTime.Text = '—'
    $M.EndTime.Text = '—'
    $M.DayPart.Text = ''
    $M.Countdown.Text = ''
    $M.Caption.Text = '距恢复'
    $M.Panel.ToolTip = $null
    # Only a confirmed unused window has a known full countdown.
    if ($unused -or $expired) {
        $M.Panel.ToolTip = if ($expired) { '上一周期已结束，额度待更新' } else { '未使用，恢复计时尚未开始' }
        $M.Track.Visibility = 'Visible'
        $M.Caption.Text = '未开始'
        $M.TimeLeft.Width = $M.Track.Width
        $M.TimeLeft.Fill = '#ABB3B1'
        [Windows.Controls.Canvas]::SetLeft($M.TimeLeft,0)
        $M.CursorMark.Visibility = 'Visible'
        $M.CursorMark.Stroke = '#828B89'
        $M.CursorMark.StrokeThickness = if ($M.Compact) { 1.5 } else { 2 }
        [Windows.Controls.Canvas]::SetLeft($M.CursorMark,-8)
        if ($expired) {
            $M.Countdown.Text = '—'
        } elseif ($minutes -gt 0) {
            Set-Countdown $M ([TimeSpan]::FromMinutes($minutes))
        }
    } elseif ($end -le 0) {
        $M.Caption.Text = '恢复时间未知'
    } else {
        $finish = [DateTimeOffset]::FromUnixTimeSeconds($end).ToLocalTime()
        $M.EndTime.Text = $finish.ToString('MM/dd HH:mm')
        $M.Panel.ToolTip = '恢复时间  ' + $finish.ToString('yyyy-MM-dd HH:mm:ss zzz')
        Set-Countdown $M ([TimeSpan]::FromSeconds($seconds))
        if ($minutes -gt 0) {
            # Epoch seconds keep the cursor accurate across daylight-saving changes.
            $duration = 60.0 * $minutes
            $start = [DateTimeOffset]::FromUnixTimeSeconds($end - $duration).ToLocalTime()
            $M.StartTime.Text = $start.ToString('MM/dd HH:mm')
            $M.Panel.ToolTip = $start.ToString('yyyy-MM-dd HH:mm:ss zzz') + '  →  ' + $finish.ToString('yyyy-MM-dd HH:mm:ss zzz')
            $M.Track.Visibility = 'Visible'
            $x = $M.Track.Width * [Math]::Max(0.0,1.0-$seconds/$duration)
            $M.TimeLeft.Width = $M.Track.Width-$x
            $M.TimeLeft.Fill = $M.TimerColor
            [Windows.Controls.Canvas]::SetLeft($M.TimeLeft,$x)
            $M.CursorMark.Stroke = $M.Ink
            $M.CursorMark.StrokeThickness = if ($M.Compact) { 1.5 } else { 2 }
            $M.CursorMark.Visibility = if ($seconds -gt $duration) { 'Hidden' } else { 'Visible' }
            [Windows.Controls.Canvas]::SetLeft($M.CursorMark,$x-8)
        }
    }
    $summary = "$($M.Period.Text) 剩余 $($M.Value.Text) $($M.Low.Text) $($M.Caption.Text) $($M.DayPart.Text) $($M.Countdown.Text) $($M.EndTime.Text)"
    if ($unused) { $summary += ' 未使用' }
    if ($M.Compact) {
        $M.Period.Text = $M.Period.Text -replace '(?<=.)额度$',''
    }
    [Windows.Automation.AutomationProperties]::SetName($M.Panel,$summary)
}
function Update-MeterPair($Primary,$Secondary,$Data,[long]$Now) {
    Update-Meter $Primary $Data.primary $Now
    Update-Meter $Secondary $Data.secondary $Now
    $both = $Primary.Panel.Visibility -eq 'Visible' -and $Secondary.Panel.Visibility -eq 'Visible'
    $Primary.Panel.HorizontalAlignment = if ($both) {'Left'} else {'Center'}
    $Secondary.Panel.HorizontalAlignment = if ($both) {'Right'} else {'Center'}
    $Primary.Divider.Visibility = if ($both) { 'Visible' } else { 'Hidden' }
}
function Show-QuotaDetails($Button) {
    $data=(Get-Limits $Button.Tag).Data
    $menu=[Windows.Controls.ContextMenu]::new()
    $menu.PlacementTarget=$Button
    $menu.Placement='Bottom'
    foreach ($group in @($data)+@($data.extra)) {
        if (!$group) { continue }
        $text=@()
        $balance=Get-CreditLabel $group.credits
        if ($balance) { $text+="可用积分  $balance" }
        if ($group -ne $data) {
            foreach ($slot in 'primary','secondary') {
                $b=$group.$slot
                if ($null -eq $b.usedPercent) { continue }
                $meter=New-Meter
                Update-Meter $meter $b ([DateTimeOffset]::Now.ToUnixTimeSeconds())
                $text+="$($meter.Period.Text)  $($meter.Value.Text)    $($meter.Caption.Text) $($meter.DayPart.Text) $($meter.Countdown.Text)"
            }
        }
        if (!$text.Count) { continue }
        $title=if ($group.limitId) { $group.limitId } else { 'Codex' }
        if ($group.recordedAt) { $title+='  ·  '+[DateTimeOffset]::FromUnixTimeSeconds($group.recordedAt).LocalDateTime.ToString('MM/dd HH:mm') }
        $entry=[Windows.Controls.MenuItem]::new()
        $entry.Header=$title+[Environment]::NewLine+($text -join [Environment]::NewLine)
        [void]$menu.Items.Add($entry)
    }
    if ($menu.Items.Count) { $menu.IsOpen=$true }
}
function Update-PlanSummary($Item,$Record) {
    $data=$Record.Data
    $plan=Get-PlanLabel $data.planType
    if (!$plan) { $plan=Get-PlanLabel $Item.Who.PlanType }
    $Item.Plan.Text=$plan
    $Item.Plan.ToolTip=$plan
    $Item.Plan.Visibility=if ($plan) {'Visible'} else {'Collapsed'}
    $hasWindows=$null -ne $data.primary.usedPercent -or $null -ne $data.secondary.usedPercent
    $balance=Get-CreditLabel $data.credits
    $count=$data.extra.Count
    $Item.More.Content=if ($count) { "另 $count 项  ›" } elseif ($balance -and $hasWindows) { "$balance 积分" } else { '' }
    $Item.More.Visibility=if ($Item.More.Content) {'Visible'} else {'Collapsed'}
    $Item.More.ToolTip='查看积分和其他额度'
    $Item.Empty.Visibility=if ($hasWindows) {'Collapsed'} else {'Visible'}
    $Item.Summary.Visibility=$Item.Empty.Visibility
    $Item.SummaryTitle.Text=if ($balance) { '可用积分' } elseif ($count) { '其他额度' } else { '暂无额度数据' }
    $Item.Balance.Text=if ($balance) { $balance } else { '--' }
    $Item.Empty.Text=if ($balance) { '未提供恢复周期' }
        elseif ($count) { '点击「另 '+$count+' 项」查看其他额度' }
        elseif ($Item.Failure) { '本次查询失败，暂无历史额度' }
        elseif ($Item.Phase) { '正在获取额度…' }
        elseif ($Record) { '暂无额度数据，未返回额度或积分' }
        else { '暂无额度记录，请刷新' }
}
function Update-Countdown {
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    foreach ($item in $displayRows) {
        $rec = Get-Limits $item.Key
        $item.Note.Text = if ($item.Failure) { $item.Failure } else { $item.Phase }
        $item.Note.Visibility = if ($item.Phase) { 'Visible' } else { 'Collapsed' }
        $item.Note.Foreground = if ($item.Failure) { '#AD3323' } else { '#555F63' }
        $item.Limits = $rec.Data
        $item.MeterTime = $now
        Update-MeterPair $item.Primary $item.Secondary $item.Limits $now
        Update-PlanSummary $item $rec
        if ($item.Who.External) {
            $item.SummaryTitle.Text = '自定义部署'
            $item.Empty.Text = '不使用 ChatGPT 额度'
        }
        $item.Source.Text=''
        if (!$rec) {
            $item.Stamp.Text = ''
        } else {
            $source=$rec.Source
            if (!$source -or ($item.Failure -and !$rec.Local) -or ($source -eq '本机实时' -and ($item.Key -ne $live.Key -or $now-$rec.Time -gt 30))) {
                $source='本机缓存'
            }
            $item.Source.Text=$source
            $prefix = if ($item.Failure -and !$rec.Local) { '本机缓存 · 上次查询  ' } else { "$source  " }
            $item.Stamp.Text = $prefix + [DateTimeOffset]::FromUnixTimeSeconds($rec.Time).LocalDateTime.ToString('MM/dd HH:mm:ss')
        }
    }
}
function Add-AccountRow($Account,[bool]$Saved,$Date) {
    $active = $Account.Key -eq $live.Key
    $row = [Windows.Markup.XamlReader]::Parse($rowTemplate)
    $row.FindName('Label').Text = $Account.Label
    $row.FindName('Label').ToolTip = $Account.Label
    $detail = if ($Saved) { '备份于 ' + $Date.ToString('MM/dd HH:mm') } else { '尚未备份' }
    $row.FindName('Detail').Text = $detail + '   ·   ' + $Account.Key.Substring(0,6)
    if ($Account.Deployment) {
        $description = $Account.Deployment
        if ($Account.External) { $description = $description.Substring($Account.Label.Length) -replace '^ · ','' }
        if ($description) { $row.FindName('Detail').Text += "`n" + $description }
        $row.FindName('Detail').ToolTip = $Account.Deployment
    }
    $button = $row.FindName('Action')
    if ($active) {
        $row.BorderBrush = '#161A1C'
        $row.FindName('Stripe').Background = '#FFDF18'
        $row.FindName('Cut').Visibility = 'Visible'
        $button.Visibility = 'Collapsed'
        $row.FindName('Active').Visibility = 'Visible'
    } else {
        $button.Tag = $Account.Key
        $button.Add_Click({ param($sender,$eventArgs) Start-Switch $sender.Tag })
    }
    $primary = New-Meter
    $secondary = New-Meter
    $graphs = $row.FindName('Graphs')
    Add-MeterPair $graphs $primary $secondary
    $more=$row.FindName('More')
    $more.Tag=$Account.Key
    $more.Add_Click({ param($sender,$e) Show-QuotaDetails $sender })
    $script:displayRows += @{ Key=$Account.Key; Who=$Account; Phase=''; Failure=''; Note=$row.FindName('Note'); Primary=$primary; Secondary=$secondary; Empty=$row.FindName('Empty'); Stamp=$row.FindName('Stamp') }
    $displayRows[-1].Plan=$row.FindName('Plan')
    $displayRows[-1].More=$more
    $displayRows[-1].Source=[Windows.Controls.TextBlock]::new()
    foreach ($part in 'Summary','SummaryTitle','Balance') { $displayRows[-1][$part]=$row.FindName($part) }
    [void]$ui.Rows.Children.Add($row)
}
function Show-Accounts {
    $ui.Rows.Children.Clear()
    $script:displayRows = @()
    $script:live = Get-CurrentDeployment
    $ui.Backup.IsEnabled = [bool]$live
    $ui.Current.Text = if ($live.External) { '当前服务   ' + $live.Label }
        elseif ($live) { '当前账号   ' + $live.Label } else { '没有检测到当前登录账号' }
    $files = @(Get-ChildItem -LiteralPath $vault -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    $bad = 0
    # Migrate the current visual order once. Subsequent writes to backups and
    # changes to the active login must not move an account to another row.
    $orderPath = Join-Path ([IO.Path]::GetDirectoryName($cacheDir)) 'account-order.json'
    if ($script:orderFile -ne $orderPath) {
        $script:orderFile = $orderPath
        $script:accountOrder = @()
        if ([IO.File]::Exists($orderPath)) {
            try {
                $savedOrder = [IO.File]::ReadAllText($orderPath) | ConvertFrom-Json
                $script:accountOrder = @($savedOrder | Where-Object { $_ -match '^[0-9a-f]{64}$' })
            }
            catch { $script:accountOrder = @() }
        }
    }
    $byKey = [ordered]@{}
    if ($live) { $byKey[$live.Key] = $null }
    foreach ($f in $files) { $byKey[$f.BaseName] = $f }
    $profiles = @(Get-ChildItem -LiteralPath (Join-Path $vault 'deployments') -Filter '*.dpapi' -File -ErrorAction SilentlyContinue)
    $covered = @{}
    $legacy = @{}
    foreach ($f in $profiles) {
        try {
            $record = Read-Deployment $f.BaseName
            $info = $record.Info
            if ($info.AccountKey) {
                if ($record.Data.Legacy) { $legacy[$info.AccountKey] = $true }
                if (!$info.External -or !$covered.ContainsKey($info.AccountKey)) { $covered[$info.AccountKey] = !$info.External }
            }
            $byKey[$f.BaseName] = $f
        } catch { $bad++ }
    }
    foreach ($id in $covered.Keys) {
        if ($id -ne $live.Key -and $byKey[$id].Extension -eq '.json' -and ($covered[$id] -or !$legacy[$id])) { $byKey.Remove($id) }
    }
    $keys = @($accountOrder + @($byKey.Keys) | Select-Object -Unique)
    foreach ($key in $keys) {
        if (!$byKey.Contains($key)) { continue }
        $f = $byKey[$key]
        if ($key -eq $live.Key) { $a = $live }
        else {
            try { $a = Get-SavedDeployment $key }
            catch { $bad++; continue }
        }
        Add-AccountRow $a ([bool]$f) $f.LastWriteTime
    }
    $newOrder = @($displayRows | ForEach-Object { $_.Key })
    $orderError = $false
    if (($newOrder -join ',') -ne ($accountOrder -join ',')) {
        $script:accountOrder = $newOrder
        try {
            $json = ConvertTo-Json -InputObject $newOrder -Compress
            Write-AtomicFile $orderPath ([Text.Encoding]::UTF8.GetBytes($json))
        } catch { $orderError = $true }
    }
    if (!$displayRows.Count) {
        $empty = [Windows.Controls.TextBlock]::new()
        $empty.Text = '请先在 Codex 登录一个账号，或导入已有的 .cxpack 备份。'
        $empty.Margin = '20,40'
        $empty.HorizontalAlignment = 'Center'
        [void]$ui.Rows.Children.Add($empty)
    }
    $mainPager.Refresh()
    Update-Countdown
    Set-Status "已保存 $(@($byKey.Values | Where-Object { $_ }).Count) 条配置"
    if ($orderError) { Set-Status '无法保存账号排序，请检查目录写入权限。' $true }
    if ($bad) { Set-Status "有 $bad 个备份无法读取，请检查备份文件。" $true }
}
function Invoke-Backup {
    try {
        $added = Save-Deployment
        Refresh-Accounts
        $verb = if ($added) { '新增' } else { '更新' }
        if ($live.AccountKey) { Sync-AfterChange "已${verb}账号和部署。完整部署仅保存在本机。" }
        else { Set-Status "已${verb}本机部署配置，不含登录凭据。" }
    } catch { Set-Status (Get-Message $_) $true }
}
function Set-NextRefresh {
    $script:nextCheck = if ($autoRefresh) { [DateTime]::UtcNow.AddMinutes($refreshMinutes) } else { [DateTime]::MaxValue }
}
function Update-RefreshControls {
    $ui.AutoRefresh.IsChecked = $autoRefresh
    $ui.Interval.Text = "每 $refreshMinutes 分钟"
    $hint = if ($autoRefresh) { "每 $refreshMinutes 分钟刷新额度，恢复计时每秒更新。" } else { '自动刷新已关闭，可手动刷新。' }
    $ui.RefreshHint.Text = $hint + '切换会关闭客户端，请先保存工作并等待任务结束。'
}
function Initialize-RefreshSettings {
    $script:refreshFile = Join-Path ([IO.Path]::GetDirectoryName($cacheDir)) 'refresh.json'
    $script:autoRefresh = $true
    $script:refreshMinutes = 5
    if ([IO.File]::Exists($refreshFile)) {
        try {
            $prefs = [IO.File]::ReadAllText($refreshFile) | ConvertFrom-Json
            if ($prefs.Enabled -isnot [bool] -or $prefs.Minutes -notmatch '^[0-9]{1,4}$' -or
                [int]$prefs.Minutes -lt 1 -or [int]$prefs.Minutes -gt 1440) { throw '无效的刷新设置' }
            $script:autoRefresh = $prefs.Enabled
            $script:refreshMinutes = [int]$prefs.Minutes
        } catch {
            # Avoid starting background queries if the saved preference is unreadable.
            $script:autoRefresh = $false
        }
    }
    Update-RefreshControls
}
function Set-RefreshSettings([bool]$Enabled,[int]$Minutes) {
    $changed = $Enabled -ne $autoRefresh
    if (!$changed -and $Minutes -eq $refreshMinutes) { return }
    $script:autoRefresh = $Enabled
    $script:refreshMinutes = $Minutes
    Update-RefreshControls
    Set-NextRefresh
    if ($changed -and (!$batch -or !$batch.Manual)) { Refresh-Accounts }
    try {
        $json = @{ Enabled=$Enabled; Minutes=$Minutes } | ConvertTo-Json -Compress
        Write-AtomicFile $refreshFile ([Text.Encoding]::UTF8.GetBytes($json))
    } catch { Set-Status '刷新设置已生效，但无法保存。请检查程序目录写入权限。' $true }
}
function Submit-RefreshInterval {
    if ($ui.Interval.Text -match '^\s*(?:每\s*)?([0-9]{1,4})\s*(?:分钟)?\s*$' -and
        [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le 1440) {
        Set-RefreshSettings $autoRefresh ([int]$Matches[1])
    } else { Set-Status '请输入 1 至 1440 之间的整数分钟，已保留原刷新间隔。' $true }
    $ui.Interval.Text = "每 $refreshMinutes 分钟"
}
function Start-NextQuery {
    while ($batch.Next -lt $displayRows.Count -and $displayRows[$batch.Next].Who.External) {
        $displayRows[$batch.Next].Phase = ''
        $batch.Next++
    }
    if ($batch.Next -ge $displayRows.Count) {
        Set-NextRefresh
        $ui.Monitor.Text = if (!$displayRows.Count) { '等待登录或导入备份' }
            elseif ($batch.Failed) { "已更新 $($batch.OK) 个账号，$($batch.Failed) 个失败。可在对应行查看原因。" }
            elseif (!$batch.OK) { '当前部署不使用 ChatGPT 额度' }
            elseif ($batch.OK -eq $displayRows.Count) { "已更新全部 $($batch.OK) 个账号" }
            else { "已更新 $($batch.OK) 个 ChatGPT 账号" }
        $script:batch = $null
        return
    }
    $item = $displayRows[$batch.Next]
    $batch.Next++
    $ui.Monitor.Text = "正在刷新额度   $($batch.Next) / $($displayRows.Count)"
    $item.Phase = '正在查询'
    $who = if ($item.Who.Account) { $item.Who.Account } else { $item.Who }
    Start-LimitRequest $who ($item.Key -ne $live.Key)
}
function Request-Limits([switch]$Manual) {
    if ($rpc) { Stop-LimitRequest }
    $script:nextCheck = [DateTime]::MaxValue
    $script:batch = @{ Next=0; OK=0; Failed=0; Manual=[bool]$Manual }
    foreach ($item in $displayRows) { $item.Phase = '等待查询'; $item.Failure = '' }
    Update-Batch
}
function Update-Batch {
    if (!$batch) { return }
    if ($rpc) {
        $item = $displayRows[$batch.Next-1]
        try {
            $limits = Receive-LimitResult
            if (!$limits) { return }
            if ($rpc.Who.Key -notin @($item.Key,$item.Who.AccountKey)) { throw '账号已变化，请刷新。' }
            Save-Limits $item.Key $limits
            $batch.OK++
            $item.Phase = ''
        } catch {
            $item.Failure = Get-Message $_
            $item.Phase = '刷新失败'
            $batch.Failed++
        } finally {
            if ($item.Phase -ne '正在查询') { Stop-LimitRequest }
        }
    }
    while (!$rpc) {
        try { Start-NextQuery; break }
        catch {
            $item = $displayRows[$batch.Next-1]
            $item.Failure = Get-Message $_
            $item.Phase = '刷新失败'
            $batch.Failed++
            Stop-LimitRequest
        }
    }
    Update-Countdown
}
function Refresh-Accounts([switch]$Manual) {
    try {
        $script:batch = $null
        Stop-LimitRequest
        Show-Accounts
        if ($watchKey -ne $live.Key -or !$sessionWatch) {
            Start-SessionWatch
            Update-LocalLimits
            Update-Countdown
        }
        if ($Manual -or $autoRefresh) { Request-Limits -Manual:$Manual }
        else {
            $script:nextCheck = [DateTime]::MaxValue
            $ui.Monitor.Text = '自动刷新已关闭，当前账号读取本机记录，其他账号显示缓存。'
        }
    } catch {
        Set-NextRefresh
        $script:live = $null
        $ui.Backup.IsEnabled = $false
        $ui.Current.Text = '当前账号不可用'
        $ui.Monitor.Text = '额度查询暂停'
        Set-Status (Get-Message $_) $true
    }
}
function Confirm-DesktopExit {
    $owner = $window
    if ($pending.FromBoard) {
        if ($boardPinned -and $board.IsVisible) { $owner = $board }
        else { Show-ManagerWindow }
    }
    $answer = [Windows.MessageBox]::Show($owner,
        'Codex 仍在后台运行。强制退出桌面端可能中断任务或丢失未保存的内容。是否强制退出并继续切换？',
        '切换账号','YesNo','Warning','No')
    return $answer -eq 'Yes'
}
function Start-Switch($Key,[switch]$FromBoard,[switch]$Restore) {
    if ($pending -or $importJob -or !$window.Content.IsEnabled -or !$window.IsEnabled -or (!$Restore -and $Key -eq $live.Key)) { return }
    $script:pending = @{ Key=$Key; FromBoard=[bool]$FromBoard; Stage='prepare' }
    try {
        [void](Get-SavedDeployment $Key)
        if ((Get-CurrentDeployment).Key -ne $live.Key) { throw '当前账号或部署已变化，请刷新。' }
        if (!$desktopPath) { throw '无法定位桌面客户端。' }
        $window.Content.IsEnabled = $false
        $script:batch = $null
        Stop-LimitRequest
        $now = [DateTime]::UtcNow
        $script:pending = @{ Key=$Key; FromBoard=[bool]$FromBoard; Stage='close'; Until=$now.AddSeconds(20); CheckTray=$now.AddSeconds(4); Desktop=@() }
        Set-Status '正在等待 Codex 正常退出…'
        foreach ($process in @(Get-DesktopProcesses)) {
            if ($process.Path -ne $desktopPath) { continue }
            # Keep the original process handle across the confirmation dialog.
            try { [void]$process.Handle } catch { if ($process.HasExited) { continue }; throw }
            $pending.Desktop += $process
        }
        foreach ($process in $pending.Desktop) {
            if (!$process.HasExited -and $process.MainWindowHandle -ne 0) { [void]$process.CloseMainWindow() }
        }
    } catch { Complete-Switch (Get-Message $_) $true }
}
function Complete-Switch($Message,$Bad) {
    $fromBoard = $pending.FromBoard
    $script:pending = $null
    $window.Content.IsEnabled = $true
    Refresh-Accounts
    if (!$Bad -and (Test-TransferReady)) { Sync-AfterChange $Message }
    else { Set-Status $Message $Bad }
    if ($fromBoard -and $Bad) { Show-ManagerWindow }
    if ($board -and $board.IsVisible) { Update-Board }
}
function Step-Switch {
    try {
        # The modal confirmation runs a nested WPF dispatcher loop.
        if ($pending.Stage -eq 'confirm') { return }
        $running = @(Get-DesktopProcesses)
        if ($pending.Stage -eq 'close') {
            if ($running.Count) {
                if ($pending.CheckTray -and [DateTime]::UtcNow -ge $pending.CheckTray) {
                    $pending.CheckTray = $null
                    $targets = @($pending.Desktop | Where-Object { $_.Id -in $running.Id -and !$_.HasExited })
                    if ($targets.Count) {
                        $pending.Stage = 'confirm'
                        if (!(Confirm-DesktopExit)) { throw '已取消切换，未更改账号。' }
                        Stop-DesktopInstances $targets
                        $pending.Stage = 'close'
                        $pending.Until = [DateTime]::UtcNow.AddSeconds(16)
                        Set-Status '正在等待 Codex 后台进程退出…'
                        return
                    }
                }
                if ([DateTime]::UtcNow -gt $pending.Until) { throw 'Codex 仍在运行，未更改账号。请检查托盘和命令行进程。' }
                return
            }
            $pending.Txn = Install-Deployment $live $pending.Key
            $pending.Stage = 'open'
            $pending.Until = [DateTime]::UtcNow.AddSeconds(35)
            Set-Status '正在启动 Codex 并检查账号…'
            Open-Desktop
            return
        }
        $visible = $running | Where-Object { $_.Path -eq $desktopPath -and $_.MainWindowHandle -ne 0 }
        if ($visible) {
            if ((Get-CurrentDeployment).Key -ne $pending.Txn.ExpectedKey) { throw '客户端已打开，账号或部署与预期不符，请检查登录状态。' }
            Complete-Switch '已切换本地账号并打开客户端。' $false
        } elseif ([DateTime]::UtcNow -gt $pending.Until) { throw '没有检测到客户端窗口，请检查客户端。' }
    } catch {
        $reason = Get-Message $_
        if ($pending.Txn) {
            try {
                if (@(Get-DesktopProcesses).Count) { $reason += ' 客户端仍在运行，未回写旧账号。' }
                else {
                    Undo-Deployment $pending.Txn
                    $reason += ' 已还原切换前的账号和部署。'
                }
            } catch { $reason += ' 未能回滚，请检查当前账号。' }
        }
        Complete-Switch $reason $true
    }
}
function Update-Manager {
    if ($importJob) { Complete-AccountMerge; return }
    if ($pending) { Step-Switch; return }
    Receive-SessionChanges
    if ($batch) { Update-Batch }
    elseif ($autoRefresh -and [DateTime]::UtcNow -ge $nextCheck -and !$rpc) { Refresh-Accounts; return }
    Update-Countdown
}
$script:meterTemplate = [IO.File]::ReadAllText("$PSScriptRoot\meter.xaml")
$script:archivo = [Windows.Media.FontFamily]::new([Uri]::new("$PSScriptRoot\"),'./fonts/#Archivo, Arial')
$script:rowTemplate = [IO.File]::ReadAllText("$PSScriptRoot\row.xaml")
$script:window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$PSScriptRoot\window.xaml"))
Set-ManagerBrand
$window.FindName('Brand').FontFamily = $archivo
$script:ui = @{}
foreach ($name in 'LocalMenu','Transfer','SecretSettings','Import','Backup','Open','Refresh','Rows','Current','Monitor','Status','AutoRefresh','Interval','RefreshHint','PinBoard','LockBoard','OpacitySlider','Level','Settings','SettingsPopup','Prev','Next') { $ui[$name] = $window.FindName($name) }
$script:mainPager = [CardPager]::new($window,$ui.Rows,206)
$window.Add_Loaded({ $mainPager.Fit() })
$ui.Prev.Add_Click({ $mainPager.TurnPage(-1) })
$ui.Next.Add_Click({ $mainPager.TurnPage(1) })
$ui.Settings.Add_Click({ $ui.SettingsPopup.IsOpen = $true })
$ui.SettingsPopup.Add_PreviewKeyDown({ param($sender,$e)
    if ($e.Key -eq 'Escape' -and !$ui.Interval.IsDropDownOpen) { $ui.SettingsPopup.IsOpen = $false }
})
$ui.SettingsPopup.Add_Closed({ if ($ui.Interval.Text) { Submit-RefreshInterval } })
$script:nextCheck = [DateTime]::MaxValue
$script:pending = $null
$script:displayRows = @()
$menu = $ui.LocalMenu.ContextMenu
$ui.Folder = $menu.Items[0]
$ui.PlainImport = $menu.Items[2]
$ui.Bulk = $menu.Items[3]
$menu.Items[7].Add_Click({
    if (!$live -or ![IO.File]::Exists((Get-DeploymentPath $live.Key))) { Set-Status '当前部署还没有完整备份。' $true; return }
    if ([Windows.MessageBox]::Show($window,'将用当前部署的备份替换配置和模型目录，并重启 Codex。是否继续？','恢复当前部署','YesNo','Warning','No') -eq 'Yes') {
        Start-Switch $live.Key -Restore
    }
})
$menu.Items[5].Add_Click({
    try {
        Save-LocalModel
        Sync-AfterChange '已备份 OllaLink 配置和模型目录。'
    } catch { Set-Status (Get-Message $_) $true }
})
$menu.Items[6].Add_Click({
    try {
        $model = Read-ModelSnapshot (Read-ModelBackup)
        $message = "将启用 OllaLink，替换当前模型设置和本地模型目录。仅恢复可信来源的配置。是否继续？`n模型：$($model.Values.model)"
        if ([Windows.MessageBox]::Show($window,$message,'恢复本地模型','YesNo','Warning','No') -eq 'Yes') {
            Restore-LocalModel
            Set-Status '已恢复 OllaLink 配置和模型目录，请重启 Codex。'
        }
    } catch { Set-Status (Get-Message $_) $true }
})
$ui.LocalMenu.Add_Click({
    $ui.LocalMenu.ContextMenu.PlacementTarget = $ui.LocalMenu
    $ui.LocalMenu.ContextMenu.Placement = 'Bottom'
    $ui.LocalMenu.ContextMenu.IsOpen = $true
})
$ui.PlainImport.Add_Click({ Invoke-PlainImport })
$ui.SecretSettings.Add_Click({ $ui.SettingsPopup.IsOpen=$false; Invoke-PasswordWindow $true })
$ui.Transfer.Add_Click({ Show-TransferFile })
Update-TransferLabel
$ui.Folder.Add_Click({
    try {
        [void][IO.Directory]::CreateDirectory($vault)
        Start-Process explorer.exe -ArgumentList ('"' + $vault + '"')
    } catch { Set-Status '无法打开备份目录，请检查权限。' $true }
})
$script:importJob = $null
$ui.Bulk.Add_Click({ Invoke-FolderImport })
$ui.Import.Add_Click({ Invoke-Import })
$ui.Backup.Add_Click({ Invoke-Backup })
$ui.Refresh.Add_Click({ Refresh-Accounts -Manual })
$ui.PinBoard.Add_Click({ Set-BoardPinned $ui.PinBoard.IsChecked })
$ui.AutoRefresh.Add_Click({ Set-RefreshSettings $ui.AutoRefresh.IsChecked $refreshMinutes })
$ui.Interval.Add_DropDownClosed({ Submit-RefreshInterval })
$ui.Interval.Add_LostKeyboardFocus({
    if (!$ui.Interval.IsKeyboardFocusWithin -and !$ui.Interval.IsDropDownOpen) { Submit-RefreshInterval }
})
$ui.Interval.Add_PreviewKeyDown({ param($sender,$e)
    if ($e.Key -eq 'Enter' -and !$sender.IsDropDownOpen) { Submit-RefreshInterval; $e.Handled=$true }
})
$ui.Open.Add_Click({ try { Find-Desktop; Open-Desktop } catch { Set-Status (Get-Message $_) $true } })
$timer = [Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
    try {
        if ($wake -and $wake.WaitOne(0)) { Show-ManagerWindow }
        Update-Manager
        if ($board -and $board.IsVisible) { Update-Board }
    } catch { Set-Status (Get-Message $_) $true }
})
$window.Add_Closing({ param($sender,$e) if ($pending -or $importJob) { $e.Cancel = $true } })
if ($TestOnly) { return }
$mutex = [Threading.Mutex]::new($false,'Local\CodexSwitchDesktopV1')
$wake = [Threading.EventWaitHandle]::new($false,'AutoReset','Local\CodexSwitchRestoreV1')
try {
    try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
    if (!$acquired) { [void]$wake.Set(); return }
    try { Find-Desktop } catch { $script:desktopPath = $null }
    try { Set-ManagerAppId } catch { Write-Warning '无法设置任务栏分组。' }
    $frame = [Windows.Threading.DispatcherFrame]::new()
    $window.Add_Closed({ $frame.Continue = $false })
    Initialize-RefreshSettings
    $window.Height = [Math]::Min($window.Height,[Windows.SystemParameters]::WorkArea.Height)
    Refresh-Accounts
    try { Start-ManagerTray } catch {
        Stop-ManagerTray
        Set-Status '托盘图标不可用，仍可使用主窗口。' $true
    }
    $timer.Start()
    $window.Show()
    [Windows.Threading.Dispatcher]::PushFrame($frame)
} finally {
    $timer.Stop()
    Stop-SessionWatch
    Stop-ManagerTray
    $wake.Dispose()
    Stop-LimitRequest
    if ($acquired) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
