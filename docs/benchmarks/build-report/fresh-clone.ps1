<#
.SYNOPSIS
Makes a brand-new clone of this checkout's committed state, as a first-time user would have it after
`git clone` + `git submodule update --init --recursive`: no build output, no downloaded tools, nothing ignored.

.DESCRIPTION
Every repository (Exosuit and each submodule, recursively) is fetched from this machine's own copies instead of the
network, so the commits are exactly the ones committed here and network speed does not enter a measurement. Only
committed work is in the clone: commit (and move submodule pointers) before cloning.

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/fresh-clone.ps1 -Dest $env:TEMP\efc
#>
param([Parameter(Mandatory)][string]$Dest, [string]$Source = '', [string]$Ref = '')
$ErrorActionPreference = 'Stop'
$source = if ($Source) { (Resolve-Path $Source).Path } else { (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path }
# An existing measurement checkout is reset instead of recloned: same state, seconds instead of a full clone.
$reuse = Test-Path (Join-Path $Dest '.git')
if ((Test-Path $Dest) -and -not $reuse) { cmd /c "rd /s /q `"$Dest`"" | Out-Null; if (Test-Path $Dest) { throw "could not remove $Dest" } }

# Map every submodule URL (at every depth) to the local repository that holds its objects.
$rewrites = [ordered]@{}
$lines = git -C $source submodule foreach --quiet --recursive 'echo "$(git config --get remote.origin.url)|$(git rev-parse --absolute-git-dir)"'
foreach ($line in $lines) {
	$url, $dir = $line -split '\|', 2
	if ($url -and $dir) { $rewrites[$url] = $dir }
}
# .gitmodules URLs may differ from the remote recorded in the local copy (e.g. a trailing .git): map those too.
$gitmodules = git -C $source submodule foreach --quiet --recursive 'echo "$toplevel|$sm_path|$name"'
foreach ($line in $gitmodules) {
	$top, $path, $name = $line -split '\|', 3
	$declared = git -C $top config -f .gitmodules --get "submodule.$name.url"
	$dir = git -C (Join-Path $top $path) rev-parse --absolute-git-dir
	if ($declared -and -not $rewrites.Contains($declared)) { $rewrites[$declared] = $dir }
}
$config = @('-c', 'protocol.file.allow=always', '-c', 'core.longpaths=true')
foreach ($url in $rewrites.Keys) { $config += @('-c', "url.$($rewrites[$url].Replace('\', '/')).insteadOf=$url") }

$started = Get-Date
$target = if ($Ref) { $Ref } else { git -C $source rev-parse HEAD }
if ($reuse) {
	& git @config -C $Dest fetch --quiet $source '+refs/heads/*:refs/remotes/origin/*'
	if ($LASTEXITCODE) { throw "fetch failed" }
	$target = git -C $source rev-parse $target
	git -C $Dest -c core.longpaths=true reset --quiet --hard $target
	if ($LASTEXITCODE) { throw "reset to $target failed" }
} else {
	& git @config clone --quiet --no-local $source $Dest
	if ($LASTEXITCODE) { throw "clone failed" }
	git -C $Dest config core.longpaths true
	git -C $Dest checkout --quiet --detach (git -C $source rev-parse $target)
	if ($LASTEXITCODE) { throw "checkout $target failed" }
}
& git @config -C $Dest submodule sync --recursive --quiet
& git @config -C $Dest submodule update --init --recursive --force --quiet
if ($LASTEXITCODE) { throw "submodule update failed" }
# Everything not committed goes, in the checkout and every submodule: the state right after a clone.
git -C $Dest clean -ffdxq
git -C $Dest submodule foreach --quiet --recursive 'git clean -ffdxq; git reset --quiet --hard'
$dirty = git -C $Dest status --porcelain --ignore-submodules=none
if ($dirty) { throw "fresh clone is not clean:`n$dirty" }
"$(if ($reuse) { 'reset' } else { 'cloned' }) $source ($(git -C $Dest rev-parse --short HEAD)) into $Dest with $($rewrites.Count) local submodule sources in $([math]::Round(((Get-Date) - $started).TotalSeconds, 1)) s"
