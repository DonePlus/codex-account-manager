function Update-TransferLabel {
    $ui.SecretSettings.Content = if (Test-TransferReady) { '修改传输密码' } else { '设置传输密码' }
}
function Sync-AfterChange($Message,[bool]$Bad=$false) {
    try {
        if (Sync-TransferPack) { Set-Status "$Message  加密传输包已更新。" $Bad }
        else { Set-Status "$Message  尚未设置传输密码，仅保存在本机。" $Bad }
    } catch { Set-Status "$Message  传输包更新失败，请检查本机备份或重新设置密码。" $true }
}
function New-PasswordWindow([bool]$Setup) {
    $p = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$PSScriptRoot\password.xaml"))
    if ($window.IsVisible) { $p.Owner = $window }
    $p.Icon = $window.Icon
    $p.FindName('Mark').Source = $window.FindName('AppMark').Source
    $p.Title = if ($Setup) { $ui.SecretSettings.Content } else { '解密导入' }
    $p.FindName('Heading').Text = $p.Title
    $p.FindName('OK').Style = $window.Resources[[Windows.Controls.Button]]
    $p.FindName('Cancel').Style = $window.Resources[[Windows.Controls.Button]]
    if ($Setup) {
        $p.FindName('Help').Text = '至少 8 位，建议使用 20 位以上的随机密码。此电脑将记住密码，备份时自动加密已保存的账号及本地模型配置（含网关密钥）。修改后，已复制到其他地方的旧包仍需原密码。'
        $p.FindName('OK').Content = '保存密码'
    } else {
        $p.FindName('Help').Text = '请输入来源电脑设置的传输密码。解密后按备份时间合并，保留较新的账号和模型备份，模型需手动恢复。本机账号目录仍为明文。'
        $p.FindName('Label').Text = '解密密码'
        $p.FindName('Repeat').Visibility = 'Collapsed'
        $p.FindName('OK').Content = '解密并合并'
    }
    return $p
}
function Invoke-PasswordWindow([bool]$Setup,[string]$SourceFile='') {
    $prompt = New-PasswordWindow $Setup
    $box = $prompt.FindName('Secret')
    $again = $prompt.FindName('Confirm')
    $notice = $prompt.FindName('Error')
    $ok = $prompt.FindName('OK')
    $prompt.Add_ContentRendered({ [void]$box.Focus() })
    $ok.Add_Click({
        $secret = $box.SecurePassword
        try {
            if (!$secret.Length) { $notice.Text='请输入密码。'; return }
            if ($Setup -and $secret.Length -lt 8) { $notice.Text='传输密码至少需要 8 位。'; return }
            if ($Setup -and ![string]::Equals($box.Password,$again.Password,[StringComparison]::Ordinal)) {
                $notice.Text='两次输入的密码不一致。'; return
            }
            $prompt.Cursor = 'Wait'
            if ($Setup) {
                Set-TransferPassword $secret
                Update-TransferLabel
                $prompt.Tag = '设置已保存'
            } else {
                $prompt.Tag = Import-TransferPack $SourceFile $secret
            }
            $prompt.DialogResult = $true
        } catch {
            $notice.Text = Get-Message $_
            $box.Clear()
            $again.Clear()
            [void]$box.Focus()
        } finally {
            $secret.Dispose()
            $prompt.Cursor = $null
        }
    })
    try {
        if (!$prompt.ShowDialog()) { return }
        if ($Setup) {
            if ([IO.File]::Exists((Get-TransferFile))) { Set-Status '密码已保存，已重新生成加密包。跨电脑只需复制 .cxpack 文件。' }
            else { Set-Status '密码已保存。下次点击「备份账号和部署」会自动生成加密包。' }
        } else {
            $s = $prompt.Tag
            Refresh-Accounts
            Sync-AfterChange "已解密  新增 $($s.Added)  更新 $($s.Updated)  跳过 $($s.Skipped)  失败 $($s.Failed)  $($s.Model)" ($s.Failed -gt 0)
        }
    } finally { $box.Clear(); $again.Clear() }
}
function Invoke-Import {
    $dialog = [Microsoft.Win32.OpenFileDialog]::new()
    $dialog.Title = '选择需要解密的账号备份包'
    $dialog.Filter = '加密备份包|*.cxpack'
    if ($dialog.ShowDialog($window)) { Invoke-PasswordWindow $false $dialog.FileName }
}
function Invoke-PlainImport {
    $dialog = [Microsoft.Win32.OpenFileDialog]::new()
    $dialog.Title = '导入旧版明文账号'
    $dialog.Filter = '明文账号|*.json'
    if (!$dialog.ShowDialog($window)) { return }
    try {
        Import-PortableAccount $dialog.FileName
        Refresh-Accounts
        Sync-AfterChange '已导入旧版明文账号。'
    } catch { Set-Status (Get-Message $_) $true }
}
function Show-TransferFile {
    try {
        if (!(Test-TransferReady)) { Set-Status '请先设置一次传输密码。' $true; return }
        if (!(Sync-TransferPack)) { Set-Status '请先备份账号或 OllaLink 本地模型。' $true; return }
        $file = Get-TransferFile
        Start-Process explorer.exe -ArgumentList ('/select,"' + $file + '"')
        Set-Status '加密包已更新。请只复制选中的 accounts.cxpack，勿复制明文目录。'
    } catch { Set-Status '无法更新传输包，请检查本机账号文件和目录权限。' $true }
}
