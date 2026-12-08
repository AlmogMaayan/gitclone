<#
.SYNOPSIS
    Creates a sibling working folder of the current repo, from the latest base branch, and cd's into it.
    With -Remove, safely deletes such a folder again.

.DESCRIPTION
    Run from anywhere inside a git repo (any subfolder). The new folder is created next to the
    repo's top-level folder and named <RepoName>.<Name>, where RepoName comes from the origin
    remote URL (e.g. https://github.com/org/Four75.git -> Four75).

    Example: inside E:\git\git37\Four75.Smw\src\Web
        gitclone name1   ->   E:\git\git37\Four75.name1

    Default mode is a git worktree on a new branch <Name> started from origin/<Base>
    (fast, shares objects with the current repo). Use -Clone for a fully independent clone.
    If a local branch <Name> already exists (e.g. kept by an earlier -Remove because it was not
    merged), gitclone asks [y/N] whether to delete it and start a fresh one; N keeps everything as is.
    A branch that is behind its upstream gets a [Y/n] offer (Enter = yes) to `git pull --ff-only` first.

    gitclone -Remove <folder> undoes it. For a worktree it runs `git worktree remove` and then
    deletes the worktree's branch if that branch is merged into its base (the branch's upstream,
    else origin's default branch) - including when it was squash-merged, which `git branch -d`
    alone cannot tell. Otherwise it keeps the branch and lists the commits that are not merged.
    For a clone it deletes the folder.
    Either way it refuses when there are uncommitted or untracked changes (and, for a clone,
    unpushed commits or stashes) unless -Force is given.

    If a worktree's folder was deleted by hand instead of with -Remove, git still lists the worktree
    and counts its branch as checked out. gitclone <Name> for that branch, or gitclone -Remove <folder>
    run from inside the repo, unregisters the leftover and then treats the branch as -Remove does
    (deleted when merged; when unmerged, -Remove keeps it and gitclone <Name> asks the usual [y/N]).

.PARAMETER Name
    Suffix of the new folder; also the new branch name in worktree mode.

.PARAMETER Base
    Branch to start from. Defaults to the origin's default branch (origin/HEAD), else master.

.PARAMETER Clone
    Make a full independent clone of <Base> instead of a worktree.

.PARAMETER Remove
    Folder to remove: a path, or just the folder name (resolved from the current directory, or as
    a sibling of the repo you are in).

.PARAMETER Force
    With -Remove: discard uncommitted changes, delete an unmerged branch, delete a clone with
    unpushed commits.

.PARAMETER Help
    Show this help.

.PARAMETER Version
    Show the gitclone version.

.EXAMPLE
    gitclone name1
.EXAMPLE
    gitclone name1 -Clone
.EXAMPLE
    gitclone name1 -Base develop
.EXAMPLE
    gitclone -Remove Four75.name1
.EXAMPLE
    gitclone -help
.EXAMPLE
    gitclone -version
#>
[CmdletBinding(DefaultParameterSetName = 'Create', SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Create')][string]$Name,
    [Parameter(ParameterSetName = 'Create')][string]$Base,
    [Parameter(ParameterSetName = 'Create')][switch]$Clone,
    [Parameter(Mandatory, ParameterSetName = 'Remove')][string]$Remove,
    [Parameter(ParameterSetName = 'Remove')][switch]$Force,
    [Parameter(Mandatory, ParameterSetName = 'Help')][switch]$Help,
    [Parameter(Mandatory, ParameterSetName = 'Version')][switch]$Version
)

# Bump on every change to this script (semver: fix -> patch, new behaviour -> minor, breaking -> major).
$GitcloneVersion = '1.5.1'

if ($Help) { Get-Help $PSCommandPath -Detailed; return }
if ($Version) { "gitclone $GitcloneVersion"; return }

function Get-RepoRoot([string]$Path) {
    $top = git -C $Path rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and $top) { [IO.Path]::GetFullPath($top) }
}

function Get-Worktrees([string]$Path) {
    @(git -C $Path worktree list --porcelain | Where-Object { $_ -like 'worktree *' } |
        ForEach-Object { [IO.Path]::GetFullPath($_.Substring(9)).TrimEnd('\') })
}

# The registered worktrees as objects: Path (as Get-Worktrees gives it) and Branch (short name; $null when detached).
function Get-WorktreeInfo([string]$Path) {
    # Collected first and emitted at the end: a pipeline would otherwise read an entry before its branch line is parsed.
    $all = @()
    foreach ($line in @(git -C $Path worktree list --porcelain)) {
        if ($line -like 'worktree *') {
            $all += [pscustomobject]@{ Path = [IO.Path]::GetFullPath($line.Substring(9)).TrimEnd('\'); Branch = $null }
        } elseif ($all.Count -and $line -like 'branch refs/heads/*') { $all[-1].Branch = $line.Substring(18) }
    }
    $all
}

# Unregisters a worktree whose folder is already gone (deleted by hand instead of with -Remove). Until then git
# keeps listing it and counts its branch as checked out. Nothing is lost: uncommitted work lived only in the folder.
# `worktree remove` (not `prune`) so only this one goes, and a locked worktree (e.g. on an unplugged drive) is refused.
function Remove-StaleWorktree([string]$Repo, [string]$Path) {
    $out = git -C $Repo worktree remove $Path 2>&1
    if ($LASTEXITCODE -ne 0) {
        $out | ForEach-Object { Write-Host "$_" }
        Write-Error "The folder of worktree '$Path' no longer exists, but git could not unregister it; see output above."
        return $false
    }
    Write-Host "Worktree folder '$Path' no longer exists; removed its stale registration." -ForegroundColor Yellow
    $true
}

# The ref a branch is measured against: its upstream, else origin's default branch, else origin/master.
function Get-BaseRef([string]$Path, [string]$Branch) {
    $up = git -C $Path rev-parse --abbrev-ref --symbolic-full-name "$Branch@{upstream}" 2>$null
    if ($LASTEXITCODE -eq 0 -and $up) { return $up }
    $head = git -C $Path symbolic-ref --short refs/remotes/origin/HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $head) { $head } else { 'origin/master' }
}

# True when everything $Branch changed since it left $Base is already in $Base: either $Branch is an
# ancestor of $Base, or $Base contains one commit whose patch equals the branch squashed into a single
# commit (a squash merge; `git branch -d` cannot see that because the branch's commits are not ancestors).
function Test-MergedInto([string]$Path, [string]$Branch, [string]$Base) {
    git -C $Path merge-base --is-ancestor $Branch $Base 2>$null
    if ($LASTEXITCODE -eq 0) { return $true }
    $mergeBase = git -C $Path merge-base $Base $Branch 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    $tree = git -C $Path rev-parse "$Branch^{tree}"
    $squash = git -C $Path commit-tree $tree -p $mergeBase -m "squash of $Branch"
    $cherry = @(git -C $Path cherry $Base $squash 2>$null)
    return ($LASTEXITCODE -eq 0) -and ($cherry.Count -eq 1) -and ($cherry[0] -like '-*')
}

# Once a worktree is gone: deletes its branch when that loses nothing (merged into its base, or -Force),
# otherwise keeps it and lists the commits that are not merged.
function Remove-WorktreeBranch([string]$Repo, [string]$Branch, [bool]$Force) {
    if ($Force) {
        git -C $Repo branch -D $Branch 2>$null
        Write-Host "Deleted branch $Branch" -ForegroundColor Green
        return
    }
    $base = Get-BaseRef $Repo $Branch
    if ($base -match '^([^/]+)/(.+)$') { git -C $Repo fetch --quiet $Matches[1] $Matches[2] 2>$null }   # best effort: judge against an up-to-date base
    if (Test-MergedInto $Repo $Branch $base) {
        git -C $Repo branch -D $Branch 2>$null
        Write-Host "Deleted branch $Branch (nothing in it that isn't already in $base)" -ForegroundColor Green
    } else {
        $unmerged = @(git -C $Repo log --oneline "$base..$Branch" 2>$null)
        Write-Warning ("Kept branch '$Branch': it has commits not in ${base}:`n  " + ($unmerged -join "`n  ") + "`nDelete it with: git branch -D $Branch")
    }
}

if ($PSCmdlet.ParameterSetName -eq 'Remove') {
    $target = $null
    $here = $null
    if (Test-Path -LiteralPath $Remove -PathType Container) {
        $target = (Resolve-Path -LiteralPath $Remove).ProviderPath
    } else {
        $here = Get-RepoRoot (Get-Location).Path
        if ($here) {
            $sibling = Join-Path (Split-Path $here -Parent) $Remove
            if (Test-Path -LiteralPath $sibling -PathType Container) { $target = (Resolve-Path -LiteralPath $sibling).ProviderPath }
        }
    }
    if (-not $target) {
        # No such folder. It may be a worktree of this repo whose folder was deleted by hand: finish that removal.
        $stale = $null
        if ($here) {
            $candidates = @($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Remove))
            if (-not [IO.Path]::IsPathRooted($Remove)) { $candidates += Join-Path (Split-Path $here -Parent) $Remove }
            $candidates = @($candidates | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') })
            $stale = Get-WorktreeInfo $here | Where-Object { $candidates -contains $_.Path } | Select-Object -First 1
        }
        if (-not $stale) { Write-Error "Folder '$Remove' not found."; return }
        if (-not $PSCmdlet.ShouldProcess($stale.Path, 'Remove')) { return }
        if (-not (Remove-StaleWorktree $here $stale.Path)) { return }
        if ($stale.Branch) { Remove-WorktreeBranch $here $stale.Branch $Force }
        return
    }
    $target = $target.TrimEnd('\')

    if ((Get-RepoRoot $target) -ne $target) { Write-Error "'$target' is not the top folder of a git repository."; return }

    $worktrees = @(Get-Worktrees $target)
    $main = $worktrees[0]
    $isWorktree = $main -ne $target
    if (-not $isWorktree -and $worktrees.Count -gt 1) {
        Write-Error "'$target' is a main repository with other worktrees attached ($($worktrees[1..($worktrees.Count - 1)] -join ', ')). Remove those first."
        return
    }

    if (-not $PSCmdlet.ShouldProcess($target, 'Remove')) { return }

    # Can't delete the folder we're standing in.
    $cwd = (Get-Location).Path.TrimEnd('\')
    if ($cwd -eq $target -or $cwd.StartsWith("$target\", [StringComparison]::OrdinalIgnoreCase)) {
        Set-Location -LiteralPath (Split-Path $target -Parent)
    }

    if ($isWorktree) {
        $branch = git -C $target branch --show-current
        $out = if ($Force) { git -C $main worktree remove --force $target 2>&1 } else { git -C $main worktree remove $target 2>&1 }
        if ($LASTEXITCODE -ne 0) {
            if ((Get-Worktrees $main) -contains $target) {
                $out | ForEach-Object { Write-Host "$_" }
                Write-Error "Not removed: '$target' has uncommitted or untracked changes. Commit/stash them, or use -Force."
                return
            }
            # git passed its checks and unregistered the worktree, but stopped deleting at something it
            # can't remove on Windows (e.g. an npm-workspace junction in node_modules). Finish the job.
            Remove-Item -LiteralPath $target -Recurse -Force
            if (Test-Path -LiteralPath $target) { Write-Error "Unregistered the worktree, but could not fully delete '$target' (a file may be in use)."; return }
        }
        Write-Host "Removed worktree $target" -ForegroundColor Green
        if ($branch) { Remove-WorktreeBranch $main $branch $Force }
    } else {
        if (-not $Force) {
            $problems = @()
            if (git -C $target status --porcelain) { $problems += 'uncommitted or untracked changes' }
            if (git -C $target log --branches --not --remotes --oneline) { $problems += 'unpushed commits' }
            if (git -C $target stash list) { $problems += 'stashes' }
            if ($problems) { Write-Error "Not removed: clone '$target' has $($problems -join ', '). Use -Force to delete anyway."; return }
        }
        Remove-Item -LiteralPath $target -Recurse -Force
        Write-Host "Removed clone $target" -ForegroundColor Green
    }
    return
}

$root = Get-RepoRoot (Get-Location).Path
if (-not $root) { Write-Error 'Not inside a git repository.'; return }

$url = git -C $root remote get-url origin 2>$null
if ($LASTEXITCODE -ne 0 -or -not $url) { Write-Error "Repository '$root' has no 'origin' remote."; return }

# https://github.com/org/Four75.git, git@github.com:org/Four75.git, or a local path -> Four75
$repo = ($url.TrimEnd('/', '\') -split '[/\\:]')[-1] -replace '\.git$', ''
$target = Join-Path (Split-Path $root -Parent) "$repo.$Name"
if (Test-Path -LiteralPath $target) { Write-Error "'$target' already exists."; return }

if (-not $Base) {
    $originHead = git -C $root symbolic-ref --short refs/remotes/origin/HEAD 2>$null
    $Base = if ($LASTEXITCODE -eq 0 -and $originHead) { $originHead -replace '^origin/', '' } else { 'master' }
}

# Courtesy check (best effort, never blocks the create): offer to fast-forward a branch that is behind its upstream.
$upstreamRef = git -C $root rev-parse --symbolic-full-name '@{upstream}' 2>$null
if ($LASTEXITCODE -eq 0 -and $upstreamRef -match '^refs/remotes/([^/]+)/(.+)$') {
    $upRemote = $Matches[1]; $upBranch = $Matches[2]
    $upstream = "$upRemote/$upBranch"
    git -C $root fetch --quiet $upRemote $upBranch 2>$null
    $counts = if ($LASTEXITCODE -eq 0) { git -C $root rev-list --left-right --count 'HEAD...@{upstream}' 2>$null } else { $null }
    if ($counts -and "$counts" -match '^\s*(\d+)\s+(\d+)\s*$') {
        $ahead = [int]$Matches[1]; $behind = [int]$Matches[2]
        $curBranch = git -C $root branch --show-current
        if ($behind -gt 0 -and $ahead -eq 0) {
            $pullAnswer = Read-Host "Branch '$curBranch' is $behind commit(s) behind $upstream. Pull now? [Y/n]"
            if ($pullAnswer -notmatch '^\s*n(o)?\s*$') {
                $pullOut = git -C $root pull --ff-only 2>&1
                if ($LASTEXITCODE -eq 0) { Write-Host "Pulled $upstream into '$curBranch'." -ForegroundColor Green }
                else { Write-Warning ($pullOut | Out-String) }
            } else { Write-Host 'Skipped pull.' -ForegroundColor Yellow }
        } elseif ($behind -gt 0 -and $ahead -gt 0) {
            Write-Host "Branch '$curBranch' has diverged from $upstream ($ahead ahead, $behind behind); not pulling." -ForegroundColor Yellow
        }
    }
}

if ($Clone) {
    git clone --branch $Base $url $target
} else {
    # `worktree add -b` refuses to reuse a branch, so an existing <Name> (e.g. kept by an earlier -Remove
    # because it was unmerged) must go first - but only with the user's say-so, since it may hold work.
    git -C $root rev-parse --verify --quiet "refs/heads/$Name" *> $null
    $branchExists = $LASTEXITCODE -eq 0
    if ($branchExists) {
        $usedIn = Get-WorktreeInfo $root | Where-Object { $_.Branch -eq $Name } | Select-Object -First 1
        $nothingToLose = $false
        if ($usedIn) {
            if (Test-Path -LiteralPath $usedIn.Path) {
                Write-Error "Branch '$Name' is already checked out in '$($usedIn.Path)'. Remove that worktree first (gitclone -Remove '$($usedIn.Path)')."
                return
            }
            # That worktree's folder was deleted by hand, so only git's registration is left. Finish the removal
            # the way -Remove would have: unregister it, and a branch that is merged into its base needs no question.
            if (-not (Remove-StaleWorktree $root $usedIn.Path)) { return }
            $staleBase = Get-BaseRef $root $Name
            if ($staleBase -match '^([^/]+)/(.+)$') { git -C $root fetch --quiet $Matches[1] $Matches[2] 2>$null }
            $nothingToLose = Test-MergedInto $root $Name $staleBase
            if ($nothingToLose) { Write-Host "Old branch '$Name' has nothing that isn't already in $staleBase (merged, or no commits of its own); deleting it and starting fresh." -ForegroundColor Yellow }
        }
        if (-not $nothingToLose) {
            $answer = Read-Host "Branch '$Name' already exists. Delete it and create a new one from origin/$Base? [y/N]"
            if ($answer -notmatch '^\s*y(es)?\s*$') { Write-Host "Kept branch '$Name'; nothing created." -ForegroundColor Yellow; return }
        }
    }
    git -C $root fetch origin $Base
    if ($LASTEXITCODE -ne 0) { Write-Error "Could not fetch '$Base' from origin."; return }
    if ($branchExists) {
        git -C $root branch -D $Name
        if ($LASTEXITCODE -ne 0) { Write-Error "Could not delete branch '$Name'."; return }
    }
    git -C $root worktree add -b $Name $target "origin/$Base"
}
if ($LASTEXITCODE -ne 0) { Write-Error 'git failed; see output above.'; return }

Set-Location -LiteralPath $target
Write-Host "Now in $target ($(if ($Clone) { "clone of $Base" } else { "worktree, branch $Name from origin/$Base" }))" -ForegroundColor Green
