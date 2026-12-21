<#
    winpkgs/scoop - an application installed through Scoop.

    properties: name, bucket (string or null), version (string or null),
                scope (user | machine)

    Scoop keeps a root per scope: `user` is $env:SCOOP, then `root_path` in
    Scoop's config, then ~\scoop; `machine` (`--global`) is $env:SCOOP_GLOBAL
    then %ProgramData%\scoop. An app's state is read from its directory under
    apps\<name>\current without running Scoop: the manifest there names the
    version, the install info the bucket. Nothing here parses Scoop's console
    output, which is localized and written for people.

    `version` is a pin: present at another version is drift, installed with
    `scoop install <name>@<version>` (and switched with `scoop reset` when
    Scoop leaves another version current). `null` is present-is-enough: an
    installed app is never updated or downgraded.

    `bucket` only chooses what `scoop install` installs, as bucket/name. An
    app already installed from another bucket is not moved: Scoop has no
    command for it, and a bucket mismatch would be drift that never converges.

    Scoop has to be there before anything is installed with it: Get throws
    when an app needs installing or switching and Scoop is missing, so plan
    says so and an apply stops before it changes anything, rather than at
    the first Scoop package halfway through. An app that is already as
    declared needs no Scoop.

    Tests point the command and roots elsewhere with WINPKGS_SCOOP,
    WINPKGS_SCOOP_ROOT and WINPKGS_SCOOP_GLOBAL_ROOT.
#>

function Get-WinPkgsScoopRoot {
    param([ValidateSet('user', 'machine')][string]$Scope = 'user')

    if ($Scope -eq 'machine') {
        if ($env:WINPKGS_SCOOP_GLOBAL_ROOT) { return $env:WINPKGS_SCOOP_GLOBAL_ROOT }
        if ($env:SCOOP_GLOBAL) { return $env:SCOOP_GLOBAL }
        return (Join-Path $env:ProgramData 'scoop')
    }
    if ($env:WINPKGS_SCOOP_ROOT) { return $env:WINPKGS_SCOOP_ROOT }
    if ($env:SCOOP) { return $env:SCOOP }
    $configDir = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
    $configFile = Join-Path $configDir 'scoop\config.json'
    if (Test-Path -LiteralPath $configFile -PathType Leaf) {
        $config = Get-Content -LiteralPath $configFile -Raw -Encoding utf8 | ConvertFrom-WinPkgsJson
        if ($config['root_path']) { return [string]$config['root_path'] }
    }
    return (Join-Path $HOME 'scoop')
}

function Read-WinPkgsScoopJson {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-WinPkgsJson) }
    catch { return $null }
}

function Get-WinPkgsScoopApp {
    param([hashtable]$Properties, [hashtable]$Context)

    $name = [string]$Properties['name']
    $root = Get-WinPkgsScoopRoot -Scope $Properties['scope']
    $current = Join-Path $root "apps\$name\current"
    if (-not (Test-Path -LiteralPath $current -PathType Container)) {
        return @{ exists = $false; root = $root }
    }

    $version = $null
    foreach ($file in 'scoop-manifest.json', 'manifest.json') {
        $manifest = Read-WinPkgsScoopJson -Path (Join-Path $current $file)
        if ($manifest -and $manifest['version']) {
            $version = [string]$manifest['version']
            break
        }
    }
    $bucket = $null
    foreach ($file in 'scoop-install.json', 'install.json') {
        $install = Read-WinPkgsScoopJson -Path (Join-Path $current $file)
        if ($install -and $install['bucket']) {
            $bucket = [string]$install['bucket']
            break
        }
    }
    if (-not $version) {
        # A nightly manifest has no version; the directory the current link
        # names is the version.
        $item = Get-Item -LiteralPath $current -Force
        if ($item.PSIsContainer -and $item.LinkType) {
            $target = @($item.Target)[0]
            if ($target) { $version = Split-Path -Leaf ([string]$target) }
        }
    }
    return @{ exists = $true; version = $version; bucket = $bucket; root = $root }
}

function Get-WinPkgsScoopPackage {
    # What is installed, and -- before anything is changed -- that Scoop is
    # there when the app will need it.
    param([hashtable]$Properties, [hashtable]$Context)
    $current = Get-WinPkgsScoopApp -Properties $Properties -Context $Context
    $want = [string]$Properties['version']
    # A prune entry only runs Scoop when there is something to uninstall.
    $needsScoop = -not $Properties['prune'] -and (-not $current['exists'] -or ($want -and [string]$current['version'] -ine $want))
    if ($needsScoop) { Get-WinPkgsScoopScript | Out-Null }
    return $current
}

function Test-WinPkgsScoopPackage {
    param([hashtable]$Properties, [hashtable]$Current, [hashtable]$Context)
    if (-not $Current['exists']) { return $false }
    $want = [string]$Properties['version']
    if (-not $want) { return $true }
    $have = [string]$Current['version']
    return [bool]($have -and $have -ieq $want)
}

function Get-WinPkgsScoopScript {
    # Scoop itself lives in the user's root -- for a system configuration,
    # the root of the account that approved the elevation.
    $script = if ($env:WINPKGS_SCOOP) { $env:WINPKGS_SCOOP } else {
        Join-Path (Get-WinPkgsScoopRoot -Scope user) 'apps\scoop\current\bin\scoop.ps1'
    }
    if (-not (Test-Path -LiteralPath $script -PathType Leaf)) {
        throw "Scoop is not installed for $([Environment]::UserName) (expected $script); install it from https://scoop.sh first"
    }
    return $script
}

function Invoke-WinPkgsScoop {
    <#
    .SYNOPSIS
        Run Scoop in a child PowerShell, so an `exit` in Scoop cannot end the
        apply, and throw when it fails.
    #>
    param([Parameter(Mandatory)][string[]]$ScoopArguments)

    $script = Get-WinPkgsScoopScript
    $userRoot = Get-WinPkgsScoopRoot -Scope user
    $shims = Join-Path $userRoot 'shims'
    # The host the elevated phase is allowed to run under: not the MSIX pwsh,
    # which cannot write the HKLM keys a --global install does.
    $hostExe = Get-WinPkgsElevationHost
    $savedPath = $env:Path
    if ((Test-Path -LiteralPath $shims -PathType Container) -and (($savedPath -split ';') -notcontains $shims)) {
        # git and the other helpers Scoop calls are shims in the user's root,
        # which a session started before Scoop installed may not have on PATH.
        $env:Path = "$shims;$savedPath"
    }
    try {
        $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $script @ScoopArguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $env:Path = $savedPath
    }
    if ($code -ne 0) {
        $text = $output.Trim()
        $message = "scoop $($ScoopArguments -join ' ') failed (exit $code)"
        if ($text) { $message += ": $text" }
        throw $message
    }
    return $output
}

function Set-WinPkgsScoopPackage {
    param([hashtable]$Properties, [hashtable]$Current, [hashtable]$Context)

    $name = [string]$Properties['name']
    $bucket = [string]$Properties['bucket']
    $version = [string]$Properties['version']
    $machine = $Properties['scope'] -eq 'machine'

    if (-not $Current['exists'] -or ($version -and $Current['version'] -ine $version)) {
        $spec = if ($bucket) { "$bucket/$name" } else { $name }
        if ($version) { $spec = "$spec@$version" }
        $arguments = @('install', $spec)
        if ($machine) { $arguments += '--global' }
        Invoke-WinPkgsScoop -ScoopArguments $arguments | Out-Null

        $after = Get-WinPkgsScoopApp -Properties $Properties -Context $Context
        if ($version -and $after['version'] -and $after['version'] -ine $version) {
            # Scoop installed the pinned version beside the current one and
            # left the old one linked; reset switches the current link.
            Invoke-WinPkgsScoop -ScoopArguments @('reset', "$name@$version") | Out-Null
            $after = Get-WinPkgsScoopApp -Properties $Properties -Context $Context
        }
        if (-not $after['exists']) { throw "scoop install $spec did not install '$name'" }
        if ($version -and $after['version'] -and $after['version'] -ine $version) {
            throw "Scoop has '$name' at $($after['version']), not the pinned $version"
        }
    }

    Add-WinPkgsOwned -Context $Context -Backend 'scoop' -Id $name
}

function Remove-WinPkgsScoopPackage {
    param([hashtable]$Properties, [hashtable]$Context)

    $name = [string]$Properties['name']
    $current = Get-WinPkgsScoopApp -Properties $Properties -Context $Context
    if ($current['exists']) {
        $arguments = @('uninstall', $name)
        if ($Properties['scope'] -eq 'machine') { $arguments += '--global' }
        Invoke-WinPkgsScoop -ScoopArguments $arguments | Out-Null
    }
    Remove-WinPkgsOwned -Context $Context -Backend 'scoop' -Id $name
}

function Format-WinPkgsScoopChange {
    param([hashtable]$Properties, [hashtable]$Current)
    $want = [string]$Properties['version']
    if (-not $Current['exists']) {
        if ($want) { return "absent -> $want" }
        return 'absent -> installed'
    }
    $have = [string]$Current['version']
    if ($want -and $have -and $have -ine $want) { return "$have -> $want" }
    if ($have) { return "installed $have" }
    return 'installed'
}

Register-WinPkgsResource -Type 'winpkgs/scoop' `
    -Get 'Get-WinPkgsScoopPackage' `
    -Test 'Test-WinPkgsScoopPackage' `
    -Set 'Set-WinPkgsScoopPackage' `
    -Remove 'Remove-WinPkgsScoopPackage' `
    -Describe 'Format-WinPkgsScoopChange'
