# A deployment references an account, not a copy of its rotating login.
# Raw TOML may contain secrets and executable hooks. Keep it local to this Windows user.
function Get-DeploymentPath([string]$Key) {
    if ($Key -notmatch '^[a-f0-9]{64}$') { throw '无效的部署编号。' }
    Join-Path $vault "deployments\$Key.dpapi"
}
function Get-DeploymentInfo($Data) {
    $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Data.Config)).TrimStart([char]0xfeff)
    $fields = @{}
    $section = ''
    foreach ($line in ($text -split '\r?\n')) {
        if ($line -match '^\s*\[([^\]]+)\]') {
            $section = $Matches[1].Replace('"','').Replace("'","")
        } elseif ($line -match '^\s*(model_provider|model|profile|model_catalog_json|model_reasoning_effort|base_url|openai_base_url|name)\s*=\s*("(?:[^"\\]|\\.)*"|''[^'']*'')') {
            if ($Matches[1] -eq 'name' -and !$section.StartsWith('model_providers.')) { continue }
            $name = "$section/$($Matches[1])"
            $value = $Matches[2]
            $fields[$name] = if ($value.StartsWith('"')) { $value | ConvertFrom-Json } else { $value.Trim("'") }
        }
    }
    $profile = $fields['/profile']
    foreach ($key in 'model_provider','model','model_catalog_json','model_reasoning_effort') {
        if ($profile -and $fields.ContainsKey("profiles.$profile/$key")) {
            $fields["/$key"] = $fields["profiles.$profile/$key"]
        }
    }
    $provider = $fields['/model_provider']
    $model = $fields['/model']
    $endpoint = $fields["model_providers.$provider/base_url"]
    if (!$endpoint) { $endpoint = $fields['/openai_base_url'] }
    $external = ($provider -and $provider -ne 'openai') -or $endpoint -or !$Data.Account
    $ref = $fields['/model_catalog_json']
    $catalog = ''
    if ($ref) {
        $path = [IO.Path]::GetFullPath([IO.Path]::Combine($rootDir,$ref))
        $catalog = [IO.Path]::GetFileName($path)
        if ($catalog -notmatch '^model[-_\w.]*\.json$' -or $path -ne (Join-Path $rootDir $catalog)) {
            throw '模型目录须为 Codex 主目录下的 model*.json 文件。'
        }
    }
    $key = $Data.Account
    if ($provider -or $model -or $profile -or $endpoint -or $catalog -or !$key) {
        $parts = @($Data.Account,$provider,$model,$profile,$endpoint,$catalog,$fields['/model_reasoning_effort'])
        $key = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes(($parts | ConvertTo-Json -Compress)))
    }
    # Display names can change without changing the identity of a saved deployment.
    $name = $provider
    if ($external) {
        $name = ([string]$fields["model_providers.$provider/name"]).Trim()
        if (!$name -and $provider -and $provider -notin 'custom','openai') { $name = $provider }
        if (!$name -and $endpoint) {
            $uri = $null
            if ([Uri]::TryCreate($endpoint,'Absolute',[ref]$uri) -and $uri.Scheme -in 'http','https') { $name = $uri.Host }
        }
        if (!$name) { $name = '自定义部署' }
    } elseif (!$name) { $name = 'ChatGPT' }
    $title = (@($name,$profile,$model) -ne $null) -join ' · '
    [pscustomobject]@{ Key=$key; AccountKey=$Data.Account; External=[bool]$external; ProviderName=$name; Title=$title; Catalog=$catalog }
}
function Get-DeploymentData($Account) {
    $file = Join-Path $rootDir 'config.toml'
    $raw = ''
    if ([IO.File]::Exists($file)) {
        if ([IO.FileInfo]::new($file).Length -gt 4MB) { throw '配置超过 4 MB。' }
        $raw = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file))
    }
    [pscustomobject]@{ Account=[string]$Account.Key; Config=$raw; Catalog='' }
}
function New-DeploymentRow($Account,$Info) {
    $label = if ($Info.External) { $Info.ProviderName } else { $Account.Label }
    $row = [pscustomobject]@{
        Key=$Info.Key; AccountKey=$Info.AccountKey; Account=$Account; External=$Info.External; Deployment=$Info.Title
        Email=$Account.Email; Label=$label; PlanType=$Account.PlanType; Digest=$Account.Digest
        UserId=$Account.UserId; Workspace=$Account.Workspace
    }
    if ($Info.External) { $row.Email=$null; $row.UserId=$null; $row.PlanType=$null }
    $row
}
function Get-CurrentDeployment {
    $a = Get-LiveAccount -AllowConfigOnly
    $data = Get-DeploymentData $a
    if (!$a -and (!$data.Config -or [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($data.Config)) -notmatch '(?m)^\s*(model_provider|openai_base_url|model|profile)\s*=')) { return }
    New-DeploymentRow $a (Get-DeploymentInfo $data)
}
function Get-CatalogBytes($Info) {
    if (!$Info.Catalog) { return }
    $file = [IO.FileInfo]::new((Join-Path $rootDir $Info.Catalog))
    if (!$file.Exists) { return }
    if ($file.Length -gt 4MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '模型目录过大或不是普通文件。' }
    return ,([IO.File]::ReadAllBytes($file.FullName))
}
function Save-Deployment {
    $a = Get-LiveAccount -AllowConfigOnly
    $data = Get-DeploymentData $a
    $info = Get-DeploymentInfo $data
    $path = Get-DeploymentPath $info.Key
    $added = ![IO.File]::Exists($path)
    # Preserve an existing login-only row when adding its first custom deployment.
    $legacy = $false
    if ($a -and $info.External) {
        if (!$added) { $legacy = (Read-Deployment $info.Key).Data.Legacy }
        else {
            $legacy = [IO.File]::Exists((Join-Path $vault "$($a.Key).json"))
            if ($legacy) {
                foreach ($f in Get-ChildItem -LiteralPath (Split-Path $path) -Filter '*.dpapi' -File -ErrorAction SilentlyContinue) {
                    $existing = Read-Deployment $f.BaseName
                    if ($existing.Info.AccountKey -eq $a.Key) { $legacy = $existing.Data.Legacy; break }
                }
            }
        }
    }
    $data | Add-Member NoteProperty Legacy ([bool]$legacy)
    if ($info.Catalog) {
        $bytes = Get-CatalogBytes $info
        try {
            $catalog = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff) | ConvertFrom-Json
            if (!$catalog.models.Count) { throw 'empty' }
        } catch { throw '当前模型目录缺失或损坏，未覆盖备份。' }
        $data.Catalog = [Convert]::ToBase64String($bytes)
    }
    if ((Get-CurrentDeployment).Key -ne $info.Key -or (Get-DeploymentData $a).Config -cne $data.Config) { throw '当前部署已变化，请重新备份。' }
    $raw = [Text.Encoding]::UTF8.GetBytes(($data | ConvertTo-Json -Compress))
    $protected = [Security.Cryptography.ProtectedData]::Protect($raw,$null,'CurrentUser')
    if ($a) { [void](Save-LiveAccount $a) }
    Write-AtomicFile $path $protected
    return $added
}
function Read-Deployment($Key) {
    $file = Get-DeploymentPath $Key
    if (![IO.File]::Exists($file)) { return }
    $raw = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($file),$null,'CurrentUser')
    $data = [Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json
    $info = Get-DeploymentInfo $data
    if ($info.Key -ne $Key) { throw '部署与备份不符。' }
    [pscustomobject]@{ Info=$info; Data=$data }
}
function Get-SavedDeployment($Key) {
    $saved = Read-Deployment $Key
    if (!$saved) { return Read-Identity (Read-SavedAccount $Key) }
    $a = $null
    if ($saved.Info.AccountKey) { $a = Read-Identity (Read-SavedAccount $saved.Info.AccountKey) }
    New-DeploymentRow $a $saved.Info
}
function Undo-Deployment($Txn) {
    foreach ($change in $Txn.Changes) {
        $now = if ([IO.File]::Exists($change.Path)) { [Convert]::ToBase64String([IO.File]::ReadAllBytes($change.Path)) } else { '' }
        if ($now -cne $change.After) { throw '配置已被其他程序修改，未回滚。' }
    }
    if ($Txn.Login) { Undo-Account $Txn.Login }
    foreach ($change in $Txn.Changes) {
        if ($null -eq $change.Before) { [IO.File]::Delete($change.Path) }
        else { Write-AtomicFile $change.Path $change.Before }
    }
}
function Install-Deployment($Expected,$Key) {
    $current = Get-CurrentDeployment
    if ($current.Key -ne $Expected.Key) { throw '当前部署已变化，请刷新。' }
    $saved = Read-Deployment $Key
    [void](Get-SavedDeployment $Key)
    $accountKey = if ($saved) { $saved.Info.AccountKey } else { $Key }
    $files = [ordered]@{}
    $config = Join-Path $rootDir 'config.toml'
    if ($saved -and $saved.Data.Config) {
        if ($saved.Info.Catalog) { $files[(Join-Path $rootDir $saved.Info.Catalog)] = $saved.Data.Catalog }
        $files[$config] = $saved.Data.Config
    } elseif ($current.External -or ($saved -and $current.Key -ne $current.AccountKey)) {
        # Legacy login-only records have no TOML. Leave other tables intact.
        $text = [IO.File]::ReadAllText($config)
        if ($text.Contains('"""') -or $text.Contains("'''")) { throw '请先在 Codex 退出自定义模型，再切换旧账号。' }
        $parts = $text -split '(?m)(?=^[ \t]*\[)',2
        $parts[0] = $parts[0] -replace '(?m)^[ \t]*(model_provider|model|profile|model_catalog_json|openai_base_url)\s*=.*$',''
        $files[$config] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($parts -join '')))
    }
    $txn = @{Login=$null; Changes=@()}
    try {
        if ($accountKey -and $accountKey -ne $current.AccountKey) {
            $txn.Login = Install-Account $current.Account $accountKey
        }
        foreach ($path in $files.Keys) {
            $change = @{Path=$path; Before=$null; After=$files[$path]}
            if ([IO.File]::Exists($path)) { $change.Before = [IO.File]::ReadAllBytes($path) }
            Write-AtomicFile $path ([Convert]::FromBase64String($change.After))
            $txn.Changes += $change
        }
        $txn.ExpectedKey = (Get-CurrentDeployment).Key
        if ($accountKey -and (Get-LiveAccount).Key -ne $accountKey) { throw '账号恢复校验失败。' }
        if ($saved -and $accountKey -and $txn.ExpectedKey -ne $Key) { throw '部署恢复校验失败。' }
        return $txn
    } catch { Undo-Deployment $txn; throw }
}
