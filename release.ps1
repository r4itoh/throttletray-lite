<#
  Publishes the version in the VERSION file as a GitHub release, with the installer attached.

  Versions follow Semantic Versioning (https://semver.org). Before each release, bump VERSION:
    MAJOR  2.0.0         changes that break existing setups (e.g. old settings no longer carry over)
    MINOR  1.1.0         new features
    PATCH  1.0.1         bug fixes only
    1.1.0-beta.1         a test build; it is published as a pre-release

  Steps:
    1. Change VERSION, and move the notes under "## [Unreleased]" in CHANGELOG.md into a new
       "## [x.y.z] - YYYY-MM-DD" section (and add its link at the bottom).
    2. Commit.
    3. Run:  powershell -ExecutionPolicy Bypass -File .\release.ps1

  This builds the installer, tags the commit vX.Y.Z, pushes, and creates the GitHub release with
  that version's changelog notes. Needs Git and GitHub CLI, signed in with "gh auth login".
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location -LiteralPath $root

# Runs git or gh and stops on failure. (Their progress messages go to stderr, which Windows
# PowerShell would otherwise treat as errors.)
function Invoke-Tool {
    $exe, $rest = $args
    $ErrorActionPreference = 'Continue'
    & $exe @rest
    if ($LASTEXITCODE -ne 0) { throw "'$exe $($rest -join ' ')' failed (exit code $LASTEXITCODE)." }
}

$version = (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim()
$tag = "v$version"

if (Invoke-Tool git status --porcelain) { throw 'Commit (or undo) your changes first, so the release matches what is on GitHub.' }
if (Invoke-Tool git tag --list $tag) { throw "$tag already exists. Bump VERSION for a new release." }

$changelog = Get-Content -LiteralPath (Join-Path $root 'CHANGELOG.md') -Raw
$section = [regex]::Match($changelog, "(?ms)^## \[$([regex]::Escape($version))\][^\r\n]*\r?\n(.*?)(?=^## \[|^\[[^\]]+\]:|\z)")
if (-not $section.Success -or -not $section.Groups[1].Value.Trim()) {
    throw "CHANGELOG.md has no notes for $version. Add a '## [$version] - $(Get-Date -Format yyyy-MM-dd)' section first."
}

& (Join-Path $root 'build.ps1')
$setup = Join-Path $root 'dist\ThrottleTrayLite-Setup.exe'
$hash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()

$notes = @"
$($section.Groups[1].Value.Trim())

### Install

Download **ThrottleTrayLite-Setup.exe** below and run it (Windows 10 or 11). The installer isn't
code-signed, so Windows may show "Windows protected your PC": click **More info**, then **Run anyway**.

SHA-256 of ThrottleTrayLite-Setup.exe: ``$hash``
"@
$notesFile = Join-Path $env:TEMP "throttletray-release-notes-$version.md"
[IO.File]::WriteAllText($notesFile, $notes, (New-Object Text.UTF8Encoding $false))

$branch = Invoke-Tool git rev-parse --abbrev-ref HEAD
Invoke-Tool git push origin $branch
Invoke-Tool git tag -a $tag -m "ThrottleTray Lite $version"
Invoke-Tool git push origin $tag

$ghArgs = @('release', 'create', $tag, $setup, '--verify-tag', '--title', "ThrottleTray Lite $version", '--notes-file', $notesFile)
if ($version.Contains('-')) { $ghArgs += '--prerelease' } else { $ghArgs += '--latest' }
Invoke-Tool gh @ghArgs
Remove-Item -LiteralPath $notesFile -ErrorAction SilentlyContinue
"Released $tag."
