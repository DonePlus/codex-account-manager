# =============================================================
#  codex-switch.ps1 - Codex 账号环境备份与切换工具
#  用法: .\codex-switch.ps1 <命令> [参数]
#    backup [-Name 别名]   备份当前账号 -> 生成加密包 .cxpack
#    list                   列出本机备份包
#    switch <别名|路径>     用备份包切换登录账号
#    current                显示当前登录账号
#    delete <别名>          删除备份包
#    restore-current         撤销最近一次切换
#    help                   帮助
#  无参数运行 = 交互菜单
# =============================================================
param(
  [Parameter(Position = 0)]
  [string]$Command = '',
  [Parameter(Position = 1)]
  [string]$Name = '',
  [switch]$SkipConfig,
  [switch]$Force
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$script:Iterations = 200000
$script:Magic = [System.Text.Encoding]::ASCII.GetBytes('CXP1')

# ---------------- 路径 ----------------
function Get-CodexDir { Join-Path $env:USERPROFILE '.codex' }
function Get-StoreDir {
  $d = Join-Path $env:USERPROFILE '.codex-switch'
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
  $d
}
function Get-RollbackRoot { Join-Path (Get-StoreDir) 'rollback' }
function Get-IndexPath { Join-Path (Get-StoreDir) 'index.json' }

# ---------------- 输出 ----------------
function Write-Ok([string]$m) { Write-Host $m -ForegroundColor Green }
function Write-Info([string]$m) { Write-Host $m -ForegroundColor Cyan }
function Write-Bad([string]$m) { Write-Host $m -ForegroundColor Red }
function Shorten([string]$s, [int]$n = 12) {
  if (-not $s) { return '' }
  if ($s.Length -le $n) { return $s }
  return $s.Substring(0, $n) + '...'
}

# ---------------- 口令 ----------------
function Convert-SecureToString($Secure) {
  if ($null -eq $Secure) { return '' }
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Secure)
  try { return [Runtime.InteropServices.Marshal]::PtrToStringUni($bstr) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($bstr) }
}
function Read-PasswordPrompt {
  param([string]$Prompt = '请输入包口令: ', [switch]$Confirm)
  $p1 = Read-Host $Prompt -AsSecureString
  if ($Confirm) {
    $p2 = Read-Host '请再次输入包口令: ' -AsSecureString
    $s1 = Convert-SecureToString $p1
    $s2 = Convert-SecureToString $p2
    if ($s1 -ne $s2) { throw '两次输入的口令不一致' }
    if (-not $s1) { throw '口令不能为空' }
    return $s1
  }
  return Convert-SecureToString $p1
}

# ---------------- 加密 (PBKDF2 + AES-256-CBC) ----------------
function Get-KeyBytes {
  param([byte[]]$PasswordBytes, [byte[]]$Salt, [int]$Iterations)
  $dk = $null
  try {
    $dk = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($PasswordBytes, $Salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
  } catch {
    $dk = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($PasswordBytes, $Salt, $Iterations)
  }
  try { return ,$dk.GetBytes(32) } finally { $dk.Dispose() }
}
function Protect-Bytes {
  param([byte[]]$Plain, [string]$Password)
  if (-not $Password) { throw '口令不能为空' }
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $salt = New-Object byte[] 16; $rng.GetBytes($salt)
    $iv = New-Object byte[] 16; $rng.GetBytes($iv)
  } finally { $rng.Dispose() }
  $key = Get-KeyBytes -PasswordBytes ([System.Text.Encoding]::UTF8.GetBytes($Password)) -Salt $salt -Iterations $script:Iterations
  $aes = [System.Security.Cryptography.Aes]::Create()
  try {
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $key; $aes.IV = $iv
    $enc = $aes.CreateEncryptor()
    $cipher = $enc.TransformFinalBlock($Plain, 0, $Plain.Length)
    $enc.Dispose()
  } finally { $aes.Dispose() }
  $header = New-Object byte[] 40
  [Array]::Copy($script:Magic, 0, $header, 0, 4)
  [Array]::Copy([BitConverter]::GetBytes([int]$script:Iterations), 0, $header, 4, 4)
  [Array]::Copy($salt, 0, $header, 8, 16)
  [Array]::Copy($iv, 0, $header, 24, 16)
  $out = New-Object byte[] ($header.Length + $cipher.Length)
  [Array]::Copy($header, 0, $out, 0, $header.Length)
  [Array]::Copy($cipher, 0, $out, $header.Length, $cipher.Length)
  return ,$out
}
function Unprotect-Bytes {
  param([byte[]]$Cipher, [string]$Password)
  if ($Cipher.Length -lt 41) { throw '备份包损坏（文件过小）' }
  for ($i = 0; $i -lt 4; $i++) {
    if ($Cipher[$i] -ne $script:Magic[$i]) { throw '不是有效的 .cxpack 备份包' }
  }
  $iterations = [BitConverter]::ToInt32($Cipher, 4)
  $salt = New-Object byte[] 16; [Array]::Copy($Cipher, 8, $salt, 0, 16)
  $iv = New-Object byte[] 16; [Array]::Copy($Cipher, 24, $iv, 0, 16)
  $ct = New-Object byte[] ($Cipher.Length - 40)
  [Array]::Copy($Cipher, 40, $ct, 0, $ct.Length)
  $key = Get-KeyBytes -PasswordBytes ([System.Text.Encoding]::UTF8.GetBytes($Password)) -Salt $salt -Iterations $iterations
  $aes = [System.Security.Cryptography.Aes]::Create()
  try {
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $key; $aes.IV = $iv
    $dec = $aes.CreateDecryptor()
    $plain = $dec.TransformFinalBlock($ct, 0, $ct.Length)
    $dec.Dispose()
  } catch {
    throw '口令错误或备份包已损坏'
  } finally { $aes.Dispose() }
  return ,$plain
}

# ---------------- ZIP ----------------
function New-ZipBytes {
  param([System.Collections.IDictionary]$Entries)
  $ms = New-Object System.IO.MemoryStream
  $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Create, $true)
  try {
    foreach ($k in $Entries.Keys) {
      $entry = $zip.CreateEntry([string]$k, [System.IO.Compression.CompressionLevel]::Optimal)
      $es = $entry.Open()
      try { $es.Write($Entries[$k], 0, $Entries[$k].Length) } finally { $es.Dispose() }
    }
  } finally { $zip.Dispose() }
  return ,$ms.ToArray()
}
function Read-ZipBytes {
  param([byte[]]$Bytes)
  $ms = New-Object System.IO.MemoryStream
  $ms.Write($Bytes, 0, $Bytes.Length)
  $ms.Position = 0
  $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
  $table = @{}
  try {
    foreach ($e in $zip.Entries) {
      $es = $e.Open()
      $copy = New-Object System.IO.MemoryStream
      try { $es.CopyTo($copy); $table[$e.FullName] = $copy.ToArray() }
      finally { $es.Dispose(); $copy.Dispose() }
    }
  } finally { $zip.Dispose(); $ms.Dispose() }
  return ,$table
}

# ---------------- 摘要与索引 ----------------
function Get-Sha256Hex {
  param([byte[]]$Bytes)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $h = $sha.ComputeHash($Bytes)
    return ([BitConverter]::ToString($h) -replace '-', '').ToLowerInvariant()
  } finally { $sha.Dispose() }
}
function Load-Index {
  $p = Get-IndexPath
  if (-not (Test-Path -LiteralPath $p)) { return @() }
  try {
    $raw = [System.IO.File]::ReadAllText($p)
    if (-not $raw.Trim()) { return @() }
    $parsed = $raw | ConvertFrom-Json
    # Windows PowerShell 5.1 emits the parsed JSON array as ONE pipeline object;
    # wrapping it with @() then nests it (Object[]{Object[]...}), which corrupts
    # on re-serialization. Flatten defensively and keep only entry objects that
    # carry an alias property. This also repairs legacy index files saved in a
    # { value: [...], Count: N } wrapped shape.
    $list = @()
    $stack = New-Object System.Collections.Stack
    $stack.Push(@($parsed))
    while ($stack.Count -gt 0) {
      foreach ($item in @($stack.Pop())) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Object[]]) { $stack.Push(@($item)); continue }
        if ($item -is [System.Management.Automation.PSCustomObject]) {
          if ($item.PSObject.Properties['alias']) { $list += $item; continue }
          $valProp = $item.PSObject.Properties['value']
          if ($valProp -and ($valProp.Value -is [System.Object[]])) { $stack.Push(@($valProp.Value)); continue }
        }
      }
    }
    return $list
  } catch { return @() }
}
function Save-Index {
  param([object[]]$Entries)
  # Flatten defensively: nested arrays must never reach the serializer.
  $flat = @()
  foreach ($e in @($Entries)) {
    if ($null -eq $e) { continue }
    $flat += $e
  }
  $json = if ($flat.Count -eq 0) { '[]' } else { ConvertTo-Json -InputObject @($flat) -Depth 6 }
  [System.IO.File]::WriteAllText((Get-IndexPath), $json, (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------- 账号信息 ----------------
function Get-JwtClaims {
  param([string]$Token)
  if (-not $Token) { return $null }
  try {
    $parts = $Token.Split('.')
    if ($parts.Count -lt 2) { return $null }
    $s = $parts[1].Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
    $bytes = [Convert]::FromBase64String($s)
    $json = [System.Text.Encoding]::UTF8.GetString($bytes)
    return ($json | ConvertFrom-Json)
  } catch { return $null }
}
function Get-CurrentAccountInfo {
  $authPath = Join-Path (Get-CodexDir) 'auth.json'
  if (-not (Test-Path -LiteralPath $authPath)) { return $null }
  $info = [pscustomobject]@{ AuthMode = ''; AccountId = ''; LoginOwnerId = ''; Email = ''; LastRefresh = '' }
  try {
    $auth = ([System.IO.File]::ReadAllText($authPath)) | ConvertFrom-Json
    $info.AuthMode = [string]$auth.auth_mode
    $info.LastRefresh = [string]$auth.last_refresh
    if ($auth.tokens) {
      $info.AccountId = [string]$auth.tokens.account_id
      $info.LoginOwnerId = [string]$auth.tokens.login_owner_id
      $claims = Get-JwtClaims $auth.tokens.id_token
      if (-not $claims) { $claims = Get-JwtClaims $auth.tokens.access_token }
      if ($claims) {
        $email = ''
        if ($claims.PSObject.Properties['email']) { $email = [string]$claims.email }
        if (-not $email) {
          $prof = $claims.PSObject.Properties['https://api.openai.com/profile']
          if ($prof -and $prof.Value -and $prof.Value.PSObject.Properties['email']) { $email = [string]$prof.Value.email }
        }
        $info.Email = $email
      }
    }
  } catch { }
  return $info
}
function Get-DefaultAlias {
  $info = Get-CurrentAccountInfo
  if ($info -and $info.Email) {
    $a = ($info.Email -replace '@.*$', '') -replace '[\\/:*?"<>|\s]', '_'
    if ($a) { return $a }
  }
  if ($info -and $info.AccountId) {
    $n = [Math]::Min(8, $info.AccountId.Length)
    return ('acct-' + $info.AccountId.Substring(0, $n))
  }
  return ('account-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
function Get-CodexProcessCount {
  @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '(?i)codex' }).Count
}
# ---------------- 命令实现 ----------------
function Prune-Rollback {
  $root = Get-RollbackRoot
  if (-not (Test-Path -LiteralPath $root)) { return }
  $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
  foreach ($d in @($dirs | Select-Object -Skip 5)) {
    Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Cmd-Backup {
  param([string]$Alias = '', [switch]$Force, [switch]$SkipConfig)
  $codexDir = Get-CodexDir
  $authPath = Join-Path $codexDir 'auth.json'
  if (-not (Test-Path -LiteralPath $authPath)) { throw "未找到 $authPath ，请先在 Codex 中登录" }
  $authBytes = [System.IO.File]::ReadAllBytes($authPath)
  $info = Get-CurrentAccountInfo
  $alias = ([string]$Alias).Trim()
  if (-not $alias) { $alias = Get-DefaultAlias }
  $alias = ($alias -replace '[\\/:*?"<>|]', '_')
  if (-not $alias) { $alias = Get-DefaultAlias }
  $pkgPath = Join-Path (Get-StoreDir) ($alias + '.cxpack')
  if ((Test-Path -LiteralPath $pkgPath) -and -not $Force) {
    Write-Info "已存在同名备份包：$pkgPath"
    $ans = Read-Host '是否覆盖？(y/N)'
    if ($ans -notmatch '^[yY]') { Write-Info '已取消'; return }
  }
  $pass = Read-PasswordPrompt -Prompt "为备份包 [$alias] 设置口令: " -Confirm
  $manifest = [pscustomobject]@{
    alias        = $alias
    created      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    machine      = [string]$env:COMPUTERNAME
    user         = [string]$env:USERNAME
    authMode     = [string]$info.AuthMode
    accountId    = [string]$info.AccountId
    loginOwnerId = [string]$info.LoginOwnerId
    email        = [string]$info.Email
    authSha256   = (Get-Sha256Hex $authBytes)
  }
  $entries = @{}
  $entries['manifest.json'] = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $manifest -Depth 5))
  $entries['auth.json'] = $authBytes
  $configPath = Join-Path $codexDir 'config.toml'
  if (-not $SkipConfig -and (Test-Path -LiteralPath $configPath)) {
    $entries['config.toml'] = [System.IO.File]::ReadAllBytes($configPath)
  }
  $cipher = Protect-Bytes -Plain (New-ZipBytes -Entries $entries) -Password $pass
  [System.IO.File]::WriteAllBytes($pkgPath, $cipher)
  $idx = @(Load-Index)
  $entry = [pscustomobject]@{
    alias     = $alias
    file      = $pkgPath
    created   = $manifest.created
    sha256    = (Get-Sha256Hex $cipher)
    authMode  = [string]$info.AuthMode
    accountId = [string]$info.AccountId
    owner     = [string]$info.LoginOwnerId
    email     = [string]$info.Email
    hasConfig = [bool]$entries.ContainsKey('config.toml')
  }
  $rest = @($idx | Where-Object { $_.alias -ne $alias })
  Save-Index -Entries ($rest + @($entry))
  $em = if ($info.Email) { [string]$info.Email } else { '(无邮箱)' }
  Write-Ok "备份完成：$pkgPath"
  Write-Info ("账号：" + $em + "  包摘要：" + $entry.sha256.Substring(0, 16) + "...")
}

function Cmd-List {
  $idx = @(Load-Index)
  if ($idx.Count -eq 0) { Write-Info '暂无备份包。先运行 backup 创建。'; return }
  Write-Host ("本机备份包（" + $idx.Count + " 个）：") -ForegroundColor Yellow
  foreach ($e in $idx) {
    $exists = Test-Path -LiteralPath ([string]$e.file)
    $mark = ''; $size = ''
    if ($exists) { $size = ('{0:N1} KB' -f ((Get-Item -LiteralPath ([string]$e.file)).Length / 1KB)) }
    else { $mark = '  [文件缺失]' }
    $em = if ($e.email) { [string]$e.email } else { '(无邮箱)' }
    Write-Host ("  - {0}  {1}  {2}  {3}{4}" -f [string]$e.alias, $em, [string]$e.created, $size, $mark)
  }
}

function Cmd-Switch {
  param([string]$Name = '')
  $Name = ([string]$Name).Trim()
  if (-not $Name) { throw '用法: switch <备份包别名|文件路径>' }
  $idx = @(Load-Index)
  $entry = @($idx | Where-Object { $_.alias -eq $Name } | Select-Object -First 1)
  $pkgPath = ''
  if ($entry.Count -gt 0) { $pkgPath = [string]$entry[0].file }
  if (-not $pkgPath -or -not (Test-Path -LiteralPath $pkgPath)) {
    if (Test-Path -LiteralPath $Name) { $pkgPath = (Resolve-Path -LiteralPath $Name).Path }
    else { throw "未找到备份包：$Name （先用 list 查看）" }
  }
  $cipher = [System.IO.File]::ReadAllBytes($pkgPath)
  if ($entry.Count -gt 0 -and [string]$entry[0].sha256) {
    $actual = Get-Sha256Hex $cipher
    if ($actual -ne [string]$entry[0].sha256) { throw '备份包摘要与索引不符，文件可能已损坏或被篡改' }
  }
  $pass = Read-PasswordPrompt -Prompt '请输入备份包口令: '
  $plain = Unprotect-Bytes -Cipher $cipher -Password $pass
  $table = Read-ZipBytes -Bytes $plain
  if (-not $table.ContainsKey('auth.json')) { throw '备份包内缺少 auth.json，包已损坏' }
  try {
    $auth = [System.Text.Encoding]::UTF8.GetString($table['auth.json']) | ConvertFrom-Json
    $tid = [string]$auth.tokens.account_id
    $claims = Get-JwtClaims ([string]$auth.tokens.id_token)
    if (-not $claims) { $claims = Get-JwtClaims ([string]$auth.tokens.access_token) }
    $temail = ''
    if ($claims -and $claims.PSObject.Properties['email']) { $temail = [string]$claims.email }
    $shown = if ($temail) { $temail } elseif ($tid) { 'ID ' + $tid } else { '(未知)' }
    Write-Info ("目标账号: " + $shown)
  } catch { }
  $procCount = Get-CodexProcessCount
  if ($procCount -gt 0 -and -not $Force) {
    Write-Bad "检测到 $procCount 个 Codex 相关进程正在运行。"
    Write-Info '切换后需重启 Codex 生效；建议先完全退出 Codex 再切换。'
    $ans = Read-Host '仍要继续？(y/N)'
    if ($ans -notmatch '^[yY]') { Write-Info '已取消'; return }
  }
  $codexDir = Get-CodexDir
  $rb = Join-Path (Get-RollbackRoot) (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
  New-Item -ItemType Directory -Path $rb -Force | Out-Null
  $note = [pscustomobject]@{ time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); hadAuth = $false; hadConfig = $false; source = $pkgPath }
  $curAuth = Join-Path $codexDir 'auth.json'
  $curConfig = Join-Path $codexDir 'config.toml'
  if (Test-Path -LiteralPath $curAuth) {
    Copy-Item -LiteralPath $curAuth -Destination (Join-Path $rb 'auth.json') -Force
    $note.hadAuth = $true
  }
  if (Test-Path -LiteralPath $curConfig) {
    Copy-Item -LiteralPath $curConfig -Destination (Join-Path $rb 'config.toml') -Force
    $note.hadConfig = $true
  }
  [System.IO.File]::WriteAllText((Join-Path $rb 'note.json'), (ConvertTo-Json -InputObject $note -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
  if (-not (Test-Path -LiteralPath $codexDir)) { New-Item -ItemType Directory -Path $codexDir -Force | Out-Null }
  [System.IO.File]::WriteAllBytes($curAuth, $table['auth.json'])
  if ($table.ContainsKey('config.toml')) {
    [System.IO.File]::WriteAllBytes($curConfig, $table['config.toml'])
  }
  Prune-Rollback
  Write-Ok '已用备份包切换登录账号。'
  Write-Info ("来源: " + $pkgPath)
  Write-Info '请重启 Codex 使新账号生效；如需撤销最近一次切换，运行 restore-current'
}

function Cmd-Current {
  $info = Get-CurrentAccountInfo
  if (-not $info) { Write-Info '当前未登录（未找到 ~/.codex/auth.json）。'; return }
  Write-Host '当前 Codex 登录状态：' -ForegroundColor Yellow
  Write-Host ("  认证方式：" + $(if ($info.AuthMode) { $info.AuthMode } else { '(未知)' }))
  Write-Host ("  邮箱：" + $(if ($info.Email) { $info.Email } else { '(未知)' }))
  Write-Host ("  账号ID：" + $(if ($info.AccountId) { $info.AccountId } else { '(未知)' }))
  Write-Host ("  所有者：" + $(if ($info.LoginOwnerId) { $info.LoginOwnerId } else { '(未知)' }))
  Write-Info ("  运行中的 Codex 相关进程：" + (Get-CodexProcessCount) + "（切换后需重启生效）")
}

function Cmd-Delete {
  param([string]$Name = '')
  $Name = ([string]$Name).Trim()
  if (-not $Name) { throw '用法: delete <别名>' }
  $idx = @(Load-Index)
  $entry = @($idx | Where-Object { $_.alias -eq $Name } | Select-Object -First 1)
  if ($entry.Count -eq 0) { throw "未找到备份包：$Name" }
  if (Test-Path -LiteralPath ([string]$entry[0].file)) { Remove-Item -LiteralPath ([string]$entry[0].file) -Force }
  $rest = @($idx | Where-Object { $_.alias -ne $Name })
  Save-Index -Entries $rest
  Write-Ok "已删除备份包：$Name"
}

function Cmd-RestoreCurrent {
  $root = Get-RollbackRoot
  if (-not (Test-Path -LiteralPath $root)) { Write-Info '没有可撤销的切换记录。'; return }
  $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
  if ($dirs.Count -eq 0) { Write-Info '没有可撤销的切换记录。'; return }
  $latest = $dirs[0].FullName
  $note = $null
  $notePath = Join-Path $latest 'note.json'
  if (Test-Path -LiteralPath $notePath) { try { $note = ([System.IO.File]::ReadAllText($notePath)) | ConvertFrom-Json } catch { } }
  $codexDir = Get-CodexDir
  $curAuth = Join-Path $codexDir 'auth.json'
  $curConfig = Join-Path $codexDir 'config.toml'
  $hadAuth = $false; $hadConfig = $false
  if ($note) { $hadAuth = [bool]$note.hadAuth; $hadConfig = [bool]$note.hadConfig }
  $rbAuth = Join-Path $latest 'auth.json'
  $rbConfig = Join-Path $latest 'config.toml'
  if ($hadAuth) {
    if (-not (Test-Path -LiteralPath $rbAuth)) { throw "回滚记录不完整（缺少 auth.json）：$latest" }
    Copy-Item -LiteralPath $rbAuth -Destination $curAuth -Force
  } elseif (Test-Path -LiteralPath $curAuth) {
    Remove-Item -LiteralPath $curAuth -Force
  }
  if ($hadConfig) {
    if (-not (Test-Path -LiteralPath $rbConfig)) { throw "回滚记录不完整（缺少 config.toml）：$latest" }
    Copy-Item -LiteralPath $rbConfig -Destination $curConfig -Force
  } elseif (Test-Path -LiteralPath $curConfig) {
    Remove-Item -LiteralPath $curConfig -Force
  }
  Remove-Item -LiteralPath $latest -Recurse -Force
  Write-Ok '已撤销最近一次切换，恢复到切换前的登录状态。'
  Write-Info '请重启 Codex 使恢复生效。'
}

# ---------------- 帮助 / 菜单 / 主入口 ----------------
function Show-Help {
  Write-Host '用法: codex-switch <命令> [参数]'
  Write-Host ''
  Write-Host '命令:'
  Write-Host '  backup [-n 别名]       备份当前登录账号，生成加密包 .cxpack'
  Write-Host '  list                    列出本机备份包'
  Write-Host '  switch <别名|路径>      用备份包切换登录账号（免重新登录）'
  Write-Host '  current                 显示当前登录账号'
  Write-Host '  delete <别名>            删除备份包'
  Write-Host '  restore-current          撤销最近一次切换'
  Write-Host '  help                    显示本帮助'
  Write-Host ''
  Write-Host '说明: backup 需设置包口令（AES-256 加密保存）；switch 输入正确口令即可直接登录。'
  Write-Host '      无参数运行进入交互菜单。-Force 跳过确认；-SkipConfig 备份时不含 config.toml。'
}
function Pause-Msg { Write-Host ''; Read-Host '按回车返回菜单' | Out-Null }

function Show-Menu {
  while ($true) {
    Clear-Host
    Write-Host '=== Codex 账号备份与切换 ===' -ForegroundColor Yellow
    $info = Get-CurrentAccountInfo
    if ($info) {
      $shown = if ($info.Email) { [string]$info.Email } else { [string]$info.AccountId }
      Write-Host ('当前账号: ' + $shown)
    } else { Write-Host '当前状态: 未登录' }
    $idx = @(Load-Index)
    Write-Host ('本机备份包: ' + $idx.Count + ' 个')
    for ($i = 0; $i -lt $idx.Count; $i++) {
      $em = if ($idx[$i].email) { [string]$idx[$i].email } else { '' }
      Write-Host ('  [' + ($i + 1) + '] ' + [string]$idx[$i].alias + '  ' + $em)
    }
    Write-Host ''
    Write-Host '  1) 备份当前账号        4) 查看当前账号'
    Write-Host '  2) 列出备份包          5) 删除备份包'
    Write-Host '  3) 切换到备份包        6) 撤销最近一次切换'
    Write-Host '  0) 退出'
    $sel = ([string](Read-Host '请选择')).Trim()
    if ($sel -eq '0') { return }
    try {
      switch ($sel) {
        '1' { Cmd-Backup; Pause-Msg }
        '2' { Cmd-List; Pause-Msg }
        '3' { $a = ([string](Read-Host '输入备份包别名')).Trim(); if ($a) { Cmd-Switch -Name $a }; Pause-Msg }
        '4' { Cmd-Current; Pause-Msg }
        '5' { $a = ([string](Read-Host '输入要删除的别名')).Trim(); if ($a) { Cmd-Delete -Name $a }; Pause-Msg }
        '6' { Cmd-RestoreCurrent; Pause-Msg }
        default { Write-Bad '无效选择'; Start-Sleep -Milliseconds 800 }
      }
    } catch { Write-Bad ('错误: ' + $_.Exception.Message); Start-Sleep -Milliseconds 1200 }
  }
}

# ---------------- 主入口 ----------------
try {
  $cmdName = ([string]$Command).Trim().ToLowerInvariant()
  switch ($cmdName) {
    '' { Show-Menu; break }
    'library' { return }
    'menu' { Show-Menu; break }
    'backup' { Cmd-Backup -Alias $Name -Force:([bool]$Force) -SkipConfig:([bool]$SkipConfig); break }
    'list' { Cmd-List; break }
    'ls' { Cmd-List; break }
    'switch' { Cmd-Switch -Name $Name; break }
    'current' { Cmd-Current; break }
    'delete' { Cmd-Delete -Name $Name; break }
    'restore-current' { Cmd-RestoreCurrent; break }
    'restorecurrent' { Cmd-RestoreCurrent; break }
    'help' { Show-Help; break }
    default { Write-Bad ('未知命令: ' + $Command); Show-Help; exit 1 }
  }
} catch {
  Write-Bad ('错误: ' + $_.Exception.Message)
  exit 1
}
