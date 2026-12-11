Set-StrictMode -Version Latest

function Test-AuthPayload {
    param([Parameter(Mandatory)][string]$Payload)
    try { $data = ConvertFrom-Json -InputObject $Payload -ErrorAction Stop } catch { throw '登录文件不是有效 JSON。' }
    if ($data.auth_mode -ne 'chatgpt' -or -not $data.tokens -or
        [string]::IsNullOrWhiteSpace($data.tokens.id_token) -or
        [string]::IsNullOrWhiteSpace($data.tokens.access_token) -or
        [string]::IsNullOrWhiteSpace($data.tokens.refresh_token) -or
        [string]::IsNullOrWhiteSpace($data.tokens.account_id)) {
        throw '登录文件不是受支持的 ChatGPT 登录格式。'
    }
    return [string]$data.tokens.account_id
}

function Get-AuthTokenClaims([string]$Token) {
    try {
        $parts = $Token -split '\.'
        if ($parts.Count -ne 3) { return $null }
        $encoded = $parts[1].Replace('-', '+').Replace('_', '/')
        $encoded = $encoded.PadRight($encoded.Length + ((4 - ($encoded.Length % 4)) % 4), '=')
        return ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json -ErrorAction Stop)
    } catch { return $null }
}

function Get-AuthEmail {
    param([Parameter(Mandatory)][string]$Payload)
    try {
        $data = ConvertFrom-Json -InputObject $Payload -ErrorAction Stop
        $claims = Get-AuthTokenClaims ([string]$data.tokens.id_token)
        $email = [string]$claims.email
        if ($email.Length -le 254 -and $email -match '^[^@\s]+@[^@\s]+\.[^@\s]+$') { return $email }
    } catch { return $null }
    return $null
}

function Assert-Label([string]$Label) {
    if ($Label -notmatch '^[\p{L}\p{N}_-]{1,32}$') { throw '标签只能包含字母、数字、下划线或连字符，长度 1-32。' }
}

function Assert-RegularFile([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '拒绝目录或链接路径。' }
}

function Assert-Store([string]$StorePath) {
    if (-not (Test-Path -LiteralPath $StorePath)) { New-Item -ItemType Directory -Path $StorePath -Force | Out-Null }
    $item = Get-Item -LiteralPath $StorePath -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '账号库路径不可用。' }
}

function Protect-Payload([string]$Payload) {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $plain = [Text.Encoding]::UTF8.GetBytes($Payload)
    $sealed = [Security.Cryptography.ProtectedData]::Protect($plain, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Convert]::ToBase64String($sealed)
}

function Unprotect-Payload([string]$Sealed) {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $plain = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Sealed), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($plain)
}

function Invoke-AtomicReplace([string]$Source, [string]$Destination) {
    $backup = Join-Path (Split-Path $Destination -Parent) ('.replace-backup-' + [guid]::NewGuid().ToString('N'))
    [IO.File]::Move($Destination, $backup)
    try { [IO.File]::Move($Source, $Destination) }
    catch {
        [IO.File]::Move($backup, $Destination)
        throw
    }
    if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Force }
}

function Write-Profile([string]$Label, [string]$Payload, [string]$StorePath, [bool]$Overwrite) {
    Assert-Label $Label
    Test-AuthPayload $Payload | Out-Null
    Assert-Store $StorePath
    $dest = Join-Path $StorePath "$Label.profile"
    if ((Test-Path -LiteralPath $dest) -and -not $Overwrite) { throw '该标签已经存在。' }
    if (Test-Path -LiteralPath $dest) { Assert-RegularFile $dest }
    $tmp = Join-Path $StorePath ('.pending-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tmp, (Protect-Payload $Payload), [Text.Encoding]::ASCII)
        if (Test-Path -LiteralPath $dest) { Invoke-AtomicReplace $tmp $dest }
        else { [IO.File]::Move($tmp, $dest) }
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
}

function Save-CurrentProfile {
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$AuthPath, [Parameter(Mandatory)][string]$StorePath)
    Assert-Label $Label
    Assert-RegularFile $AuthPath
    $payload = [IO.File]::ReadAllText($AuthPath)
    Write-Profile $Label $payload $StorePath $false
}

function Get-SavedProfile {
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$StorePath)
    Assert-Label $Label
    $path = Join-Path $StorePath "$Label.profile"
    Assert-RegularFile $path
    $payload = Unprotect-Payload ([IO.File]::ReadAllText($path))
    Test-AuthPayload $payload | Out-Null
    return $payload
}

function Get-ProfileLabels {
    param([Parameter(Mandatory)][string]$StorePath)
    if (-not (Test-Path -LiteralPath $StorePath)) { return @() }
    Assert-Store $StorePath
    return @(Get-ChildItem -LiteralPath $StorePath -File -Filter '*.profile' | ForEach-Object { $_.BaseName })
}

function Assert-TrashId([string]$Id) {
    if ($Id -notmatch '^(?<Stamp>\d{17})_[0-9a-f]{32}_(?<Label>[\p{L}\p{N}_-]{1,32})$') {
        throw '垃圾箱记录标识无效。'
    }
    return $Matches.Label
}

function Get-TrashDirectory([string]$StorePath, [bool]$Create) {
    if (-not (Test-Path -LiteralPath $StorePath)) {
        if (-not $Create) { return $null }
        Assert-Store $StorePath
    }
    Assert-Store $StorePath
    $trash = Join-Path $StorePath 'trash'
    if (-not (Test-Path -LiteralPath $trash)) {
        if (-not $Create) { return $null }
        Assert-Store $trash
    }
    $item = Get-Item -LiteralPath $trash -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '垃圾箱路径不可用。'
    }
    return $trash
}

function Move-ProfileToTrash {
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$AuthPath,
          [Parameter(Mandatory)][string]$StorePath, [switch]$SkipProcessCheck)
    Assert-Label $Label
    Assert-AppClosed ([bool]$SkipProcessCheck)
    if (Get-PendingProfile -StorePath $StorePath) { throw '请先完成或恢复正在添加的账号。' }
    Assert-RegularFile $AuthPath
    $currentId = Test-AuthPayload ([IO.File]::ReadAllText($AuthPath))
    if ($currentId -eq (Test-AuthPayload (Get-SavedProfile -Label $Label -StorePath $StorePath))) {
        throw '不能将当前登录账号移到垃圾箱，请先切换到其他账号。'
    }
    $trash = Get-TrashDirectory $StorePath $true
    $source = Join-Path $StorePath "$Label.profile"
    Assert-RegularFile $source
    $id = (Get-Date -Format 'yyyyMMddHHmmssfff') + '_' + [guid]::NewGuid().ToString('N') + '_' + $Label
    [IO.File]::Move($source, (Join-Path $trash "$id.profile"))
    return $id
}

function Get-TrashedProfiles {
    param([Parameter(Mandatory)][string]$StorePath)
    $trash = Get-TrashDirectory $StorePath $false
    if (-not $trash) { return @() }
    return @(Get-ChildItem -LiteralPath $trash -File -Filter '*.profile' | Sort-Object Name -Descending | ForEach-Object {
        try {
            Assert-RegularFile $_.FullName
            $id = $_.BaseName
            $label = Assert-TrashId $id
            [pscustomobject]@{ Id = $id; Label = $label; DeletedAt = [datetime]::ParseExact($id.Substring(0,17), 'yyyyMMddHHmmssfff', [Globalization.CultureInfo]::InvariantCulture) }
        } catch { Write-Warning '已跳过一个无效的垃圾箱记录。' }
    })
}

function Restore-TrashedProfile {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$StorePath,
          [switch]$SkipProcessCheck)
    $label = Assert-TrashId $Id
    Assert-AppClosed ([bool]$SkipProcessCheck)
    if (Get-PendingProfile -StorePath $StorePath) { throw '请先完成或恢复正在添加的账号。' }
    $trash = Get-TrashDirectory $StorePath $false
    if (-not $trash) { throw '垃圾箱中没有该账号。' }
    $source = Join-Path $trash "$Id.profile"
    Assert-RegularFile $source
    $destination = Join-Path $StorePath "$label.profile"
    if (Test-Path -LiteralPath $destination) { throw '同名账号已存在，不能覆盖；请先处理名称冲突。' }
    Test-AuthPayload (Unprotect-Payload ([IO.File]::ReadAllText($source))) | Out-Null
    [IO.File]::Move($source, $destination)
}

function Remove-TrashedProfile {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$AuthPath,
          [Parameter(Mandatory)][string]$StorePath,
          [switch]$SkipProcessCheck)
    Assert-TrashId $Id | Out-Null
    Assert-AppClosed ([bool]$SkipProcessCheck)
    if (Get-PendingProfile -StorePath $StorePath) { throw '请先完成或恢复正在添加的账号。' }
    $trash = Get-TrashDirectory $StorePath $false
    if (-not $trash) { throw '垃圾箱中没有该账号。' }
    $source = Join-Path $trash "$Id.profile"
    Assert-RegularFile $source
    Assert-RegularFile $AuthPath
    $currentId = Test-AuthPayload ([IO.File]::ReadAllText($AuthPath))
    $deletedId = Test-AuthPayload (Unprotect-Payload ([IO.File]::ReadAllText($source)))
    if ($currentId -eq $deletedId) { throw '不能永久删除当前登录账号的保存记录。' }
    [IO.File]::Delete($source)
}

function Assert-AppClosed([bool]$SkipProcessCheck) {
    if (-not $SkipProcessCheck -and @(Get-Process -Name ChatGPT,codex,codex-code-mode-host -ErrorAction SilentlyContinue).Count -gt 0) {
        throw '请先完全退出 ChatGPT/Codex 桌面应用及正在运行的任务。'
    }
}

function Get-PendingProfile {
    param([Parameter(Mandatory)][string]$StorePath)
    $path = Join-Path $StorePath 'add-account.dpapi'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    Assert-RegularFile $path
    $pending = Unprotect-Payload ([IO.File]::ReadAllText($path)) | ConvertFrom-Json -ErrorAction Stop
    Assert-Label ([string]$pending.SourceLabel)
    if ((Test-AuthPayload ([string]$pending.Payload)) -ne [string]$pending.AccountId) { throw '待添加账号的恢复记录无效。' }
    return $pending
}

function Start-AddProfile {
    param([Parameter(Mandatory)][string]$SourceLabel, [Parameter(Mandatory)][string]$AuthPath,
          [Parameter(Mandatory)][string]$StorePath, [switch]$SkipProcessCheck)
    Assert-Label $SourceLabel
    Assert-AppClosed ([bool]$SkipProcessCheck)
    Assert-Store $StorePath
    if (Get-PendingProfile -StorePath $StorePath) { throw '已有待添加的账号，请先完成保存或恢复。' }
    Assert-RegularFile $AuthPath
    $payload = [IO.File]::ReadAllText($AuthPath)
    $id = Test-AuthPayload $payload
    $saved = Get-SavedProfile -Label $SourceLabel -StorePath $StorePath
    if ($id -ne (Test-AuthPayload $saved)) { throw '当前登录账号与已保存账号不匹配。' }
    Write-Profile $SourceLabel $payload $StorePath $true
    $path = Join-Path $StorePath 'add-account.dpapi'
    $pending = @{ SourceLabel = $SourceLabel; AccountId = $id; Payload = $payload } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($path, (Protect-Payload $pending), [Text.Encoding]::ASCII)
    try { [IO.File]::Delete($AuthPath) }
    catch { throw '移走登录文件失败；恢复记录已保留，请先恢复原账号。' }
}

function Complete-AddProfile {
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$AuthPath,
          [Parameter(Mandatory)][string]$StorePath, [switch]$SkipProcessCheck)
    Assert-Label $Label
    Assert-AppClosed ([bool]$SkipProcessCheck)
    $pending = Get-PendingProfile -StorePath $StorePath
    if (-not $pending) { throw '没有待添加的账号。' }
    Assert-RegularFile $AuthPath
    $payload = [IO.File]::ReadAllText($AuthPath)
    if ((Test-AuthPayload $payload) -eq [string]$pending.AccountId) { throw '仍是原账号；请登录另一个账号后再保存。' }
    Write-Profile $Label $payload $StorePath $false
    [IO.File]::Delete((Join-Path $StorePath 'add-account.dpapi'))
}

function Restore-PendingProfile {
    param([Parameter(Mandatory)][string]$AuthPath, [Parameter(Mandatory)][string]$StorePath,
          [switch]$SkipProcessCheck)
    Assert-AppClosed ([bool]$SkipProcessCheck)
    $pending = Get-PendingProfile -StorePath $StorePath
    if (-not $pending) { throw '没有待恢复的账号。' }
    if (Test-Path -LiteralPath $AuthPath) {
        Assert-RegularFile $AuthPath
        if ((Test-AuthPayload ([IO.File]::ReadAllText($AuthPath))) -ne [string]$pending.AccountId) {
            throw '当前已有另一个账号，请先完成保存，不能直接覆盖。'
        }
    }
    $parent = Split-Path $AuthPath -Parent
    $temp = Join-Path $parent ('.auth-restore-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temp, [string]$pending.Payload, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $AuthPath) { Invoke-AtomicReplace $temp $AuthPath }
        else { [IO.File]::Move($temp, $AuthPath) }
        [IO.File]::Delete((Join-Path $StorePath 'add-account.dpapi'))
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
}

function Switch-SavedProfile {
    param([Parameter(Mandatory)][string]$SourceLabel, [Parameter(Mandatory)][string]$TargetLabel,
          [Parameter(Mandatory)][string]$AuthPath, [Parameter(Mandatory)][string]$StorePath,
          [switch]$SkipProcessCheck)
    Assert-Label $SourceLabel
    Assert-Label $TargetLabel
    if ($SourceLabel -eq $TargetLabel) { throw '源账号和目标账号相同。' }
    if (-not $SkipProcessCheck -and @(Get-Process -Name ChatGPT,codex,codex-code-mode-host -ErrorAction SilentlyContinue).Count -gt 0) {
        throw '请先完全退出 ChatGPT/Codex 桌面应用及正在运行的任务。'
    }
    Assert-RegularFile $AuthPath
    $current = [IO.File]::ReadAllText($AuthPath)
    $currentId = Test-AuthPayload $current
    $savedSource = Get-SavedProfile -Label $SourceLabel -StorePath $StorePath
    if ($currentId -ne (Test-AuthPayload $savedSource)) { throw '当前登录账号与源标签不匹配，已拒绝覆盖。' }
    $target = Get-SavedProfile -Label $TargetLabel -StorePath $StorePath
    $targetId = Test-AuthPayload $target
    if ($currentId -eq $targetId) { throw '两个标签指向同一个账号。' }
    Write-Profile $SourceLabel $current $StorePath $true
    $parent = Split-Path $AuthPath -Parent
    $temp = Join-Path $parent ('.auth-switch-' + [guid]::NewGuid().ToString('N'))
    $backup = Join-Path $StorePath ('recovery-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N') + '.dpapi')
    try {
        [IO.File]::WriteAllText($backup, (Protect-Payload $current), [Text.Encoding]::ASCII)
        [IO.File]::WriteAllText($temp, $target, (New-Object Text.UTF8Encoding($false)))
        Invoke-AtomicReplace $temp $AuthPath
        if ((Test-AuthPayload ([IO.File]::ReadAllText($AuthPath))) -ne $targetId) { throw '切换后校验失败。' }
    } catch {
        $failed = $_
        if (Test-Path -LiteralPath $backup) {
            $restore = Join-Path $parent ('.auth-restore-' + [guid]::NewGuid().ToString('N'))
            try {
                [IO.File]::WriteAllText($restore, (Unprotect-Payload ([IO.File]::ReadAllText($backup))), (New-Object Text.UTF8Encoding($false)))
                Invoke-AtomicReplace $restore $AuthPath
            } finally { if (Test-Path -LiteralPath $restore) { Remove-Item -LiteralPath $restore -Force } }
        }
        throw $failed
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
    return $backup
}

. (Join-Path $PSScriptRoot 'AccountQuota.ps1')

Export-ModuleMember -Function Test-AuthPayload,Get-AuthEmail,Save-CurrentProfile,Get-SavedProfile,Get-ProfileLabels,Move-ProfileToTrash,Get-TrashedProfiles,Restore-TrashedProfile,Remove-TrashedProfile,Switch-SavedProfile,Get-PendingProfile,Start-AddProfile,Complete-AddProfile,Restore-PendingProfile,Get-AccountQuotaKey,Get-CachedAccountQuota,Update-AccountQuota,Update-AccountQuotaBatch
