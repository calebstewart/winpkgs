<#
    winpkgs/scoopBucket - a Scoop bucket, added to the user's Scoop root.

    properties: name, source (string or null)

    A bucket is a git repository of manifests under <root>\buckets\<name>.
    `scoop bucket add <name> [<source>]` adds one; with no source, Scoop
    resolves one of its known bucket names (`scoop bucket known` lists them).
    Buckets belong to the user's Scoop root -- Scoop has no `--global` bucket --
    while the resource's scope is the document's.

    Get checks that the bucket directory exists and Test asks only that: the
    URL it was added from is not compared, since Scoop has no command to
    repoint a bucket and a changed source would otherwise be drift that never
    converges. Remove runs `scoop bucket rm`.
#>

function Get-WinPkgsScoopBucket {
    param([hashtable]$Properties, [hashtable]$Context)

    $name = [string]$Properties['name']
    $root = Get-WinPkgsScoopRoot -Scope user
    $dir = Join-Path $root "buckets\$name"
    return @{ exists = (Test-Path -LiteralPath $dir -PathType Container); name = $name; root = $root }
}

function Test-WinPkgsScoopBucket {
    param([hashtable]$Properties, [hashtable]$Current, [hashtable]$Context)
    return [bool]$Current['exists']
}

function Set-WinPkgsScoopBucket {
    param([hashtable]$Properties, [hashtable]$Current, [hashtable]$Context)

    $name = [string]$Properties['name']
    $source = [string]$Properties['source']
    if (-not $Current['exists']) {
        $arguments = @('bucket', 'add', $name)
        if ($source) { $arguments += $source }
        Invoke-WinPkgsScoop -ScoopArguments $arguments | Out-Null
        $after = Get-WinPkgsScoopBucket -Properties $Properties -Context $Context
        if (-not $after['exists']) { throw "scoop bucket add $name did not add the bucket" }
    }
    Add-WinPkgsOwned -Context $Context -Backend 'scoopBuckets' -Id $name
}

function Remove-WinPkgsScoopBucket {
    param([hashtable]$Properties, [hashtable]$Context)

    $name = [string]$Properties['name']
    $current = Get-WinPkgsScoopBucket -Properties $Properties -Context $Context
    if ($current['exists']) {
        Invoke-WinPkgsScoop -ScoopArguments @('bucket', 'rm', $name) | Out-Null
    }
    Remove-WinPkgsOwned -Context $Context -Backend 'scoopBuckets' -Id $name
}

function Format-WinPkgsScoopBucketChange {
    param([hashtable]$Properties, [hashtable]$Current)
    if (-not $Current['exists']) { return 'absent -> added' }
    return 'present'
}

Register-WinPkgsResource -Type 'winpkgs/scoopBucket' `
    -Get 'Get-WinPkgsScoopBucket' `
    -Test 'Test-WinPkgsScoopBucket' `
    -Set 'Set-WinPkgsScoopBucket' `
    -Remove 'Remove-WinPkgsScoopBucket' `
    -Describe 'Format-WinPkgsScoopBucketChange'
