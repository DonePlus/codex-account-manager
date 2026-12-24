# Windows PowerShell 5.1. No auth material is passed on a command line.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\codex-switch.ps1" -Command library
$script:rootDir = if ($env:CODEX_HOME) { [IO.Path]::GetFullPath($env:CODEX_HOME) } else { Get-CodexDir }
$script:authFile = Join-Path $rootDir 'auth.json'
$script:vault = Join-Path $PSScriptRoot 'data\accounts'
$script:cacheDir = Join-Path $PSScriptRoot 'data\limits'
$script:quota = @{}

function Write-AtomicFile([string]$Path,[byte[]]$Bytes,$ModifiedUtc=$null) {
    $dir = [IO.Path]::GetDirectoryName($Path)
    [void][IO.Directory]::CreateDirectory($dir)
    $tmp = Join-Path $dir ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllBytes($tmp,$Bytes)
        if ($null -ne $ModifiedUtc) { [IO.File]::SetLastWriteTimeUtc($tmp,$ModifiedUtc) }
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,[NullString]::Value) }
        else { [IO.File]::Move($tmp,$Path) }
    } finally { [IO.File]::Delete($tmp) }
}
function Read-Identity([byte[]]$Bytes) {
    try { $data = [Text.Encoding]::UTF8.GetString($Bytes).TrimStart([char]0xfeff) | ConvertFrom-Json }
    catch { throw '登录文件无法解析，未更改任何账号。' }
    $t = $data.tokens
    if (!$t.account_id -or !$t.access_token -or !$t.refresh_token -or ($data.auth_mode -and $data.auth_mode -ne 'chatgpt')) {
        throw '只支持文件方式保存的 ChatGPT 登录账号，请先在 Codex 登录。'
    }
    $claims = Get-JwtClaims $t.id_token
    $access = Get-JwtClaims $t.access_token
    $email = [string]$claims.email
    if (!$email) { $email = [string]$access.'https://api.openai.com/profile'.email }
    $owner = [string]$claims.sub
    if (!$owner) { $owner = [string]$t.login_owner_id }
    if (!$owner) { $owner = $email.ToLowerInvariant() }
    if (!$owner) { throw '缺少用户标识，无法安全地区分账号。' }
    $key = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes("$owner|$($t.account_id)"))
    $label = if ($email) { $email } else { 'ChatGPT 用户' }
    $userId = $access.'https://api.openai.com/auth'.chatgpt_user_id
    if (!$userId) { $userId = $claims.'https://api.openai.com/auth'.chatgpt_user_id }
    $plan=$access.'https://api.openai.com/auth'.chatgpt_plan_type
    if (!$plan) { $plan=$claims.'https://api.openai.com/auth'.chatgpt_plan_type }
    [pscustomobject]@{ Key=$key; Email=$email; Label=$label; Digest=(Get-Sha256Hex $Bytes); UserId=$userId; Workspace=$t.account_id; PlanType=$plan }
}
function Get-LiveAccount([switch]$AllowConfigOnly) {
    $config = Join-Path $rootDir 'config.toml'
    if ([IO.File]::Exists($config) -and [IO.File]::ReadAllText($config) -match '(?m)^\s*cli_auth_credentials_store\s*=\s*["''](keyring|auto|ephemeral)["'']') {
        if ($AllowConfigOnly) { return }
        throw '当前凭据存储不是明确的文件模式，无法安全切换。'
    }
    if ([IO.File]::Exists($authFile)) {
        $bytes = [IO.File]::ReadAllBytes($authFile)
        if ($AllowConfigOnly) {
            $auth = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff) | ConvertFrom-Json
            if ($auth.auth_mode -eq 'apikey' -or (!$auth.tokens -and $auth.OPENAI_API_KEY)) { return }
        }
        Read-Identity $bytes
    }
}
function Save-LiveAccount($Expected) {
    $live = Get-LiveAccount
    if (!$live) { throw '没有找到 auth.json，请先登录 Codex。' }
    $bytes = [IO.File]::ReadAllBytes($authFile)
    $who = Read-Identity $bytes
    if ($Expected.Key -ne $who.Key -or $live.Key -ne $who.Key) { throw '当前账号已变化，请刷新。' }
    Write-AtomicFile (Join-Path $vault "$($who.Key).json") $bytes
    return $who
}
function Read-SavedAccount([string]$Key) {
    if ($Key -notmatch '^[a-f0-9]{64}$') { throw '账号编号无效。' }
    $raw = [IO.File]::ReadAllBytes((Join-Path $vault "$Key.json"))
    if ((Read-Identity $raw).Key -ne $Key) { throw '账号与备份不符。' }
    return ,$raw
}
function Add-PortableAccount([byte[]]$Raw) {
    $who = Read-Identity $Raw
    $pathOut = Join-Path $vault "$($who.Key).json"
    if ([IO.File]::Exists($pathOut)) { throw '已保存该账号，未用旧备份覆盖。' }
    Write-AtomicFile $pathOut $Raw
}
function Import-PortableAccount($Path,$Password) {
    if ([IO.Path]::GetExtension($Path) -eq '.json') {
        if ([IO.FileInfo]::new($Path).Length -gt 1MB) { throw '登录文件过大。' }
        Add-PortableAccount ([IO.File]::ReadAllBytes($Path))
        return
    }
    $cipher = [IO.File]::ReadAllBytes($Path)
    if ($cipher.Length -gt 8MB -or $cipher.Length -lt 41 -or [BitConverter]::ToInt32($cipher,4) -ne $script:Iterations) { throw '备份包不受支持。' }
    $plain = Unprotect-Bytes -Cipher $cipher -Password $Password
    $zip = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($plain),'Read')
    try {
        $entry = $zip.GetEntry('auth.json')
        if (!$entry -or $entry.Length -gt 1MB) { throw '登录文件无效。' }
        $ms = [IO.MemoryStream]::new()
        $entry.Open().CopyTo($ms)
        Add-PortableAccount $ms.ToArray()
    } finally { $zip.Dispose() }
}
function Merge-AccountRecord($Key,[byte[]]$Raw,$Stamp,$Result) {
    $path = Join-Path $vault "$Key.json"
    $existing = [IO.File]::Exists($path)
    if ($existing -and [IO.File]::GetLastWriteTimeUtc($path) -ge $stamp) {
        $result.Skipped++
        return
    }
    Write-AtomicFile $path $raw $stamp
    if ($existing) { $result.Updated++ } else { $result.Added++ }
}
function Merge-AccountFolder([string]$Source) {
    $sourceDir = [IO.DirectoryInfo]::new($Source)
    if (!$sourceDir.Exists) { throw '找不到来源目录，请检查路径或共享权限。' }
    if ($sourceDir.FullName.TrimEnd('\') -eq [IO.Path]::GetFullPath($vault).TrimEnd('\')) {
        throw '请选择另一份 accounts 目录。'
    }
    $result = [pscustomobject]@{ Added=0; Updated=0; Skipped=0; Failed=0 }
    # Newest valid backup wins even if a copy was renamed.
    $files = $sourceDir.GetFiles('*.json') | Sort-Object @{Expression='LastWriteTimeUtc';Descending=$true},Name
    foreach ($f in $files) {
        try {
            if ($f.Length -gt 1MB -or $f.Length -eq 0 -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw '无效备份文件'
            }
            $stamp = $f.LastWriteTimeUtc
            $raw = [IO.File]::ReadAllBytes($f.FullName)
            $who = Read-Identity $raw
            $f.Refresh()
            if (!$f.Exists -or $f.LastWriteTimeUtc -ne $stamp -or $f.Length -ne $raw.Length) { throw '读取期间文件已变化' }
            Merge-AccountRecord $who.Key $raw $stamp $result
        } catch { $result.Failed++ }
    }
    return $result
}
function Install-Account($Expected,$TargetKey) {
    $target = Read-SavedAccount $TargetKey
    $old = Get-LiveAccount
    if ($old.Key -ne $Expected.Key -or $old.Key -eq $TargetKey) { throw '当前账号已变化，请刷新。' }
    # A newer imported copy must survive leaving an older live session.
    $previous = $null
    $previousTime = $null
    if ($old) {
        $previousTime = [IO.File]::GetLastWriteTimeUtc($authFile)
        $previous = [IO.File]::ReadAllBytes($authFile)
        if ((Get-Sha256Hex $previous) -ne $old.Digest) { throw '登录文件已变化，请重试。' }
        $oldFile = Join-Path $vault "$($old.Key).json"
        if (![IO.File]::Exists($oldFile) -or [IO.File]::GetLastWriteTimeUtc($oldFile) -le $previousTime) {
            Write-AtomicFile $oldFile $previous
        }
    }
    if ((Get-LiveAccount).Digest -ne $old.Digest) { throw '登录文件已变化，请重试。' }
    $txn = [pscustomobject]@{ Old=$old; Previous=$previous; PreviousTime=$previousTime; New=(Read-Identity $target) }
    Write-AtomicFile $authFile $target
    return $txn
}
function Undo-Account($Txn) {
    if ((Get-LiveAccount).Digest -ne $Txn.New.Digest) { throw '登录文件已变化，已保留当前文件，请手动切回。' }
    if ($Txn.Old) { Write-AtomicFile $authFile $Txn.Previous $Txn.PreviousTime }
    else { [IO.File]::Delete($authFile) }
}
function Find-Desktop {
    $pkg = Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
    if (!$pkg) { throw '没有找到 Windows 商店版 Codex。' }
    $entry = (Get-AppxPackageManifest $pkg).Package.Applications.Application | Where-Object Id -eq App | Select-Object -First 1
    if (!$entry.Executable) { throw '找不到桌面启动入口。' }
    $script:desktopPath = [IO.Path]::GetFullPath((Join-Path $pkg.InstallLocation $entry.Executable))
    $script:cliPath = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
    $script:appId = $pkg.PackageFamilyName + '!App'
}
function Get-DesktopProcesses {
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($desktopPath)),'codex' -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $session -and $_.Path -in @($desktopPath,$cliPath) }
}
function Get-CodexProxy([string]$Launcher = "$env:USERPROFILE\v2rayN-codex\codex-app-proxy.vbs") {
    if (![IO.File]::Exists($Launcher)) { return }
    # Read only the local loopback endpoint. Never execute the VBS.
    $source = [IO.File]::ReadAllText($Launcher)
    if ($source -notmatch '(?im)^\s*env\("HTTPS_PROXY"\)\s*=\s*"http://127\.0\.0\.1:(\d{1,5})"') { return }
    $port = [int]$Matches[1]
    if ($port -lt 1 -or $port -gt 65535) { return }
    return "127.0.0.1:$port"
}
function Set-CodexProxy($Info,$Endpoint) {
    if (!$Endpoint) { return }
    $Info.EnvironmentVariables['HTTPS_PROXY'] = "http://$Endpoint"
    $Info.EnvironmentVariables['HTTP_PROXY'] = "http://$Endpoint"
    $Info.EnvironmentVariables['ALL_PROXY'] = "socks5://$Endpoint"
    $Info.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
}
function Stop-DesktopInstances($Targets) {
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    foreach ($instance in $Targets) {
        if ($instance.Path -ne $desktopPath -or $instance.SessionId -ne $session) { continue }
        try {
            if (!$instance.HasExited) { $instance.Kill() }
        } catch {
            if (!$instance.HasExited) { throw '无法退出 Codex 桌面端，未更改账号。' }
        }
    }
}
function Open-Desktop {
    $endpoint = Get-CodexProxy
    $appAlias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
    if ($endpoint -and [IO.File]::Exists($appAlias)) {
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $appAlias
        $info.WorkingDirectory = $env:USERPROFILE
        $info.UseShellExecute = $false
        $info.Arguments = "--proxy-server=http://$endpoint"
        Set-CodexProxy $info $endpoint
        $process = [Diagnostics.Process]::Start($info)
        if ($process) { $process.Dispose() }
    } else {
        Start-Process explorer.exe -ArgumentList "shell:AppsFolder\$appId"
    }
}
function Save-Limits($Key,$Limits,[long]$LocalTime=0,[switch]$KeepSource,[long]$TimeMs=0,[switch]$Realtime) {
    $time = if ($LocalTime) { $LocalTime } else { [DateTimeOffset]::Now.ToUnixTimeSeconds() }
    $record = [pscustomobject]@{ Key=$Key; Time=$time; TimeMs=$TimeMs; Data=$Limits; Local=[bool]$LocalTime }
    $source=if (!$LocalTime) { '联网查询' } elseif ($Realtime) { '本机实时' } else { '本机缓存' }
    if ($KeepSource) {
        $record.Local=[bool]$quota[$Key].Local
        $record.TimeMs=$quota[$Key].TimeMs
        $source=$quota[$Key].Source
    }
    $json = ConvertTo-Json -InputObject $record -Depth 8 -Compress
    # Live provenance belongs to this process only. Reloaded files are cache.
    $record | Add-Member -NotePropertyName Source -NotePropertyValue $source
    $script:quota[$Key] = $record
    Write-AtomicFile (Join-Path $cacheDir "$Key.json") ([Text.Encoding]::UTF8.GetBytes($json))
}
function Get-Limits($Key) {
    if (!$quota.ContainsKey($Key)) {
        $file = Join-Path $cacheDir "$Key.json"
        if ([IO.File]::Exists($file)) {
            try {
                $r = [Text.Encoding]::UTF8.GetString(([IO.File]::ReadAllBytes($file))) | ConvertFrom-Json
                if ($r.Key -eq $Key) { $script:quota[$Key] = $r }
            } catch { }
        }
    }
    return $quota[$Key]
}
