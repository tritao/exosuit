<#
.SYNOPSIS
Makes a brand-new clone of this checkout's committed state, as a first-time user would have it after
`git clone` + `git submodule update --init --recursive`: no build output, no downloaded tools, nothing ignored.

.DESCRIPTION
Every repository (Exosuit and each submodule, recursively) is fetched from this machine's own copies instead of the
network, so the commits are exactly the ones committed here and network speed does not enter a measurement. Only
committed work is in the clone: commit (and move submodule pointers) before cloning.

An existing -Dest is deleted and cloned anew, so every file in it is new (as on a first-time user's disk: no file-cache
or Defender history). It must be empty or an earlier clone of the source; anything else is refused. -Reuse keeps an
earlier clone and resets it instead (fetch, reset --hard, clean): seconds instead of a full clone, but files unchanged
since its earlier runs keep their state. The last output line starts with "cloned" or "reset".

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/fresh-clone.ps1 -Dest $env:TEMP\efc
#>
param([Parameter(Mandatory)][string]$Dest, [string]$Source = '', [string]$Ref = '', [switch]$Reuse)
$ErrorActionPreference = 'Stop'
$source = if ($Source) { (Resolve-Path $Source).Path } else { (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path }
# Full paths without trailing separators, for comparing (PowerShell's resolution: .NET's current folder is not $PWD).
function Get-FullPath([string]$Path) {
	if (-not $Path) { return '' }
	$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path).Replace('/', '\').TrimEnd('\')
}
$Dest = Get-FullPath $Dest
$sourceFull = Get-FullPath $source
$within = { param($inner, $outer) $inner.Equals($outer, [StringComparison]::OrdinalIgnoreCase) -or $inner.StartsWith($outer + '\', [StringComparison]::OrdinalIgnoreCase) }
if (-not $Dest -or [IO.Path]::GetPathRoot("$Dest\").TrimEnd('\') -eq $Dest -or (& $within $Dest $sourceFull) -or (& $within $sourceFull $Dest)) {
	throw "refusing -Dest ${Dest}: it is a drive root, the source checkout $sourceFull, or contains or lies inside it"
}
# Only an empty folder or an earlier clone of this source is ever deleted or reset.
$isClone = (Test-Path (Join-Path $Dest '.git')) -and
	((Get-FullPath ([string](git -C $Dest config --get remote.origin.url))) -eq $sourceFull)
if ((Test-Path $Dest) -and -not $isClone -and @(Get-ChildItem -Force $Dest).Count) {
	throw "refusing -Dest ${Dest}: it is not empty and not a clone of $sourceFull; delete it yourself or pick another folder"
}
$resetInPlace = $Reuse -and $isClone
if ((Test-Path $Dest) -and -not $resetInPlace) {
	# cmd's rd handles paths past MAX_PATH that Remove-Item trips on.
	cmd /c "rd /s /q `"$Dest`"" | Out-Null
	if (Test-Path $Dest) { throw "could not remove $Dest (is a program running from it?)" }
}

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
# The commit itself is fetched as well: a ref the source resolves (a remote-tracking branch, a bare hash) may be
# reachable from none of its branches, which are all a clone copies.
$target = git -C $source rev-parse --verify "$(if ($Ref) { $Ref } else { 'HEAD' })^{commit}"
if ($LASTEXITCODE -or -not $target) { throw "$Ref is not a commit in $source" }
if ($resetInPlace) {
	& git @config -C $Dest fetch --quiet $source '+refs/heads/*:refs/remotes/origin/*' $target
	if ($LASTEXITCODE) { throw "fetch failed" }
	git -C $Dest -c core.longpaths=true reset --quiet --hard $target
	if ($LASTEXITCODE) { throw "reset to $target failed" }
} else {
	& git @config clone --quiet --no-local $source $Dest
	if ($LASTEXITCODE) { throw "clone failed" }
	git -C $Dest config core.longpaths true
	& git @config -C $Dest fetch --quiet $source $target
	if ($LASTEXITCODE) { throw "fetch of $target failed" }
	git -C $Dest checkout --quiet --detach $target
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
"$(if ($resetInPlace) { 'reset' } else { 'cloned' }) $source ($(git -C $Dest rev-parse --short HEAD)) into $Dest with $($rewrites.Count) local submodule sources in $([math]::Round(((Get-Date) - $started).TotalSeconds, 1)) s"
