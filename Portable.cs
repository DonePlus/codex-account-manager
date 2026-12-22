using System;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("Codex 账号管理器")]
[assembly: AssemblyProduct("Codex 账号管理器")]
[assembly: AssemblyVersion("1.0.0.0")]

internal static class Portable
{
    // Only the explicit, build-time resource list is unpacked. User data always stays beside the EXE.
    [STAThread]
    private static int Main(string[] args)
    {
        bool test = args.Length == 1 && args[0] == "--self-test";
        string home = AppDomain.CurrentDomain.BaseDirectory;
        string temp = Path.Combine(Path.GetTempPath(), "CodexManager-" + Guid.NewGuid().ToString("N"));
        var files = new List<string>();
        try {
            var assembly = Assembly.GetExecutingAssembly();
            Directory.CreateDirectory(temp);
            foreach (string name in assembly.GetManifestResourceNames()) {
                if (!name.StartsWith("Payload.", StringComparison.Ordinal)) continue;
                string path = Path.GetFullPath(Path.Combine(temp, name.Substring(8).Replace("__", "\\")));
                if (!path.StartsWith(temp + "\\", StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Invalid package path");
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                using (var input = assembly.GetManifestResourceStream(name))
                using (var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                    files.Add(path);
                    input.CopyTo(output);
                }
            }
            var state = InitialSessionState.CreateDefault();
            state.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.RemoteSigned;
            using (var runspace = RunspaceFactory.CreateRunspace(state))
            using (var ps = PowerShell.Create()) {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                ps.Runspace = runspace;
                if (test) {
                    ps.AddScript(@"
                        param($root,$homeDir)
                        . (Join-Path $root 'manager.ps1') -TestOnly -PortableRoot $homeDir
                        if ($vault -ne (Join-Path $homeDir 'data\accounts')) { throw 'account root' }
                        if ($cacheDir -ne (Join-Path $homeDir 'data\limits')) { throw 'cache root' }
                        if (!$ui.Bulk -or !$window.Icon) { throw 'missing assets' }
                        $meter = New-Meter
                        Update-Meter $meter @{usedPercent=0;windowDurationMins=10080} 0
                        if ($meter.DayPart.Text -ne '7 天' -or $meter.StartTime.Text -ne '—' -or $meter.EndTime.Text -ne '—') { throw 'unused meter' }
                        $cacheDir = Join-Path $root 'limits'
                        Initialize-RefreshSettings
                        if (!$ui.AutoRefresh.IsChecked -or !$ui.Interval.Text) { throw 'refresh controls' }
                        try {
                            $ui.Interval.Text = '17'
                            Submit-RefreshInterval
                            Initialize-RefreshSettings
                            if ($refreshMinutes -ne 17) { throw 'refresh settings' }
                        } finally { [IO.File]::Delete($refreshFile) }
                        $secret=ConvertTo-SecureString 'selftest' -AsPlainText -Force
                        $encrypted=[TransferPack]::Seal([byte[]](42,38),$secret)
                        if ([TransferPack]::Open($encrypted,$secret)[0] -ne 42) { throw 'package self-test' }
                        $secret.Dispose()
                        if (!(New-PasswordWindow $true).FindName('Confirm')) { throw 'password UI' }
                        Set-ManagerAppId
                        try {
                            Start-ManagerTray
                            $small = New-Meter -Compact
                            Update-Meter $small @{usedPercent=0;windowDurationMins=300} 0
                            if ($small.Period.Text -ne '5小时' -or $small.Countdown.Text -ne '05:00:00') { throw 'compact meter' }
                            $ui.OpacitySlider.Value = 70
                            if (!$board.AllowsTransparency -or $board.FindName('Glass').Opacity -ne 0.7 -or $board.Opacity -ne 1) { throw 'glass opacity' }
                            $board.Opacity = 0
                            $r = [ManagerShell]::IconBounds($notifyIcon)
                            $point = [Drawing.Point]::new($r.Left + 2, $r.Top + 2)
                            Show-Board $point
                            if (!$board.IsVisible) { throw 'board hidden' }
                            if (!$r.IsEmpty -and !$boardAnchor.Equals($r)) { throw 'icon bounds' }
                            $pinItem.PerformClick()
                            if (!$boardPinned -or !$ui.PinBoard.IsChecked -or !$board.Topmost) { throw 'pin board' }
                            $board.Width = 480
                            $board.Height = 360
                            Start-BoardHover
                            Hide-Board
                            if ($hoverTimer.IsEnabled -or !$board.IsVisible) { throw 'hover while pinned' }
                            $pinItem.PerformClick()
                            if ($board.IsVisible -or $boardPinned) { throw 'unpin board' }
                            Show-Board $point
                            if (!$board.IsVisible -or $board.Width -ne $hoverWidth) { throw 'resume hover' }
                            Hide-Board
                            if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) { Find-Desktop }
                        } finally {
                            Stop-ManagerTray
                            if ($boardFile) { [IO.File]::Delete($boardFile) }
                        }
                        $testDir = Join-Path $root 'empty'
                        [void][IO.Directory]::CreateDirectory($testDir)
                        $job = Start-AccountMerge $testDir (Join-Path $root 'output')
                        try {
                            $result = $job.Worker.EndInvoke($job.Handle)
                            if ($result.Count -ne 1 -or $job.Worker.HadErrors) { throw 'merge worker' }
                        } finally { $job.Worker.Dispose(); [IO.Directory]::Delete($testDir) }
                    ").AddArgument(temp).AddArgument(home);
                } else {
                    ps.AddCommand(Path.Combine(temp, "manager.ps1")).AddParameter("PortableRoot", home);
                }
                ps.Invoke();
                if (test && ps.HadErrors) throw ps.Streams.Error[0].Exception;
            }
            return 0;
        } catch (Exception ex) {
            if (test) {
                Console.Error.WriteLine(ex.ToString());
            } else {
                MessageBox.Show("启动或运行失败，请检查 Windows PowerShell 5.1 和临时目录权限。\n" +
                    ex.GetType().Name, "Codex 账号管理器", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            return 1;
        } finally {
            // Do not recurse into anything added by a different process.
            foreach (string path in files) { try { File.Delete(path); } catch (IOException) {} catch (UnauthorizedAccessException) {} }
            foreach (string dir in new string[] { "icons", "fonts", "" }) {
                try { Directory.Delete(Path.Combine(temp, dir), false); } catch (IOException) {} catch (UnauthorizedAccessException) {}
            }
        }
    }
}
