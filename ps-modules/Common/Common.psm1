function Write-Utf8NoBom {
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-GitUtf8 {
    <#
    .SYNOPSIS
    Runs git in RepoDir with UTF-8 stdout/stderr decoding (compatible with
    Windows PowerShell 5.1 and PowerShell 7+ across platforms). Private helper.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$RepoDir,
        [Parameter(Mandatory)] [string[]]$Arguments
    )

    $gitCmd = Get-Command git -ErrorAction Stop
    $allArgs = @('-C', $RepoDir, '-c', 'core.quotepath=false') + $Arguments

    $quotedArgs = foreach ($arg in $allArgs) {
        if ($arg.Length -eq 0) {
            '""'
        } elseif ($arg -notmatch '[\s"]') {
            $arg
        } else {
            $sb = [System.Text.StringBuilder]::new('"')
            $bs = 0
            foreach ($ch in $arg.ToCharArray()) {
                if ($ch -eq '\') {
                    $bs++
                } elseif ($ch -eq '"') {
                    $null = $sb.Append('\', $bs * 2 + 1).Append('"')
                    $bs = 0
                } else {
                    if ($bs -gt 0) { $null = $sb.Append('\', $bs); $bs = 0 }
                    $null = $sb.Append($ch)
                }
            }
            if ($bs -gt 0) { $null = $sb.Append('\', $bs * 2) }
            $null = $sb.Append('"')
            $sb.ToString()
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $gitCmd.Source
    $psi.Arguments = ($quotedArgs -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    try {
        $null = $proc.Start()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        $stderr = $errTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) {
            throw "git $($Arguments -join ' ') failed (exit $($proc.ExitCode)): $stderr"
        }
        return $stdout
    } finally {
        $proc.Dispose()
    }
}

function New-GitReleaseNotesMarkdown {
    <#
    .SYNOPSIS
    Generates GitHub-flavored Markdown release notes from Conventional Commits
    since the previous stable release tag (cumulative for both stable and
    insider channels), writes "<ProductKey>-<VersionTag>-release-notes.md" in
    OutDir, and returns the generated file's name (not full path).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$RepoDir,
        [Parameter(Mandatory)] [string]$ProductKey,
        [Parameter(Mandatory)] [string]$VersionTag,
        [Parameter(Mandatory)] [string]$OutDir,
        [string]$Repository = "",
        [string]$BaseTag = ""
    )

    if ([string]::IsNullOrWhiteSpace($BaseTag)) {
        $rawTags = Invoke-GitUtf8 -RepoDir $RepoDir -Arguments @(
            'tag', '-l', 'v[0-9]*', '--merged', 'HEAD', '--sort=-v:refname', '--sort=-creatordate'
        )
        $stableTagRx = [regex]'^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$'
        $resolvedBaseTag = ""
        foreach ($line in ($rawTags -split "\r?\n")) {
            $tag = $line.Trim()
            if (-not $tag -or $tag -eq $VersionTag) { continue }
            if (-not $stableTagRx.IsMatch($tag)) { continue }
            $resolvedBaseTag = $tag
            break
        }
    } else {
        $resolvedBaseTag = $BaseTag.Trim()
    }

    $range = if ($resolvedBaseTag) { "$resolvedBaseTag..HEAD" } else { "HEAD" }
    $rawLog = Invoke-GitUtf8 -RepoDir $RepoDir -Arguments @(
        'log', '--no-merges', '--format=%H%x1f%h%x1f%s%x1f%b%x1e', $range
    )

    $categories = [ordered]@{
        'Breaking Changes' = [System.Collections.Generic.List[string]]::new()
        'Features'         = [System.Collections.Generic.List[string]]::new()
        'Bug Fixes'        = [System.Collections.Generic.List[string]]::new()
        'Security'         = [System.Collections.Generic.List[string]]::new()
        'Performance'      = [System.Collections.Generic.List[string]]::new()
        'Refactoring'      = [System.Collections.Generic.List[string]]::new()
        'Documentation'    = [System.Collections.Generic.List[string]]::new()
        'Other Changes'    = [System.Collections.Generic.List[string]]::new()
    }
    $maintenanceItems = [System.Collections.Generic.List[string]]::new()

    $commitRx = [regex]'^(?<type>[a-zA-Z]+)(?:\((?<scope>[^)]+)\))?(?<breaking>!)?:\s*(?<desc>.+)$'
    $records = $rawLog -split [char]0x1E
    foreach ($rec in $records) {
        if ([string]::IsNullOrWhiteSpace($rec)) { continue }
        $parts = $rec -split [char]0x1F, 4
        if ($parts.Count -lt 3) { continue }

        $fullHash  = $parts[0].Trim()
        $shortHash = $parts[1].Trim()
        $subject   = $parts[2].Trim()
        $body      = if ($parts.Count -ge 4) { $parts[3] } else { "" }
        if (-not $fullHash -or -not $subject) { continue }

        $refSuffix = if ($Repository) {
            " ([$shortHash](https://github.com/$Repository/commit/$fullHash))"
        } else {
            " (``$shortHash``)"
        }

        $match = $commitRx.Match($subject)
        if ($match.Success) {
            $type       = $match.Groups['type'].Value.ToLowerInvariant()
            $scope      = $match.Groups['scope'].Value.Trim()
            $breaking   = $match.Groups['breaking'].Value
            $desc       = $match.Groups['desc'].Value.Trim()
            $isBreaking = ($breaking -eq '!') -or ($body -match '(?m)^BREAKING[ -]CHANGE:\s*')

            if (-not $isBreaking) {
                if ($type -eq 'chore' -and ($desc -match '^bump version\b' -or $scope -eq 'release')) {
                    continue
                }
                if ($type -eq 'docs' -and $scope -ieq 'changelog') {
                    continue
                }
            }

            $bullet = if ($scope) {
                "- **${scope}:** $desc$refSuffix"
            } else {
                "- $desc$refSuffix"
            }

            if ($isBreaking) {
                $categories['Breaking Changes'].Add($bullet)
            } else {
                switch ($type) {
                    'feat'     { $categories['Features'].Add($bullet) }
                    'fix'      { $categories['Bug Fixes'].Add($bullet) }
                    'security' { $categories['Security'].Add($bullet) }
                    'sec'      { $categories['Security'].Add($bullet) }
                    'perf'     { $categories['Performance'].Add($bullet) }
                    'refactor' { $categories['Refactoring'].Add($bullet) }
                    'docs'     { $categories['Documentation'].Add($bullet) }
                    { $_ -in @('chore', 'ci', 'test', 'style', 'build') } {
                        $maintenanceItems.Add($bullet)
                    }
                    default { $categories['Other Changes'].Add($bullet) }
                }
            }
        } else {
            if ($subject -match '^Merge ') { continue }
            $isBreaking = ($body -match '(?m)^BREAKING[ -]CHANGE:\s*')
            $bullet = "- $subject$refSuffix"
            if ($isBreaking) {
                $categories['Breaking Changes'].Add($bullet)
            } else {
                $categories['Other Changes'].Add($bullet)
            }
        }
    }

    $sections = [System.Collections.Generic.List[string]]::new()
    foreach ($heading in $categories.Keys) {
        $items = $categories[$heading]
        if ($items.Count -eq 0) { continue }
        $sections.Add("### $heading`n`n" + ($items -join "`n"))
    }

    if ($sections.Count -eq 0) {
        if ($maintenanceItems.Count -gt 0) {
            $sections.Add("### Maintenance`n`n" + ($maintenanceItems -join "`n"))
        } elseif ($resolvedBaseTag) {
            $sections.Add("No notable changes since ``$resolvedBaseTag``.")
        } else {
            $sections.Add("Automatically generated release.")
        }
    }

    if ($Repository) {
        if ($resolvedBaseTag) {
            $sections.Add("**Full Changelog:** https://github.com/$Repository/compare/$resolvedBaseTag...$VersionTag")
        } else {
            $sections.Add("**Full Changelog:** https://github.com/$Repository/commits/$VersionTag")
        }
    }

    $fileName = "$ProductKey-$VersionTag-release-notes.md"
    $outputPath = Join-Path $OutDir $fileName
    $content = ($sections -join "`n`n") + "`n"
    Write-Utf8NoBom -Path $outputPath -Content $content
    return $fileName
}

function Remove-EmptyEntries {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Table
    )

    $result = [ordered]@{}
    foreach ($key in $Table.Keys) {
        $value = $Table[$key]
        if ($value -is [System.Collections.IDictionary]) {
            $value = Remove-EmptyEntries -Table $value
            if ($value.Count -eq 0) { continue }
        }
        $result[$key] = $value
    }
    return $result
}

function New-Manifest {
    <#
    .SYNOPSIS
    Writes "manifest.json" for a Nikrun product build (matching Niksphere's manifest schema).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$ProductKey,
        [Parameter(Mandatory)] [string]$ProductName,
        [Parameter(Mandatory)] [string]$VersionTag,
        [Parameter(Mandatory)] [string]$OutDir,
        [System.Collections.Specialized.OrderedDictionary]$Downloads = [ordered]@{},
        [System.Collections.Specialized.OrderedDictionary]$Specs = [ordered]@{},
        [System.Collections.Specialized.OrderedDictionary]$Sdks = [ordered]@{}
    )

    $cleanSemVer = ($VersionTag.Trim()) -replace '^[vV]', ''
    $product = [ordered]@{
        "name"         = $ProductName
        "version"      = $cleanSemVer
        "published_at" = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        "downloads"    = $Downloads
    }

    $prunedSpecs = Remove-EmptyEntries -Table $Specs
    if ($prunedSpecs.Count -gt 0) { $product["specs"] = $prunedSpecs }
    $prunedSdks = Remove-EmptyEntries -Table $Sdks
    if ($prunedSdks.Count -gt 0) { $product["sdks"] = $prunedSdks }

    $manifest = [ordered]@{ $ProductKey = $product }

    $manifestPath = Join-Path $OutDir "manifest.json"
    $json = $manifest | ConvertTo-Json -Depth 10
    Write-Utf8NoBom -Path $manifestPath -Content "$json`n"

    return $manifest
}

function Resolve-BuildVersion {
    <#
    .SYNOPSIS
    Resolves SemVer Version (without leading "v", e.g. "0.1.0", "0.1.0-insider.42", "0.1.0-dev.0"),
    Git VersionTag (with leading "v", e.g. "v0.1.0", "v0.1.0-insider.42", "v0.1.0-dev.0"),
    and CleanVersion (core "MAJOR.MINOR.PATCH", e.g. "0.1.0") from an explicit -Version or version.txt.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$RootDir,
        [string]$Version = "",
        [ValidateSet('dev', 'insider', 'stable')]
        [string]$Channel = "dev",
        [ValidateRange(0, [int]::MaxValue)]
        [int]$BuildNumber = 0
    )

    $semVerRx = [regex]'^(?<core>(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))(?:-(?<pre>(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+(?<build>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$'

    if ([string]::IsNullOrWhiteSpace($Version)) {
        $versionFile = Join-Path $RootDir "version.txt"
        if (-not (Test-Path $versionFile)) {
            throw "Error: version.txt not found in directory $RootDir"
        }
        $baseVersion = ((Get-Content -Path $versionFile -Raw).Trim()) -replace '^[vV]', ''
        if ($baseVersion -notmatch '^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$') {
            throw "Error: version.txt in $RootDir must contain a valid MAJOR.MINOR.PATCH SemVer, got '$baseVersion'"
        }
        $cleanVersion = $baseVersion
        switch ($Channel) {
            'stable'  { $semVer = $baseVersion }
            'insider' { $semVer = "${baseVersion}-insider.${BuildNumber}" }
            default   { $semVer = "${baseVersion}-dev.${BuildNumber}" }
        }
    } else {
        $semVer = ($Version.Trim()) -replace '^[vV]', ''
        $m = $semVerRx.Match($semVer)
        if (-not $m.Success) {
            throw "Error: -Version '$Version' is not a valid Semantic Versioning 2.0.0 version."
        }
        $cleanVersion = $m.Groups['core'].Value
    }

    return [PSCustomObject]@{
        Version      = $semVer
        VersionTag   = "v$semVer"
        CleanVersion = $cleanVersion
    }
}

function Get-FileSha256 {
    <#
    .SYNOPSIS
    Computes and returns the lowercase SHA-256 hex digest of FilePath.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$FilePath
    )

    if (-not (Test-Path $FilePath -PathType Leaf)) {
        throw "Cannot compute SHA-256: file not found at $FilePath"
    }

    return (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
}

function New-ZipArchive {
    <#
    .SYNOPSIS
    Packages Files (staged into a clean temporary directory so archive entries sit at
    the root and preserve Unix executable permissions) into DestinationZipPath.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string[]]$SourceFiles,
        [Parameter(Mandatory)] [string]$DestinationZipPath
    )

    $isWinHost = if (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) {
        [bool]$IsWindows
    } else {
        ($env:OS -match 'Windows')
    }

    $destFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationZipPath)
    $destParent = Split-Path -Parent $destFull
    if ($destParent -and -not (Test-Path $destParent)) {
        New-Item -ItemType Directory -Path $destParent -Force | Out-Null
    }
    if (Test-Path $destFull) {
        Remove-Item -Path $destFull -Force
    }

    $stageDir = Join-Path ([System.IO.Path]::GetTempPath()) ("nikrun-zip-stage-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    try {
        $entryNames = @()
        foreach ($src in $SourceFiles) {
            if (-not (Test-Path $src -PathType Leaf)) {
                throw "Source file for ZIP archive not found: $src"
            }
            $name = [System.IO.Path]::GetFileName($src)
            $stagedFile = Join-Path $stageDir $name
            Copy-Item -Path $src -Destination $stagedFile -Force
            if ((-not $isWinHost) -and ($name -notmatch '^(LICENSE|COPYING|README)(\..+)?$') -and ($name -notmatch '\.(txt|md|json|yaml|yml)$') -and (Get-Command chmod -ErrorAction SilentlyContinue)) {
                & chmod +x $stagedFile
            }
            $entryNames += $name
        }

        if ((-not $isWinHost) -and (Get-Command zip -ErrorAction SilentlyContinue)) {
            Push-Location $stageDir
            try {
                & zip -q $destFull @entryNames
                if ($LASTEXITCODE -ne 0) { throw "zip failed with exit code $LASTEXITCODE" }
            } finally {
                Pop-Location
            }
        } elseif ($isWinHost -and (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
            Push-Location $stageDir
            try {
                & tar.exe -a -cf $destFull @entryNames
                if ($LASTEXITCODE -ne 0) { throw "tar.exe failed with exit code $LASTEXITCODE" }
            } finally {
                Pop-Location
            }
        } else {
            $stagedPaths = $entryNames | ForEach-Object { Join-Path $stageDir $_ }
            Compress-Archive -Path $stagedPaths -DestinationPath $destFull -Force
        }
    } finally {
        Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    return $destFull
}

function New-NpmCycloneDxSbom {
    <#
    .SYNOPSIS
    Runs "@cyclonedx/cyclonedx-npm" against FrontendDir (excluding devDependencies),
    patches main component version/purl to VersionTag, enriches component hashes from
    package-lock.json SRI integrity strings, and writes
    "<ProductKey>-<VersionTag>-sbom.cdx.json" in OutDir.
    Returns the generated file's name (not full path).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$FrontendDir,
        [Parameter(Mandatory)] [string]$ProductKey,
        [Parameter(Mandatory)] [string]$VersionTag,
        [string]$ComponentKey = "",
        [Parameter(Mandatory)] [string]$OutDir
    )

    Write-Host "  -> Generating CycloneDX SBOM$(if ($ComponentKey) { " ($ComponentKey)" })..."
    $sbomFileName = if ($ComponentKey) { "$ProductKey-$VersionTag-$ComponentKey-sbom.cdx.json" } else { "$ProductKey-$VersionTag-sbom.cdx.json" }
    $sbomPath = Join-Path $OutDir $sbomFileName

    Push-Location $FrontendDir
    try {
        npx --yes @cyclonedx/cyclonedx-npm --omit dev --ignore-npm-errors --output-file $sbomPath
        if ($LASTEXITCODE -ne 0 -and $null -ne $LASTEXITCODE) {
            throw "cyclonedx-npm failed for $ProductKey$(if ($ComponentKey) { " ($ComponentKey)" })"
        }

        $patchScript = @'
const fs = require('fs');
const path = require('path');

const sbomPath = process.argv[2];
const lockPath = process.argv[3];
const versionTag = process.argv[4];

const bom = JSON.parse(fs.readFileSync(sbomPath, 'utf8'));
if (bom.metadata && bom.metadata.component) {
  const comp = bom.metadata.component;
  const origVer = comp.version || '';
  comp.version = versionTag;
  if (origVer && typeof comp.purl === 'string') {
    comp.purl = comp.purl.replace('@' + origVer, '@' + versionTag);
  }
  if (origVer && typeof comp['bom-ref'] === 'string') {
    comp['bom-ref'] = comp['bom-ref'].replace('@' + origVer, '@' + versionTag);
  }
}

const integrityMap = new Map();
if (fs.existsSync(lockPath)) {
  const lock = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
  const packages = lock.packages || {};
  for (const [pkgPath, pkg] of Object.entries(packages)) {
    const nmIdx = pkgPath.lastIndexOf('node_modules/');
    if (!pkg || !pkg.integrity || nmIdx < 0) continue;
    const name = pkgPath.slice(nmIdx + 'node_modules/'.length);
    integrityMap.set(`${name}@${pkg.version}`, pkg.integrity);
  }
}

const algByPrefix = { sha512: 'SHA-512', sha384: 'SHA-384', sha256: 'SHA-256', sha1: 'SHA-1' };
for (const comp of bom.components || []) {
  if (Array.isArray(comp.hashes) && comp.hashes.length > 0) continue;
  const key = comp.group ? `${comp.group}/${comp.name}@${comp.version}` : `${comp.name}@${comp.version}`;
  const integrity = integrityMap.get(key) || integrityMap.get(`${comp.name}@${comp.version}`);
  if (!integrity) continue;
  const firstToken = integrity.trim().split(/\s+/)[0];
  const dashIdx = firstToken.indexOf('-');
  if (dashIdx <= 0) continue;
  const alg = algByPrefix[firstToken.slice(0, dashIdx)];
  if (!alg) continue;
  const hex = Buffer.from(firstToken.slice(dashIdx + 1), 'base64').toString('hex');
  comp.hashes = [{ alg, content: hex }];
}

fs.writeFileSync(sbomPath, JSON.stringify(bom, null, 2) + '\n', 'utf8');
'@

        $lockPath = Join-Path $FrontendDir "package-lock.json"
        & node -e $patchScript $sbomPath $lockPath $VersionTag
        if ($LASTEXITCODE -ne 0 -and $null -ne $LASTEXITCODE) {
            throw "Failed to post-process CycloneDX SBOM at $sbomPath"
        }
    } finally {
        Pop-Location
    }

    return $sbomFileName
}

function Invoke-BuildLibTests {
    <#
    .SYNOPSIS
    Runs the Pester 5+ unit tests shipped with build-lib.
    Automatically installs Pester 5+ in CI environments when missing.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$RootDir,
        [string]$BuildLibDir = ""
    )

    $resolvedLibDir = if ($BuildLibDir) { $BuildLibDir } else { Join-Path $RootDir "build-lib" }
    $testsDir = Join-Path $resolvedLibDir "ps-modules"

    $pester = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version -ge [version]"5.0.0" } |
        Sort-Object Version -Descending |
        Select-Object -First 1

    if (-not $pester -and $env:CI) {
        Write-Host "  -> Installing Pester 5+ for CI runner..."
        Install-Module -Name Pester -MinimumVersion 5.0.0 -Scope CurrentUser -Force -SkipPublisherCheck
        $pester = Get-Module -ListAvailable -Name Pester |
            Where-Object { $_.Version -ge [version]"5.0.0" } |
            Sort-Object Version -Descending |
            Select-Object -First 1
    }

    if (-not $pester) {
        throw "Pester 5 or newer is required to run build-lib tests. Install with: Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -SkipPublisherCheck"
    }

    Import-Module $pester -Force
    $result = Invoke-Pester -Path $testsDir -PassThru -Output Minimal
    if ($result.FailedCount -gt 0 -or $result.Result -eq "Failed") {
        throw "build-lib Pester tests failed ($($result.FailedCount) failed)"
    }
}

Export-ModuleMember -Function @(
    'Resolve-BuildVersion',
    'New-GitReleaseNotesMarkdown',
    'New-Manifest',
    'Get-FileSha256',
    'New-ZipArchive',
    'New-NpmCycloneDxSbom',
    'Invoke-BuildLibTests'
)
