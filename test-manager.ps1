param([switch]$Preview)
# Run in a separate powershell.exe process. All test files and accounts are synthetic.
. "$PSScriptRoot\manager.ps1" -TestOnly
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-manager-test-'+[guid]::NewGuid().ToString('N'))
$script:rootDir = Join-Path $testRoot 'home'
$script:authFile = Join-Path $rootDir 'auth.json'
$script:vault = Join-Path $testRoot 'vault'
$script:cacheDir = Join-Path $testRoot 'limits'
$script:secretRoot = Join-Path $testRoot 'settings'
function Assert-True($ok,$msg) { if (!$ok) { throw $msg } }
function New-Sample([string]$id,[string]$version='first') {
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"email":"'+$id+'@example.invalid","sub":"'+$id+'"}')).TrimEnd('=')
    $obj = @{ auth_mode='chatgpt'; tokens=@{ account_id='workspace'; id_token="test.$payload.test"; access_token='fake'; refresh_token=$version } }
    return ,([Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress)))
}
function Get-DesktopProcesses {
    if ($script:fakeRunning) { $script:client }
    if ($script:cliRunning) { [pscustomobject]@{Path='mock-cli';Id=2;MainWindowHandle=0} }
}
$script:client = [pscustomobject]@{Path='mock';Id=1;SessionId=[Diagnostics.Process]::GetCurrentProcess().SessionId;MainWindowHandle=1;HasExited=$false;Handle=1}
$client | Add-Member ScriptMethod CloseMainWindow { $this.MainWindowHandle=0 }
$client | Add-Member ScriptMethod Kill { $script:fakeRunning=$false }
function Confirm-DesktopExit {
    Step-Switch
    return $script:allowExit
}
function Open-Desktop { if ($script:failOpen) { throw '模拟启动失败' }; $script:fakeRunning=$true }
function Start-LimitRequest($Who,[bool]$Saved) {
    $script:rpc = @{ Who=$Who; Saved=$Saved }
}
function Receive-LimitResult {
    if ($rpc.Who.Key -eq $script:failKey) { throw '需要重新授权并更新备份。' }
    if ($rpc.Saved) { return @{primary=@{usedPercent=9;windowDurationMins=300;resetsAt=$now+14066};secondary=@{usedPercent=59;windowDurationMins=10080;resetsAt=$now+308800}} }
    return $limits
}
function Stop-LimitRequest { $script:rpc=$null }
$script:desktopPath = 'mock'
try {
    Initialize-RefreshSettings
    Assert-True ($autoRefresh -and $refreshMinutes -eq 5 -and $ui.Interval.Text -eq '每 5 分钟') 'default refresh settings'
    Assert-True ($window.Icon.Decoder.Frames.Count -eq 11) 'application icon'
    Assert-True ($window.FindName('AppMark').Source.PixelWidth -eq 256) 'brand mark'
    $testIcon = [Drawing.Icon]::new((Join-Path $iconDir 'tray.ico'),16,16)
    Assert-True ($testIcon.Width -eq 16) 'tray icon'
    $testIcon.Dispose()
    Show-Accounts
    Assert-True (!$live) 'empty state'
    $a = New-Sample 'alice'
    $b = New-Sample 'bob'
    Write-AtomicFile $authFile $a
    Show-Accounts
    Invoke-Backup
    $first = $live
    $file = Join-Path $vault "$($first.Key).json"
    Assert-True ([IO.File]::Exists($file)) 'backup button'
    Assert-True ((Get-Sha256Hex ([IO.File]::ReadAllBytes($file))) -eq (Get-Sha256Hex $a)) 'plaintext'
    $original = $vault
    $script:vault = Join-Path $testRoot 'second-machine'
    Import-PortableAccount $file
    Assert-True ((Get-Sha256Hex (Read-SavedAccount $first.Key)) -eq (Get-Sha256Hex $a)) 'portable import'
    $script:vault = $original
    $pack = Join-Path $testRoot 'sample.cxpack'
    $zip = New-ZipBytes -Entries @{'auth.json'=$b}
    $cipher = Protect-Bytes -Plain $zip -Password 'simulation'
    Write-AtomicFile $pack $cipher
    Import-PortableAccount $pack 'simulation'
    $second = Read-Identity $b
    # Simulate independent source/destination libraries. No real account data is read.
    $short = ConvertTo-SecureString '1234567' -AsPlainText -Force
    $pw = ConvertTo-SecureString '密码Aa1234' -AsPlainText -Force
    $wrong = ConvertTo-SecureString '密码aa1234' -AsPlainText -Force
    $rejected=$false
    try { Set-TransferPassword $short } catch { $rejected=$true }
    Assert-True ($rejected -and !(Test-TransferReady)) 'seven characters must be rejected'
    Set-TransferPassword $pw
    $sealed = Get-TransferFile
    $contents = [IO.File]::ReadAllBytes($sealed)
    Assert-True ((Test-TransferReady) -and [Text.Encoding]::ASCII.GetString($contents,0,4) -eq 'CXP2') 'eight character transport password'
    Assert-True (![Text.Encoding]::UTF8.GetString($contents).Contains('refresh_token')) 'no plaintext'
    Assert-True (Sync-TransferPack) 'automatic encrypted backup'
    Assert-True ((Get-Sha256Hex $contents) -ne (Get-Sha256Hex ([IO.File]::ReadAllBytes($sealed)))) 'random salt and nonce'
    $script:vault=Join-Path $testRoot 'destination\accounts'
    $tampered=Join-Path $testRoot 'bad.cxpack'
    $contents[48]=$contents[48] -bxor 1
    Write-AtomicFile $tampered $contents
    foreach ($case in @(@{path=$sealed;password=$wrong},@{path=$tampered;password=$pw})) {
        $rejected=$false
        try { Import-TransferPack $case.path $case.password } catch { $rejected=$_.Exception.Message -like '解密失败*' }
        Assert-True ($rejected -and ![IO.Directory]::Exists($vault)) 'bad password or corruption writes nothing'
    }
    $r=Import-TransferPack $sealed $pw
    Assert-True ($r.Added -eq 2 -and !(Test-TransferReady)) 'import two accounts without remembering source password'
    Assert-True ((Get-Sha256Hex (Read-SavedAccount $second.Key)) -eq (Get-Sha256Hex $b)) 'imported exact account'
    $changed=New-Sample 'bob' 'more recent'
    Write-AtomicFile (Join-Path $vault "$($second.Key).json") $changed ([DateTime]::UtcNow.AddMinutes(2))
    $r=Import-TransferPack $sealed $pw
    Assert-True ($r.Skipped -eq 2 -and (Get-Sha256Hex (Read-SavedAccount $second.Key)) -eq (Get-Sha256Hex $changed)) 'skip same and older'
    Assert-True ((Get-LiveAccount).Key -eq $first.Key) 'encrypted import leaves active login unchanged'
    $script:vault=$original
    $script:secretRoot=Join-Path $testRoot 'unconfigured'
    # Local model backup does not require a login and import is never activation.
    $script:rootDir = Join-Path $testRoot 'model-source\home'
    $script:vault = Join-Path $testRoot 'model-source\accounts'
    $configPath = Join-Path $rootDir 'config.toml'
    $catalogPath = Join-Path $rootDir 'model-catalog-local.json'
    $sample = @"
model = "test/local"
model_provider = "ollalink"
model_catalog_json = "model-catalog-local.json"
model_reasoning_effort = "high"
[projects.test]
trust_level = "trusted"
[model_providers.ollalink]
name = "OllaLink"
base_url = "http://127.0.0.1:11436/v1"
wire_api = "responses"
experimental_bearer_token = "synthetic"
"@
    Write-AtomicFile $configPath ([Text.Encoding]::UTF8.GetBytes($sample))
    $catalogBytes = [Text.Encoding]::UTF8.GetBytes('{"models":[{"slug":"test/local"}]}')
    Write-AtomicFile $catalogPath $catalogBytes
    Save-LocalModel
    $before = Get-Sha256Hex (Read-ModelBackup)
    Write-AtomicFile $catalogPath ([Text.Encoding]::UTF8.GetBytes('{}'))
    $rejected = $false
    try { Save-LocalModel } catch { $rejected = $true }
    Assert-True ($rejected -and (Get-Sha256Hex (Read-ModelBackup)) -eq $before) 'bad catalog preserves backup'
    $modelPack = Join-Path $testRoot 'model.cxpack'
    Write-AtomicFile $modelPack (New-TransferBytes $pw)
    $script:vault = Join-Path $testRoot 'model-target\accounts'
    $script:rootDir = Join-Path $testRoot 'model-target\home'
    $configPath = Join-Path $rootDir 'config.toml'
    $currentConfig = "model = 'old'`n[desktop]`nkeep = true"
    Write-AtomicFile $configPath ([Text.Encoding]::UTF8.GetBytes($currentConfig))
    $r = Import-TransferPack $modelPack $pw
    Assert-True ($r.Model -and [IO.File]::ReadAllText($configPath) -eq $currentConfig) 'model import stays inactive'
    Restore-LocalModel
    $restored = [IO.File]::ReadAllText($configPath)
    Assert-True ($restored.Contains('keep = true') -and !$restored.Contains('projects.test') -and $restored.Contains('synthetic') -and $restored.Contains($rootDir.Replace('\','/'))) 'restore only model settings'
    Assert-True ((Get-Sha256Hex ([IO.File]::ReadAllBytes((Join-Path $rootDir 'model-catalog-local.json')))) -eq (Get-Sha256Hex $catalogBytes)) 'model catalog restored'
    Save-LocalModel
    # Simulate deployment and account changes while a stale row is selected.
    $oldAuthPath = $authFile
    $script:authFile = Join-Path $rootDir 'auth.json'
    $script:cacheDir = Join-Path $testRoot 'model-target\limits'
    Show-Accounts
    Assert-True ($live.External -and !$live.AccountKey -and $ui.Backup.IsEnabled) "model-only $($live.Deployment)"
    Invoke-Backup
    $standalone = $live.Key
    Assert-True ([IO.File]::Exists((Get-DeploymentPath $standalone))) "model-only save $($ui.Status.Text)"
    Write-AtomicFile $authFile $a
    Invoke-Backup
    $localA = $live.Key
    Assert-True ($localA -ne $standalone -and $live.Deployment -match 'ollalink.*test/local' -and $live.AccountKey -eq $first.Key) "new account row $($live.Deployment)"
    Assert-True (!(Save-Deployment)) 'same deployment updates'
    $cloudText = "model = 'cloud'`n[desktop]`nkeep = true"
    Write-AtomicFile $configPath ([Text.Encoding]::UTF8.GetBytes($cloudText))
    Invoke-Backup
    $cloudA = $live.Key
    Assert-True (!$live.External -and $cloudA -ne $localA -and $displayRows.Key -contains $localA) 'same user separate cloud profile'
    Write-AtomicFile $authFile $b
    Invoke-Backup
    $cloudB = $live.Key
    Assert-True ($cloudB -ne $cloudA -and $displayRows.Key -contains $cloudA -and $displayRows.Count -eq 4) "account mismatch creates a separate row $($displayRows.Count)"
    $localPath = Join-Path $rootDir 'model-catalog-local.json'
    Write-AtomicFile $localPath ([Text.Encoding]::UTF8.GetBytes('{}'))
    $txn = Install-Deployment $live $localA
    Show-Accounts
    Assert-True ($live.Key -eq $localA -and (Get-LiveAccount).Key -eq $first.Key -and [IO.File]::ReadAllText($configPath) -ceq $restored) 'switch login and full config'
    Assert-True ((Get-Sha256Hex ([IO.File]::ReadAllBytes($localPath))) -eq (Get-Sha256Hex $catalogBytes)) 'restore exact catalog'
    Request-Limits -Manual
    $count=0
    while ($batch) {
        Assert-True (!$displayRows[$batch.Next-1].Who.External) 'custom providers never queried'
        $count++
        Update-Batch
    }
    Assert-True ($count -eq 2) 'cloud only queries'
    Undo-Deployment $txn
    Assert-True ((Get-CurrentDeployment).Key -eq $cloudB -and [IO.File]::ReadAllText($configPath) -ceq $cloudText -and [IO.File]::ReadAllText($localPath) -eq '{}') 'rollback login config and catalog'
    $legacy = New-Sample 'legacy'
    $legacyId = (Read-Identity $legacy).Key
    Add-PortableAccount $legacy
    $toLocal = Install-Deployment (Get-CurrentDeployment) $localA
    $toLegacy = Install-Deployment (Get-CurrentDeployment) $legacyId
    Assert-True ((Get-CurrentDeployment).Key -eq $legacyId -and [IO.File]::ReadAllText($configPath).Contains('keep = true')) 'legacy account leaves local provider without losing desktop settings'
    Undo-Deployment $toLegacy
    Undo-Deployment $toLocal
    $custom = @"
model_provider = "custom"
model = "example-model"
[model_providers.custom]
base_url = "https://gateway.example.invalid/v1?test=private"
name = "APIKEY.FAN"
[model_providers.ollalink]
name = "OllaLink"
"@
    Write-AtomicFile $configPath ([Text.Encoding]::UTF8.GetBytes($custom))
    Invoke-Backup
    $customKey = $live.Key
    $customRow = $ui.Rows.Children[[array]::IndexOf($displayRows.Key,$customKey)]
    Assert-True ($live.Label -ceq 'APIKEY.FAN' -and !$live.Email -and $ui.Current.Text.Contains('APIKEY.FAN')) 'use active provider rather than stale ChatGPT login'
    Assert-True ($customRow.FindName('Label').Text -ceq 'APIKEY.FAN' -and $customRow.FindName('Detail').Text.Contains('example-model')) 'custom card title and model'
    Assert-True ((Get-SavedDeployment $customKey).Label -ceq 'APIKEY.FAN') 'provider name survives backup'
    Write-AtomicFile $configPath ([Text.Encoding]::UTF8.GetBytes($custom.Replace('APIKEY.FAN','')))
    $fallback = Get-CurrentDeployment
    Assert-True ($fallback.Key -eq $customKey -and $fallback.Label -eq 'gateway.example.invalid') 'unnamed custom provider uses host only without changing identity'
    $script:authFile = $oldAuthPath
    $script:cacheDir = Join-Path $testRoot 'limits'
    $script:rootDir = Split-Path $authFile
    $script:vault=$original
    $short.Dispose(); $pw.Dispose(); $wrong.Dispose()
    $new = New-Sample 'alice' 'rotated'
    Write-AtomicFile $authFile $new
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $limits = @{primary=@{usedPercent=28;windowDurationMins=300;resetsAt=$now+7777};secondary=@{usedPercent=95;windowDurationMins=10080;resetsAt=$now+91000}}
    Save-Limits $first.Key $limits
    $script:quota = @{}
    Show-Accounts
    Assert-True ($displayRows.Count -eq 2) 'list'
    $m = $displayRows[0].Primary
    $week = $displayRows[0].Secondary
    Assert-True ($m.Value.Text -eq '72%' -and $week.Period.Text -eq '7天额度' -and $m.Period.Text -eq '5小时额度') 'quota labels'
    Assert-True ($m.Fill.FlowDirection -eq 'RightToLeft' -and $m.Divider.Visibility -eq 'Visible') 'paired quota layout'
    Assert-True ($ui.Rows.Children[0].FindName('Active').Visibility -eq 'Visible' -and $ui.Rows.Children[1].FindName('Action').Content -eq '切换') 'active status and switch'
    Assert-True ($week.Filled -eq 0 -and $week.Value.Foreground.ToString() -eq '#FFAD3323') 'quota warning'
    Assert-True ($displayRows[1].Empty.Visibility -eq 'Visible') 'no snapshot'
    Update-Meter $m $limits.primary ($now+7777-9000)
    Assert-True ($m.TimeLeft.Width -eq 132 -and $m.Countdown.Text -eq '02:30:00') 'half time'
    Assert-True ($m.Filled -eq 7) 'independent balance'
    foreach ($reset in ($now+18000),($now-1),0) {
        Update-Meter $m @{usedPercent=0;windowDurationMins=300;resetsAt=$reset} $now
        Assert-True ($m.Value.Text -eq '100%' -and $m.Caption.Text -eq '未开始' -and $m.Countdown.Text -eq '05:00:00' -and $m.StartTime.Text -eq '—' -and $m.EndTime.Text -eq '—' -and $m.Track.Visibility -eq 'Visible') 'unused quota'
        Assert-True ($m.TimeLeft.Width -eq 264 -and [Windows.Controls.Canvas]::GetLeft($m.CursorMark) -eq -8 -and $m.CursorMark.Stroke.ToString() -eq '#FF828B89' -and $m.CursorMark.Fill.ToString() -eq '#FFFFFFFF') 'unused cursor'
    }
    $unusedWeek = @{usedPercent=0;windowDurationMins=10080;resetsAt=$now+91000}
    foreach ($tick in $now,($now+60)) {
        Update-Meter $week $unusedWeek $tick
        Assert-True ($week.DayPart.Text -eq '7 天' -and $week.Countdown.Text -eq '00:00:00') 'full weekly countdown stays fixed'
        Assert-True ($week.StartTime.Text -eq '—' -and $week.EndTime.Text -eq '—') 'weekly dates use a single dash'
    }
    Update-Meter $week $limits.secondary ($now+4601)
    Assert-True (!$week.DayPart.Text -and $week.Countdown.Text -eq '23:59:59') 'under one day'
    Update-Meter $m $limits.primary $now
    Assert-True ($m.Countdown.Text -eq '02:09:37' -and $m.Track.Visibility -eq 'Visible' -and $m.CursorMark.Stroke.ToString() -eq '#FF161A1C') 'countdown resumes'
    Update-Meter $m $limits.primary ($now+1)
    Assert-True ($m.Countdown.Text -eq '02:09:36') 'used quota counts down'
    Update-Meter $m $limits.primary ($now+7777)
    Assert-True ($m.Low.Text -eq '待更新' -and $m.Value.Text -eq '—' -and !$m.Filled) 'expired balance stays unknown'
    Assert-True ($m.Caption.Text -eq '未开始' -and $m.Countdown.Text -eq '—' -and $m.StartTime.Text -eq '—' -and $m.EndTime.Text -eq '—') 'expired timer shows dash at boundary'
    Assert-True ($m.Track.Visibility -eq 'Visible' -and $m.TimeLeft.Width -eq $m.Track.Width -and $m.TimeLeft.Fill.ToString() -eq '#FFABB3B1' -and [Windows.Controls.Canvas]::GetLeft($m.CursorMark) -eq -8) 'expired timer shows full grey track'
    foreach ($pct in 0,4,5,9,10,19,58,69,70,72,95,99,100) {
        Update-Meter $m @{usedPercent=(100-$pct)} $now
        $painted = @($m.Fill.Children | Where-Object { $_.Background.ToString() -ne '#FFE3E7E6' }).Count
        Assert-True ($painted -eq [Math]::Floor($pct/10) -and $m.Value.Text -eq "$pct%" -and $m.Fill.Children.Count -eq 10) "whole segments $pct"
    }
    Update-Meter $m @{usedPercent=100} $now
    Assert-True ($m.Track.Visibility -eq 'Hidden' -and $m.Value.Text -eq '0%') 'unknown window'
    Update-Meter $m $limits.primary ($now-20000)
    Assert-True ($m.CursorMark.Visibility -eq 'Hidden') 'before window'
    Update-Countdown
    $window.Content.Measure([Windows.Size]::new(1028,600))
    $window.Content.Arrange([Windows.Rect]::new(0,0,1028,600))
    $window.Content.UpdateLayout()
    Assert-True ($ui.Rows.ActualHeight -gt 190) 'WPF layout'
    Assert-True ($mainPager.Capacity -eq 1 -and $ui.Rows.Children[1].Visibility -eq 'Collapsed') 'main hides partial row'
    $hint = $window.FindName('Range')
    Assert-True ($window.FindName('Pager').Visibility -eq 'Visible' -and $hint.Text -match '第 1 / 2 页.*还有 1 个账号') 'page and remaining account hint'
    $ui.Next.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($mainPager.First -eq 1 -and $ui.Rows.Children[1].Visibility -eq 'Visible') 'main next'
    Assert-True ($hint.Text -match '第 2 / 2 页.*末页' -and !$ui.Next.IsEnabled -and $ui.Prev.IsEnabled) 'last page'
    $window.Content.Measure([Windows.Size]::new(1028,700))
    $window.Content.Arrange([Windows.Rect]::new(0,0,1028,700))
    $window.Content.UpdateLayout()
    Assert-True ($window.FindName('Pager').Visibility -eq 'Collapsed') 'hide hint when all fit'
    foreach ($id in 'c','d','e') { Add-AccountRow (Read-Identity (New-Sample $id)) $true ([datetime]::Now) }
    $mainPager.Refresh()
    $mainPager.TurnPage(1)
    Assert-True ($mainPager.First -eq 2 -and $hint.Text -match '第 2 / 3 页.*还有 1 个账号') 'full page step'
    $mainPager.TurnPage(1)
    Assert-True ($mainPager.First -eq 3 -and $hint.Text -match '第 3 / 3 页') 'short final page'
    $mainPager.TurnPage(-1)
    Assert-True ($mainPager.First -eq 2) 'previous page after short final page'
    $mainPager.Move(-1)
    Assert-True ($hint.Text -match '第 2–3 个.*还有 2 个账号') 'wheel position'
    $ui.Rows.Children.RemoveRange(2,3)
    $script:displayRows = @($displayRows[0],$displayRows[1])
    $mainPager.Refresh()
    $ui.Prev.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($mainPager.First -eq 0 -and $mainPager.Snap(815,300,1.25) -eq 558 -and $mainPager.Snap(816,300,1.25) -eq 816) '125% sizing'
    foreach ($meter in $m,$week) {
        $y=$meter.Fill.TranslatePoint([Windows.Point]::new(0,0),$meter.Panel).Y
        $t=$meter.Track.TranslatePoint([Windows.Point]::new(0,5),$meter.Panel).Y
        Assert-True ($y -lt $t -and $meter.Fill.ActualWidth -eq $meter.Track.Width+2) 'bar geometry'
    }
    $ui.Interval.Text='17'
    Submit-RefreshInterval
    Assert-True ($refreshMinutes -eq 17 -and $ui.Interval.Text -eq '每 17 分钟') 'custom refresh interval'
    $ui.Interval.Text='0'
    Submit-RefreshInterval
    Assert-True ($refreshMinutes -eq 17 -and $ui.Interval.Text -eq '每 17 分钟') 'reject invalid interval'
    Refresh-Accounts
    Assert-True ($batch -and $rpc) 'automatic request started'
    $ui.AutoRefresh.IsChecked=$false
    $ui.AutoRefresh.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True (!$autoRefresh -and !$rpc -and !$batch) 'turning off cancels automatic request'
    Initialize-RefreshSettings
    Refresh-Accounts
    Assert-True (!$autoRefresh -and !$ui.AutoRefresh.IsChecked -and $refreshMinutes -eq 17 -and !$rpc -and !$batch) 'restart with cached data only'
    $script:nextCheck=[datetime]::MinValue
    $displayRows[0].Primary.Countdown.Text=''
    Update-Manager
    Assert-True (!$rpc -and !$batch -and $displayRows[0].Primary.Countdown.Text) 'offline timer still updates'
    $ui.Refresh.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($batch.Manual -and $rpc) 'manual request while disabled'
    Update-Batch
    Update-Batch
    Assert-True (!$rpc -and !$batch -and $nextCheck -eq [DateTime]::MaxValue) 'manual request leaves timer disabled'
    Set-RefreshSettings $true 17
    Assert-True ($rpc -and $batch) 're-enable immediate refresh'
    Update-Batch
    Update-Batch
    Assert-True ([math]::Abs(($nextCheck-[DateTime]::UtcNow).TotalMinutes-17) -lt 0.1) 'scheduled interval'
    $script:nextCheck=[datetime]::MinValue
    Update-Manager
    Assert-True ($batch -and $rpc) 'automatic refresh due'
    $ui.Interval.SelectedIndex=1
    Submit-RefreshInterval
    Assert-True ($refreshMinutes -eq 5) 'preset interval'
    Request-Limits
    Assert-True (!$rpc.Saved -and $rpc.Who.Key -eq $first.Key) 'current query'
    Update-Batch
    Assert-True ($rpc.Saved -and $rpc.Who.Key -eq $second.Key) 'isolated query'
    Update-Batch
    Assert-True (!$batch -and !$rpc -and $displayRows[1].Primary.Value.Text -eq '91%' -and $displayRows[0].Primary.Value.Text -eq '72%') 'all quotas'
    Assert-True ((Get-LiveAccount).Digest -eq (Get-Sha256Hex $new)) 'no account switch'
    Assert-True ($ui.Monitor.Text -match '全部 2 个账号') "success summary $($ui.Monitor.Text) $($displayRows[0].Failure) $($displayRows[1].Failure)"
    # Position is independent of which side of the icon the pointer enters.
    $iconRect = [Drawing.Rectangle]::new(980,1040,32,40)
    $desktop = [Drawing.Rectangle]::new(0,0,1920,1040)
    $pos = Get-BoardPosition $iconRect $desktop 408 320 1 1
    Assert-True ($pos.X+204 -eq 996 -and $pos.Y+320 -eq 1032) 'center above icon'
    $pos = Get-BoardPosition $iconRect $desktop 408 320 0.8 0.8
    Assert-True ([Math]::Abs($pos.X+204-796.8) -lt 0.001) '125% DPI'
    $pos = Get-BoardPosition ([Drawing.Rectangle]::new(-950,1040,20,40)) ([Drawing.Rectangle]::new(-1920,0,1920,1040)) 408 320 1 1
    Assert-True ($pos.X+204 -eq -940) 'negative secondary screen origin'
    $pos = Get-BoardPosition ([Drawing.Rectangle]::new(1890,1040,30,40)) $desktop 408 320 1 1
    Assert-True ($pos.X+408 -eq 1916) 'right edge'
    $pos = Get-BoardPosition ([Drawing.Rectangle]::new(0,0,30,40)) $desktop 408 320 1 1
    Assert-True ($pos.X -eq 4 -and $pos.Y -eq 48) 'top left fallback'
    Initialize-Board
    $compact = New-Meter -Compact
    Update-Meter $compact $limits.secondary $now
    foreach ($tick in ($now+91000),($now+91060)) {
        Update-Meter $compact $limits.secondary $tick
        Assert-True ($compact.Caption.Text -eq '未开始' -and !$compact.DayPart.Text -and $compact.Countdown.Text -eq '—' -and $compact.Track.Visibility -eq 'Visible') 'expired board timer clears days and keeps dash'
    }
    Update-Meter $compact $limits.primary $now
    Assert-True ($compact.Caption.Text -eq '距恢复' -and $compact.Countdown.Text -eq '02:09:37') 'new snapshot resumes board timer'
    Update-Board
    $cards = $boardCards
    Assert-True ($cards.Count -eq 2 -and $cards[0].Label -match '\*\*\*' -and $cards[1].A.Value.Text -eq '91%') 'hover content'
    Assert-True ($cards[1].B.DayPart.Text -eq '3 天') 'tray countdown includes days'
    foreach ($width in 300,$hoverWidth,480) {
        $board.Content.Measure([Windows.Size]::new($width,800))
        $board.Content.Arrange([Windows.Rect]::new(0,0,$width,$board.Content.DesiredSize.Height))
        $board.Content.UpdateLayout()
        foreach ($i in 0,1) {
            $source = @($displayRows[$i].Primary,$displayRows[$i].Secondary)
            $target = @($cards[$i].A,$cards[$i].B)
            foreach ($j in 0,1) {
                $small = $target[$j]
                $full = $source[$j]
                foreach ($part in 'DayPart','Countdown','Value') {
                    Assert-True ($small[$part].Text -eq $full[$part].Text) "compact $part"
                }
                Assert-True ($small.Fill.ActualWidth -eq $small.Track.Width+2 -and $small.Panel.ActualHeight -eq 72) 'compact meter layout'
                $y1=$small.Fill.TranslatePoint([Windows.Point]::new(0,3),$board.Content).Y
                $y2=$small.Track.TranslatePoint([Windows.Point]::new(0,7),$board.Content).Y
                Assert-True ($y2 -gt $y1) 'compact bar alignment'
                Assert-True ([math]::Abs($small.TimeLeft.Width/$small.Track.Width-$full.TimeLeft.Width/$full.Track.Width) -lt 0.001) 'compact time scale'
            }
        }
    }
    $slider=$ui.OpacitySlider
    Assert-True ($board.AllowsTransparency -and $board.FindName('Toolbar').Visibility -eq 'Collapsed') 'borderless board with hidden toolbar'
    # Render the entire composition. Opaque text, marks and fills must be
    # attenuated together, while the underlying glass stays translucent.
    function Get-BoardPixels {
        $board.Content.UpdateLayout()
        $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new(480,180,96,96,[Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($board.Content)
        $pixels = [byte[]]::new(480*180*4)
        $bmp.CopyPixels($pixels,480*4,0)
        return ,$pixels
    }
    $slider.Value=100
    $solid=Get-BoardPixels
    $slider.Value=65
    $faded=Get-BoardPixels
    $compact=$cards[0].A
    foreach ($part in 'Value','Period','Fill','Countdown','CursorMark','Track') {
        $element=$compact[$part]
        $rect=$element.TransformToAncestor($board.Content).TransformBounds([Windows.Rect]::new(0,0,$element.ActualWidth,$element.ActualHeight))
        $found=$false
        for ($y=[int]$rect.Top; $y -lt $rect.Bottom; $y++) {
            for ($x=[int]$rect.Left; $x -lt $rect.Right; $x++) {
                $index=($y*480+$x)*4+3
                if ($solid[$index] -ge 250) {
                    Assert-True ($faded[$index] -ge 160 -and $faded[$index] -le 168) "opacity of $part"
                    $found=$true
                }
            }
        }
        Assert-True $found "rendered pixels for $part"
    }
    Assert-True ($board.Content.Opacity -eq 0.65 -and $board.Opacity -eq 1 -and $boardSaveTimer.IsEnabled) 'whole glass surface opacity'
    Save-BoardSettings
    $slider.Value=100
    Restore-BoardSettings
    Assert-True ($board.FindName('Glass').Opacity -eq 0.65 -and !$boardSaveTimer.IsEnabled) 'remember glass opacity'
    Set-BoardSurface $true
    Assert-True ($board.Content.Opacity -eq 1 -and $board.FindName('Tint').Background.Color.A -eq 255 -and $board.Content.BorderBrush.Color.A -eq 255) 'fully opaque hover'
    Set-BoardSurface $false
    Assert-True ($board.Content.Opacity -eq 0.65 -and $board.FindName('Tint').Background.Color.A -lt 255) 'restore glass on leave'
    $slider.Value=80
    $boardSaveTimer.Stop()
    $sample='{"rateLimitsByLimitId":{"codex":{"planType":"pro","primary":{"usedPercent":22,"windowDurationMins":120},"credits":{"balance":"0"}},"fast":{"secondary":{"usedPercent":25,"windowDurationMins":1440}}}}' | ConvertFrom-Json
    $parsed=Convert-OnlineLimits $sample 'unknown'
    Assert-True ($parsed.planType -eq 'PRO' -and $parsed.extra.Count -eq 1 -and $parsed.extra[0].secondary.windowDurationMins -eq 1440) 'online plan and extra windows'
    $firstRow=$displayRows[0]
    $originalQuota=Get-Limits $firstRow.Key
    Save-Limits $firstRow.Key $parsed
    Update-Countdown
    Update-Board
    Assert-True ($firstRow.More.Content -match '另 1' -and $firstRow.Primary.Period.Text -eq '2小时额度' -and $firstRow.Primary.Panel.HorizontalAlignment -eq 'Center' -and $boardCards[0].Plan.Text -eq 'PRO') 'single window and more'
    $creditsOnly=Convert-OnlineLimits @{rateLimits=@{credits=@{balance='0'}}} 'enterprise'
    Save-Limits $firstRow.Key $creditsOnly
    Update-Countdown
    Update-Board
    Assert-True ($boardCards[0].Balance.Text -eq '0' -and $firstRow.Plan.Text -eq 'ENTERPRISE' -and $firstRow.Summary.Visibility -eq 'Visible') 'zero credit balance'
    Save-Limits $firstRow.Key (Convert-OnlineLimits @{} 'edu')
    Update-Countdown
    Assert-True ($firstRow.Balance.Text -eq '--' -and $firstRow.Plan.Text -eq 'EDU') 'no invented balance'
    Save-Limits $firstRow.Key $originalQuota.Data
    Update-Countdown
    Update-Board
    if ($Preview) {
        # Compare an expired cached window with a confirmed unused one.
        $third = Read-Identity (New-Sample 'carol')
        Add-AccountRow $third $true ([datetime]::Now)
        $secondQuota=Get-Limits $second.Key
        Save-Limits $first.Key @{planType='plus';primary=$limits.primary;secondary=$limits.secondary} $now -Realtime
        Save-Limits $second.Key @{planType='free';primary=@{usedPercent=40;windowDurationMins=10080;resetsAt=$now-60}} ($now-3600)
        $script:quota.Remove($second.Key)
        Save-Limits $third.Key @{planType='business';credits=@{balance='320'};primary=@{usedPercent=0;windowDurationMins=300};secondary=@{usedPercent=42;windowDurationMins=10080;resetsAt=$now+491200}}
        Update-Countdown
        Set-Status '已保存 3 个账号'
        $ui.Monitor.Text = '已更新全部 3 个账号'
        Update-Board
        $board.Content.Measure([Windows.Size]::new($board.Width,800))
        $h = [int][Math]::Ceiling($board.Content.DesiredSize.Height)
        $board.Content.Arrange([Windows.Rect]::new(0,0,$board.Width,$h))
        $board.Content.UpdateLayout()
        $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new($board.Width,$h,96,96,[Windows.Media.PixelFormats]::Pbgra32)
        $bitmap.Render($board.Content)
        $enc=[Windows.Media.Imaging.PngBitmapEncoder]::new()
        $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $stream=[IO.MemoryStream]::new()
        $enc.Save($stream)
        [IO.File]::WriteAllBytes("$PSScriptRoot\board-preview.png",$stream.ToArray())
        $stream.Dispose()
        Add-AccountRow (Read-Identity (New-Sample 'dan')) $true ([datetime]::Now)
        Set-Status '已保存 4 个账号'
        $ui.Monitor.Text = '已保存 4 个账号'
        $window.Content.Measure([Windows.Size]::new(1136,880))
        $window.Content.Arrange([Windows.Rect]::new(0,0,1136,880))
        $window.Content.UpdateLayout()
        $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new(1136,880,96,96,[Windows.Media.PixelFormats]::Pbgra32)
        $bitmap.Render($window.Content)
        $enc=[Windows.Media.Imaging.PngBitmapEncoder]::new()
        $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $stream=[IO.MemoryStream]::new()
        $enc.Save($stream)
        [IO.File]::WriteAllBytes("$PSScriptRoot\waymark-preview.png",$stream.ToArray())
        $stream.Dispose()
        Save-Limits $first.Key $originalQuota.Data
        Save-Limits $second.Key $secondQuota.Data
        Show-Accounts
    }
    # Exercise the real resize hooks without moving the pointer.
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CardDrag {
    [DllImport("user32.dll")]
    static extern IntPtr SendMessage(IntPtr hwnd,int message,IntPtr edge,[In,Out] int[] rect);
    public static int[] Size(IntPtr hwnd, int edge, int height) {
        int[] rect = { 10, 20, 500, 20+height };
        SendMessage(hwnd,0x214,(IntPtr)edge,rect);
        return rect;
    }
}
'@
    function Check-CardSnap($win,$view,$step) {
        $win.UpdateLayout()
        $handle = [Windows.Interop.WindowInteropHelper]::new($win).Handle
        $scale = [Windows.Interop.HwndSource]::FromHwnd($handle).CompositionTarget.TransformToDevice.M22
        $base = [int](($win.ActualHeight-$view.ActualHeight)*$scale)
        $one = $base + [int]($step*$scale)
        $two = $base + 2*[int]($step*$scale)
        $up = [CardDrag]::Size($handle,4,$two-1)
        $down = [CardDrag]::Size($handle,6,$two-1)
        $full = [CardDrag]::Size($handle,8,$two)
        Assert-True ($up[1] -eq 19+$two-$one -and $up[3] -eq 19+$two -and $down[1] -eq 20 -and $down[3] -eq 20+$one -and $full[3] -eq 20+$two) "snap top and bottom $one $two $up $down $full"
    }
    $window.Opacity=0
    $window.ShowInTaskbar=$false
    $window.ShowActivated=$false
    $window.Show()
    Check-CardSnap $window $ui.Rows.Parent 206
    $window.Hide()
    $board.Opacity=0
    $ui.PinBoard.IsChecked=$true
    $ui.PinBoard.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($boardPinned -and $board.IsVisible -and $board.Topmost -and $board.ResizeMode -eq 'CanResize') "pin board $($ui.Status.Text)"
    Check-CardSnap $board $board.FindName('Viewport') 108
    $board.Height=112
    $board.UpdateLayout()
    $boardPager.Move(1)
    Assert-True ($boardPager.First -eq 1 -and $board.FindName('Cards').Children[0].Visibility -eq 'Collapsed') 'board next card'
    $board.Width=493
    $board.Height=390
    $board.Left=74
    $board.Top=62
    Start-BoardHover
    Watch-BoardHover
    Hide-Board
    Assert-True (!$hoverTimer.IsEnabled -and !$boardAnchor -and $board.IsVisible -and $board.Left -eq 74) 'pin suppresses hover'
    $ui.LockBoard.IsChecked=$true
    $ui.LockBoard.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($boardPager.Locked -and [Windows.Shell.WindowChrome]::GetWindowChrome($board).ResizeBorderThickness.Left -eq 0) 'lock board'
    Save-BoardSettings
    Set-BoardPinned $false -Restore
    $script:boardBounds=$null
    Restore-BoardSettings
    Assert-True ($boardPinned -and $board.Width -eq 493 -and $board.Height -eq 220 -and $board.Left -eq 74 -and $board.Top -eq 62) 'restore pinned board geometry'
    Assert-True ($boardPager.Locked -and $ui.LockBoard.IsChecked) 'restore lock'
    Set-BoardLock $false
    $board.FindName('Pin').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True (!$boardPinned -and !$ui.PinBoard.IsChecked -and !$board.IsVisible -and $board.Width -eq $hoverWidth) 'unpin returns to hover'
    Start-BoardHover
    Assert-True $hoverTimer.IsEnabled 'hover resumes'
    Hide-Board
    $script:failKey=$second.Key
    Request-Limits
    Update-Batch
    Update-Batch
    Assert-True ($displayRows[1].Failure -match '重新授权' -and $displayRows[1].Stamp.Text -match '上次查询' -and $displayRows[1].Primary.Value.Text -eq '91%') 'stale cache'
    Assert-True ($ui.Monitor.Text -match '1 个失败') 'partial failure summary'
    $script:failKey=$first.Key
    Request-Limits
    Update-Batch
    Update-Batch
    Assert-True ($displayRows[0].Failure -and !$displayRows[1].Failure -and !$batch) 'continue after failure'
    $script:failKey=$null
    $script:failOpen=$true
    Start-Switch $second.Key
    Step-Switch
    Assert-True ((Get-LiveAccount).Digest -eq (Get-Sha256Hex $new) -and $ui.Status.Text -match '已还原') "rollback $($ui.Status.Text)"
    $script:failOpen=$false
    Set-BoardPinned $true -Restore
    $board.Height=112
    $board.UpdateLayout()
    $boardPager.Move(1)
    $lines = $board.FindName('Cards').Children
    $switch = $lines[1].FindName('Action')
    Assert-True ($switch.Content -eq '切换' -and $lines[0].FindName('Active').Visibility -eq 'Visible') 'board actions'
    $switch.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-True ($pending.FromBoard -and $pending.Key -eq $second.Key -and !$switch.IsEnabled) 'board initiated switch'
    $script:orderFile=$null # Reload from disk as after a restart.
    Step-Switch
    Step-Switch
    Assert-True (!$pending -and $live.Key -eq $second.Key) "switch $($ui.Status.Text)"
    Assert-True ((Get-Sha256Hex (Read-SavedAccount $first.Key)) -eq (Get-Sha256Hex $new)) 'rotation'
    Assert-True ($displayRows[0].Key -eq $first.Key -and $displayRows[1].Key -eq $second.Key -and $ui.Rows.Children[1].FindName('Active').Visibility -eq 'Visible') 'stable main order'
    Assert-True ($boardPager.First -eq 1 -and $lines[1].FindName('Active').Visibility -eq 'Visible' -and $lines[0].FindName('Action').Tag -eq $first.Key) 'preserve board position'
    Set-BoardPinned $false -Restore
    $board.Close()
    $window.Close()
    Start-Switch $first.Key
    $pending.CheckTray=[DateTime]::UtcNow.AddSeconds(-1)
    Step-Switch
    Assert-True (!$pending -and $fakeRunning -and !$client.MainWindowHandle -and $live.Key -eq $second.Key -and $ui.Status.Text -match '取消') 'decline after minimize to tray'
    $script:allowExit=$true
    $script:cliRunning=$true
    Start-Switch $first.Key
    $pending.CheckTray=[DateTime]::UtcNow.AddSeconds(-1)
    Step-Switch
    Assert-True (!$fakeRunning -and $pending.Stage -eq 'close' -and (Get-LiveAccount).Key -eq $second.Key) 'tray exit waits for CLI'
    $pending.Until=[DateTime]::UtcNow.AddSeconds(-1)
    Step-Switch
    Assert-True ($ui.Status.Text -match '托盘' -and (Get-LiveAccount).Key -eq $second.Key) "timeout $($ui.Status.Text)"
    $script:cliRunning=$false
    $script:fakeRunning=$true
    Start-Switch $first.Key
    $pending.CheckTray=[DateTime]::UtcNow.AddSeconds(-1)
    Step-Switch
    Step-Switch
    $client.MainWindowHandle=1
    Step-Switch
    Assert-True (!$pending -and $live.Key -eq $first.Key) 'tray exit and reopen'
    $script:fakeRunning=$false
    Start-Switch $second.Key
    Step-Switch
    Step-Switch
    Write-AtomicFile $file ([byte[]](42,12,8))
    Start-Switch $first.Key
    Assert-True (!$pending -and (Get-LiveAccount).Key -eq $second.Key) 'corrupt backup'
    $launcher = Join-Path $testRoot 'proxy.vbs'
    [IO.File]::WriteAllText($launcher,'env("HTTPS_PROXY") = "http://127.0.0.1:10818"')
    $info = [Diagnostics.ProcessStartInfo]::new()
    Set-CodexProxy $info (Get-CodexProxy $launcher)
    Assert-True ($info.EnvironmentVariables['HTTPS_PROXY'] -eq 'http://127.0.0.1:10818' -and $info.EnvironmentVariables['ALL_PROXY'] -eq 'socks5://127.0.0.1:10818') 'proxy environment'
    [IO.File]::WriteAllText($launcher,'env("HTTPS_PROXY") = "http://other:10818"')
    Assert-True (!(Get-CodexProxy $launcher)) 'deny nonlocal launcher'
    $source = Join-Path $testRoot 'remote\accounts'
    $script:vault = Join-Path $testRoot 'local\accounts'
    $stamp = [DateTime]::UtcNow.AddMinutes(-20)
    $aFile = Join-Path $vault "$($first.Key).json"
    Write-AtomicFile $aFile $a $stamp
    Write-AtomicFile $authFile $a $stamp
    Write-AtomicFile (Join-Path $source 'a_new.json') $new $stamp.AddMinutes(2)
    Write-AtomicFile (Join-Path $source 'a_copy.json') $a $stamp.AddMinutes(1)
    Write-AtomicFile (Join-Path $source 'b.json') $b $stamp
    Write-AtomicFile (Join-Path $source 'broken.json') ([byte[]](42,12,8))
    Write-AtomicFile (Join-Path $source 'sub\ignored.json') (New-Sample 'ignore')
    $script:importJob = Start-AccountMerge $source $vault
    Assert-True ($importJob.Handle.AsyncWaitHandle.WaitOne(12000)) 'merge worker timeout'
    Complete-AccountMerge
    Assert-True ($ui.Status.Text -match '新增 1 +更新 1 +跳过 1 +失败 1') "merge outcome $($ui.Status.Text)"
    Assert-True ([IO.File]::GetLastWriteTimeUtc($aFile) -eq $stamp.AddMinutes(2)) 'preserve source timestamp'
    Assert-True ((Get-LiveAccount).Digest -eq (Get-Sha256Hex $a)) 'merge leaves active login intact'
    $again = Merge-AccountFolder $source
    Assert-True ($again.Skipped -eq 3 -and !$again.Updated -and !$again.Added) 'equal and older skipped'
    $txn = Install-Account (Get-LiveAccount) $second.Key
    Assert-True ((Get-Sha256Hex (Read-SavedAccount $first.Key)) -eq (Get-Sha256Hex $new)) 'newer import survives switch'
    Undo-Account $txn
    Assert-True ((Get-LiveAccount).Digest -eq (Get-Sha256Hex $a)) 'restore exact login'
    $script:autoRefresh=$false
    $script:batch=$null
    $script:rpc=$null
    $script:live=Get-LiveAccount
    $live.UserId='example-user'
    $script:quota.Remove($live.Key)
    $script:cacheDir=Join-Path $testRoot 'fresh-local-cache'
    $file=Join-Path $rootDir 'sessions\2026\01\01\sample.jsonl'
    $meta='{"type":"session_meta","payload":{"creator_account_id":"workspace","creator_user_id":"example-user"}}'
    $line='{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":31,"window_minutes":300,"resets_at":1767240000}}}}'
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($meta,$line,'{"unfinished"' -join [char]10)))
    Update-LocalLimits
    $local=Get-Limits $live.Key
    $otherLine=$line.Replace('"codex"','"fast"').Replace('"primary"','"plan_type":"pro","credits":{"balance":"12"},"primary"')
    $probe=@{Extras=@{};LoginTime=0}
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($meta,$otherLine,$line -join [char]10)))
    $result=Read-SessionLimits (Get-Item $file) $live 0 $probe
    Assert-True ($result.Data.primary.usedPercent -eq 31 -and $probe.Extras.fast.planType -eq 'PRO' -and $probe.Extras.fast.credits.balance -eq '12') 'offline extras and plan'
    Assert-True ($local.Local -and $local.Data.primary.usedPercent -eq 31 -and $local.Data.primary.resetsAt -eq 1767240000 -and !$rpc) 'local session without network'
    $live.UserId='another-user'
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0)) 'ignore another user'
    $login=@{Data=$local.Data;LoginTime=0;Others=@()}
    Assert-True ((Read-SessionLimits (Get-Item $file) $live 0 $login).Data.primary.usedPercent -eq 31) 'resumed session with matching active reset'
    $login.Others=@($local.Data)
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0 $login)) 'ambiguous reset'
    $login.Others=@()
    $login.LoginTime=$local.Time+1
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0 $login)) 'before login'
    $login.LoginTime=0
    $login.Data=@{primary=@{usedPercent=30;windowDurationMins=300;resetsAt=1767240001}}
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0 $login)) 'conflicting reset'
    $live.UserId='example-user'
    $live.Workspace='other'
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0)) 'ignore another workspace'
    $live.Workspace='workspace'
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live $local.Time)) 'ignore stale local record'
    $stamp=[DateTimeOffset]::UtcNow.AddSeconds(-10)
    [IO.File]::SetLastWriteTimeUtc($authFile,$stamp.AddMinutes(-1).UtcDateTime)
    $extraEvent=$otherLine.Replace('2026-01-01T00:00:00Z',$stamp.ToString('o'))
    $mainEvent=$line.Replace('2026-01-01T00:00:00Z',$stamp.AddSeconds(1).ToString('o')).Replace('"primary"','"plan_type":"pro","primary"')
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($meta,$extraEvent,$mainEvent -join [char]10)))
    Update-LocalLimits
    $script:quota.Remove($live.Key)
    $loaded=Get-Limits $live.Key
    Assert-True ($loaded.Data.planType -eq 'PRO' -and $loaded.Data.extra[0].credits.balance -eq '12') 'offline plan and extra persisted'
    $newExtra=$extraEvent.Replace($stamp.ToString('o'),$stamp.AddSeconds(2).ToString('o')).Replace('"12"','"15"')
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($meta,$newExtra -join [char]10)))
    Update-LocalLimits
    $script:quota.Remove($live.Key)
    $updated=Get-Limits $live.Key
    Assert-True ($updated.Time -eq $loaded.Time -and $updated.Data.extra[0].credits.balance -eq '15' -and $updated.Data.primary.usedPercent -eq 31) 'independent offline timestamps'
    # A resumed session belongs to a different creator. Its two reset times
    # can round up or down independently between consecutive snapshots.
    $start=[DateTimeOffset]::UtcNow.AddMinutes(-2)
    [IO.File]::SetLastWriteTimeUtc($authFile,$start.AddMinutes(-1).UtcDateTime)
    $shortReset=$start.ToUnixTimeSeconds()+9000
    $longReset=$start.ToUnixTimeSeconds()+300000
    $saved=@{primary=@{usedPercent=90;windowDurationMins=300;resetsAt=$shortReset}
             secondary=@{usedPercent=71;windowDurationMins=10080;resetsAt=$longReset}}
    Save-Limits $live.Key $saved $start.ToUnixTimeSeconds()
    $resumed=$meta.Replace('example-user','previous-user')
    $eventData=$line | ConvertFrom-Json
    $rates=$eventData.payload.rate_limits
    $rates | Add-Member -NotePropertyName secondary -NotePropertyValue @{used_percent=71;window_minutes=10080;resets_at=$longReset}
    $script:displayRows=@(@{Key=$live.Key},@{Key=$second.Key})
    $script:quota.Remove($second.Key)
    $deltaList=@(-1,0,1,0)
    for($i=0;$i -lt $deltaList.Count;$i++){
        $eventData.timestamp=$start.AddSeconds($i+1).ToString('o')
        $rates.primary.resets_at=$shortReset+$deltaList[$i]
        $rates.primary.used_percent=91+$i
        $json=$eventData | ConvertTo-Json -Depth 6 -Compress
        Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($resumed,$json -join [char]10)))
        Update-LocalLimits
        $current=Get-Limits $live.Key
        Assert-True ($current.Local -and $current.Data.primary.usedPercent -eq (91+$i) -and !$rpc) 'offline update across one-second reset rounding'
    }
    $check=@{LoginTime=0;Data=$saved;Others=@()}
    $rates.primary.resets_at=$shortReset+2
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($resumed,($eventData|ConvertTo-Json -Depth 6 -Compress) -join [char]10)))
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0 $check)) 'reject larger reset mismatch'
    $rates.primary.resets_at=$shortReset-1
    $rates.secondary.resets_at=$longReset+1
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes(($resumed,($eventData|ConvertTo-Json -Depth 6 -Compress) -join [char]10)))
    Assert-True (Read-SessionLimits (Get-Item $file) $live 0 $check) 'both windows rounded'
    $check.Others=@(@{primary=@{resetsAt=($shortReset-2)}})
    Assert-True (!(Read-SessionLimits (Get-Item $file) $live 0 $check)) 'reject adjacent reset belonging to another account'
    # Test native notifications with a real writer in the synthetic sessions tree.
    function Wait-QuotaEvent([int]$Expected) {
        $deadline=[DateTime]::UtcNow.AddSeconds(3)
        do {
            Start-Sleep -Milliseconds 30
            Receive-SessionChanges
            $result=Get-Limits $live.Key
            if ($result.Data.primary.usedPercent -eq $Expected) { break }
        } while ([DateTime]::UtcNow -lt $deadline)
        Assert-True ($result.Data.primary.usedPercent -eq $Expected -and $result.Source -eq '本机实时') "event expected $Expected, got $($result.Data.primary.usedPercent) $($result.Source)"
    }
    function New-TestEvent([int]$Percent,[int]$Millis) {
        $eventData.timestamp=$eventBase.AddMilliseconds($Millis).ToString('o')
        $rates.primary.used_percent=$Percent
        return ($eventData | ConvertTo-Json -Depth 6 -Compress)
    }
    $eventBase=[DateTimeOffset]::FromUnixTimeSeconds([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()-8)
    $nl=[Environment]::NewLine
    Write-AtomicFile $file ([Text.Encoding]::UTF8.GetBytes($meta+$nl+(New-TestEvent 95 0)+$nl))
    Start-SessionWatch
    Receive-SessionChanges
    Assert-True ($sessionWatch -and $sessionTails[$file].Offset -gt 0 -and (Get-Limits $live.Key).Source -eq '本机缓存') 'startup local scan'
    Assert-True (($nextLocalRead-[DateTime]::UtcNow).TotalSeconds -gt 25) 'fallback interval'
    $offset=$sessionTails[$file].Offset
    $split=New-TestEvent 96 200
    [IO.File]::AppendAllText($file,$split.Substring(0,80))
    Start-Sleep -Milliseconds 150
    Receive-SessionChanges
    Assert-True ($sessionTails[$file].Offset -eq $offset -and (Get-Limits $live.Key).Data.primary.usedPercent -eq 95) 'partial line retained'
    [IO.File]::AppendAllText($file,$split.Substring(80)+$nl)
    Wait-QuotaEvent 96
    Assert-True ($sessionTails[$file].Offset -eq (Get-Item $file).Length -and !$rpc) 'incremental cursor without network'
    $script:autoRefresh=$true
    $script:batch=@{Manual=$false}
    [IO.File]::AppendAllText($file,(New-TestEvent 97 600)+$nl)
    Wait-QuotaEvent 97
    $script:batch=$null
    $newFile=Join-Path (Split-Path $file) 'new-session.jsonl'
    [IO.File]::WriteAllText($newFile,$meta+$nl+(New-TestEvent 98 1200)+$nl)
    Wait-QuotaEvent 98
    $script:autoRefresh=$false
    [IO.File]::AppendAllText($newFile,(New-TestEvent 99 1500)+$nl)
    Start-Sleep -Milliseconds 150
    [void]$sessionWatch.Drain($sessionTails)
    $script:nextLocalRead=[DateTime]::MinValue
    Receive-SessionChanges
    Assert-True ((Get-Limits $live.Key).Data.primary.usedPercent -eq 99 -and !$rpc) 'fallback recovers dropped event'
    $replacement=$newFile+'.tmp'
    [IO.File]::WriteAllText($replacement,$meta+$nl+(New-TestEvent 100 2000)+$nl)
    [IO.File]::Delete($newFile)
    [IO.File]::Move($replacement,$newFile)
    Wait-QuotaEvent 100
    $script:live=$second
    $script:live.UserId='test-second'
    Receive-SessionChanges
    Assert-True ($watchKey -eq $second.Key -and !$sessionTails.Count) 'account change resets watcher cursor'
    Stop-SessionWatch
    Assert-True (!$sessionWatch) 'watch disposed'
    'PASS: offline quota, native card snapping, paging, lock, opaque hover, board switch, stable order, refresh controls, persistence, manual refresh, paired meters, countdown states, transfer password, authenticated import, OllaLink backup and restore, deployment identity and rollback, batch merge, proxy, icon alignment, hover, pin, resize, restored board geometry, WPF layout, portable JSON, legacy import, all account queries, independent failures and cache, switch, rotation, rollback, timeout and corrupt backup'
} finally {
    Stop-SessionWatch
    if ((Split-Path $testRoot -Leaf) -match '^codex-manager-test-[0-9a-f]{32}$' -and (Test-Path -LiteralPath $testRoot)) {
        Remove-Item -LiteralPath $testRoot -Force -Recurse
    }
}
