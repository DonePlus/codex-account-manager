# Run potentially slow UNC reads on a worker, with only one writer at a time.
function Start-AccountMerge($Source,$Destination) {
    $worker = [PowerShell]::Create()
    try {
        $code = {
            param($basePath,$sourceFolder,$destinationFolder)
            . (Join-Path $basePath 'account-core.ps1')
            $script:vault = $destinationFolder
            Merge-AccountFolder $sourceFolder
        }
        [void]$worker.AddScript($code.ToString()).AddArgument($PSScriptRoot).AddArgument($Source).AddArgument($Destination)
        return @{ Worker=$worker; Handle=$worker.BeginInvoke() }
    } catch { $worker.Dispose(); throw }
}
function Invoke-FolderImport {
    if ($pending -or $importJob) { return }
    try {
        $owner = [Windows.Interop.WindowInteropHelper]::new($window).Handle
        $shell = New-Object -ComObject Shell.Application
        $selection = $shell.BrowseForFolder($owner.ToInt32(),'选择另一台电脑的 accounts 文件夹（支持输入共享路径）。重复账号保留修改时间较新的文件。',0x51)
        if (!$selection) { return }
        $source = $selection.Self.Path
        if (!$source) { return }
        $script:batch = $null
        Stop-LimitRequest
        $window.Content.IsEnabled = $false
        Set-Status '正在合并账号，请稍候…'
        $script:importJob = Start-AccountMerge $source $vault
    } catch {
        $window.Content.IsEnabled = $true
        Refresh-Accounts
        Set-Status '无法打开文件夹或启动导入，请检查路径。' $true
    }
}
function Complete-AccountMerge {
    if (!$importJob.Handle.IsCompleted) { return }
    try {
        $output = $importJob.Worker.EndInvoke($importJob.Handle)
        if ($importJob.Worker.HadErrors -or $output.Count -ne 1) { throw '导入失败' }
        $summary = $output[0]
        $message = "批量导入完成    新增 $($summary.Added)    更新 $($summary.Updated)    跳过 $($summary.Skipped)    失败 $($summary.Failed)"
        $failed = $summary.Failed -gt 0
    } catch {
        $message = '无法合并，请选择另一份 accounts 文件夹并检查共享权限。'
        $failed = $true
    } finally {
        $importJob.Worker.Dispose()
        $script:importJob = $null
        $window.Content.IsEnabled = $true
    }
    Refresh-Accounts
    if ($summary.Added -or $summary.Updated) { Sync-AfterChange $message $failed }
    else { Set-Status $message $failed }
}