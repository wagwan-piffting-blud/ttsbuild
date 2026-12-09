# Point every engine's ttsbuild submodule at one commit of this repo, by
# default origin/main, and commit that in each engine's repo.
#
#     pwsh -File /home/wags/Documents/ttsbuild/bump_engines.ps1 -DryRun
#     pwsh -File /home/wags/Documents/ttsbuild/bump_engines.ps1
#     pwsh -File /home/wags/Documents/ttsbuild/bump_engines.ps1 -Push
#     pwsh -File /home/wags/Documents/ttsbuild/bump_engines.ps1 -Only loqng,ssrs -Push -Ci
#     pwsh -File /home/wags/Documents/ttsbuild/bump_engines.ps1 -To 962ee09
#
# The engines are engines.ps1's. Each commit is "[skip ci] Bump ttsbuild to
# <sha> (<its subject>)": every push to an engine's main builds, signs and
# releases, and a bump alone is not a release. -Ci leaves the [skip ci] out.
# Only the submodule's path is committed, so anything else staged in an
# engine's repo stays as it was.
#
# Without -To, this checkout has to be clean and pushed: the engines fetch
# ttsbuild from GitHub, so a commit that is only here would not reach them.
#
# An engine is skipped, and says why, when its ttsbuild/ has changes of its
# own, its repo is not on main, or (with -Push) it has other commits not yet
# pushed, which the push would publish along with the bump.

param(
    [string[]]$Only = @(),
    [string]$To = "",
    [switch]$Push,
    [switch]$Ci,
    [switch]$DryRun,
    [string]$Docs = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "engines.ps1")

# pwsh -File passes "-Only a,b" as one string, not a list.
$Only = @($Only | ForEach-Object { $_ -split "," } | Where-Object { $_ })
foreach ($o in $Only) {
    if (-not ($Engines | Where-Object { $_.n -eq $o })) {
        throw "-Only $o is not an engine: $(($Engines | ForEach-Object { $_.n }) -join ', ')"
    }
}
if ($Only) { $Engines = @($Engines | Where-Object { $Only -contains $_.n }) }

# Invoke-Git <dir> <git arguments...>: the output as one trimmed string, or a
# throw with git's own message. $args, not a param block: a declared
# parameter would make PowerShell take git's -e or -o as its own.
function Invoke-Git {
    $dir, $rest = $args
    $out = & git -C $dir @rest 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($rest -join ' '): $($out -join ' ')" }
    return ($out -join "`n").Trim()
}

$self = $PSScriptRoot
Invoke-Git $self fetch -q origin | Out-Null
if ($To) {
    $target = Invoke-Git $self rev-parse --verify "$To^{commit}"
} else {
    if (Invoke-Git $self status --porcelain) {
        throw "$self has uncommitted changes, which would not be in the bump: commit and push them first, or pass -To"
    }
    $ahead = [int](Invoke-Git $self rev-list --count origin/main..HEAD)
    if ($ahead) { throw "$self has $ahead commit(s) not on origin/main, which the engines cannot fetch: push first" }
    $target = Invoke-Git $self rev-parse origin/main
}
$short = Invoke-Git $self rev-parse --short $target
$subject = Invoke-Git $self log -1 --format=%s $target
$msg = "Bump ttsbuild to $short ($subject)"
if (-not $Ci) { $msg = "[skip ci] $msg" }
Write-Host "ttsbuild $short`: $subject" -ForegroundColor Cyan

$results = @()
foreach ($e in $Engines) {
    $dir = Join-Path $Docs $e.dir
    $sub = Join-Path $dir "ttsbuild"
    $r = [pscustomobject]@{ Engine = $e.n; Was = "-"; Now = "-"; Result = "" }
    $results += $r
    try {
        if (-not (Test-Path (Join-Path $sub ".git"))) {
            $r.Result = "skipped: no ttsbuild/ (git submodule update --init)"
            continue
        }
        $top = Invoke-Git $dir rev-parse --show-toplevel
        $path = [System.IO.Path]::GetRelativePath($top, $sub).Replace("\", "/")
        $r.Was = Invoke-Git $sub rev-parse --short HEAD
        $branch = Invoke-Git $top branch --show-current
        if ($branch -ne "main") {
            $r.Result = "skipped: on branch $(if ($branch) { $branch } else { '(detached)' }), not main"
            continue
        }
        if (Invoke-Git $sub status --porcelain) {
            $r.Result = "skipped: ttsbuild/ has changes of its own"
            continue
        }
        if ($Push) {
            Invoke-Git $top fetch -q origin | Out-Null
            $others = @((Invoke-Git $top log --format=%s origin/main..HEAD) -split "`n" |
                Where-Object { $_ -and $_ -notmatch '^(\[skip ci\] )?Bump ttsbuild to ' })
            if ($others.Count) {
                $r.Result = "skipped: $($others.Count) other commit(s) not pushed yet, which -Push would publish too"
                continue
            }
        }
        Invoke-Git $sub fetch -q origin | Out-Null
        # "160000 commit <sha>\t<path>": the commit the repo records now
        $recorded = (-split (Invoke-Git $top ls-tree HEAD -- $path))[2]
        $r.Now = $short
        if ($DryRun) {
            Invoke-Git $sub cat-file -e "$target^{commit}" | Out-Null
            $r.Result = if ($recorded -eq $target) { "already there" } else { "would commit" }
            continue
        }
        Invoke-Git $sub checkout -q --detach $target | Out-Null
        if ($recorded -eq $target) {
            $r.Result = "already there"
        } else {
            Invoke-Git $top commit -q -m $msg -- $path | Out-Null
            $r.Result = "committed"
        }
        # Earlier bumps made without -Push go out with this one.
        if ($Push -and [int](Invoke-Git $top rev-list --count origin/main..HEAD)) {
            Invoke-Git $top push -q origin main | Out-Null
            $r.Result += ", pushed"
        }
    } catch {
        $r.Result = "FAILED: $_"
    }
}

Write-Host ""
$results | Format-Table Engine, Was, Now, Result -AutoSize
if ($DryRun) { Write-Host "dry run: nothing was checked out or committed" -ForegroundColor DarkGray }
if ($results | Where-Object { $_.Result -like "FAILED*" }) { exit 1 }
