#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Common.psd1')

    function Read-Manifest([string]$Dir) {
        return Get-Content (Join-Path $Dir 'manifest.json') -Raw | ConvertFrom-Json
    }

    $script:downloads = [ordered]@{
        'x86_64-win64' = [ordered]@{
            url    = 'nik-v0.1.0-dev.0-x86_64-win64.zip'
            size   = 1024
            sha256 = ('a' * 64)
        }
    }
}

Describe 'Resolve-BuildVersion' {
    It 'reads version.txt and constructs dev, insider, and stable SemVer Version + VersionTag when -Version is omitted' {
        $dir = Join-Path $TestDrive 'ver-default'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -Path (Join-Path $dir 'version.txt') -Value "0.1.0`n" -NoNewline

        $devRes = Resolve-BuildVersion -RootDir $dir
        $devRes.CleanVersion | Should -Be '0.1.0'
        $devRes.Version      | Should -Be '0.1.0-dev.0'
        $devRes.VersionTag   | Should -Be 'v0.1.0-dev.0'

        $insRes = Resolve-BuildVersion -RootDir $dir -Channel insider -BuildNumber 42
        $insRes.CleanVersion | Should -Be '0.1.0'
        $insRes.Version      | Should -Be '0.1.0-insider.42'
        $insRes.VersionTag   | Should -Be 'v0.1.0-insider.42'

        $stbRes = Resolve-BuildVersion -RootDir $dir -Channel stable
        $stbRes.CleanVersion | Should -Be '0.1.0'
        $stbRes.Version      | Should -Be '0.1.0'
        $stbRes.VersionTag   | Should -Be 'v0.1.0'
    }

    It 'parses explicit -Version (with or without leading v) into Version, VersionTag, and CleanVersion' {
        $dir = Join-Path $TestDrive 'ver-explicit'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $res1 = Resolve-BuildVersion -RootDir $dir -Version 'v1.2.3-insider.42'
        $res1.CleanVersion | Should -Be '1.2.3'
        $res1.Version      | Should -Be '1.2.3-insider.42'
        $res1.VersionTag   | Should -Be 'v1.2.3-insider.42'

        $res2 = Resolve-BuildVersion -RootDir $dir -Version '1.4.2+build.16'
        $res2.CleanVersion | Should -Be '1.4.2'
        $res2.Version      | Should -Be '1.4.2+build.16'
        $res2.VersionTag   | Should -Be 'v1.4.2+build.16'

        { Resolve-BuildVersion -RootDir $dir -Version 'not-a-semver' } | Should -Throw
    }
}

Describe 'New-GitReleaseNotesMarkdown' {
    BeforeAll {
        function New-TestGitRepo([string]$Dir) {
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            & git -C $Dir init -q
            if ($LASTEXITCODE -ne 0) { throw "git init failed" }
            & git -C $Dir config user.name 'Test User'
            & git -C $Dir config user.email 'test@example.com'
        }
        function Add-TestCommit([string]$Dir, [string]$Message) {
            & git -C $Dir commit --allow-empty -q -m $Message
            if ($LASTEXITCODE -ne 0) { throw "git commit failed: $Message" }
        }
        function Add-TestTag([string]$Dir, [string]$TagName) {
            & git -C $Dir tag $TagName
            if ($LASTEXITCODE -ne 0) { throw "git tag failed: $TagName" }
        }
    }

    It 'collects cumulative changes since last stable SemVer tag, ignores insider tags, and filters noise' {
        $repo = Join-Path $TestDrive 'git-notes-cumul'
        New-TestGitRepo $repo
        Add-TestCommit $repo 'feat: initial release'
        Add-TestTag $repo 'v0.1.0'
        Add-TestCommit $repo 'chore: bump version to 0.2.0'
        Add-TestCommit $repo 'feat(cli): add nik clean'
        Add-TestTag $repo 'v0.2.0-insider.2'
        Add-TestCommit $repo 'fix(lsp): keep open diagnostics'
        Add-TestCommit $repo 'test(cli): add unit tests'
        Add-TestCommit $repo 'docs(changelog): old entry'
        Add-TestCommit $repo 'feat(sdk)!: adopt nested SDK schema'
        Add-TestCommit $repo 'Rename legacy helper'

        $outDir = Join-Path $TestDrive 'out-cumul'
        $fileName = New-GitReleaseNotesMarkdown -RepoDir $repo -ProductKey 'nik' -VersionTag 'v0.2.0-insider.3' -OutDir $outDir -Repository 'nikrun/cli'
        $fileName | Should -Be 'nik-v0.2.0-insider.3-release-notes.md'
        $md = Get-Content (Join-Path $outDir $fileName) -Raw

        $md | Should -Match '### Breaking Changes'
        $md | Should -Match '\*\*sdk:\*\* adopt nested SDK schema \(\[[0-9a-f]+\]\(https://github\.com/nikrun/cli/commit/[0-9a-f]+\)\)'
        $md | Should -Match '### Features'
        $md | Should -Match '\*\*cli:\*\* add nik clean'
        $md | Should -Not -Match 'initial release'
        $md | Should -Match '### Bug Fixes'
        $md | Should -Match '\*\*lsp:\*\* keep open diagnostics'
        $md | Should -Match '### Other Changes'
        $md | Should -Match 'Rename legacy helper'
        $md | Should -Not -Match 'bump version'
        $md | Should -Not -Match 'add unit tests'
        $md | Should -Not -Match 'old entry'
        $md | Should -Match '\*\*Full Changelog:\*\* https://github\.com/nikrun/cli/compare/v0\.1\.0\.\.\.v0\.2\.0-insider\.3'
    }

    It 'includes all commits when no prior stable tag exists' {
        $repo = Join-Path $TestDrive 'git-notes-no-stable'
        New-TestGitRepo $repo
        Add-TestCommit $repo 'feat: initial extension'
        Add-TestTag $repo 'v0.1.0-insider.1'
        Add-TestCommit $repo 'fix(dap): handle launch args'

        $outDir = Join-Path $TestDrive 'out-no-stable'
        $fileName = New-GitReleaseNotesMarkdown -RepoDir $repo -ProductKey 'nikrun-vscode' -VersionTag 'v0.1.0-insider.2' -OutDir $outDir -Repository 'nikrun/vscode'
        $fileName | Should -Be 'nikrun-vscode-v0.1.0-insider.2-release-notes.md'
        $md = Get-Content (Join-Path $outDir $fileName) -Raw

        $md | Should -Match 'initial extension'
        $md | Should -Match '\*\*dap:\*\* handle launch args'
        $md | Should -Match '\*\*Full Changelog:\*\* https://github\.com/nikrun/vscode/commits/v0\.1\.0-insider\.2'
    }

    It 'ignores VersionTag when already tagged on HEAD (workflow re-run)' {
        $repo = Join-Path $TestDrive 'git-notes-rerun'
        New-TestGitRepo $repo
        Add-TestCommit $repo 'feat: base release'
        Add-TestTag $repo 'v0.1.0'
        Add-TestCommit $repo 'fix: repair crash on exit'
        Add-TestTag $repo 'v0.2.0'

        $outDir = Join-Path $TestDrive 'out-rerun'
        $fileName = New-GitReleaseNotesMarkdown -RepoDir $repo -ProductKey 'nik' -VersionTag 'v0.2.0' -OutDir $outDir -Repository 'nikrun/cli'
        $fileName | Should -Be 'nik-v0.2.0-release-notes.md'
        $md = Get-Content (Join-Path $outDir $fileName) -Raw

        $md | Should -Match 'repair crash on exit'
        $md | Should -Match '\*\*Full Changelog:\*\* https://github\.com/nikrun/cli/compare/v0\.1\.0\.\.\.v0\.2\.0'
    }

    It 'falls back to Maintenance section when only build/test commits exist' {
        $repo = Join-Path $TestDrive 'git-notes-maint'
        New-TestGitRepo $repo
        Add-TestCommit $repo 'feat: base release'
        Add-TestTag $repo 'v0.1.0'
        Add-TestCommit $repo 'build: update CI workflow'
        Add-TestCommit $repo 'chore: bump version to 0.2.0'

        $outDir = Join-Path $TestDrive 'out-maint'
        $fileName = New-GitReleaseNotesMarkdown -RepoDir $repo -ProductKey 'nik' -VersionTag 'v0.2.0-insider.5' -OutDir $outDir -Repository 'nikrun/cli'
        $fileName | Should -Be 'nik-v0.2.0-insider.5-release-notes.md'
        $md = Get-Content (Join-Path $outDir $fileName) -Raw

        $md | Should -Match '### Maintenance'
        $md | Should -Match 'update CI workflow'
        $md | Should -Not -Match 'bump version'
    }
}

Describe 'New-Manifest' {
    It 'stores clean SemVer version without leading v and omits "specs" and "sdks" when empty' {
        $dir = Join-Path $TestDrive 'm1'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        New-Manifest -ProductKey nik -ProductName 'Nikrun CLI' -VersionTag 'v0.1.0-dev.0' -OutDir $dir -Downloads $script:downloads | Out-Null
        $product = (Read-Manifest $dir).nik
        $product.version | Should -Be '0.1.0-dev.0'
        $product.PSObject.Properties.Name | Should -Not -Contain 'specs'
        $product.PSObject.Properties.Name | Should -Not -Contain 'sdks'
        $product.downloads.'x86_64-win64'.url | Should -Be 'nik-v0.1.0-dev.0-x86_64-win64.zip'
    }

    It 'omits "specs" when it only contains an empty nested table' {
        $dir = Join-Path $TestDrive 'm2'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $specs = [ordered]@{ sbom = [ordered]@{} }
        New-Manifest -ProductKey nik -ProductName 'Nikrun CLI' -VersionTag 'v0.1.0' -OutDir $dir -Downloads $script:downloads -Specs $specs | Out-Null
        (Read-Manifest $dir).nik.PSObject.Properties.Name | Should -Not -Contain 'specs'
    }

    It 'keeps populated specs and prunes empty nested entries' {
        $dir = Join-Path $TestDrive 'm3'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $specs = [ordered]@{
            'release-notes' = 'nik-v0.1.0-release-notes.md'
            sbom            = 'nikrun-vscode-v0.1.0-sbom.cdx.json'
            empty           = [ordered]@{}
        }
        New-Manifest -ProductKey nik -ProductName 'Nikrun CLI' -VersionTag 'v0.1.0' -OutDir $dir -Downloads $script:downloads -Specs $specs | Out-Null
        $product = (Read-Manifest $dir).nik
        $product.version | Should -Be '0.1.0'
        $product.specs.'release-notes' | Should -Be 'nik-v0.1.0-release-notes.md'
        $product.specs.sbom | Should -Be 'nikrun-vscode-v0.1.0-sbom.cdx.json'
        $product.specs.PSObject.Properties.Name | Should -Not -Contain 'empty'
    }
}

Describe 'New-ZipArchive & Get-FileSha256' {
    It 'creates a root-level zip archive and computes lowercase SHA-256 without sidecar files' {
        $dir = Join-Path $TestDrive 'zip-test'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $dummyBin = Join-Path $dir 'nik.exe'
        Set-Content -Path $dummyBin -Value 'dummy-binary-payload' -Encoding ASCII

        $zipPath = Join-Path $dir 'nik-v0.1.0-x86_64-win64.zip'
        New-ZipArchive -SourceFiles @($dummyBin) -DestinationZipPath $zipPath | Out-Null
        Test-Path $zipPath | Should -BeTrue

        $sha = Get-FileSha256 -FilePath $zipPath
        $sha | Should -Match '^[0-9a-f]{64}$'
        Test-Path "$zipPath.sha256" | Should -BeFalse
    }
}
