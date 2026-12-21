# winpkgs/scoop: what it reads from Scoop's own app directories, what a
# version pin means, and the commands a change runs. Scoop itself is never
# run: state is a fixture root under $TestDrive, and the CLI is a stand-in
# script that records its arguments and writes what an install would leave.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\WinPkgs') -Force

    $env:WINPKGS_SCOOP_ROOT = Join-Path $TestDrive 'scoop'
    $env:WINPKGS_SCOOP_GLOBAL_ROOT = Join-Path $TestDrive 'scoop-global'

    $script:Log = Join-Path $TestDrive 'scoop-log.txt'
    $script:Fake = Join-Path $TestDrive 'scoop.ps1'
    Set-Content -LiteralPath $script:Fake -Value @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
Add-Content -LiteralPath $env:WINPKGS_SCOOP_LOG -Value ($Arguments -join ' ')
if ($env:WINPKGS_SCOOP_CODE_OVERRIDE) {
    Write-Output 'scoop: test failure'
    exit [int]$env:WINPKGS_SCOOP_CODE_OVERRIDE
}
if ($Arguments[0] -eq 'install') {
    $spec = $Arguments | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^-' } | Select-Object -First 1
    $m = [regex]::Match($spec, '^(?:[^/]+/)?([^@]+)(?:@(.+))?$')
    $app = $m.Groups[1].Value
    $ver = if ($m.Groups[2].Success) { $m.Groups[2].Value } else { '0.0.0' }
    $base = if ($Arguments -contains '--global') { $env:WINPKGS_SCOOP_GLOBAL_ROOT } else { $env:WINPKGS_SCOOP_ROOT }
    $cur = Join-Path $base "apps\$app\current"
    New-Item -ItemType Directory -Force -Path $cur | Out-Null
    @{ version = $ver } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $cur 'scoop-manifest.json') -Encoding utf8
    @{ bucket = 'main'; architecture = '64bit' } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $cur 'scoop-install.json') -Encoding utf8
}
exit 0
'@
    Set-Content -LiteralPath $script:Log -Value ''
    $env:WINPKGS_SCOOP = $script:Fake
    $env:WINPKGS_SCOOP_LOG = $script:Log

    function Props([string]$Name, [string]$Scope = 'user', [string]$Version = $null, [string]$Bucket = $null) {
        return @{ name = $Name; bucket = $Bucket; version = $Version; scope = $Scope }
    }
    function Op([string]$Operation, [hashtable]$P, [hashtable]$Current) {
        $splat = @{ Type = 'winpkgs/scoop'; Operation = $Operation; Properties = $P; Context = @{} }
        if ($Current) { $splat['Current'] = $Current }
        Invoke-WinPkgsResource @splat
    }
    function Install-App([string]$Name, [string]$Version, [string]$Bucket = 'main', [string]$Scope = 'user') {
        $root = if ($Scope -eq 'machine') { $env:WINPKGS_SCOOP_GLOBAL_ROOT } else { $env:WINPKGS_SCOOP_ROOT }
        $current = Join-Path $root "apps\$Name\current"
        New-Item -ItemType Directory -Force -Path $current | Out-Null
        @{ version = $Version } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $current 'scoop-manifest.json') -Encoding utf8
        @{ bucket = $Bucket; architecture = '64bit' } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $current 'scoop-install.json') -Encoding utf8
    }
    function Calls {
        @(Get-Content -LiteralPath $script:Log | Where-Object { $_ })
    }
    function New-OwnedContext([string[]]$Owned = @()) {
        return @{ State = @{ owned = @{ scoop = @($Owned) } } }
    }
}

AfterAll {
    foreach ($v in 'WINPKGS_SCOOP', 'WINPKGS_SCOOP_ROOT', 'WINPKGS_SCOOP_GLOBAL_ROOT',
        'WINPKGS_SCOOP_LOG', 'WINPKGS_SCOOP_CODE_OVERRIDE') {
        Remove-Item "Env:\$v" -ErrorAction SilentlyContinue
    }
}

Describe 'winpkgs/scoop reads what is installed' {
    It 'reads the version from the manifest and the bucket from the install info' {
        Install-App 'neovim' '0.13.0' 'main'
        $c = Op Get (Props 'neovim')
        $c.exists | Should -BeTrue
        $c.version | Should -Be '0.13.0'
        $c.bucket | Should -Be 'main'
    }

    It 'reads a machine-scope app from the global root, not the user one' {
        Install-App '7zip' '26.06' 'main' 'machine'
        (Op Get (Props '7zip' -Scope 'machine')).exists | Should -BeTrue
        (Op Get (Props '7zip')).exists | Should -BeFalse
    }

    It 'reports an app directory without current as absent' {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_SCOOP_ROOT 'apps\partial') | Out-Null
        (Op Get (Props 'partial')).exists | Should -BeFalse
    }
}

Describe 'winpkgs/scoop version pin' {
    BeforeAll {
        Install-App 'gh' '2.108.0'
        Install-App 'nodejs' '26.14.0'
    }

    It 'accepts any installed version when no version is pinned' {
        $c = Op Get (Props 'nodejs')
        Op Test (Props 'nodejs') $c | Should -BeTrue
        Op Test (Props 'nodejs' -Version '26.15.1') $c | Should -BeFalse
    }

    It 'wants a pinned version exactly, and describes the change' {
        $c = Op Get (Props 'gh')
        Op Test (Props 'gh' -Version '2.108.0') $c | Should -BeTrue
        Op Test (Props 'gh' -Version '2.107.0') $c | Should -BeFalse
        Op Describe (Props 'gh' -Version '2.107.0') $c | Should -Be '2.108.0 -> 2.107.0'
    }

    It 'is not satisfied by absence' {
        $c = Op Get (Props 'missing')
        $c.exists | Should -BeFalse
        Op Test (Props 'missing') $c | Should -BeFalse
        Op Describe (Props 'missing' -Version '1.0.0') $c | Should -Be 'absent -> 1.0.0'
    }
}

Describe 'winpkgs/scoop without Scoop installed' {
    BeforeAll {
        $script:SavedScoop = $env:WINPKGS_SCOOP
        $env:WINPKGS_SCOOP = Join-Path $TestDrive 'no-such-scoop.ps1'
        Install-App 'ripgrep' '15.0.0'
    }
    AfterAll { $env:WINPKGS_SCOOP = $script:SavedScoop }

    It 'refuses to plan installing an absent app, before anything changes' {
        { Op Get (Props 'firefox') } | Should -Throw '*Scoop is not installed*no-such-scoop.ps1*'
    }

    It 'refuses to plan switching to another pinned version' {
        { Op Get (Props 'ripgrep' -Version '14.1.1') } | Should -Throw '*Scoop is not installed*'
    }

    It 'needs no Scoop to prune an app that is already gone' {
        $p = Props 'firefox'; $p['prune'] = $true
        (Op Get $p).exists | Should -BeFalse
    }

    It 'needs no Scoop for an app that is already as declared' {
        (Op Get (Props 'ripgrep')).exists | Should -BeTrue
        (Op Get (Props 'ripgrep' -Version '15.0.0')).version | Should -Be '15.0.0'
    }
}

Describe 'winpkgs/scoop changes' {
    BeforeEach {
        Set-Content -LiteralPath $script:Log -Value ''
        Remove-Item Env:\WINPKGS_SCOOP_CODE_OVERRIDE -ErrorAction SilentlyContinue
        foreach ($n in 'firefox', 'gh') {
            Remove-Item -LiteralPath (Join-Path $env:WINPKGS_SCOOP_ROOT "apps\$n") -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $env:WINPKGS_SCOOP_GLOBAL_ROOT "apps\$n") -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'installs an absent app with bucket and pin, and records it as owned' {
        $ctx = New-OwnedContext
        $p = Props 'firefox' -Bucket 'extras' -Version '1.0.0'
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties $p -Current @{ exists = $false } -Context $ctx
        Calls | Should -Be @('install extras/firefox@1.0.0')
        $ctx.State.owned.scoop | Should -Contain 'firefox'
    }

    It 'installs a machine-scope app with --global' {
        $ctx = New-OwnedContext
        $p = Props 'firefox' -Scope 'machine'
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties $p -Current @{ exists = $false } -Context $ctx
        Calls | Should -Be @('install firefox --global')
    }

    It 'does nothing when the app is present at the pinned version' {
        $ctx = New-OwnedContext @('firefox')
        $p = Props 'firefox' -Version '0.13.0'
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties $p -Current @{ exists = $true; version = '0.13.0' } -Context $ctx
        Calls | Should -BeNullOrEmpty
        $ctx.State.owned.scoop | Should -Contain 'firefox'
    }

    It 'installs the pinned version when another one is installed' {
        Install-App 'gh' '2.107.0'
        $ctx = New-OwnedContext
        $p = Props 'gh' -Version '2.108.0'
        $cur = Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Get -Properties $p -Context @{}
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties $p -Current $cur -Context $ctx
        Calls | Should -Be @('install gh@2.108.0')
        $cur = Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Get -Properties $p -Context @{}
        $cur.version | Should -Be '2.108.0'
    }

    It 'uninstalls on remove, forgets ownership, and passes --global for machine scope' {
        Install-App 'gh' '2.108.0' 'main' 'machine'
        $ctx = New-OwnedContext @('gh')
        $p = Props 'gh' -Scope 'machine'
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Remove -Properties $p -Context $ctx
        Calls | Should -Be @('uninstall gh --global')
        $ctx.State.owned.scoop | Should -Not -Contain 'gh'
    }

    It 'runs Scoop under the host the elevated phase uses, not whichever pwsh is on PATH' {
        $hostPath = (Get-Process -Id $PID).Path
        Mock -ModuleName WinPkgs Get-WinPkgsElevationHost { $hostPath }
        $ctx = New-OwnedContext
        Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties (Props 'firefox') -Current @{ exists = $false } -Context $ctx
        Should -Invoke -ModuleName WinPkgs Get-WinPkgsElevationHost -Times 1 -Exactly
        Calls | Should -Be @('install firefox')
    }

    It 'throws with the output when scoop exits non-zero' {
        $env:WINPKGS_SCOOP_CODE_OVERRIDE = '1'
        $ctx = New-OwnedContext
        $p = Props 'firefox'
        { Invoke-WinPkgsResource -Type 'winpkgs/scoop' -Operation Set -Properties $p -Current @{ exists = $false } -Context $ctx } |
            Should -Throw '*scoop install firefox failed (exit 1)*scoop: test failure*'
    }
}

Describe 'scoop prune policy' {
    BeforeAll {
        $env:WINPKGS_STATE_DIR = Join-Path $TestDrive 'state'
        New-Item -ItemType Directory -Force -Path (Join-Path $env:WINPKGS_STATE_DIR 'home') | Out-Null
        @{ owned = @{ scoop = @('oldapp') } } | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath (Join-Path $env:WINPKGS_STATE_DIR 'home\state.json') -Encoding utf8

        function Write-ScoopDoc([bool]$Prune) {
            return @{
                version   = 2; kind = 'home'; name = 'scoop-prune'; root = $TestDrive
                settings  = @{
                    prune         = @{ scoop = $Prune; winget = $false; files = $false }
                    generations   = @{ keep = 10; deleteOlderThan = $null }
                    substitutions = @()
                }
                resources = @()
            }
        }
    }

    AfterAll {
        Remove-Item Env:\WINPKGS_STATE_DIR -ErrorAction SilentlyContinue
    }

    It 'plans a remove for an owned scoop package that is no longer declared' {
        $removes = @(Get-WinPkgsPlan -Document (Write-ScoopDoc $true) | Where-Object Action -eq 'remove')
        $removes.Count | Should -Be 1
        $removes[0].Type | Should -Be 'winpkgs/scoop'
        $removes[0].Id | Should -Be 'oldapp'
        $removes[0].Detail | Should -Match 'no longer declared'
    }

    It 'plans nothing when winpkgs.prune.scoop is off' {
        $removes = @(Get-WinPkgsPlan -Document (Write-ScoopDoc $false) | Where-Object Action -eq 'remove')
        $removes.Count | Should -Be 0
    }
}
