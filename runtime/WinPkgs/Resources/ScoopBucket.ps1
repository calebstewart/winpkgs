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

    Both configurations share the one Scoop root, so a bucket one of them
    stops declaring may still be the other's: owned by it, or declared by
    the generation it is on. Then prune only forgets owning it (properties
    `forget`) and the bucket stays (Get-WinPkgsScoopBucketsInUse).

    Get throws when the bucket has to be added and Scoop is missing, so the
    apply stops before it changes anything (see Scoop.ps1).
#>

function Get-WinPkgsScoopBucket {
    param([hashtable]$Properties, [hashtable]$Context)

    $name = [string]$Properties['name']
    $root = Get-WinPkgsScoopRoot -Scope user
    $dir = Join-Path $root "buckets\$name"
    $exists = Test-Path -LiteralPath $dir -PathType Container
    if (-not $exists -and -not $Properties['prune']) { Get-WinPkgsScoopScript | Out-Null }
    return @{ exists = $exists; name = $name; root = $root }
}

function Get-WinPkgsScoopBucketsInUse {
    <#
        The buckets the other configuration kind uses: those its ledger owns and
        those the document of its current generation declares. Throws when that
        cannot be read, so that the caller can leave the bucket alone.
    #>
    param([Parameter(Mandatory)][ValidateSet('system', 'home')][string]$Kind)
    $names = @{}
    $state = Read-WinPkgsState -Kind $Kind
    foreach ($n in @($state['owned']['scoopBuckets'])) { if ($n) { $names[[string]$n] = $true } }
    $current = [int]$state['current']
    if ($current -gt 0 -and (Get-WinPkgsGenerationManifest -Kind $Kind -Number $current)) {
        $document = Read-WinPkgsGenerationDocument -Kind $Kind -Number $current
        foreach ($r in @($document['resources'])) {
            if ($r['type'] -eq 'winpkgs/scoopBucket') { $names[[string]$r['properties']['name']] = $true }
        }
    }
    return $names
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
    if ($current['exists'] -and -not $Properties['forget']) {
        Invoke-WinPkgsScoop -ScoopArguments @('bucket', 'rm', $name) | Out-Null
    }
    Remove-WinPkgsOwned -Context $Context -Backend 'scoopBuckets' -Id $name
}

function Format-WinPkgsScoopBucketChange {
    param([hashtable]$Properties, [hashtable]$Current)
    if ($Properties['forget']) { return 'still used by the other configuration; forgotten, not removed' }
    if (-not $Current['exists']) { return 'absent -> added' }
    return 'present'
}

Register-WinPkgsResource -Type 'winpkgs/scoopBucket' `
    -Get 'Get-WinPkgsScoopBucket' `
    -Test 'Test-WinPkgsScoopBucket' `
    -Set 'Set-WinPkgsScoopBucket' `
    -Remove 'Remove-WinPkgsScoopBucket' `
    -Describe 'Format-WinPkgsScoopBucketChange'
