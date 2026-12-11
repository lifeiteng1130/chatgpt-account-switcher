$script:codexQuotaBaseUrl = 'https://chatgpt.com/backend-api/'

function Test-CodexQuotaConnection([Threading.CancellationToken]$CancellationToken) {
    $CancellationToken.ThrowIfCancellationRequested()
    Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseCookies = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $deadline = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken, [Threading.CancellationToken]::None)
    $deadline.CancelAfter(5000)
    $response = $null
    try {
        $uri = [Uri]($script:codexQuotaBaseUrl + 'wham/usage')
        $response = $client.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
        # An unauthenticated 401 or 403 still establishes HTTPS reachability.
        return $response.StatusCode -ne [Net.HttpStatusCode]::ProxyAuthenticationRequired
    } catch {
        $CancellationToken.ThrowIfCancellationRequested()
        return $false
    } finally {
        if ($response) { $response.Dispose() }
        $client.Dispose()
        $deadline.Dispose()
    }
}

function Get-AccountQuotaKey([string]$Label, [string]$Payload) {
    Assert-Label $Label
    $id = Test-AuthPayload $Payload
    $data = ConvertFrom-Json -InputObject $Payload -ErrorAction Stop
    $idToken = [string]$data.tokens.id_token
    $claims = Get-AuthTokenClaims $idToken
    $subject = if ($claims -and $claims.PSObject.Properties['sub']) { [string]$claims.sub } else { $idToken }
    $keyInput = @($Label.ToLowerInvariant(), $id, $subject) | ConvertTo-Json -Compress
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($keyInput))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-CachedAccountQuota([string]$StorePath, [string]$Key) {
    if ($Key -notmatch '^[a-f0-9]{64}$') { return $null }
    $folder = Join-Path $StorePath 'quota'
    $path = Join-Path $folder "$Key.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        Assert-Store $folder
        Assert-RegularFile $path
        return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
    } catch { return $null }
}

function Get-CodexQuotaExecutable {
    $command = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    $desktopBin = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
    $executable = Get-ChildItem -LiteralPath $desktopBin -Directory -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        ForEach-Object { Join-Path $_.FullName 'codex.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1
    if ($executable) { return $executable }
    $npmBin = Join-Path $env:APPDATA 'npm\node_modules\@openai\codex\node_modules\@openai'
    $executable = Get-ChildItem -LiteralPath $npmBin -Filter codex.exe -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($executable) { return $executable.FullName }
    throw [IO.FileNotFoundException]::new('找不到 Codex CLI。')
}

function Send-CodexQuotaMessage($Process, [hashtable]$Message) {
    $Process.StandardInput.WriteLine(($Message | ConvertTo-Json -Depth 8 -Compress))
    $Process.StandardInput.Flush()
}

function Read-CodexQuotaReply($Process, [int]$Id, $Clock, [Threading.CancellationToken]$CancellationToken) {
    while ($true) {
        $lineTask = $Process.StandardOutput.ReadLineAsync()
        do {
            $CancellationToken.ThrowIfCancellationRequested()
            if ($Clock.ElapsedMilliseconds -ge 15000) { throw [TimeoutException]::new('额度查询超时。') }
        } until ($lineTask.Wait(200))
        if ($null -eq $lineTask.Result) { throw 'Codex 额度查询进程已退出。' }
        $reply = ConvertFrom-Json -InputObject $lineTask.Result -ErrorAction Stop
        if ($reply.PSObject.Properties['method']) {
            if ($reply.method -eq 'account/chatgptAuthTokens/refresh') {
                throw [UnauthorizedAccessException]::new('保存的登录已过期。')
            }
            continue
        }
        if (-not $reply.PSObject.Properties['id'] -or $reply.id -ne $Id) { continue }
        if ($reply.PSObject.Properties['error']) {
            if ([string]$reply.error.message -match '(?i)\b401\b|unauthorized|(?:token|session)\s+(?:has\s+)?expired') {
                throw [UnauthorizedAccessException]::new('保存的登录已过期。')
            }
            throw 'Codex 未能返回额度。'
        }
        if ($reply.PSObject.Properties['result']) { return $reply.result }
        throw 'Codex 额度响应无效。'
    }
}

function Invoke-CodexQuotaRead([string]$AccessToken, [string]$AccountId, [Threading.CancellationToken]$CancellationToken) {
    $CancellationToken.ThrowIfCancellationRequested()
    $exe = Get-CodexQuotaExecutable
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    $quotaHome = [IO.Path]::GetFullPath((Join-Path $tempRoot ('switcher-quota-' + [guid]::NewGuid().ToString('N'))))
    if ([IO.Path]::GetDirectoryName($quotaHome) -ne $tempRoot) { throw '额度查询目录无效。' }
    [void][IO.Directory]::CreateDirectory($quotaHome)
    $process = New-Object Diagnostics.Process
    $started = $false
    try {
        $process.StartInfo.FileName = $exe
        $process.StartInfo.Arguments = 'app-server --listen stdio:// -c chatgpt_base_url=' + $script:codexQuotaBaseUrl
        $process.StartInfo.WorkingDirectory = $quotaHome
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardInput = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        $process.StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
        $process.StartInfo.EnvironmentVariables['CODEX_HOME'] = $quotaHome
        $process.StartInfo.EnvironmentVariables['RUST_LOG'] = 'off'
        foreach ($name in @('OPENAI_API_KEY', 'CODEX_API_KEY', 'OPENAI_BASE_URL', 'CHATGPT_BASE_URL')) {
            $process.StartInfo.EnvironmentVariables.Remove($name)
        }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $started = $process.Start()
        if (-not $started) { throw '无法启动 Codex 额度查询。' }
        $process.BeginErrorReadLine()
        Send-CodexQuotaMessage $process @{ id = 1; method = 'initialize'; params = @{
            clientInfo = @{ name = 'local_account_switcher'; version = '1.0' }
            capabilities = @{ experimentalApi = $true }
        } }
        Read-CodexQuotaReply $process 1 $clock $CancellationToken | Out-Null
        Send-CodexQuotaMessage $process @{ method = 'initialized' }
        Send-CodexQuotaMessage $process @{ id = 2; method = 'account/login/start'; params = @{
            type = 'chatgptAuthTokens'; accessToken = $AccessToken; chatgptAccountId = $AccountId
        } }
        $login = Read-CodexQuotaReply $process 2 $clock $CancellationToken
        if ($login.type -ne 'chatgptAuthTokens') { throw 'Codex 未接受本次查询的账号。' }
        Send-CodexQuotaMessage $process @{ id = 3; method = 'account/rateLimits/read' }
        return (Read-CodexQuotaReply $process 3 $clock $CancellationToken)
    } finally {
        try {
            if ($started -and -not $process.HasExited) {
                $process.Kill()
                [void]$process.WaitForExit(1000)
            }
        } finally {
            $process.Dispose()
            try { [IO.Directory]::Delete($quotaHome, $true) } catch {}
        }
    }
}

function Update-AccountQuota {
    param(
        [string]$Label, [string]$StorePath, [string]$AuthPath,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )
    $saved = Get-SavedProfile -Label $Label -StorePath $StorePath
    $accountId = Test-AuthPayload $saved
    $key = Get-AccountQuotaKey -Label $Label -Payload $saved
    $payload = $saved
    try {
        Assert-RegularFile $AuthPath
        $current = [IO.File]::ReadAllText($AuthPath)
        if ((Get-AccountQuotaKey -Label $Label -Payload $current) -eq $key) { $payload = $current }
    } catch {}
    $tokens = (ConvertFrom-Json -InputObject $payload -ErrorAction Stop).tokens
    $result = Invoke-CodexQuotaRead -AccessToken $tokens.access_token -AccountId $accountId -CancellationToken $CancellationToken
    $limits = if ($result.PSObject.Properties['rateLimitsByLimitId'] -and $result.rateLimitsByLimitId -and
        $result.rateLimitsByLimitId.PSObject.Properties['codex']) { $result.rateLimitsByLimitId.codex } else { $result.rateLimits }
    $windows = @(foreach ($name in @('primary', 'secondary')) {
        if (-not $limits -or -not $limits.PSObject.Properties[$name]) { continue }
        $window = $limits.$name
        if (-not $window -or -not $window.PSObject.Properties['usedPercent'] -or $null -eq $window.usedPercent) { continue }
        $remaining = [Math]::Max(0, [Math]::Min(100, 100 - [double]$window.usedPercent))
        [pscustomobject]@{
            Minutes = if ($window.PSObject.Properties['windowDurationMins']) { [int]$window.windowDurationMins } else { 0 }
            RemainingPercent = $remaining
            ResetAt = if ($window.PSObject.Properties['resetsAt'] -and $window.resetsAt) { [long]$window.resetsAt } else { $null }
        }
    })
    if (-not $windows.Count) { throw '这个账号未返回可显示的 Codex 额度。' }
    $CancellationToken.ThrowIfCancellationRequested()
    $snapshot = [pscustomobject]@{ FetchedAt = [DateTimeOffset]::UtcNow.ToString('o'); Windows = $windows }
    Assert-Store $StorePath
    $folder = Join-Path $StorePath 'quota'
    Assert-Store $folder
    $path = Join-Path $folder "$key.json"
    $temp = Join-Path $folder ('.quota-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temp, ($snapshot | ConvertTo-Json -Depth 5 -Compress))
        if (Test-Path -LiteralPath $path) {
            Assert-RegularFile $path
            [IO.File]::Replace($temp, $path, [NullString]::Value)
        } else { [IO.File]::Move($temp, $path) }
    } finally {
        if (Test-Path -LiteralPath $temp) { [IO.File]::Delete($temp) }
    }
    return $snapshot
}

function Update-AccountQuotaBatch {
    param(
        [string]$StorePath, [string]$AuthPath, [object[]]$Targets,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )
    if (-not $Targets.Count) { return }
    $connected = Test-CodexQuotaConnection -CancellationToken $CancellationToken
    foreach ($target in $Targets) {
        if ($CancellationToken.IsCancellationRequested) { break }
        $message = ''
        if ($connected) {
            try {
                Update-AccountQuota -Label $target.Label -StorePath $StorePath -AuthPath $AuthPath -CancellationToken $CancellationToken | Out-Null
            } catch [UnauthorizedAccessException] { $message = '登录已过期，请重新登录后保存。' }
            catch [IO.FileNotFoundException] { $message = '找不到 Codex CLI，无法查询。' }
            catch [TimeoutException] { $message = '查询超时，请检查网络或 VPN 后重试。' }
            catch { $message = '暂时无法获取额度，请检查网络或账号状态。' }
        } else { $message = '无法连接 Codex。请开启 VPN 或检查代理后重试。' }
        [pscustomobject]@{ Key = $target.Key; Message = $message; ConnectionFailed = -not $connected }
    }
}
