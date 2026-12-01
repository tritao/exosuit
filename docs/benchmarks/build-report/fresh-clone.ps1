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
if (Test-Path $Dest) { cmd /c "rd /s /q `"$Dest`"" | Out-Null; if (Test-Path $Dest) { throw "could not remove $Dest" } }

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
& git @config clone --quiet --no-local $source $Dest
if ($LASTEXITCODE) { throw "clone failed" }
if ($Ref) { git -C $Dest checkout --quiet $Ref; if ($LASTEXITCODE) { throw "checkout $Ref failed" } }
& git @config -C $Dest submodule update --init --recursive --quiet
if ($LASTEXITCODE) { throw "submodule update failed" }
git -C $Dest config core.longpaths true
$dirty = git -C $Dest status --porcelain --ignore-submodules=none
if ($dirty) { throw "fresh clone is not clean:`n$dirty" }
"cloned $source ($(git -C $source rev-parse --short HEAD)) into $Dest with $($rewrites.Count) local submodule sources in $([math]::Round(((Get-Date) - $started).TotalSeconds, 1)) s"
