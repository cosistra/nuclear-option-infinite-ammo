<#
.SYNOPSIS
    One-step release for Infinite Ammo: build, tag, publish a GitHub Release, and refresh the
    NOMNOM manifest.

.DESCRIPTION
    Single source of truth for the version is PluginVersion in InfiniteAmmoPlugin.cs. The script:
      1. Builds the Release DLL and computes its SHA-256.
      2. Writes version / downloadUrl / hash into the local NOMNOM manifest.
      3. Commits any pending changes (unless -NoCommit), so the tag contains its own manifest.
      4. Tags vX.Y.Z and pushes the branch + tag.
      5. Creates a GitHub Release with the DLL as an asset (gh CLI).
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

    Note that gameVersion is metadata only - NOModManifestHandler's Artifact model does not even
    deserialize the field, so a wrong value misleads humans reading the listing rather than breaking
    an install. Worth getting right, not worth blocking a release over.

.PARAMETER NoCommit
    Skip the auto-commit step (assume the working tree is already committed).

.PARAMETER NomnomOnly
    Skip build/commit/tag/release and only (re)submit the NOMNOM PR. The recovery path for when the
    release published but the PR did not - e.g. the 'workflow' scope was missing. Requires
    -GameVersion and an already-built DLL in bin/Release.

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
    [switch]$NomnomOnly,
    [switch]$Deploy
)

$ErrorActionPreference = 'Stop'
# 'Stop' does NOT cover native commands (git, gh, dotnet) - a rejected `git push` used to print its
# error and let the script sail on into tagging and publishing. This makes a non-zero exit code from
# any native command terminating. PS 7.3+; a harmless no-op on Windows PowerShell 5.1, which is why
# the pushes below still carry an explicit check.
$PSNativeCommandUseErrorActionPreference = $true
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
if ($NomnomOnly -and -not $GameVersion) { throw "-NomnomOnly needs -GameVersion - the PR exists to state one." }
Step $(if ($NomnomOnly) { "Resubmitting $tag to NOMNOM only" } else { "Releasing $tag" })

# Precondition, checked here rather than at step 7 so we do not publish a release and only then
# discover the PR cannot be raised - which is exactly what happened on v1.3.0. Syncing the NOMNOM
# fork writes .github/workflows, which GitHub refuses for an OAuth token lacking the `workflow`
# scope, and it surfaces as a bare 404 on ref creation rather than anything legible.
if ($GameVersion) {
    $ErrorActionPreference = 'Continue'
    $scopes = "$(gh api -i user 2>$null | Select-String -Pattern '^X-OAuth-Scopes:')" -replace '(?i)^X-OAuth-Scopes:\s*', ''
    $ErrorActionPreference = 'Stop'
    if ($scopes -and $scopes -notmatch '\bworkflow\b') {
        throw "gh token scopes are [$($scopes.Trim())] but 'workflow' is required to sync the NOMNOM fork.`nRun:  gh auth refresh -s workflow`nThen re-run this command."
    }
}

# --- 2. Build ----------------------------------------------------------------------------------
if ($NomnomOnly) {
    if (-not (Test-Path $dll)) { throw "-NomnomOnly hashes the already-built $dll, which is missing. Build first." }
    Write-Host "Skipping build, commit, tag and release (-NomnomOnly)."
} else {
    Step "Building Release"
    dotnet build $csproj -c Release
    if ($LASTEXITCODE -ne 0) { throw "Build failed" }
    if (-not (Test-Path $dll)) { throw "Build did not produce $dll" }
}

$hash = (Get-FileHash -Path $dll -Algorithm SHA256).Hash.ToLower()
Write-Host "SHA-256: $hash"

# --- 3. Refresh the local NOMNOM manifest --------------------------------------------------------
# Ahead of the commit, not after it: everything this needs (version, tag, hash) is known by now, and
# updating it later left the manifest permanently one release behind its own tag and the tree dirty.
#
# Targeted string edits rather than ConvertFrom/ConvertTo-Json: PS 5.1 can collapse single-element
# arrays on round-trip (breaking the schema).
#
# The single-match replaces use the INSTANCE .Replace, which takes a count. Static [regex]::Replace
# has no count overload - a trailing 1 binds to RegexOptions.IgnoreCase and quietly replaces ALL
# matches. Harmless while this manifest holds one artifact and no dependencies; it would clobber a
# dependency's version the moment either changes. (MouseAim's manifest hit exactly that up to v0.50.)
Step "Updating NOMNOM manifest ($manifest)"
$downloadUrl = "https://github.com/$repoSlug/releases/download/$tag/NuclearOption-InfiniteAmmo.dll"
$text = Get-Content -Raw -LiteralPath $manifest
$text = ([regex]'("version":\s*")[^"]*(")').Replace($text, "`${1}$version`${2}", 1)
$text = [regex]::Replace($text, '("downloadUrl":\s*")[^"]*(")', "`${1}$downloadUrl`${2}")
$text = [regex]::Replace($text, '("hash":\s*")[^"]*(")', "`${1}sha256:$hash`${2}")
if ($GameVersion) {
    $text = ([regex]'("gameVersion":\s*")[^"]*(")').Replace($text, "`${1}$GameVersion`${2}", 1)
}
Set-Content -LiteralPath $manifest -Value $text -Encoding UTF8 -NoNewline

# --- 4. Commit pending changes -----------------------------------------------------------------
if (-not $NoCommit -and -not $NomnomOnly) {
    $dirty = git status --porcelain
    if ($dirty) {
        Step "Committing pending changes"
        git add -A
        git commit -m "$tag - $Notes"
    } else {
        Write-Host "Working tree clean - nothing to commit."
    }
}

# --- 5. Tag + push -----------------------------------------------------------------------------
if (-not $NomnomOnly) {
if (git tag -l $tag) { throw "Tag $tag already exists. Bump PluginVersion or delete the tag." }
Step "Tagging and pushing"
git tag $tag
# Explicit checks: publishing a release whose commit never reached the remote is the one failure
# here that is a pain to unwind, so do not rely on the preference variable alone.
git push origin HEAD
if ($LASTEXITCODE -ne 0) {
    git tag -d $tag | Out-Null
    throw "git push origin HEAD failed - the remote has commits you do not. Run 'git pull' (merge, not rebase - a published tag must stay on main), then re-run. Local tag $tag has been removed."
}
git push origin $tag
if ($LASTEXITCODE -ne 0) { throw "Pushed the branch but not the tag $tag - re-run 'git push origin $tag'." }

# --- 6. GitHub Release -------------------------------------------------------------------------
Step "Publishing GitHub Release"
$exists = $false
try { gh release view $tag --repo $repoSlug *> $null; if ($LASTEXITCODE -eq 0) { $exists = $true } } catch {}
if ($exists) {
    gh release upload $tag $dll --repo $repoSlug --clobber
} else {
    gh release create $tag $dll --repo $repoSlug --title $tag --notes $Notes
}
}   # end -not $NomnomOnly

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

    # Every gh call in this block is checked explicitly, because a 404 here usually means something
    # specific and fixable and the raw gh message does not say what. Let them return non-zero rather
    # than throw, so those checks are reached.
    $ErrorActionPreference = 'Continue'

    $me = gh api user --jq .login
    if ($LASTEXITCODE -ne 0 -or -not $me) { throw "gh is not authenticated - run 'gh auth login'" }

    # Fork + sync are both idempotent; sync matters because a fork left over from a previous release
    # does not contain the upstream commit we want to branch from.
    gh repo fork $nomnomRepo --clone=false 2>&1 | Out-Null
    $syncOut = gh repo sync "$me/NOMNOM" --source $nomnomRepo --force 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to sync $me/NOMNOM from ${nomnomRepo}: $syncOut" }

    $fileJson = gh api "repos/$me/NOMNOM/contents/$manifestPath" 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "$manifestPath is not in $nomnomRepo. If this mod has never been listed, submit $manifest as a first-time PR; otherwise your fork is out of date and the sync above did not take."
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

        gh api -X DELETE "repos/$me/NOMNOM/git/refs/heads/$branch" 2>&1 | Out-Null   # re-run safe
        gh api -X POST "repos/$me/NOMNOM/git/refs" -f ref="refs/heads/$branch" -f sha=$baseSha 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not create branch $branch on $me/NOMNOM" }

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
    $ErrorActionPreference = 'Stop'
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
