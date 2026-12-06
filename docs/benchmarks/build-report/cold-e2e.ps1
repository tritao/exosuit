<#
.SYNOPSIS
One fully cold, end-to-end, self-hosted Windows build of Exosuit, traced as completely as the machine allows.

.DESCRIPTION
"Cold" here means everything is rebuilt from source. By default the build runs in a brand-new clone of the committed
state (fresh-clone.ps1, into -CloneDir, at -Ref or this checkout's HEAD): an earlier clone there is deleted first, so
every file is new and nothing ignored or built exists. -ReuseClone resets an earlier clone instead (faster, but files
unchanged since its earlier runs keep their file-cache and Defender state); meta.json records which (cloneReused). Every
per-user cache the build reads is pointed at a new, empty place inside the run folder (ccache, Haxeon's artifact,
digest, source and script caches, the compiler session folder), and every HAXEON_* and EXOSUIT_* variable the session
inherited is cleared first (their names recorded in meta.json, values only where they cannot be secrets), so nothing of
another checkout leaks in. PATH is recorded, and entries inside another Exosuit or Haxeon checkout are removed (the build
starts cmake, ninja and others by name). The user's own caches are not touched. Downloaded SDKs outside the checkout
(Visual Studio, Windows SDK) are kept.

Before the build it waits for other builds to end (wait-quiet.ps1) and for the machine's total CPU to stay under
-QuietPercent for a few seconds, up to -QuietTimeoutSeconds (then it builds anyway and the report says so). The report
notes a run during which programs outside the build used much CPU (Defender's share named).

-InPlace builds this checkout (or -Root) instead, after deleting every git-ignored path in it and in all its
submodules (app build folders, haxeon/out, haxeon/.tools, local env files, scratch state, anything else ignored), except
a short keep-list. It lists what it deletes before deleting it. Use it only on a checkout whose ignored files are
disposable.

The build itself runs unmodified: `scripts/build-windows.ps1 --timings` (bootstrap, native preset, the four app
builds) exactly as a first-time user runs it (no HAXEON_SELF_HOSTED unless -SelfHosted), under the crash-dialog guard,
every output line timestamped.

Recorded alongside it:
  - a kernel ETW trace (exact process/thread lifetimes, context switches with what readied each thread, disk and file
    I/O, hard faults, 1 ms CPU samples with stacks), started and stopped by etw-helper.ps1 running elevated;
  - per-core CPU (typeperf, 1 s);
  - ccache's counters; every .ninja_log, build.ninja and CMakeCache.txt under the checkout (copied after the build);
  - the machine's state before the run (other build processes, Defender, power plan).

Then e2e_analyze.py turns it into a Perfetto trace and a report.

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/cold-e2e.ps1 -Name after-1201
A fresh clone of this checkout's HEAD in %TEMP%\efc (an earlier clone there is deleted first).

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/cold-e2e.ps1 -Name quick-1201 -ReuseClone
Resets the earlier clone in %TEMP%\efc instead of recloning: faster, not as cold.

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/cold-e2e.ps1 -Name base-1201 -Ref 1369cf3f
A fresh clone at an older commit, for a baseline.

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/build-report/cold-e2e.ps1 -InPlace -Root C:\path\to\disposable-checkout
Deletes every git-ignored path in that checkout, then builds it there.
#>
param(
	[string]$Name = ('cold-' + (Get-Date -Format 'yyyyMMdd-HHmmss')),
	[string]$Out = '',
	[int]$TimeoutSeconds = 1500,
	[switch]$NoEtw,
	[string]$EtwQueue = (Join-Path ([IO.Path]::GetTempPath()) 'exosuit-build-reports\etw'),
	[switch]$SkipAnalysis,
	# The default: build in a brand-new clone of the committed state (fresh-clone.ps1), at -Ref (default: this
	# checkout's HEAD), deleting an earlier clone in -CloneDir first. Nothing ignored or built exists in it, so no clean
	# is needed. The switch is accepted for scripts that pass it.
	[switch]$FreshClone,
	[string]$CloneDir = (Join-Path ([IO.Path]::GetTempPath()) 'efc'),
	[string]$Ref = '',
	# Reset an earlier clone in -CloneDir (fetch, reset --hard, clean) instead of deleting it and cloning anew.
	[switch]$ReuseClone,
	# Destructive: build this checkout (or -Root) where it is, after deleting every git-ignored path in it and its
	# submodules (listed first). -SkipClean builds it as it is (testing the pipeline only).
	[switch]$InPlace,
	[string]$Root = '',
	[switch]$SkipClean,
	# Build with HAXEON_SELF_HOSTED=1 (one-shot self-hosted compiles, no resident worker) instead of the defaults.
	[switch]$SelfHosted,
	# Before the build: wait until total CPU stays under -QuietPercent for 5 s, at most -QuietTimeoutSeconds (other
	# builds included: they are waited for first, with wait-quiet.ps1). -NoQuietWait skips the CPU wait.
	[ValidateRange(1, 100)][int]$QuietPercent = 15,
	[ValidateRange(0, 3600)][int]$QuietTimeoutSeconds = 300,
	[switch]$NoQuietWait,
	# The checkout a fresh clone is made from (fresh-clone.ps1 -Source); this script's own by default.
	[string]$Source = '',
	# After a successful build, the run also times what the user does next: `python scripts/run.py` until the window's
	# first frame (perf-harness/measure.ps1 -FirstFrame, isolated app state, the build's caches and PATH). Skipped with this.
	[switch]$NoFirstFrame,
	# Build even while other builds run (machines shared with other work): they are recorded in meta.json (busyAtStart)
	# and the run is not comparable with a quiet one.
	[switch]$AllowBusy
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
. (Join-Path $here 'common.ps1')
if ($InPlace -and $FreshClone) { throw '-InPlace and -FreshClone exclude each other' }
if (-not $InPlace -and ($Root -or $SkipClean)) { throw '-Root and -SkipClean build a checkout in place: pass -InPlace with them' }
if ($InPlace -and $Ref) { throw '-Ref picks the commit of a fresh clone; with -InPlace the checkout is built as it is' }
if ($InPlace -and $ReuseClone) { throw '-ReuseClone resets an earlier fresh clone; with -InPlace no clone is made' }
$mode = if ($InPlace) { 'in-place' } else { 'fresh-clone' }
if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "bad run name $Name" }
if (-not $Out) { $Out = Join-Path ([IO.Path]::GetTempPath()) "exosuit-build-reports\$Name" }
if (Test-Path $Out) { throw "run folder $Out already exists" }

# --- Environment: what a first-time user has. -------------------------------------------------------------------------
# Every HAXEON_* and EXOSUIT_* variable this session inherited goes before anything runs (a worktree session inherits
# another checkout's HAXEON_ROOT, HAXEON_HOME, HAXEON_BIN, HAXEON_NATIVE_CACHE, HAXEON_CCACHE, ...). The run sets only
# its own caches below. What was cleared is recorded in meta.json: every name, and the value only when the name cannot
# be a credential (EXOSUIT_EXOHOST_LOGIN_KEY and the like are masked; a report is shared).
$inherited = [ordered]@{}
foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(HAXEON|EXOSUIT)_' } | Sort-Object Name)) {
	$inherited[$item.Name] = if ($item.Name -match 'KEY|TOKEN|SECRET|PASSWORD|CREDENTIAL') { '<masked>' } else { $item.Value }
	Remove-Item "Env:$($item.Name)"
}

$source = if ($Source) { (Resolve-Path $Source).Path } else { (Resolve-Path (Join-Path $here '..\..\..')).Path }
$cloneReused = $null
if ($mode -eq 'fresh-clone') {
	$cloneArguments = @('-NoProfile', '-File', (Join-Path $here 'fresh-clone.ps1'), '-Dest', $CloneDir, '-Source', $source)
	if ($Ref) { $cloneArguments += @('-Ref', $Ref) }
	if ($ReuseClone) { $cloneArguments += '-Reuse' }
	$cloneOutput = @(& pwsh @cloneArguments)
	$cloneOutput | Write-Host
	if ($LASTEXITCODE) { throw 'fresh clone failed' }
	# Its last line says whether it reset an earlier clone or cloned anew.
	$cloneReused = [string]$cloneOutput[-1] -like 'reset *'
	$Root = $CloneDir
	$SkipClean = $true
}
$root = if ($Root) { (Resolve-Path $Root).Path } else { $source }

# PATH: the build starts cmake, ninja, git and others by name, and its programs load DLLs through it. An entry inside
# another Exosuit or Haxeon checkout (a session started from one has its haxeon\out or tool folders on PATH) would put
# that checkout's programs and DLLs in the run: such entries are removed. The PATH the build sees is recorded.
function Get-CheckoutOf([string]$Folder) {
	try { $at = [IO.DirectoryInfo]::new($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Folder)) } catch { return $null }
	while ($at) {
		$exosuit = (Test-Path -LiteralPath (Join-Path $at.FullName 'scripts\build-windows.ps1')) -and (Test-Path -LiteralPath (Join-Path $at.FullName 'haxeon'))
		$haxeonCheckout = (Test-Path -LiteralPath (Join-Path $at.FullName 'bootstrap\compiler.hl')) -and (Test-Path -LiteralPath (Join-Path $at.FullName 'src\build'))
		if ($exosuit -or $haxeonCheckout) { return $at.FullName.TrimEnd('\') }
		$at = $at.Parent
	}
	$null
}
$pathKept = [Collections.Generic.List[string]]::new()
$pathRemoved = [Collections.Generic.List[string]]::new()
foreach ($entry in @($env:PATH -split ';' | Where-Object { $_ })) {
	$checkout = Get-CheckoutOf $entry
	$own = $checkout -and ($checkout.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
		$checkout.Equals((Join-Path $root 'haxeon'), [StringComparison]::OrdinalIgnoreCase))
	if ($checkout -and -not $own) { $pathRemoved.Add($entry) } else { $pathKept.Add($entry) }
}
$env:PATH = $pathKept -join ';'
$haxeon = Join-Path $root 'haxeon'
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = (Resolve-Path $Out).Path
$python = (Get-Command python -ErrorAction Stop).Source
function Log([string]$Text) { $line = "$(Get-Date -Format 'HH:mm:ss.fff') $Text"; Write-Host $line; Add-Content -Encoding utf8 (Join-Path $Out 'runner.log') $line }

foreach ($entry in $pathRemoved) { Log "removed from PATH (inside another checkout): $entry" }

# --- Preconditions: nothing else building, nothing of this checkout running. ---------------------------------------
function Get-OtherBuilds {
	@(Get-CimInstance Win32_Process | Where-Object {
		$cmd = [string]$_.CommandLine
		($_.Name -match '^(cl|clang-cl|link|lib|ninja|cmake|ctest|haxe|ccache)\.exe$') -or
		($_.Name -eq 'hl.exe' -and $cmd -match '(haxeon-cli\.hl|compiler\.hl)') -or
		($_.Name -eq 'python.exe' -and $cmd -match '(build\.py|test[-\w]*\.py)')
	})
}
$busy = Get-OtherBuilds
if ($busy -and $QuietTimeoutSeconds -gt 0) {
	Log "other builds are running; waiting up to $QuietTimeoutSeconds s for them to end (wait-quiet.ps1)"
	pwsh -NoProfile -File (Join-Path $here 'wait-quiet.ps1') -MaxMinutes ([math]::Ceiling($QuietTimeoutSeconds / 60)) -QuietChecks 1 |
		ForEach-Object { Log "wait-quiet: $_" }
	$busy = Get-OtherBuilds
}
$busyAtStart = @($busy | ForEach-Object { "$($_.Name) $([string]$_.CommandLine)" })
if ($busy) {
	$busy | ForEach-Object { Log "busy: $($_.ProcessId) $($_.Name) $([string]$_.CommandLine)" }
	if (-not $AllowBusy) { throw 'other build processes are running; the run would not be clean' }
	Log "building anyway (-AllowBusy): $($busy.Count) other build processes"
}
# A program running from the checkout (the editor, exohost, a test) holds files the clean has to delete.
$inside = @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) })
if ($inside -and -not $SkipClean) {
	$inside | ForEach-Object { Log "running from the checkout: $($_.ProcessId) $($_.ExecutablePath)" }
	throw 'programs are running from the checkout; quit them first (the clean deletes their files)'
}

# --- Machine state. ------------------------------------------------------------------------------------------------
# Logical CPUs and which are performance cores, as the kernel trace numbers them (group * 64 + index), from
# GetSystemCpuSetInformation: one SYSTEM_CPU_SET_INFORMATION per logical CPU (Size at byte 0, Type at 4, Group at 12,
# LogicalProcessorIndex at 14, EfficiencyClass at 18). A CPU of the highest efficiency class is a performance core:
# EfficiencyClass is 1 on P-cores and 0 on E-cores of a hybrid Intel CPU, and the same for every CPU of a CPU with one
# kind of core.
function Get-CpuSets {
	if (-not ('BuildReport.CpuSets' -as [type])) {
		Add-Type -Namespace BuildReport -Name CpuSets -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetSystemCpuSetInformation(byte[] information, uint bufferLength, out uint returnedLength, System.IntPtr process, uint flags);
'@
	}
	$length = [uint32]0
	[void][BuildReport.CpuSets]::GetSystemCpuSetInformation($null, 0, [ref]$length, [IntPtr]::Zero, 0)
	if ($length -eq 0) { return $null }
	$buffer = [byte[]]::new($length)
	if (-not [BuildReport.CpuSets]::GetSystemCpuSetInformation($buffer, $length, [ref]$length, [IntPtr]::Zero, 0)) { return $null }
	$classes = @{}
	$offset = 0
	while ($offset + 20 -le $length) {
		$size = [BitConverter]::ToUInt32($buffer, $offset)
		if ($size -eq 0) { break }
		if ([BitConverter]::ToUInt32($buffer, $offset + 4) -eq 0) {
			$classes[[int][BitConverter]::ToUInt16($buffer, $offset + 12) * 64 + [int]$buffer[$offset + 14]] = [int]$buffer[$offset + 18]
		}
		$offset += $size
	}
	if (-not $classes.Count) { return $null }
	$top = ($classes.Values | Measure-Object -Maximum).Maximum
	[ordered]@{
		logicalCpus = @($classes.Keys | Sort-Object)
		performanceCpus = @($classes.Keys | Where-Object { $classes[$_] -eq $top } | Sort-Object)
	}
}
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$cpuSets = Get-CpuSets
$defender = try { $p = Get-MpComputerStatus -ErrorAction Stop; [ordered]@{ realtime = $p.RealTimeProtectionEnabled; behavior = $p.BehaviorMonitorEnabled; onAccess = $p.OnAccessProtectionEnabled } } catch { "unknown: $($_.Exception.Message)" }
$power = (powercfg /getactivescheme) -join ' '
$git = $BuildReportGit
$meta = [ordered]@{
	name = $Name; kind = 'cold-e2e'; selfHosted = [bool]$SelfHosted
	mode = $mode; ref = $(if ($mode -eq 'fresh-clone') { if ($Ref) { $Ref } else { 'HEAD' } } else { $null })
	cloneDir = $(if ($mode -eq 'fresh-clone') { $CloneDir } else { $null }); source = $source; skipClean = [bool]$SkipClean
	root = $root
	exosuitCommit = (git @git -C $root rev-parse HEAD); exosuitDirty = @(git @git -C $root status --porcelain).Count
	haxeonCommit = (git @git -C $haxeon rev-parse HEAD)
	machine = [ordered]@{ cpu = $cpu.Name.Trim(); cores = $cpu.NumberOfCores; logical = [Environment]::ProcessorCount
		logicalCpus = $(if ($cpuSets) { $cpuSets.logicalCpus } else { $null })
		performanceCpus = $(if ($cpuSets) { $cpuSets.performanceCpus } else { $null })
		memoryGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
		disks = @(Get-PhysicalDisk | ForEach-Object { "$($_.FriendlyName) $($_.MediaType) $($_.BusType)" })
		os = (Get-CimInstance Win32_OperatingSystem).Caption + ' ' + [Environment]::OSVersion.Version.ToString() }
	defender = $defender; powerScheme = $power; busyAtStart = $busyAtStart
	inheritedEnvironment = $inherited
	cloneReused = $cloneReused
	path = @($pathKept); pathRemoved = @($pathRemoved)
}

# --- Clean, -InPlace only (timed, outside the measured build). ------------------------------------------------------
$clean = [Diagnostics.Stopwatch]::StartNew()
# Reset to what a fresh clone has: every git-ignored path in the checkout and in every submodule goes, except local
# state no build reads (agent and user settings, recorded perf runs, node tooling of the relay and naming tools).
$keep = '^(\.claude/|\.local/|docs/benchmarks/perf-harness/runs/)|(^|/)(node_modules|\.wrangler)/'
$targets = if ($SkipClean) { @() } else { @(
	@(git -C $root clean -ndX | ForEach-Object { $_ -replace '^Would remove ', '' }) +
	@(git -C $root submodule foreach --quiet --recursive 'git clean -ndX | sed "s|^Would remove |$displaypath/|"') |
		Where-Object { $_ -and $_ -notmatch $keep } |
		ForEach-Object { Join-Path $root $_ }
) }
if ($targets) {
	# Everything that goes is listed before anything goes.
	Log "-InPlace: deleting $($targets.Count) git-ignored paths in $root and its submodules:"
	foreach ($target in $targets) { Log "  will remove $target" }
}
foreach ($target in $targets) {
	if (Test-Path $target) {
		Log "removing $target"
		# cmd's rd and del handle paths past MAX_PATH that Remove-Item and git trip on.
		if (Test-Path -PathType Container $target) { cmd /c "rd /s /q `"$target`"" | Out-Null } else { cmd /c "del /f /q `"$target`"" | Out-Null }
		if (Test-Path $target) { throw "could not remove $target" }
	}
}
$meta.cleanSeconds = [math]::Round($clean.Elapsed.TotalSeconds, 1)
$meta.removed = $targets | Where-Object { $_ } | ForEach-Object { $_.Replace($root, '<root>') }

# --- Fresh, empty caches inside the run folder. ---------------------------------------------------------------------
$caches = Join-Path $Out 'caches'
New-Item -ItemType Directory -Force $caches | Out-Null
$cacheFolders = [ordered]@{
	CCACHE_DIR = 'ccache'; HAXEON_ARTIFACT_CACHE = 'artifacts'; HAXEON_SOURCE_CACHE = 'sources'
	HAXEON_SCRIPT_CACHE = 'scripts'; HAXEON_COMPILER_SESSION_DIR = 'compiler'
}
foreach ($variable in $cacheFolders.Keys) {
	$folder = Join-Path $caches $cacheFolders[$variable]
	New-Item -ItemType Directory -Force $folder | Out-Null
	[Environment]::SetEnvironmentVariable($variable, $folder)
}
# HAXEON_DIGEST_STORE names a file, not a folder: DigestStore (haxeon/src/build/execution/DigestStore.hx) reads it and
# saves by renaming a temporary file onto it. It is not created here; the build writes it.
[Environment]::SetEnvironmentVariable('HAXEON_DIGEST_STORE', (Join-Path $caches 'content-digests.tsv'))
# A first-time user sets nothing: the default path (resident compiler worker) is what is measured, unless asked.
if ($SelfHosted) { $env:HAXEON_SELF_HOSTED = '1' }
# The effective values: every HAXEON_* and EXOSUIT_* variable the build sees, and ccache's folder.
$meta.environment = [ordered]@{}
foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(HAXEON|EXOSUIT)_' -or $_.Name -eq 'CCACHE_DIR' } | Sort-Object Name)) {
	$meta.environment[$item.Name] = ([string]$item.Value).Replace($Out, '<run>')
}

# --- A quiet machine. -------------------------------------------------------------------------------------------------
# Total CPU (all programs) under -QuietPercent for 5 consecutive 1 s samples, waiting at most -QuietTimeoutSeconds. A
# machine that stays busy is built on anyway; meta.json says so and the report notes it.
if (-not $NoQuietWait -and $QuietTimeoutSeconds -gt 0) {
	$waited = [Diagnostics.Stopwatch]::StartNew()
	$calm = 0; $last = $null; $reached = $false
	try {
		while ($waited.Elapsed.TotalSeconds -lt $QuietTimeoutSeconds) {
			$last = [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples[0].CookedValue, 1)
			$calm = if ($last -lt $QuietPercent) { $calm + 1 } else { 0 }
			if ($calm -ge 5) { $reached = $true; break }
		}
		Log "quiet wait: $(if ($reached) { 'quiet' } else { 'still busy' }) after $([math]::Round($waited.Elapsed.TotalSeconds)) s (last $last% total CPU, threshold $QuietPercent%)"
		$meta.quietWait = [ordered]@{ thresholdPercent = $QuietPercent; reached = $reached; lastPercent = $last
			waitedSeconds = [math]::Round($waited.Elapsed.TotalSeconds, 1) }
	} catch {
		Log "quiet wait skipped: CPU counter unavailable ($($_.Exception.Message))"
		$meta.quietWait = "skipped: $($_.Exception.Message)"
	}
} else {
	$meta.quietWait = 'skipped (-NoQuietWait)'
}

# --- Recorders. -------------------------------------------------------------------------------------------------------
$etwName = $null
if (-not $NoEtw) {
	$etwName = $Name
	New-Item -ItemType Directory -Force $EtwQueue | Out-Null
	foreach ($leftover in 'started', 'failed', 'stopped') { Remove-Item (Join-Path $EtwQueue "$etwName.$leftover") -ErrorAction SilentlyContinue }
	New-Item -ItemType File (Join-Path $EtwQueue "$etwName.start") | Out-Null
	Log 'asked etw-helper.ps1 for a kernel trace'
	$deadline = (Get-Date).AddSeconds(60)
	while (-not (Test-Path (Join-Path $EtwQueue "$etwName.started"))) {
		if (Test-Path (Join-Path $EtwQueue "$etwName.failed")) { throw "kernel trace did not start: $(Get-Content -Raw (Join-Path $EtwQueue "$etwName.failed"))" }
		if ((Get-Date) -gt $deadline) {
			Remove-Item (Join-Path $EtwQueue "$etwName.start") -ErrorAction SilentlyContinue
			throw 'etw-helper.ps1 did not answer in 60 s: is it running elevated? (-NoEtw runs without the kernel trace)'
		}
		Start-Sleep -Milliseconds 200
	}
	Log 'kernel trace running'
}
$cpuCsv = Join-Path $Out 'cpu.csv'
$typeperf = Start-Process -FilePath typeperf -WindowStyle Hidden -PassThru -ArgumentList @(
	'"\Processor(*)\% Processor Time"', '-si', '1', '-sc', ($TimeoutSeconds + 300), '-f', 'CSV', '-o', "`"$cpuCsv`"", '-y')
$sampler = $null
if ($NoEtw) {
	# Without the kernel trace, fall back to polling processes (misses anything shorter than the interval).
	$sampler = Start-Process -FilePath pwsh -WindowStyle Hidden -PassThru -ArgumentList @(
		'-NoProfile', '-File', (Join-Path $here 'sampler.ps1'), '-Out', (Join-Path $Out 'samples.jsonl'), '-IntervalMs', '250',
		'-MaxSeconds', ($TimeoutSeconds + 300), '-StopFile', (Join-Path $Out 'sampler.stop'), '-WatchPid', $PID)
}

# --- The build. -------------------------------------------------------------------------------------------------------
$code = $null
try {
	Start-Sleep -Seconds 3   # a few seconds of the idle machine before the build, in the trace
	$meta.started = (Get-Date).ToUniversalTime().ToString('o')
	Log 'build starting'
	Invoke-BuildReportGuarded -Exe pwsh -TimeoutSeconds $TimeoutSeconds -WorkingDirectory $root -Log (Join-Path $Out 'guard.log') `
		-ArgLine "-NoProfile -File `"$(Join-Path $here 'stamped-build.ps1')`" -Log `"$(Join-Path $Out 'build.log')`" -BuildArguments --timings"
	$code = $LASTEXITCODE
	$meta.finished = (Get-Date).ToUniversalTime().ToString('o')
	Log "build exit $code"
	Start-Sleep -Seconds 3
} finally {
	# Compiler processes the build left behind (a resident worker keeps running until its idle timeout).
	# Command lines use forward slashes, the folder backslashes: compare both normalised.
	$cachesKey = $caches.Replace('\', '/').ToLowerInvariant()
	$left = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'hl.exe' -and ([string]$_.CommandLine).Replace('\', '/').ToLowerInvariant().Contains($cachesKey) })
	foreach ($process in $left) { Log "stopping leftover $($process.ProcessId) $($process.CommandLine)"; Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue }
	$meta.leftoverProcesses = $left.Count
	if ($etwName) {
		New-Item -ItemType File -Force (Join-Path $EtwQueue "$etwName.stop") | Out-Null
		Log 'asked etw-helper.ps1 to stop the kernel trace (merging can take minutes)'
		$deadline = (Get-Date).AddMinutes(15)
		while (-not (Test-Path (Join-Path $EtwQueue "$etwName.stopped")) -and -not (Test-Path (Join-Path $EtwQueue "$etwName.failed"))) {
			if ((Get-Date) -gt $deadline) { Log 'kernel trace did not stop in 15 min'; break }
			Start-Sleep -Milliseconds 500
		}
		if (Test-Path (Join-Path $EtwQueue "$etwName.stopped")) {
			Move-Item (Join-Path $EtwQueue "$etwName\trace.etl") (Join-Path $Out 'trace.etl')
			Log "kernel trace: $([math]::Round((Get-Item (Join-Path $Out 'trace.etl')).Length / 1MB)) MB"
		} elseif (Test-Path (Join-Path $EtwQueue "$etwName.failed")) {
			Log "kernel trace failed: $(Get-Content -Raw (Join-Path $EtwQueue "$etwName.failed"))"
		}
	}
	Stop-Process -Id $typeperf.Id -ErrorAction SilentlyContinue
	if ($sampler) {
		New-Item -ItemType File -Force (Join-Path $Out 'sampler.stop') | Out-Null
		if (-not $sampler.WaitForExit(30000)) { Stop-Process -Id $sampler.Id -Force -ErrorAction SilentlyContinue }
	}
	$meta.exitCode = $code
	$meta | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 (Join-Path $Out 'meta.json')
}

# --- Window drawn. ---------------------------------------------------------------------------------------------------
# What a first-time user runs after the build: `python scripts/run.py`, timed until the window's first frame. It runs in
# this environment (the run's caches, the cleaned PATH, no inherited HAXEON_* / EXOSUIT_*), from a plain shell's point of
# view: the build's Visual Studio environment stayed in its own process. measure.ps1 holds the machine-wide GUI lock.
if (-not $NoFirstFrame -and $code -eq 0) {
	$firstFrameName = "$Name-first-frame"
	Log 'window drawn: python scripts/run.py until the first frame (perf-harness/measure.ps1 -FirstFrame)'
	$measure = Join-Path $here '..\perf-harness\measure.ps1'
	pwsh -NoProfile -File $measure -Name $firstFrameName -Root $root -FirstFrame -DeadlineSeconds 300 | ForEach-Object { Log "first frame: $_" }
	$firstFrameRun = Join-Path $here "..\perf-harness\runs\$firstFrameName"
	if (Test-Path (Join-Path $firstFrameRun 'first-frame.json')) {
		Copy-Item (Join-Path $firstFrameRun 'first-frame.json') (Join-Path $Out 'first-frame.json')
		Copy-Item (Join-Path $firstFrameRun 'run.log') (Join-Path $Out 'first-frame-run.log') -ErrorAction SilentlyContinue
		Copy-Item (Join-Path $firstFrameRun 'run.log.err') (Join-Path $Out 'first-frame-run.log.err') -ErrorAction SilentlyContinue
		$firstFrame = Get-Content -Raw (Join-Path $Out 'first-frame.json') | ConvertFrom-Json
		$buildSeconds = ([datetime]$meta.finished - [datetime]$meta.started).TotalSeconds
		if ($null -ne $firstFrame.firstFrameSeconds) {
			Log ("window drawn {0:0.0} s after the build started: build {1:0.0} s + run.py to first frame {2:0.0} s (run.py before the editor {3:0.0} s)" -f `
				($buildSeconds + $firstFrame.firstFrameSeconds), $buildSeconds, $firstFrame.firstFrameSeconds, $firstFrame.editorStartSeconds)
			$meta.windowDrawn = [ordered]@{ buildSeconds = [math]::Round($buildSeconds, 1); runToFirstFrameSeconds = $firstFrame.firstFrameSeconds
				runBeforeEditorSeconds = $firstFrame.editorStartSeconds; appFirstFrameMs = $firstFrame.firstFrameAppMs
				totalSeconds = [math]::Round($buildSeconds + $firstFrame.firstFrameSeconds, 1) }
		} else { Log 'window drawn: no first frame was reported'; $meta.windowDrawn = 'no first frame' }
	} else { Log 'window drawn: measure.ps1 wrote no first-frame.json'; $meta.windowDrawn = 'not measured' }
	$meta | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 (Join-Path $Out 'meta.json')
}

# --- Build-tree facts. ------------------------------------------------------------------------------------------------
$ccache = Join-Path $haxeon '.tools\ccache\ccache.exe'
if (Test-Path $ccache) {
	(Invoke-BuildReportGuarded -Exe $ccache -ArgLine '--print-stats' -TimeoutSeconds 60 -Capture) | Set-Content -Encoding utf8 (Join-Path $Out 'ccache-stats.txt')
}
$trees = Join-Path $Out 'trees'
foreach ($file in Get-ChildItem $root -Recurse -File -Force -Include '.ninja_log', 'build.ninja', 'CMakeCache.txt', 'CMakeConfigureLog.yaml' -ErrorAction SilentlyContinue |
		Where-Object { $_.FullName -notmatch '\\(\.git|node_modules)\\' }) {
	$relative = $file.FullName.Substring($root.Length + 1)
	$target = Join-Path $trees $relative
	New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
	Copy-Item $file.FullName $target
}
Copy-Item -Recurse (Join-Path $caches 'compiler') (Join-Path $Out 'compiler-session') -ErrorAction SilentlyContinue
Log "build-tree files copied to $trees"

if (-not $SkipAnalysis) {
	& $python -I (Join-Path $here 'e2e_analyze.py') $Out
}
Log "run folder: $Out"
exit $code
