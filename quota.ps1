# Saved accounts only use an isolated app-server with ephemeral credentials.
function Remove-QueryHome([string]$Path) {
    if (!$Path) { return }
    $base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($Path) -ne $base -or [IO.Path]::GetFileName($Path) -notmatch '^codex-quota-[0-9a-f]{32}$') { throw '查询目录无效。' }
    if ([IO.Directory]::Exists($Path)) { Remove-Item -LiteralPath $Path -Recurse -Force }
}
function Send-ExternalAccount {
    $bytes = Read-SavedAccount $rpc.Who.Key
    $identity = Read-Identity $bytes
    if ($identity.Key -ne $rpc.Who.Key) { throw '账号与备份不匹配。' }
    $data = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff) | ConvertFrom-Json
    $params = @{type='chatgptAuthTokens'; accessToken=$data.tokens.access_token; chatgptAccountId=$data.tokens.account_id}
    $req = @{id=4; method='account/login/start'; params=$params}
    $rpc.Process.StandardInput.WriteLine((ConvertTo-Json -InputObject $req -Compress -Depth 4))
}
$script:rpc = $null
# Read only the metadata and a bounded tail. An active writer can leave a partial final line.
function Read-SessionLimits($File,$Who,[long]$After,$Anchor=$null) {
    $stream = [IO.File]::Open($File.FullName,'Open','Read','ReadWrite,Delete')
    try {
        $head = [IO.StreamReader]::new($stream,[Text.Encoding]::UTF8,$true,4096,$true)
        try { $first = $head.ReadLine() } finally { $head.Dispose() }
        if (!$first -or $first -notmatch '"session_meta"') { return }
        $meta = ($first | ConvertFrom-Json).payload
        $creator = $meta.creator_account_id -ceq $Who.Workspace -and $meta.creator_user_id -ceq $Who.UserId
        if (!$creator -and !$Anchor) { return }
        $stream.Position = [Math]::Max(0L,$stream.Length-524288)
        $tail = [IO.StreamReader]::new($stream)
        try {
            [void]$tail.ReadLine()
            $lines = $tail.ReadToEnd().Split([char]10)
        } finally { $tail.Dispose() }
    } finally { $stream.Dispose() }
    for ($i=$lines.Count-1;$i -ge 0;$i--) {
        $line=$lines[$i]
        if (!$line.Contains('"token_count"') -or !$line.Contains('"rate_limits"')) { continue }
        try {
            $event = $line | ConvertFrom-Json
            $r = $event.payload.rate_limits
            if ($event.type -ne 'event_msg' -or $event.payload.type -ne 'token_count' -or $r.limit_id -ne 'codex') { continue }
            $stamp = [DateTimeOffset]::Parse($event.timestamp).ToUnixTimeSeconds()
            if ($stamp -le $After) { return }
            if ($stamp -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { continue }
            $data=@{}
            foreach ($slot in 'primary','secondary') {
                $b=$r.$slot
                if ($null -eq $b.used_percent -or $b.window_minutes -le 0) { continue }
                $used=[double]$b.used_percent
                if ($used -lt 0 -or $used -gt 100) { continue }
                $data[$slot]=@{usedPercent=$used;windowDurationMins=[int]$b.window_minutes;resetsAt=[long]$b.resets_at}
            }
            if (!$data.Count) { continue }
            # A resumed thread keeps its original creator. Reject conflicting
            # active windows even when the thread was created by this login.
            $matched=@()
            foreach ($slot in 'primary','secondary') {
                $old=$Anchor.Data.$slot
                if (!$old -or $old.resetsAt -le $stamp -or $old.usedPercent -eq 0) { continue }
                if (!$data[$slot]) { return }
                if ($old.resetsAt -ne $data[$slot].resetsAt -or $old.windowDurationMins -ne $data[$slot].windowDurationMins) { return }
                $matched+=$slot
            }
            if (!$creator) {
                if (!$matched.Count -or $stamp -lt $Anchor.LoginTime) { return }
                foreach ($other in $Anchor.Others) {
                    foreach ($slot in $matched) {
                        if ($other.$slot.resetsAt -eq $data[$slot].resetsAt) { return }
                    }
                }
            }
            return @{Time=$stamp;Data=$data}
        } catch { continue }
    }
}
function Update-LocalLimits {
    $script:nextLocalRead=[DateTime]::UtcNow.AddSeconds(3)
    if ($autoRefresh -or !$live.UserId -or !$live.Workspace -or $batch -or $rpc -or $pending -or $importJob) { return }
    try {
        if ((Get-LiveAccount).Key -ne $live.Key) { return }
        $cached=Get-Limits $live.Key
        $after=[long]$cached.Time
        $anchorInfo=@{
            Data=$cached.Data
            LoginTime=[DateTimeOffset]::new([IO.File]::GetLastWriteTimeUtc($authFile)).ToUnixTimeSeconds()
            Others=@(foreach ($row in $displayRows) {
                if ($row.Key -ne $live.Key) { (Get-Limits $row.Key).Data }
            })
        }
        $best=$null
        $files=Get-ChildItem -Path (Join-Path $rootDir 'sessions\*\*\*\*.jsonl') -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 20
        $signature = $live.Key + ':' + $after + ':' + (@($files | ForEach-Object { $_.FullName + $_.LastWriteTimeUtc.Ticks + ':' + $_.Length }) -join '|')
        if ($signature -eq $script:lastLocalScan) { return }
        $retry=$false
        foreach ($file in $files) {
            if ([DateTimeOffset]::new($file.LastWriteTimeUtc).ToUnixTimeSeconds() -le $after) { break }
            try { $candidate=Read-SessionLimits $file $live $after $anchorInfo } catch { $retry=$true; continue }
            if ($candidate) { $best=$candidate; $after=$candidate.Time }
        }
        if ($best -and (Get-LiveAccount).Key -eq $live.Key) { Save-Limits $live.Key $best.Data $best.Time }
        if (!$retry) { $script:lastLocalScan=$signature }
    } catch { return }
}
function Stop-LimitRequest {
    if (!$rpc) { return }
    $p = $rpc.Process
    try {
        if (!$p.HasExited) {
            $p.StandardInput.Close()
            if (!$p.WaitForExit(1200)) { $p.Kill(); [void]$p.WaitForExit(1000) }
        }
    } finally {
        $dir = $rpc.Dir
        $p.Dispose()
        $script:rpc = $null
        Remove-QueryHome $dir
    }
}
function Start-LimitRequest($Who,[bool]$Saved=$false) {
    if ($rpc -or !$Who) { return }
    if (!$cliPath -or !(Test-Path -LiteralPath $cliPath)) { throw '找不到额度查询组件。' }
    $p = [Diagnostics.Process]::new()
    $i = $p.StartInfo
    $i.FileName = $cliPath
    $i.Arguments = 'app-server --listen stdio://'
    $i.WorkingDirectory = $env:USERPROFILE
    $i.CreateNoWindow = $true
    $i.UseShellExecute = $false
    $i.RedirectStandardInput = $true
    $i.RedirectStandardOutput = $true
    $i.RedirectStandardError = $true
    $i.StandardOutputEncoding = [Text.Encoding]::UTF8
    Set-CodexProxy $i (Get-CodexProxy)
    $dir = $null
    if ($Saved) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('codex-quota-'+[guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($dir)
        $i.WorkingDirectory = $dir
        $i.EnvironmentVariables['CODEX_HOME'] = $dir
        foreach ($var in 'OPENAI_API_KEY','CODEX_API_KEY','OPENAI_BASE_URL','CODEX_AUTH_JSON') { $i.EnvironmentVariables.Remove($var) }
        $i.Arguments += ' -c cli_auth_credentials_store=ephemeral'
    }
    try { [void]$p.Start() } catch { $p.Dispose(); Remove-QueryHome $dir; throw }
    $script:rpc = @{ Process=$p; Who=$Who; Dir=$dir; Deadline=[DateTime]::UtcNow.AddSeconds(25) }
    $p.BeginErrorReadLine()
    $p.StandardInput.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"local_account_manager","title":"Account Manager","version":"1.0.0"},"capabilities":{"experimentalApi":true}}}')
    $rpc.Line = $p.StandardOutput.ReadLineAsync()
}
function Receive-LimitResult {
    if (!$rpc) { return }
    if ([DateTime]::UtcNow -gt $rpc.Deadline) { throw '额度查询超时。' }
    $p = $rpc.Process
    for ($n=0; $n -lt 20 -and $rpc.Line.IsCompleted; $n++) {
        $line = $rpc.Line.GetAwaiter().GetResult()
        if (!$line) { throw '额度查询组件已退出。' }
        $rpc.Line = $p.StandardOutput.ReadLineAsync()
        $msg = $line | ConvertFrom-Json
        if ($msg.method -eq 'account/chatgptAuthTokens/refresh') { throw '需要重新授权并更新备份。' }
        if ($msg.method -or $null -eq $msg.id) { continue }
        if ($msg.error) {
            if ($msg.error.message -match '401|unauthorized|invalid_grant|not logged in|refresh_token') { throw '需要重新授权并更新备份。' }
            throw '暂时无法获取额度，请检查网络或登录状态。'
        }
        switch ($msg.id) {
            1 {
                $p.StandardInput.WriteLine('{"method":"initialized","params":{}}')
                if ($rpc.Dir) { Send-ExternalAccount }
                else { $p.StandardInput.WriteLine('{"id":2,"method":"account/read","params":{"refreshToken":false}}') }
            }
            4 {
                if (!$rpc.Dir -or $msg.result.type -ne 'chatgptAuthTokens') { throw '查询组件不支持独立授权。' }
                $p.StandardInput.WriteLine('{"id":2,"method":"account/read","params":{"refreshToken":false}}')
            }
            2 {
                $account = $msg.result.account
                if (!$account -or ($rpc.Who.Email -and $account.email -ne $rpc.Who.Email)) { throw '客户端账号不匹配或未登录。' }
                $p.StandardInput.WriteLine('{"id":3,"method":"account/rateLimits/read"}')
            }
            3 {
                if (!$rpc.Dir -and (Get-LiveAccount).Key -ne $rpc.Who.Key) { throw '账号已变化，请刷新。' }
                $limits = $msg.result.rateLimitsByLimitId.codex
                if (!$limits) { $limits = $msg.result.rateLimits }
                if (!$limits.primary -and !$limits.secondary) { throw '当前套餐没有可显示的额度窗口。' }
                return $limits
            }
        }
    }
}
