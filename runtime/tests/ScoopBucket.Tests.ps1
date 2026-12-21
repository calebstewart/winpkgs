# winpkgs/scoopBucket: bucket directories under the user's Scoop root, the
# `scoop bucket add` / `rm` arguments a change runs, ownership, and prune.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\WinPkgs') -Force

    $env:WINPKGS_SCOOP_ROOT = Join-Path $TestDrive 'scoop'
    $script:Log = Join-Path $TestDrive 'scoop-log.txt'
    $script:Fake = Join-Path $TestDrive 'scoop.ps1'
    Set-Content -LiteralPath $script:Fake -Value @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
Add-Content -LiteralPath $env:WINPKGS_SCOOP_LOG -Value ($Arguments -join ' ')
if ($env:WINPKGS_SCOOP_CODE_OVERRIDE) {
    Write-Output 'scoop: test failure'
    exit [int]$env:WINPKGS_SCOOP_CODE_OVERRIDE
}
if ($Arguments.Count -ge 3 -and $Arguments[0] -eq 'bucket' -and $Arguments[1] -eq 'add') {
    New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT "buckets\$($Arguments[2])") | Out-Null
}
exit 0
'@
    Set-Content -LiteralPath $script:Log -Value ''
    $env:WINPKGS_SCOOP = $script:Fake
    $env:WINPKGS_SCOOP_LOG = $script:Log

    function Props([string]$Name, [string]$Source = $null) {
        return @{ name = $Name; source = $Source }
    }
    function Op([string]$Operation, [hashtable]$P, [hashtable]$Current) {
        $splat = @{ Type = 'winpkgs/scoopBucket'; Operation = $Operation; Properties = $P; Context = @{} }
        if ($Current) { $splat['Current'] = $Current }
        Invoke-WinPkgsResource @splat
    }
    function Calls { @(Get-Content -LiteralPath $script:Log | Where-Object { $_ }) }
    function New-OwnedContext([string[]]$Owned = @()) {
        return @{ State = @{ owned = @{ scoopBuckets = @($Owned) } } }
    }
}

AfterAll {
    foreach ($v in 'WINPKGS_SCOOP', 'WINPKGS_SCOOP_ROOT', 'WINPKGS_SCOOP_LOG', 'WINPKGS_SCOOP_CODE_OVERRIDE') {
        Remove-Item "Env:\$v" -ErrorAction SilentlyContinue
    }
}

Describe 'winpkgs/scoopBucket' {
    BeforeEach {
        Set-Content -LiteralPath $script:Log -Value ''
        Remove-Item Env:\WINPKGS_SCOOP_CODE_OVERRIDE -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets') -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'reads a bucket from the buckets directory of the user root' {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets\extras') | Out-Null
        $c = Op Get (Props 'extras')
        $c.exists | Should -BeTrue
        Op Test (Props 'extras') $c | Should -BeTrue
        (Op Get (Props 'absent')).exists | Should -BeFalse
        Op Describe (Props 'absent') (Op Get (Props 'absent')) | Should -Be 'absent -> added'
    }

    It 'adds a known bucket by name, without a source' {
        $ctx = New-OwnedContext
        Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Set -Properties (Props 'extras') -Current @{ exists = $false } -Context $ctx
        Calls | Should -Be @('bucket add extras')
        $ctx.State.owned.scoopBuckets | Should -Contain 'extras'
    }

    It 'adds a custom bucket with its repository URL' {
        $ctx = New-OwnedContext
        Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Set -Properties (Props 'mine' 'https://example.com/bucket') -Current @{ exists = $false } -Context $ctx
        Calls | Should -Be @('bucket add mine https://example.com/bucket')
    }

    It 'does nothing when the bucket is already there' {
        $ctx = New-OwnedContext @('extras')
        Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Set -Properties (Props 'extras') -Current @{ exists = $true } -Context $ctx
        Calls | Should -BeNullOrEmpty
        $ctx.State.owned.scoopBuckets | Should -Contain 'extras'
    }

    It 'removes a bucket and forgets ownership' {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets\extras') | Out-Null
        $ctx = New-OwnedContext @('extras')
        Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Remove -Properties (Props 'extras') -Context $ctx
        Calls | Should -Be @('bucket rm extras')
        $ctx.State.owned.scoopBuckets | Should -Not -Contain 'extras'
    }

    It 'throws when scoop exits non-zero' {
        $env:WINPKGS_SCOOP_CODE_OVERRIDE = '1'
        $ctx = New-OwnedContext
        { Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Set -Properties (Props 'extras') -Current @{ exists = $false } -Context $ctx } |
            Should -Throw '*scoop bucket add extras failed (exit 1)*scoop: test failure*'
    }
}

Describe 'scoop bucket prune policy' {
    BeforeAll {
        $env:WINPKGS_STATE_DIR = Join-Path $TestDrive 'state'
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_STATE_DIR 'home') | Out-Null
        @{ owned = @{ scoopBuckets = @('oldbucket') } } | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath (Join-Path $env:WINPKGS_STATE_DIR 'home\state.json') -Encoding utf8

        function Write-BucketDoc([bool]$Prune) {
            return @{
                version   = 2; kind = 'home'; name = 'bucket-prune'; root = $TestDrive
                settings  = @{
                    prune         = @{ scoopBuckets = $Prune; scoop = $false; winget = $false; files = $false }
                    generations   = @{ keep = 10; deleteOlderThan = $null }
                    substitutions = @()
                }
                resources = @()
            }
        }
    }

    AfterAll { Remove-Item Env:\WINPKGS_STATE_DIR -ErrorAction SilentlyContinue }

    It 'plans a remove for an owned bucket that is no longer declared' {
        $removes = @(Get-WinPkgsPlan -Document (Write-BucketDoc $true) | Where-Object Action -eq 'remove')
        $removes.Count | Should -Be 1
        $removes[0].Type | Should -Be 'winpkgs/scoopBucket'
        $removes[0].Id | Should -Be 'oldbucket'
        $removes[0].Detail | Should -Match 'no longer declared'
    }

    It 'plans nothing when winpkgs.prune.scoopBuckets is off' {
        $removes = @(Get-WinPkgsPlan -Document (Write-BucketDoc $false) | Where-Object Action -eq 'remove')
        $removes.Count | Should -Be 0
    }
}
