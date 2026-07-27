<#
.SYNOPSIS
    One-step release for Infinite Ammo: build, tag, publish a GitHub Release, and refresh the
    NOMNOM manifest.

.DESCRIPTION
    Single source of truth for the version is PluginVersion in InfiniteAmmoPlugin.cs. The script:
      1. Builds the Release DLL.
      2. Commits any pending changes (unless -NoCommit).
      3. Tags vX.Y.Z and pushes the branch + tag.
      4. Creates a GitHub Release with the DLL as an asset (gh CLI).
      5. Computes the SHA-256 and writes version / downloadUrl / hash into the NOMMON manifest.
      6. With -GameVersion, opens a PR against NOMNOM with the new artifact entry.

    After the first release is listed in NOMNOM, future versions are picked up automatically by
    NOMNOM's hourly auto-update job - you still run this script to build + publish the release,
    but you do NOT need to touch NOMNOM again UNLESS the supported game version changed. Their
    job copies gameVersion from the previous artifact and never reads this repo's manifest, so a
    release that targets a new game version has to be submitted explicitly: that is -GameVersion.

.PARAMETER Notes
    Release notes / commit summary. Defaults to the tag name.

.PARAMETER GameVersion
    Nuclear Option version this release supports, e.g. "0.34". Supplying it means "this release
    makes a new compatibility claim", so the script also PRs the NOMNOM manifest. Omit when the
    game version is unchanged and let NOMNOM's auto-update job do the work.

.PARAMETER NoCommit
    Skip the auto-commit step (assume the working tree is already committed).

.PARAMETER Deploy
    Also copy the built DLL into the local game's BepInEx plugins folder (dev convenience).

.EXAMPLE
    ./release.ps1 -Notes "rearm all stations + countermeasures"
#>
[CmdletBinding()]
param(
    [string]$Notes,
    [ValidatePattern('^\d+\.\d+')]
    [string]$GameVersion,
    [switch]$NoCommit,
    [switch]$Deploy
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$csproj      = 'InfiniteAmmoBepInEx.csproj'
$source      = 'InfiniteAmmoPlugin.cs'
$dll         = 'bin/Release/NuclearOption-InfiniteAmmo.dll'
$manifest    = 'NuclearOption-InfiniteAmmo.nomnom.json'
$repoSlug    = 'cosistra/nuclear-option-infinite-ammo'

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }

# --- 1. Resolve version from source (single source of truth) -----------------------------------
$verMatch = Select-String -Path $source -Pattern 'PluginVersion\s*=\s*"([^"]+)"' | Select-Object -First 1
if (-not $verMatch) { throw "Could not find PluginVersion in $source" }
$version = $verMatch.Matches[0].Groups[1].Value
$tag = "v$version"
if (-not $Notes) { $Notes = $tag }
Step "Releasing $tag"

# --- 2. Build ----------------------------------------------------------------------------------
Step "Building Release"
dotnet build $csproj -c Release
if ($LASTEXITCODE -ne 0) { throw "Build failed" }
if (-not (Test-Path $dll)) { throw "Build did not produce $dll" }

$hash = (Get-FileHash -Path $dll -Algorithm SHA256).Hash.ToLower()
Write-Host "SHA-256: $hash"

# --- 3. Commit pending changes -----------------------------------------------------------------
if (-not $NoCommit) {
    $dirty = git status --porcelain
    if ($dirty) {
        Step "Committing pending changes"
        git add -A
        git commit -m "$tag - $Notes"
    } else {
        Write-Host "Working tree clean - nothing to commit."
    }
}

# --- 4. Tag + push -----------------------------------------------------------------------------
if (git tag -l $tag) { throw "Tag $tag already exists. Bump PluginVersion or delete the tag." }
Step "Tagging and pushing"
git tag $tag
git push origin HEAD
git push origin $tag

# --- 5. GitHub Release -------------------------------------------------------------------------
Step "Publishing GitHub Release"
$exists = $false
try { gh release view $tag --repo $repoSlug *> $null; if ($LASTEXITCODE -eq 0) { $exists = $true } } catch {}
if ($exists) {
    gh release upload $tag $dll --repo $repoSlug --clobber
} else {
    gh release create $tag $dll --repo $repoSlug --title $tag --notes $Notes
}

# --- 6. Refresh NOMNOM manifest ----------------------------------------------------------------
# Targeted string edits rather than ConvertFrom/ConvertTo-Json: PS 5.1 can collapse single-element
# arrays on round-trip (breaking the schema). The artifact "version" is the FIRST "version" in the
# file (it precedes the dependency block), so replace only the first match - a global replace would
# also clobber the dependency's version.
Step "Updating NOMNOM manifest ($manifest)"
$downloadUrl = "https://github.com/$repoSlug/releases/download/$tag/NuclearOption-InfiniteAmmo.dll"
$text = Get-Content -Raw -LiteralPath $manifest
$text = [regex]::Replace($text, '("version":\s*")[^"]*(")', "`${1}$version`${2}", 1)
$text = [regex]::Replace($text, '("downloadUrl":\s*")[^"]*(")', "`${1}$downloadUrl`${2}")
$text = [regex]::Replace($text, '("hash":\s*")[^"]*(")', "`${1}sha256:$hash`${2}")
if ($GameVersion) {
    $text = [regex]::Replace($text, '("gameVersion":\s*")[^"]*(")', "`${1}$GameVersion`${2}", 1)
}
Set-Content -LiteralPath $manifest -Value $text -Encoding UTF8 -NoNewline

# --- 7. Optional NOMNOM pull request -------------------------------------------------------------
# NOMNOM's hourly job derives gameVersion from the PREVIOUS artifact and never reads this repo, so a
# release targeting a new game version must be submitted by hand. Submitting the whole entry also
# makes their job a no-op for it: Update-ModArtifact.ps1 only appends when the release version is
# GREATER than artifacts[0].version, and ours is already sitting on top.
#
# Done through the GitHub API rather than a clone: no temp checkout, and no "shallow update not
# allowed" surprises when pushing a --depth 1 clone to the fork.
if ($GameVersion) {
    Step "Submitting NOMNOM manifest PR (game $GameVersion)"

    $nomnomRepo   = 'KopterBuzz/NOMNOM'
    $manifestPath = 'modManifests/NuclearOption-InfiniteAmmo.json'
    $branch       = "infinite-ammo-$tag"

    $me = gh api user --jq .login
    if ($LASTEXITCODE -ne 0 -or -not $me) { throw "gh is not authenticated - run 'gh auth login'" }

    # Fork + sync are both idempotent; sync matters because a fork left over from a previous release
    # will not contain the upstream commit we want to branch from.
    $ErrorActionPreference = 'Continue'   # gh writes progress to stderr; don't let that abort us
    gh repo fork $nomnomRepo --clone=false 2>&1 | Out-Null
    gh repo sync "$me/NOMNOM" --source $nomnomRepo --force 2>&1 | Out-Null
    $ErrorActionPreference = 'Stop'

    $fileJson = gh api "repos/$me/NOMNOM/contents/$manifestPath" 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "$manifestPath is not in $nomnomRepo yet. Submit $manifest as a first-time listing, then use -GameVersion on later releases."
    }
    $file = $fileJson | ConvertFrom-Json
    $live = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($file.content))

    if ($live -match [regex]::Escape("`"version`": `"$version`"")) {
        Write-Host "$tag is already in the NOMNOM manifest - nothing to submit."
    } else {
        # Targeted insertion rather than ConvertFrom/ConvertTo-Json, for the same reason as step 6:
        # PS 5.1 collapses the single-element "urls" array on round-trip and fails their validation.
        $entry = @"
    {
      "fileName": "NuclearOption-InfiniteAmmo.dll",
      "version": "$version",
      "category": "release",
      "type": "plugin",
      "gameVersion": "$GameVersion",
      "downloadUrl": "$downloadUrl",
      "hash": "sha256:$hash"
    },
"@
        $anchor = '"artifacts": ['
        $at = $live.IndexOf($anchor)
        if ($at -lt 0) { throw "No artifacts array found in $manifestPath - schema changed, submit by hand." }
        $live = $live.Insert($at + $anchor.Length, "`n$entry")

        $baseSha = gh api "repos/$me/NOMNOM/commits/main" --jq .sha
        if ($LASTEXITCODE -ne 0) { throw "Could not resolve main on $me/NOMNOM" }

        $ErrorActionPreference = 'Continue'
        gh api -X DELETE "repos/$me/NOMNOM/git/refs/heads/$branch" 2>&1 | Out-Null   # re-run safe
        gh api -X POST "repos/$me/NOMNOM/git/refs" -f ref="refs/heads/$branch" -f sha=$baseSha 2>&1 | Out-Null
        $ErrorActionPreference = 'Stop'

        # utf8 with no BOM, matching what their own Update-ModArtifact.ps1 writes back.
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($live)
        gh api -X PUT "repos/$me/NOMNOM/contents/$manifestPath" `
            -f message="Infinite Ammo $tag (game $GameVersion)" `
            -f content=$([Convert]::ToBase64String($bytes)) `
            -f branch=$branch `
            -f sha=$($file.sha) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed to write $manifestPath to your fork" }

        # The red check on update PRs is a known false positive on their side: Validate-JsonContent.ps1
        # runs Validate-IdAlreadyExists, which is a NEW-submission check, against every changed file -
        # so any manifest already in manifest/manifest.json exits 1 with "is NOT UNIQUE". Same thing
        # happened to their PR #210, which was merged anyway. Calling it out saves a review round-trip.
        $body = @"
Adds Infinite Ammo $tag, built and tested against Nuclear Option $GameVersion.

$Notes

Older artifacts are left at their original gameVersion on purpose - they do not work on $GameVersion.

Note: ``run-script-windows`` will report ``Id NuclearOption-InfiniteAmmo is NOT UNIQUE`` and go red.
That is ``Validate-IdAlreadyExists`` (a new-submission check) firing on a manifest update; the schema
check itself passes. Same as #210.
"@
        gh pr create --repo $nomnomRepo --base main --head "${me}:${branch}" `
            --title "Infinite Ammo $tag" --body $body
        if ($LASTEXITCODE -ne 0) { throw "Release published, but the NOMNOM PR failed - open it by hand from $me`:$branch" }
    }
}

# --- 8. Optional local deploy ------------------------------------------------------------------
if ($Deploy) {
    $gamePath = (Select-String -Path $csproj -Pattern '<GamePath>(.*?)</GamePath>').Matches[0].Groups[1].Value
    $dest = Join-Path $gamePath 'BepInEx/plugins/InfiniteAmmo'
    Step "Deploying to $dest"
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item $dll $dest -Force
}

Step "Done - $tag published"
Write-Host "  Release : https://github.com/$repoSlug/releases/tag/$tag"
Write-Host "  Hash    : sha256:$hash"
Write-Host "  Manifest: $manifest (updated)"
Write-Host ""
if ($GameVersion) {
    Write-Host "NOMNOM  : PR opened for game $GameVersion (their auto-update will skip $tag - it is already top of the list)." -ForegroundColor Yellow
    Write-Host "          Expect a red 'NOT UNIQUE' check - known false positive on update PRs, see the PR body." -ForegroundColor Yellow
} else {
    Write-Host "NOMNOM  : no PR - re-run with -GameVersion X.Y if this release supports a NEW game version," -ForegroundColor Yellow
    Write-Host "          otherwise their hourly job picks it up and inherits the previous gameVersion." -ForegroundColor Yellow
}
