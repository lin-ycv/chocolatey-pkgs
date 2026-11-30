[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('everythingcmdpal', 'everythingcmdpal3', 'everythingpowertoys',
                 'everything-development', 'windows-app-runtime16', 'windows-app-runtime17')]
    [string]$Package
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$baseSha = git -C $root rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Could not resolve checkout commit.' }
$dir = Join-Path $root "manifests/$Package"
$nuspec = Join-Path $dir "$Package.nuspec"

function ConvertTo-NumericVersion([string]$Value) {
    if ($Value -notmatch '^\d+\.\d+(\.\d+){0,2}$') {
        throw "Unsupported non-numeric package version: $Value"
    }
    $v = [version]$Value
    return [version]::new($v.Major, $v.Minor, [Math]::Max(0, $v.Build), [Math]::Max(0, $v.Revision))
}

function Get-NuspecVersion {
    [xml]$doc = Get-Content -LiteralPath $nuspec -Raw
    if ([string]$doc.package.metadata.id -ne $Package) { throw 'Unexpected package ID in nuspec.' }
    return ConvertTo-NumericVersion ([string]$doc.package.metadata.version)
}

function Set-NuspecVersion([string]$Value) {
    $doc = [xml]::new()
    $doc.PreserveWhitespace = $true
    $doc.Load($nuspec)
    $doc.package.metadata.version = $Value
    $doc.Save($nuspec)
}

function Get-FeedVersions {
    # Use Chocolatey's own feed client rather than assuming the OData XML
    # contains a particular set of metadata elements.
    $rows = @(choco search $Package --exact --all-versions --limit-output --source 'https://community.chocolatey.org/api/v2/')
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "Chocolatey version lookup failed (exit code $exitCode)."
    }

    $versions = @(
        foreach ($row in $rows) {
            # Limited output uses package-id|version. Ignore informational lines.
            $parts = ([string]$row).Trim() -split '\|', 2
            if ($parts.Count -ne 2 -or $parts[0] -ine $Package) { continue }
            ConvertTo-NumericVersion $parts[1].Trim()
        }
    )
    if ($versions.Count -eq 0) {
        throw "Chocolatey returned no parseable published versions for $Package. Refusing to guess the next revision."
    }
    Write-Host "Chocolatey returned $($versions.Count) version(s) for $Package."
    return $versions
}

Push-Location $dir
try {
    $original = Get-NuspecVersion
    Import-Module Chocolatey-AU -ErrorAction Stop

    # AU's Force option can generate its own date-based fix version when the
    # local nuspec is already current. Reset only the runner's working copy
    # before synchronization so AU always uses the actual upstream version.
    Set-NuspecVersion '0.0.0'
    $global:au_Force = $true
    $global:au_NoCheckChocoVersion = $true
    $global:au_NoReadme = $true
    $result = ./update.ps1
    if (-not $result.Updated) { throw 'AU did not successfully synchronize the package.' }
    $upstream = Get-NuspecVersion
    if ($upstream -eq [version]'0.0.0.0') { throw 'AU did not set an upstream version.' }

    # Include the stored revision and all visible feed revisions; never publish
    # a lower version than the current package, even if upstream is stale.
    $versions = @($original, $upstream) + @(Get-FeedVersions)
    $highest = $versions | Sort-Object -Descending | Select-Object -First 1
    if ($highest.ToString(3) -ne $upstream.ToString(3)) {
        throw "Upstream $upstream is older than existing package $highest; refusing revision."
    }
    if ($highest.Revision -eq [int]::MaxValue) { throw 'Revision overflow.' }
    $revision = [version]::new($highest.Major, $highest.Minor, $highest.Build, ($highest.Revision + 1))
    Set-NuspecVersion $revision.ToString()

    # AU has already packed the base version. Build only the revised version
    # into a fresh directory, so the publishing step cannot pick the wrong file.
    $output = Join-Path $env:RUNNER_TEMP ("choco-revision-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $output | Out-Null
    choco pack $nuspec --outputdirectory $output
    if ($LASTEXITCODE -ne 0) { throw "Chocolatey pack failed: $LASTEXITCODE" }
    $packages = @(Get-ChildItem -LiteralPath $output -Filter '*.nupkg' -File)
    if ($packages.Count -ne 1) { throw 'Expected exactly one revised nupkg.' }
    if ($packages[0].Name -ne "$Package.$revision.nupkg") {
        throw "Unexpected packed filename: $($packages[0].Name)"
    }
    Write-Host "Upstream: $upstream; highest known: $highest; revision: $revision"
    "version=$revision" >> $env:GITHUB_OUTPUT
    "nupkg=$($packages[0].FullName)" >> $env:GITHUB_OUTPUT
    "base_sha=$baseSha" >> $env:GITHUB_OUTPUT
}
finally {
    Pop-Location
}
