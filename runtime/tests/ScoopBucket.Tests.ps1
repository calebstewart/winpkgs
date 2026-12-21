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

Describe 'a bucket the other configuration still uses' {
    BeforeAll {
        $env:WINPKGS_STATE_DIR = Join-Path $TestDrive 'shared-state'
        function Write-State([string]$Kind, [hashtable]$State) {
            $dir = Join-Path $env:WINPKGS_STATE_DIR $Kind
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $dir 'state.json') -Encoding utf8
        }
        function Write-SystemGeneration([string[]]$Buckets) {
            # Generation 1 of the system kind, declaring the given buckets.
            $gen = Join-Path $env:WINPKGS_STATE_DIR 'system\generations\001'
            New-Item -ItemType Directory -Force -Path (Join-Path $gen 'closure') | Out-Null
            $resources = @(foreach ($b in $Buckets) {
                    @{ type = 'winpkgs/scoopBucket'; id = $b; scope = 'machine'; properties = @{ name = $b; source = $null } }
                })
            @{ version = 2; kind = 'system'; name = 'sys'; settings = @{}; resources = $resources } | ConvertTo-Json -Depth 10 |
                Set-Content -LiteralPath (Join-Path $gen 'closure\config.json') -Encoding utf8
            @{ fingerprint = 'x'; files = @{}; directories = @() } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $gen 'manifest.json') -Encoding utf8
        }
        function Write-HomeDoc {
            return @{
                version   = 2; kind = 'home'; name = 'bucket-prune'; root = $TestDrive
                settings  = @{
                    prune         = @{ scoopBuckets = $true; scoop = $false; winget = $false; files = $false }
                    generations   = @{ keep = 10; deleteOlderThan = $null }
                    substitutions = @()
                }
                resources = @()
            }
        }
        function Removes { @(Get-WinPkgsPlan -Document (Write-HomeDoc) | Where-Object Action -eq 'remove') }
    }
    BeforeEach {
        Remove-Item -LiteralPath $env:WINPKGS_STATE_DIR -Recurse -Force -ErrorAction SilentlyContinue
        Set-Content -LiteralPath $script:Log -Value ''
        Write-State home @{ owned = @{ scoopBuckets = @('extras') } }
    }
    AfterAll { Remove-Item Env:\WINPKGS_STATE_DIR -ErrorAction SilentlyContinue }

    It 'removes a bucket nothing else uses' {
        Write-State system @{ owned = @{ scoopBuckets = @() } }
        $r = @(Removes)
        $r.Count | Should -Be 1
        $r[0].Resource.properties.forget | Should -BeFalse
    }

    It 'only forgets a bucket the other kind owns' {
        Write-State system @{ owned = @{ scoopBuckets = @('extras') } }
        $r = @(Removes)
        $r.Count | Should -Be 1
        $r[0].Resource.properties.forget | Should -BeTrue
        $r[0].Detail | Should -Match 'system configuration still uses it'
    }

    It 'only forgets a bucket the other kind''s current generation declares, owned or not' {
        Write-State system @{ owned = @{ scoopBuckets = @() }; current = 1 }
        Write-SystemGeneration @('extras')
        (Removes)[0].Resource.properties.forget | Should -BeTrue
    }

    It 'leaves the bucket and its ownership alone when the other kind cannot be read' {
        $dir = Join-Path $env:WINPKGS_STATE_DIR 'system'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'state.json') -Value '{ not json'
        $r = @(Removes) 3>$null
        $r.Count | Should -Be 0
    }

    It 'forgetting runs no scoop and drops only the ownership' {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets\extras') | Out-Null
        $ctx = New-OwnedContext @('extras')
        Invoke-WinPkgsResource -Type 'winpkgs/scoopBucket' -Operation Remove -Properties @{ name = 'extras'; source = $null; forget = $true } -Context $ctx
        Calls | Should -BeNullOrEmpty
        $ctx.State.owned.scoopBuckets | Should -Not -Contain 'extras'
        Test-Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets\extras') | Should -BeTrue
    }
}

Describe 'winpkgs/scoopBucket without Scoop installed' {
    BeforeAll {
        $script:SavedScoop = $env:WINPKGS_SCOOP
        $env:WINPKGS_SCOOP = Join-Path $TestDrive 'no-such-scoop.ps1'
    }
    AfterAll { $env:WINPKGS_SCOOP = $script:SavedScoop }

    It 'refuses to plan adding a bucket' {
        { Op Get (Props 'nonportable') } | Should -Throw '*Scoop is not installed*'
    }

    It 'needs no Scoop to prune a bucket that is already gone' {
        (Op Get @{ name = 'gone'; source = $null; prune = $true }).exists | Should -BeFalse
    }

    It 'needs no Scoop for a bucket that is already there' {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'buckets\versions') | Out-Null
        (Op Get (Props 'versions')).exists | Should -BeTrue
    }
}
