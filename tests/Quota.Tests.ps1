$module = Join-Path (Split-Path $PSScriptRoot -Parent) 'AccountSwitcher.psm1'
Import-Module $module -Force

Describe 'Saved account quotas' {
    BeforeEach {
        $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $store = Join-Path $caseRoot 'store'
        $auth = Join-Path $caseRoot 'auth.json'
        New-Item -ItemType Directory -Path $caseRoot | Out-Null
        $payloadA = '{"auth_mode":"chatgpt","tokens":{"id_token":"a","access_token":"saved-a","refresh_token":"c","account_id":"one"}}'
        $payloadB = '{"auth_mode":"chatgpt","tokens":{"id_token":"d","access_token":"saved-b","refresh_token":"f","account_id":"two"}}'
        [IO.File]::WriteAllText($auth, $payloadA)
        Save-CurrentProfile -Label 'one' -AuthPath $auth -StorePath $store
        [IO.File]::WriteAllText($auth, $payloadB)
        Save-CurrentProfile -Label 'two' -AuthPath $auth -StorePath $store
        $current = $payloadA.Replace('saved-a', 'current-a')
        [IO.File]::WriteAllText($auth, $current)
    }

    It 'reads both accounts independently, uses newer matching current auth, and retains cache after network failure' {
        Mock Invoke-CodexQuotaRead -ModuleName AccountSwitcher {
            $used = if ($AccessToken -eq 'current-a' -and $AccountId -eq 'one') { 23 } elseif ($AccessToken -eq 'saved-b' -and $AccountId -eq 'two') { 42 } else { throw 'Wrong account login' }
            [pscustomobject]@{ rateLimits = [pscustomobject]@{
                primary = [pscustomobject]@{ usedPercent = $used; windowDurationMins = 300; resetsAt = 1799215200 }
                secondary = [pscustomobject]@{ usedPercent = 10; windowDurationMins = 10080; resetsAt = 1799235200 }
            } }
        }
        $first = Update-AccountQuota -Label 'one' -StorePath $store -AuthPath $auth
        $second = Update-AccountQuota -Label 'two' -StorePath $store -AuthPath $auth
        $first.Windows[0].RemainingPercent | Should Be 77
        $second.Windows[0].RemainingPercent | Should Be 58
        $first.Windows[1].Minutes | Should Be 10080
        $first.Windows[0].ResetAt | Should Be 1799215200
        [IO.File]::ReadAllText($auth) | Should Be $current
        Get-SavedProfile -Label 'one' -StorePath $store | Should Be $payloadA

        Mock Invoke-CodexQuotaRead -ModuleName AccountSwitcher { throw [TimeoutException]::new('offline') }
        { Update-AccountQuota -Label 'one' -StorePath $store -AuthPath $auth } | Should Throw
        $key = Get-AccountQuotaKey -Label 'one' -Payload $payloadA
        (Get-CachedAccountQuota -StorePath $store -Key $key).Windows[0].RemainingPercent | Should Be 77
        $cacheFile = Get-ChildItem -LiteralPath (Join-Path $store 'quota') -Filter '*.json' | Select-Object -First 1
        [IO.File]::ReadAllText($cacheFile.FullName) | Should Not Match 'access_token|current-a|saved-a|saved-b'
    }

    It 'does not treat absent quota fields as 100 percent' {
        Mock Invoke-CodexQuotaRead -ModuleName AccountSwitcher {
            [pscustomobject]@{ rateLimits = [pscustomobject]@{ primary = $null; secondary = $null } }
        }
        { Update-AccountQuota -Label 'one' -StorePath $store -AuthPath $auth } | Should Throw
        $key = Get-AccountQuotaKey -Label 'one' -Payload $payloadA
        Get-CachedAccountQuota -StorePath $store -Key $key | Should BeNullOrEmpty
    }

    It 'checks connectivity once and skips account queries when the service is unreachable' {
        Mock Invoke-CodexQuotaRead -ModuleName AccountSwitcher {
            [pscustomobject]@{ rateLimits = [pscustomobject]@{
                primary = [pscustomobject]@{ usedPercent = 25; windowDurationMins = 300 }
            } }
        }
        Update-AccountQuota -Label 'one' -StorePath $store -AuthPath $auth | Out-Null
        $keyA = Get-AccountQuotaKey -Label 'one' -Payload $payloadA
        $keyB = Get-AccountQuotaKey -Label 'two' -Payload $payloadB
        $targets = @(
            [pscustomobject]@{ Label = 'one'; Key = $keyA }
            [pscustomobject]@{ Label = 'two'; Key = $keyB }
        )
        Mock Test-CodexQuotaConnection -ModuleName AccountSwitcher { $false }
        $results = @(Update-AccountQuotaBatch -StorePath $store -AuthPath $auth -Targets $targets)
        $results.Count | Should Be 2
        $results[0].ConnectionFailed | Should Be $true
        $results[1].ConnectionFailed | Should Be $true
        $results[0].Message | Should Match 'VPN'
        Assert-MockCalled Test-CodexQuotaConnection -ModuleName AccountSwitcher -Times 1 -Exactly -Scope It
        Assert-MockCalled Invoke-CodexQuotaRead -ModuleName AccountSwitcher -Times 1 -Exactly -Scope It
        (Get-CachedAccountQuota -StorePath $store -Key $keyA).Windows[0].RemainingPercent | Should Be 75
    }
}
