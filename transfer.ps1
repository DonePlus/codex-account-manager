# Cross-computer packages only. The local account store retains its existing format.
if (!('TransferPack' -as [type])) {
    $meta = "$env:WINDIR\System32\WinMetadata"
    $runtime = (Get-ChildItem "$env:WINDIR\Microsoft.NET\assembly\GAC_MSIL\System.Runtime" -Filter System.Runtime.dll -Recurse | Select-Object -First 1).FullName
    $refs = @('System.dll',"$meta\Windows.Security.winmd","$meta\Windows.Storage.winmd","$meta\Windows.Foundation.winmd",$runtime)
    $parameters=[CodeDom.Compiler.CompilerParameters]::new()
    $parameters.GenerateInMemory=$true
    foreach ($r in $refs) { [void]$parameters.ReferencedAssemblies.Add($r) }
    Add-Type -TypeDefinition ([IO.File]::ReadAllText("$PSScriptRoot\Transfer.cs")) -CompilerParameters $parameters
}

function Get-TransferFile {
    Join-Path ([IO.Path]::GetDirectoryName($vault)) 'transfer\accounts.cxpack'
}
function Get-TransferSecretPath {
    $id = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($vault).ToUpperInvariant()))
    Join-Path $script:secretRoot "$id.dpapi"
}
$script:secretRoot = Join-Path $env:LOCALAPPDATA 'Waymark\CodexManager'
function Test-TransferReady {
    [IO.File]::Exists((Get-TransferSecretPath))
}
function New-TransferBytes([Security.SecureString]$Secret) {
    if (!$Secret -or $Secret.Length -lt 8) { throw '传输密码至少需要 8 位。' }
    if (![IO.Directory]::Exists($vault)) { return }
    $total = 0
    $items = @(foreach ($f in [IO.DirectoryInfo]::new($vault).GetFiles('*.json')) {
        $stamp = $f.LastWriteTimeUtc
        $total += $f.Length
        if ($f.Length -gt 1MB -or $total -gt 16MB -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '账号文件过大或无效。'
        }
        $bytes = Read-SavedAccount $f.BaseName
        $f.Refresh()
        if (!$f.Exists -or $f.LastWriteTimeUtc -ne $stamp) { throw '备份文件已变化，请重试。' }
        @{ utc=$stamp.Ticks.ToString(); raw=[Convert]::ToBase64String($bytes) }
    })
    $payload = @{accounts=$items}
    $modelPath = Get-ModelBackupPath
    if ([IO.File]::Exists($modelPath)) {
        $stamp = [IO.File]::GetLastWriteTimeUtc($modelPath)
        $model = Read-ModelBackup
        [void](Read-ModelSnapshot $model)
        $payload.ollalink = @{utc=$stamp.Ticks.ToString(); raw=[Convert]::ToBase64String($model)}
    } elseif (!$items.Count) { return }
    $json = ConvertTo-Json -InputObject $payload -Compress -Depth 4
    $plain = [Text.Encoding]::UTF8.GetBytes($json)
    if ($plain.Length -gt (24MB-48)) { throw '备份包超过大小限制。' }
    try { return ,([TransferPack]::Seal($plain,$Secret)) }
    finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Set-TransferPassword([Security.SecureString]$Secret) {
    $package = New-TransferBytes $Secret
    $path = Get-TransferSecretPath
    $old = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllBytes($path) }
    # Windows PowerShell encrypts the saved setting using DPAPI for this Windows user.
    $protected = ConvertFrom-SecureString -SecureString $Secret
    Write-AtomicFile $path ([Text.Encoding]::ASCII.GetBytes($protected))
    try {
        if ($package) { Write-AtomicFile (Get-TransferFile) $package }
    } catch {
        if ($old) { Write-AtomicFile $path $old } else { [IO.File]::Delete($path) }
        throw
    }
}
function Sync-TransferPack {
    if (!(Test-TransferReady)) { return $false }
    $secret = ConvertTo-SecureString -String ([IO.File]::ReadAllText((Get-TransferSecretPath)))
    try {
        $package = New-TransferBytes $secret
        if (!$package) { return $false }
        Write-AtomicFile (Get-TransferFile) $package
        return $true
    } finally { $secret.Dispose() }
}
function Import-TransferPack([string]$Path,[Security.SecureString]$Secret) {
    if (!$Secret -or !$Secret.Length) { throw '请输入解密密码。' }
    if ([IO.Path]::GetExtension($Path) -ne '.cxpack' -or [IO.FileInfo]::new($Path).Length -gt 24MB) { throw '请选择有效的 .cxpack 文件。' }
    $cipher = [IO.File]::ReadAllBytes($Path)
    if ($cipher.Length -lt 48) { throw '备份包已损坏。' }
    if ([Text.Encoding]::ASCII.GetString($cipher,0,4) -eq 'CXP1') {
        # Only the legacy single-account reader requires a string password.
        $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)
        try { Import-PortableAccount $Path ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
        return [pscustomobject]@{Added=1; Updated=0; Skipped=0; Failed=0}
    }
    try { $plain = [TransferPack]::Open($cipher,$Secret) }
    catch { throw '解密失败，密码错误或备份包已损坏。未更改账号。' }
    try {
        $data = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        if (!$data.accounts.Count -and !$data.ollalink) { throw '空备份' }
        if ($data.ollalink) {
            $model = [Convert]::FromBase64String($data.ollalink.raw)
            [void](Read-ModelSnapshot $model)
            $modelTime = [DateTime]::new([long]$data.ollalink.utc,[DateTimeKind]::Utc)
        }
        $records = @(foreach ($item in $data.accounts) {
            $raw = [Convert]::FromBase64String($item.raw)
            if ($raw.Length -gt 1MB) { throw '账号文件过大' }
            $who = Read-Identity $raw
            $stamp = [DateTime]::new([long]$item.utc,[DateTimeKind]::Utc)
            [pscustomobject]@{ Key=$who.Key; Stamp=$stamp; Raw=$raw }
        })
    } catch { throw '备份内容无效，未更改账号。' }
    finally { [Array]::Clear($plain,0,$plain.Length) }
    $result = [pscustomobject]@{ Added=0; Updated=0; Skipped=0; Failed=0 }
    if ($data.ollalink) {
        $pathOut = Get-ModelBackupPath
        if ([IO.File]::Exists($pathOut) -and [IO.File]::GetLastWriteTimeUtc($pathOut) -ge $modelTime) {
            $result | Add-Member NoteProperty Model '已保留本机模型备份'
        } else {
            Write-ModelBackup $model $modelTime
            $result | Add-Member NoteProperty Model '模型已导入，请在「本机与模型」恢复'
        }
    }
    foreach ($record in ($records | Sort-Object Stamp -Descending)) {
        try { Merge-AccountRecord $record.Key $record.Raw $record.Stamp $result }
        catch { $result.Failed++ }
    }
    return $result
}
