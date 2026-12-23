<#
.SYNOPSIS
  Installs the Version Guard hooks into the current Git repository.

.PARAMETER Version
  Release tag to install. Default: the latest GitHub release.

.PARAMETER Branches
  Branch globs to protect. Only used if .githooks\release-branches does not exist yet.

.PARAMETER Source
  Local folder (containing .githooks\) or .zip to install from instead of GitHub.

.PARAMETER Force
  Install even if existing hooks would stop running. Also overwrites a foreign
  .githooks\pre-push or .githooks\commit-msg and replaces a different
  repository-level core.hooksPath.

.PARAMETER Uninstall
  Remove the hook files and unset core.hooksPath.
#>
[CmdletBinding()]
param(
    [string]$Version = 'latest',
    [string[]]$Branches = @('master', 'release/*'),
    [string]$Source,
    [switch]$Force,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$Repo  = 'abordeianu02/Yet-another-CI-Project'
$Files = @('pre-push', 'commit-msg', 'VersionCheck.java', 'bump-version.cmd', 'setup-hooks.cmd')
$OptionalFiles = @('tag-deployment.cmd')
$Branches = @($Branches | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Write-Text([string]$Path, [string]$Text, [switch]$Lf) {
    if ($Lf) { $Text = $Text -replace "`r`n", "`n" }
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

# --- locate the repository ---------------------------------------------------
$root = (& git rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -ne 0 -or -not $root) { throw 'Not inside a Git repository. cd into your project first.' }
Set-Location $root
$hooks = Join-Path $root '.githooks'

# --- uninstall ---------------------------------------------------------------
if ($Uninstall) {
    foreach ($f in ($Files + $OptionalFiles)) { Remove-Item (Join-Path $hooks $f) -ErrorAction SilentlyContinue }
    if ((& git config --local core.hooksPath) -eq '.githooks') { & git config --local --unset core.hooksPath }
    Write-Host 'Removed hook files and unset core.hooksPath.'
    Write-Host '(.githooks\release-branches and the .gitattributes rules were left in place.)'
    return
}

# --- pre-flight checks -------------------------------------------------------
if (-not (Test-Path (Join-Path $root 'pom.xml'))) {
    throw "No pom.xml at the repository root ($root). The hook only supports a root pom.xml."
}
$localPath     = (& git config --local core.hooksPath)
$effectivePath = (& git config core.hooksPath)
if ($localPath -and $localPath -ne '.githooks' -and -not $Force) {
    throw "This repository already sets core.hooksPath to '$localPath'. Re-run with -Force to replace it."
}
$existing = Join-Path $hooks 'pre-push'
if ((Test-Path $existing) -and -not $Force -and -not (Select-String -Path $existing -Pattern 'VersionCheck.java' -Quiet)) {
    throw '.githooks\pre-push exists and is not this hook. Re-run with -Force to overwrite it.'
}
$existingCommitMsg = Join-Path $hooks 'commit-msg'
if ((Test-Path $existingCommitMsg) -and -not $Force -and
    -not (Select-String -Path $existingCommitMsg -Pattern 'Standalone Conventional Commits 1\.0\.0 validation' -Quiet)) {
    throw '.githooks\commit-msg exists and is not this hook. Re-run with -Force to overwrite it.'
}

# --- existing hooks that would stop running ----------------------------------
# Git uses ONE hooks folder. Once core.hooksPath points to .githooks, every hook
# in the folder used today (.git\hooks, or a global core.hooksPath) is ignored.
$oldDir = $null
if ($localPath) {
    if ($localPath -ne '.githooks') { $oldDir = $localPath }
}
elseif (-not $effectivePath) { $oldDir = (& git rev-parse --git-path hooks) }
elseif ($effectivePath -ne '.githooks') { $oldDir = $effectivePath }
$lost = @()
$oldFull = $null
if ($oldDir) {
    $oldFull = $oldDir
    if (-not [IO.Path]::IsPathRooted($oldDir)) { $oldFull = Join-Path $root $oldDir }
    if (Test-Path $oldFull -PathType Container) {
        $lost = @(Get-ChildItem $oldFull -File | Where-Object { $_.Extension -ne '.sample' } | ForEach-Object { $_.Name })
    }
}
if ($lost.Count -gt 0 -and -not $Force) {
    throw ("Installing would switch off $($lost.Count) existing hook(s) in this repository:`n" +
           "  folder: $oldFull`n" +
           "  hooks:  $($lost -join ', ')`n" +
           "Git can use only one hooks folder, so these would stop running here.`n" +
           "Nothing was changed. Re-run with -Force to install anyway.")
}

# --- fetch the package -------------------------------------------------------
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('pomhook-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $label = 'local source'
    if ($Source -and (Test-Path $Source -PathType Container)) {
        $srcHooks = Join-Path $Source '.githooks'
    }
    else {
        if ($Source) {
            $zip = $Source
        }
        else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $label = $Version
            if ($Version -eq 'latest') {
                try {
                    $label = (Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest" -UseBasicParsing).tag_name
                }
                catch {
                    throw "Could not find a GitHub release for $Repo. Create one first, or pass -Version <tag>."
                }
            }
            $zip = Join-Path $tmp 'src.zip'
            Invoke-WebRequest "https://github.com/$Repo/archive/refs/tags/$label.zip" -OutFile $zip -UseBasicParsing
        }
        $out = Join-Path $tmp 'x'
        Expand-Archive -Path $zip -DestinationPath $out
        $srcHooks = Join-Path (Get-ChildItem $out -Directory | Select-Object -First 1).FullName '.githooks'
    }
    if (-not (Test-Path (Join-Path $srcHooks 'pre-push'))) {
        throw 'The package contains no .githooks\pre-push. Wrong tag?'
    }
    $missingFiles = @($Files | Where-Object { -not (Test-Path (Join-Path $srcHooks $_)) })
    if ($missingFiles.Count -gt 0) {
        throw "The package is missing required file(s): $($missingFiles -join ', ')."
    }

    # --- install files -------------------------------------------------------
    New-Item -ItemType Directory -Force -Path $hooks | Out-Null
    foreach ($f in ($Files + $OptionalFiles)) {
        $sourceFile = Join-Path $srcHooks $f
        if (Test-Path $sourceFile) { Copy-Item $sourceFile (Join-Path $hooks $f) -Force }
        else { Write-Warning "This release does not include $f; an existing copy may not work with it." }
    }

    # Shell hooks must have LF endings, whatever the package was built with.
    Write-Text $existing (Get-Content $existing -Raw) -Lf
    $commitMsg = Join-Path $hooks 'commit-msg'
    Write-Text $commitMsg (Get-Content $commitMsg -Raw) -Lf

    $rb = Join-Path $hooks 'release-branches'
    if (-not (Test-Path $rb)) {
        Write-Text $rb ("# One branch glob per line. Pushes to matching branches require a version bump.`n" +
                        ($Branches -join "`n") + "`n") -Lf
    }
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --- .gitattributes: keep line endings right on Windows ----------------------
$ga    = Join-Path $root '.gitattributes'
$rules = @('.githooks/pre-push text eol=lf', '.githooks/commit-msg text eol=lf', '.githooks/release-branches text eol=lf', '.githooks/*.cmd text eol=crlf')
$gaText = ''
if (Test-Path $ga) { $gaText = [IO.File]::ReadAllText($ga) }
$missing = @($rules | Where-Object { $gaText -notmatch [regex]::Escape($_) })
if ($missing.Count -gt 0) {
    $prefix = ''
    if ($gaText -and -not $gaText.EndsWith("`n")) { $prefix = "`n" }
    [IO.File]::AppendAllText($ga, $prefix + ($missing -join "`n") + "`n", (New-Object Text.UTF8Encoding($false)))
}

# --- git setup ---------------------------------------------------------------
& git add -- .githooks .gitattributes
& git update-index --chmod=+x .githooks/pre-push
& git update-index --chmod=+x .githooks/commit-msg
& git config --local core.hooksPath .githooks
& git config --local push.followTags true

# --- done --------------------------------------------------------------------
Write-Host ''
Write-Host "Installed pom-version hook ($label) into $root"
Write-Host '  1. Review "git status", then commit the staged files.'
Write-Host '  2. Protected branches: see .githooks\release-branches'
Write-Host '  3. Teammates run .githooks\setup-hooks.cmd once after cloning.'
if ($lost.Count -gt 0) {
    Write-Warning "These hooks no longer run in this repository: $($lost -join ', ') (files untouched in $oldFull)."
}
elseif ($oldDir -and $effectivePath) {
    Write-Warning "A global/system core.hooksPath ('$effectivePath') is set. In this repository it is now overridden."
}
if (-not (Get-Command java -ErrorAction SilentlyContinue) -and -not $env:JAVA_HOME) {
    Write-Warning 'No java on PATH and JAVA_HOME is not set. The hook needs JDK 17+ to run.'
}
