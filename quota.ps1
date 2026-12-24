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
function Get-PlanLabel($Plan) {
    if ($Plan -and $Plan -ne 'unknown' -and $Plan -match '^[a-z][a-z0-9_-]{0,23}$') {
        return ([string]$Plan).ToUpperInvariant()
    }
}
function Get-CreditLabel($Credits) {
    if ($Credits.unlimited -eq $true) { return '不限量' }
    if ([string]$Credits.balance -match '^-?\d+(\.\d+)?$') { return [string]$Credits.balance }
}
function Convert-QuotaGroup($Source,$Id) {
    $group=@{limitId=$Id}
    foreach ($slot in 'primary','secondary') {
        $bucket=$Source.$slot
        $pct=$bucket.usedPercent
        if ($null -eq $pct) { $pct=$bucket.used_percent }
        if ([string]::IsNullOrWhiteSpace([string]$pct) -or [string]$pct -notmatch '^\d+(\.\d+)?$' -or [double]$pct -gt 100) { continue }
        $duration=$bucket.windowDurationMins
        if (!$duration) { $duration=$bucket.window_minutes }
        $reset=$bucket.resetsAt
        if (!$reset) { $reset=$bucket.resets_at }
        $group[$slot]=@{usedPercent=[double]$pct;windowDurationMins=[int]$duration;resetsAt=[long]$reset}
    }
    $group.planType=Get-PlanLabel $Source.planType
    if (!$group.planType) { $group.planType=Get-PlanLabel $Source.plan_type }
    if (Get-CreditLabel $Source.credits) {
        $group.credits=@{balance=$Source.credits.balance;unlimited=($Source.credits.unlimited -eq $true)}
    }
    return $group
}
function Convert-OnlineLimits($Result,$Plan) {
    $map=$Result.rateLimitsByLimitId
    $base=$map.codex
    if (!$base) { $base=$Result.rateLimits }
    $id=if ($base.limitId) { $base.limitId } else { 'codex' }
    $data=Convert-QuotaGroup $base $id
    if (!$data.planType) { $data.planType=Get-PlanLabel $Plan }
    if (!$data.credits -and (Get-CreditLabel $Result.rateLimits.credits)) { $data.credits=$Result.rateLimits.credits }
    $names=if ($map -is [Collections.IDictionary]) { $map.Keys } elseif ($map) { $map.PSObject.Properties.Name }
    $data.extra=@(foreach ($name in $names) {
        if ($name -eq $id -or $name -eq 'codex') { continue }
        $group=Convert-QuotaGroup $map.$name $name
        $group.recordedAt=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if (!$data.planType) { $data.planType=$group.planType }
        if ($group.primary -or $group.secondary -or $group.credits) { $group }
    })
    return $data
}
# Read only the metadata and a bounded tail. An active writer can leave a partial final line.
function Read-SessionLimits($File,$Who,[long]$After,$Anchor=$null,$Tail=$null,[switch]$Incremental) {
    if (!$Tail) { $Tail=[SessionTail]::new() }
    $stream = [IO.File]::Open($File.FullName,'Open','Read','ReadWrite,Delete')
    try {
        $created=$File.CreationTimeUtc.Ticks
        $resume=$Incremental -and $Tail.CanResume($stream,$created)
        if (!$resume) {
            $head = [IO.StreamReader]::new($stream,[Text.Encoding]::UTF8,$true,4096,$true)
            try { $first = $head.ReadLine() } finally { $head.Dispose() }
            if (!$first -or $first -notmatch '"session_meta"') { return }
            $meta = ($first | ConvertFrom-Json).payload
            $Tail.Creator = $meta.creator_account_id -ceq $Who.Workspace -and $meta.creator_user_id -ceq $Who.UserId
        }
        $creator=$Tail.Creator
        if (!$creator -and !$Anchor) { return }
        $lines=$Tail.Read($stream,$created,$resume)
    } finally { $stream.Dispose() }
    $candidate=$null
    for ($i=$lines.Count-1;$i -ge 0;$i--) {
        $line=$lines[$i]
        if (!$line.Contains('"token_count"') -or !$line.Contains('"rate_limits"')) { continue }
        try {
            $event = $line | ConvertFrom-Json
            $r = $event.payload.rate_limits
            if ($event.type -ne 'event_msg' -or $event.payload.type -ne 'token_count' -or !$r) { continue }
            $instant = [DateTimeOffset]::Parse($event.timestamp)
            $stamp = $instant.ToUnixTimeSeconds()
            $ms = $instant.ToUnixTimeMilliseconds()
            if ($stamp -lt $After -or ($stamp -eq $After -and (!$Anchor.AfterMs -or $ms -le $Anchor.AfterMs))) { break }
            if ($stamp -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { continue }
            $id=if ($r.limit_id) { $r.limit_id } else { 'codex' }
            $data=Convert-QuotaGroup $r $id
            if (!$data.primary -and !$data.secondary -and !$data.credits) {
                if ($data.planType -and $creator -and $stamp -ge $Anchor.LoginTime -and $null -ne $Anchor.Extras -and $stamp -gt $Anchor.PlanTime) {
                    $Anchor.Plan=$data.planType
                    $Anchor.PlanTime=$stamp
                }
                continue
            }
            if ($id -ne 'codex') {
                if ($creator -and $stamp -ge $Anchor.LoginTime -and $null -ne $Anchor.Extras -and $stamp -gt $Anchor.Extras[$id].recordedAt) {
                    $data.recordedAt=$stamp
                    $Anchor.Extras[$id]=$data
                }
                continue
            }
            if ($candidate) { continue }
            # A resumed thread keeps its original creator. Reject conflicting
            # active windows even when the thread was created by this login.
            $matched=@()
            $exact=$false
            foreach ($slot in 'primary','secondary') {
                $old=$Anchor.Data.$slot
                if (!$old -or $old.resetsAt -le $stamp -or $old.usedPercent -eq 0) { continue }
                if (!$data[$slot]) { return }
                # Successive snapshots of the same reset can round to adjacent seconds.
                $delta=[Math]::Abs([long]$old.resetsAt-[long]$data[$slot].resetsAt)
                if ($delta -gt 1 -or $old.windowDurationMins -ne $data[$slot].windowDurationMins) { return }
                if ($delta -eq 0) { $exact=$true }
                $matched+=$slot
            }
            if (!$creator) {
                # A single approximate timestamp cannot identify a resumed login.
                if ((!$exact -and $matched.Count -lt 2) -or $stamp -lt $Anchor.LoginTime) { return }
                foreach ($other in $Anchor.Others) {
                    foreach ($slot in $matched) {
                        if ([Math]::Abs([long]$other.$slot.resetsAt-[long]$data[$slot].resetsAt) -le 1) { return }
                    }
                }
            }
            $candidate=@{Time=$stamp;TimeMs=$ms;Data=$data}
            if (!$creator -or $null -eq $Anchor.Extras) { break }
        } catch { continue }
    }
    return $candidate
}
function Stop-SessionWatch {
    if ($sessionWatch) { $sessionWatch.Dispose(); $script:sessionWatch=$null }
    $script:sessionTails=@{}
    $script:watchKey=$null
    $script:lastLocalScan=$null
}
function Start-SessionWatch {
    Stop-SessionWatch
    $script:nextLocalRead=[DateTime]::UtcNow
    if (!$live.UserId -or !$live.Workspace) { return }
    $dir=Join-Path $rootDir 'sessions'
    if (![IO.Directory]::Exists($dir)) { return }
    try {
        $script:sessionWatch=[SessionChanges]::new($dir)
        $script:watchKey=$live.Key
    } catch { $script:sessionWatch=$null }
}
function Receive-SessionChanges {
    if ($pending -or $importJob -or !$live.UserId -or !$live.Workspace) { return }
    $due=[DateTime]::UtcNow -ge $nextLocalRead
    if ($sessionWatch -and ($sessionWatch.Failed -or $watchKey -ne $live.Key)) {
        Start-SessionWatch
        $due=$true
    }
    if ($due -and !$sessionWatch) { Start-SessionWatch }
    if ($sessionWatch) {
        $paths=$sessionWatch.Drain($sessionTails)
        if ($paths.Count) { Update-LocalLimits -Paths $paths }
    }
    if ($due) { Update-LocalLimits }
}
function Update-LocalLimits([string[]]$Paths) {
    $incremental=$Paths.Count -gt 0
    if (!$incremental) { $script:nextLocalRead=[DateTime]::UtcNow.AddSeconds(30) }
    if (!$live.UserId -or !$live.Workspace -or $pending -or $importJob) { return }
    try {
        if ((Get-CurrentDeployment).Key -ne $live.Key) { return }
        $cached=Get-Limits $live.Key
        $after=[long]$cached.Time
        $anchorInfo=@{
            Data=$cached.Data
            AfterMs=$cached.TimeMs
            Extras=@{}
            LoginTime=[DateTimeOffset]::new([IO.File]::GetLastWriteTimeUtc($authFile)).ToUnixTimeSeconds()
            Others=@(foreach ($row in $displayRows) {
                if ($row.Key -ne $live.Key) { (Get-Limits $row.Key).Data }
            })
        }
        $best=$null
        if ($incremental) {
            $files=Get-Item -LiteralPath $Paths -ErrorAction SilentlyContinue | Where-Object { !$_.PSIsContainer }
        } else {
            $files=Get-ChildItem -Path (Join-Path $rootDir 'sessions\*\*\*\*.jsonl') -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 20
            $signature = $live.Key + ':' + $after + ':' + (@($files | ForEach-Object { $_.FullName + $_.LastWriteTimeUtc.Ticks + ':' + $_.Length }) -join '|')
            if ($signature -eq $script:lastLocalScan) { return }
        }
        $retry=$false
        foreach ($file in $files) {
            if (!$incremental -and [DateTimeOffset]::new($file.LastWriteTimeUtc).ToUnixTimeSeconds() -lt $cached.Time) { break }
            $cursor=$null
            if ($sessionWatch -and $watchKey -eq $live.Key) {
                if ($sessionTails.Count -gt 128) { $sessionTails.Clear() }
                if (!$sessionTails[$file.FullName]) { $sessionTails[$file.FullName]=[SessionTail]::new() }
                $cursor=$sessionTails[$file.FullName]
            }
            try { $candidate=Read-SessionLimits $file $live ([long]$cached.Time) $anchorInfo $cursor -Incremental:$incremental } catch { $retry=$true; continue }
            if ($candidate -and (!$best -or $candidate.TimeMs -gt $best.TimeMs)) { $best=$candidate; $after=$candidate.Time }
        }
        if (($best -or $anchorInfo.Extras.Count -or $anchorInfo.Plan) -and (Get-CurrentDeployment).Key -eq $live.Key) {
            $data=if ($best) { $best.Data } else {
                @{primary=$cached.Data.primary;secondary=$cached.Data.secondary;credits=$cached.Data.credits;planType=$cached.Data.planType}
            }
            if ($anchorInfo.PlanTime -gt $after) { $data.planType=$anchorInfo.Plan }
            if (!$data.planType) { $data.planType=$cached.Data.planType }
            foreach ($prior in $cached.Data.extra) {
                if ($prior.limitId -and [long]$prior.recordedAt -gt [long]$anchorInfo.Extras[$prior.limitId].recordedAt) {
                    $anchorInfo.Extras[$prior.limitId]=$prior
                }
            }
            $data.extra=@($anchorInfo.Extras.Values | Sort-Object { $_.recordedAt } -Descending)
            if (!$data.planType -and $data.extra.Count) { $data.planType=$data.extra[0].planType }
            if (!$after) { $after=[Math]::Max([long]$anchorInfo.PlanTime,[long]$data.extra[0].recordedAt) }
            Save-Limits $live.Key $data $after -KeepSource:(!$best -and $null -ne $cached) -TimeMs $best.TimeMs -Realtime:$incremental
        }
        if (!$incremental -and !$retry) { $script:lastLocalScan=$signature }
        if ($retry) { $script:lastLocalScan=$null }
    } catch { $script:lastLocalScan=$null }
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
                if (!$account) { throw '客户端未返回 ChatGPT 登录，无法查询额度。' }
                if ($rpc.Who.Email -and $account.email -ne $rpc.Who.Email) { throw '客户端与备份账号不同，未写入额度。请核对登录后重新备份。' }
                $rpc.Plan=$account.planType
                $p.StandardInput.WriteLine('{"id":3,"method":"account/rateLimits/read"}')
            }
            3 {
                if (!$rpc.Dir -and (Get-LiveAccount).Key -ne $rpc.Who.Key) { throw '账号已变化，请刷新。' }
                return Convert-OnlineLimits $msg.result $rpc.Plan
            }
        }
    }
}
