<#
.SYNOPSIS
Measures the editor in one checkout: launches it with the profiler, drives it through scenario.py with real OS input,
stops it, waits for the trace, and writes metrics. Only one measurement runs at a time on this machine (a named mutex),
because the scenario moves the real mouse.

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/perf-harness/measure.ps1 -Name m19-workspaces -Drive m19_workspaces
(GUI check: output in runs/<Name>/result/results.json and screenshots; exit 0 when every check passed, 1 when one failed.)
pwsh -NoProfile -File docs/benchmarks/perf-harness/measure.ps1 -Name baseline
pwsh -NoProfile -File docs/benchmarks/perf-harness/measure.ps1 -Name first-frame -Root C:\src\exosuit -FirstFrame
(first frame: runs/<Name>/first-frame.json)
pwsh -NoProfile -File docs/benchmarks/perf-harness/measure.ps1 -Name longline -File graphical/src/app/ApplicationIcons.hx -Profile instrument

Output: docs/benchmarks/perf-harness/runs/<Name>/ (run.log, guard.txt, scenario.json, metrics.txt, metrics.json, and
trace.txt naming the .pftrace). Build the checkout first (scripts/build-windows.ps1); this does not wait on a build.
Exit status 0 when metrics were written; 125 when a crash or error dialog appeared; 124 on the deadline.
#>
param(
	[Parameter(Mandatory)][string]$Name,
	[ValidateSet('sampling', 'instrument')][string]$Profile = 'sampling',
	[string]$File = 'src/editor/TextBuffer.hx',
	[switch]$Live,
	[int]$DeadlineSeconds = 0,
	[int]$LockWaitMinutes = 7,
	# The checkout to measure; this script's own by default. Output still goes under this script's runs folder.
	[string]$Root = '',
	# Optional deterministic native fixture; capture its uniquely titled window without input.
	[string]$UiPreviewExecutable = '',
	[string[]]$UiPreviewArgs = @(),
	[string]$UiPreviewTitle = 'Exosuit UI exploration',
	# Drive the editor with a GUI scenario (gui_scenarios/<Drive>.py, gui_driver.py) instead of the profiler scenario:
	# over exohost's control plane (synthetic input, the app's ui.snapshot), isolated state and exohost; no trace or metrics.
	[string]$Drive = '',
	[int]$DriveSeconds = 100,
	# Time `python scripts/run.py` (what a user runs after building) to the window's first drawn frame; writes
	# first-frame.json (launch, editor process start, the app's startup marks) and stops the editor. No input, no profiler.
	[switch]$FirstFrame,
	# With -Drive: record the run with the profiler (sampling or instrument); the trace path goes to trace.txt.
	[ValidateSet('', 'sampling', 'instrument')][string]$DriveProfile = ''
)
$ErrorActionPreference = 'Stop'
# A whole capture takes at most 7 minutes. Instrumented runs build and export more slowly; after a clean build, build
# build-instrument before measuring, because building it from scratch does not fit.
if (-not $DeadlineSeconds) { $DeadlineSeconds = if ($Profile -eq 'instrument') { 420 } else { 300 } }
$editorLimit = if ($Profile -eq 'instrument') { 240 } else { 150 }
# A capture records at most two minutes of the editor, from its launch to its exit; the build before it does not count.
$editorSeconds = 120
Import-Module (Join-Path $PSScriptRoot 'guard.psm1') -Force
$root = if ($Root) { (Resolve-Path $Root).Path } else { (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path }
$out = Join-Path $PSScriptRoot "runs\$Name"
# A stopped run's manager or exohost can hold its files for a moment; retry before giving up.
for ($attempt = 0; (Test-Path $out) -and $attempt -lt 30; $attempt++) {
	try { Remove-Item -Recurse -Force $out -ErrorAction Stop } catch { Start-Sleep -Seconds 2 }
}
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force (Join-Path $out 'state') | Out-Null
function Note([string]$text) { $line = "[{0:HH:mm:ss}] {1}" -f (Get-Date), $text; Add-Content (Join-Path $out 'measure.log') $line; Write-Host $line }

$lock = [System.Threading.Mutex]::new($false, 'Global\exosuit-perf-gui')
Note "waiting for the screen lock (one GUI measurement at a time)"
try { $acquired = $lock.WaitOne([TimeSpan]::FromMinutes($LockWaitMinutes)) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
if (-not $acquired) { Note "screen lock not free after $LockWaitMinutes min"; exit 124 }
# A previous capture's exohost daemon (idle timeout 150 s) or editor of this checkout still running makes this run's
# exohost start fail; the lock is ours, so nothing of this checkout belongs to a running capture. Compiler workers stay.
# Instances that instances.py holds (isolated editors running side by side, of any checkout) are not leftovers: their
# editors, exohost daemons and everything those started stay (instances.py, REGISTRY).
function Get-ParallelInstanceProcesses {
	$keep = [System.Collections.Generic.HashSet[int]]::new()
	$folder = Join-Path ([IO.Path]::GetTempPath()) 'exosuit-par-instances'
	foreach ($file in @(Get-ChildItem $folder -Filter *.json -ErrorAction SilentlyContinue)) {
		try { $entry = Get-Content $file.FullName -Raw | ConvertFrom-Json } catch { continue }
		if (-not (Get-Process -Id $entry.keeper -ErrorAction SilentlyContinue)) { continue }
		foreach ($id in @($entry.pids)) { foreach ($p in (Get-ProcessTree ([int]$id))) { [void]$keep.Add($p) } }
	}
	return , $keep
}
$parallel = Get-ParallelInstanceProcesses
$rootPattern = [regex]::Escape(($root -replace '\\', '/')) + '/(exohost|graphical)/build[^/]*/host/main\.hl'
Get-CimInstance Win32_Process -Filter "Name='hl.exe'" | Where-Object {
	-not $parallel.Contains([int]$_.ProcessId) -and $_.CommandLine -and (($_.CommandLine -replace '\\', '/') -match $rootPattern) -and $_.CommandLine -notmatch 'compiler'
} | ForEach-Object { Note "stopping leftover hl.exe $($_.ProcessId)"; Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
$exit = 0
function Get-CpuLoad { [int]((Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 3).CounterSamples | Measure-Object CookedValue -Average).Average }
try {
	if ($UiPreviewExecutable) {
		Add-Type -AssemblyName System.Drawing
		Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PreviewWindowBounds {
    public delegate bool EnumProc(IntPtr hwnd, IntPtr param);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr param);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr window, System.Text.StringBuilder text, int max);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int X, Y; }
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
}
'@
		$preview = @{ handle = [IntPtr]::Zero; foundAt = 0.0; captured = $false; error = $null }
		$tickPreview = {
			param($process, $elapsed, $tree)
			if ($preview.handle -eq [IntPtr]::Zero) {
				# Owned native windows are not reported as Process.MainWindowHandle.
				$findWindow = [PreviewWindowBounds+EnumProc] {
					param($hwnd, $unused)
					[uint32]$ownerId = 0
					[void][PreviewWindowBounds]::GetWindowThreadProcessId($hwnd, [ref]$ownerId)
					$title = [System.Text.StringBuilder]::new(512)
					[void][PreviewWindowBounds]::GetWindowText($hwnd, $title, $title.Capacity)
					if ($tree -contains [int]$ownerId -and [PreviewWindowBounds]::IsWindowVisible($hwnd) -and $title.ToString() -eq $UiPreviewTitle) {
						$preview.handle = $hwnd; return $false
					}
					return $true
				}
				[void][PreviewWindowBounds]::EnumWindows($findWindow, [IntPtr]::Zero)
				if ($preview.handle -ne [IntPtr]::Zero) {
					$preview.foundAt = $elapsed
					if (-not [PreviewWindowBounds]::SetWindowPos($preview.handle, [IntPtr](-1), 0, 0, 0, 0, 0x53)) { $preview.error = 'Could not raise preview window' }
				}
				foreach ($id in $tree) {
					if ($preview.handle -ne [IntPtr]::Zero) { break }
					$p = Get-Process -Id $id -ErrorAction SilentlyContinue
					if ($p -and $p.MainWindowTitle -eq $UiPreviewTitle -and $p.MainWindowHandle -ne [IntPtr]::Zero) {
						$preview.handle = $p.MainWindowHandle; $preview.foundAt = $elapsed
						# Raise only this fixture, without focus or pointer movement, then let it repaint.
						if (-not [PreviewWindowBounds]::SetWindowPos($preview.handle, [IntPtr](-1), 0, 0, 0, 0, 0x53)) { $preview.error = 'Could not raise preview window' }
						break
					}
				}
			}
			if ($preview.handle -ne [IntPtr]::Zero -and -not $preview.captured -and $elapsed - $preview.foundAt -ge 3) {
				try {
				if ($preview.error) { throw $preview.error }
				$rect = [PreviewWindowBounds+Rect]::new()
				if (-not [PreviewWindowBounds]::GetClientRect($preview.handle, [ref]$rect)) { throw 'Could not get preview client bounds' }
				$origin = [PreviewWindowBounds+Point]::new()
				if (-not [PreviewWindowBounds]::ClientToScreen($preview.handle, [ref]$origin)) { throw 'Could not locate preview client' }
				$width = $rect.Right - $rect.Left; $height = $rect.Bottom - $rect.Top
				if ($width -le 0 -or $height -le 0) { throw 'Preview window has empty bounds' }
				$bitmap = [System.Drawing.Bitmap]::new($width, $height)
				$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
				try {
					$graphics.CopyFromScreen($origin.X, $origin.Y, 0, 0, $bitmap.Size)
					$bitmap.Save((Join-Path $out 'frame.png'), [System.Drawing.Imaging.ImageFormat]::Png)
				} finally { $graphics.Dispose(); $bitmap.Dispose() }
				$preview.captured = $true
				} catch { $preview.error = $_.Exception.Message }
				[void][PreviewWindowBounds]::PostMessage($preview.handle, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
			}
			return $null
		}
		$result = Invoke-Guarded -FilePath $UiPreviewExecutable -ArgumentList $UiPreviewArgs -WorkingDirectory $root -TimeoutSeconds 60 -LogPath (Join-Path $out 'run.log') -OnTick $tickPreview
		Format-GuardResult $result | Set-Content (Join-Path $out 'guard.txt')
		Note (Format-GuardResult $result)
		if ($result.ExitCode -ne 0) { exit $result.ExitCode }
		if (-not $preview.captured) { Note "preview screenshot failed: $($preview.error)"; exit 1 }
		Note "captured $(Join-Path $out 'frame.png')"
		exit 0
	}
	if ($FirstFrame) {
		# Time from `python scripts/run.py` (what a user types after building) to the window's first presented frame, with
		# the app's own startup marks (EXOSUIT_CONNECT_LOG prints each ConnectTimeline mark to stderr). No input, no
		# profiler; isolated state as for any run. The editor is stopped as soon as its first frame is reported.
		$env:PRAGTICAL_PORTABLE = Join-Path $out 'state'
		$env:EXOSUIT_AGENT_STATE_HOME = Join-Path $out 'agent-state'
		$env:EXOSUIT_SCRATCH_HOME = Join-Path $out 'scratch'
		$env:EXOSUIT_EXOHOST_HOME = Join-Path $out 'exohost-home'
		$env:EXOSUIT_EXOHOST_SCAN = '0'
		$env:EXOSUIT_EXOHOST_TRAY = '0'
		$env:EXOSUIT_EXOHOST_LAUNCHER = Join-Path $root 'exohost\build\host\main.hl'
		$env:EXOSUIT_CONNECT_LOG = '1'
		$log = Join-Path $out 'run.log'
		$appPattern = [regex]::Escape(($root -replace '\\', '/')) + '/graphical/build[^/]*/host/'
		$ff = [ordered]@{ launched = (Get-Date).ToUniversalTime().ToString('o'); editorPid = $null; editorCreated = $null; editorCreatedAt = $null
			editorSeenSeconds = $null; firstFrameSeenSeconds = $null; firstFrameAppMs = $null; marks = @() }
		$launchedAt = Get-Date
		$tickFirst = {
			param($process, $elapsed, $tree)
			# A plain run's app writes the marks to standard error; under --live haxeon forwards them to standard output.
			$err = "$(Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue)`n$(Get-Content $log -Raw -ErrorAction SilentlyContinue)"
			# From the launch, read after the log: the guard's own elapsed starts after Start-Process and is taken before its
			# dialog scan, so it can be earlier than the frame it reports.
			$seen = ((Get-Date) - $launchedAt).TotalSeconds
			$drawn = $err -and $err -match 'connect (\d+)ms first-frame'
			$drawnMs = if ($drawn) { [int]$Matches[1] } else { $null }
			# Looked for after reading the log, so an editor that started and drew within one tick is still found.
			if (-not $ff.editorPid) {
				$editor = Get-CimInstance Win32_Process -Filter "Name='hl.exe'" |
					Where-Object { $tree.Contains([int]$_.ProcessId) -and ($_.CommandLine -replace '\\', '/') -match $appPattern -and $_.CommandLine -notmatch 'haxeon[\\/]compiler|--output|--launch-plan' } |
					Select-Object -First 1
				if ($editor) {
					$ff.editorPid = [int]$editor.ProcessId
					$ff.editorCreatedAt = $editor.CreationDate
					$ff.editorCreated = $editor.CreationDate.ToUniversalTime().ToString('o')
					$ff.editorSeenSeconds = [math]::Round($seen, 2)
					Note "editor started: pid $($ff.editorPid) after $([math]::Round(($editor.CreationDate - $launchedAt).TotalSeconds, 2)) s"
				}
			}
			if ($drawn) {
				$ff.firstFrameAppMs = $drawnMs
				$ff.firstFrameSeenSeconds = [math]::Round($seen, 2)
				if ($ff.editorPid) { Stop-Process -Id $ff.editorPid -Force -ErrorAction SilentlyContinue }
				return 'first frame drawn'
			}
			if ($elapsed -gt $editorSeconds) { return "no first frame after $editorSeconds s" }
			return $null
		}
		$result = Invoke-Guarded -FilePath python -ArgumentList (@('scripts/run.py') + $(if ($Live) { @('--live') } else { @() })) -WorkingDirectory $root -TimeoutSeconds $DeadlineSeconds -LogPath $log -OnTick $tickFirst
		Format-GuardResult $result | Set-Content (Join-Path $out 'guard.txt')
		Note (Format-GuardResult $result)
		$err = @(Get-Content "$log.err" -ErrorAction SilentlyContinue) + @(Get-Content $log -ErrorAction SilentlyContinue)
		$ff.marks = @($err | ForEach-Object { if ($_ -match '^connect (\d+)ms (\S+)') { [ordered]@{ ms = [int]$Matches[1]; event = $Matches[2] } } })
		if ($ff.editorCreatedAt -and $null -ne $ff.firstFrameAppMs) {
			# The app's marks count from its main class's static init, after the VM loaded and JIT-compiled the program: the
			# frame is seen at most one guard tick (0.5 s) after it was drawn, and at least app ms after the process began.
			$ff.editorStartSeconds = [math]::Round(($ff.editorCreatedAt - $launchedAt).TotalSeconds, 3)
			$ff.firstFrameSeconds = [math]::Round($ff.firstFrameSeenSeconds, 2)
			$ff.vmLoadUpperSeconds = [math]::Round($ff.firstFrameSeenSeconds - $ff.editorStartSeconds - $ff.firstFrameAppMs / 1000, 2)
			Note "first frame seen $($ff.firstFrameSeconds) s after launch: run.py before the editor $($ff.editorStartSeconds) s, VM load + JIT <= $($ff.vmLoadUpperSeconds) s, app $($ff.firstFrameAppMs) ms"
		}
		# The app prints when its marks' clock began (ConnectTimeline, connect-epoch): before that the VM loaded and JIT-compiled
		# the program. With it the first frame is timed exactly instead of to the guard's tick.
		$epoch = @($err | ForEach-Object { if ($_ -match '^connect-epoch (\d+)') { [long]$Matches[1] } }) | Select-Object -First 1
		if ($epoch -and $ff.editorCreatedAt -and $null -ne $ff.firstFrameAppMs) {
			$began = [DateTimeOffset]::FromUnixTimeMilliseconds($epoch).LocalDateTime
			$ff.vmLoadSeconds = [math]::Round(($began - $ff.editorCreatedAt).TotalSeconds, 3)
			$ff.firstFrameSeconds = [math]::Round(($began - $launchedAt).TotalSeconds + $ff.firstFrameAppMs / 1000, 3)
			Note "exact: VM load + JIT $($ff.vmLoadSeconds) s, first frame $($ff.firstFrameSeconds) s after launch"
		}
		$ff.Remove('editorCreatedAt')
		$ff.exitCode = $result.ExitCode
		$ff | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 (Join-Path $out 'first-frame.json')
		exit $(if ($null -ne $ff.firstFrameAppMs) { 0 } elseif ($result.ExitCode -in 124, 125) { $result.ExitCode } else { 1 })
	}
	if ($Drive) {
		$driveScript = Join-Path $PSScriptRoot "gui_scenarios\$Drive.py"
		if (-not (Test-Path $driveScript)) { Note "no scenario $driveScript"; exit 2 }
		$fx = Invoke-Guarded -FilePath python -ArgumentList @('-I', (Join-Path $PSScriptRoot 'gui_fixture.py'), '--root', $root, '--out', $out, '--scenario', $Drive) `
			-WorkingDirectory $root -TimeoutSeconds 120 -LogPath (Join-Path $out 'fixture.log')
		if ($fx.ExitCode -ne 0) { Note "fixture failed: $(Format-GuardResult $fx)"; exit 1 }
		$cfg = Get-Content (Join-Path $out 'ENV.json') -Raw | ConvertFrom-Json
		foreach ($p in $cfg.env.PSObject.Properties) { Set-Item -Path "env:$($p.Name)" -Value $p.Value }
		Note "driving $root with $Drive (isolated state under $out)"
		# -DriveProfile records the driven run with the profiler: the scenario quits the app, run.py exports the trace.
		$runArgs = @('scripts/run.py') + $(if ($Live) { @('--live') } else { @() }) + $(if ($DriveProfile) { @("--profile=$DriveProfile") } else { @() }) + @($cfg.appArgs) + @($cfg.open)
		$log = Join-Path $out 'run.log'
		$state = @{ editor = $null; editorAt = 0; scenario = $null; stopped = $false; finishedAt = 0 }
		$appPattern = [regex]::Escape(($root -replace '\\', '/')) + '/graphical/build[^/]*/host/'
		$tickDrive = {
			param($process, $elapsed, $tree)
			if (-not $state.editor) {
				$state.editor = Get-CimInstance Win32_Process -Filter "Name='hl.exe'" |
					Where-Object { $tree.Contains([int]$_.ProcessId) -and ($_.CommandLine -replace '\\', '/') -match $appPattern -and $_.CommandLine -notmatch 'haxeon[\\/]compiler|--output|--launch-plan' } |
					Select-Object -First 1
				if ($state.editor) {
					$state.editorAt = $elapsed
					Note "editor started: pid $($state.editor.ProcessId) after $([int]$elapsed) s"
					$state.scenario = Start-Process python -ArgumentList @('-I', $driveScript, '--pid', $state.editor.ProcessId,
						'--out', (Join-Path $out 'result'), '--deadline', $DriveSeconds, '--wait-window', '60') `
						-RedirectStandardOutput (Join-Path $out 'scenario.log') -RedirectStandardError (Join-Path $out 'scenario.err') -PassThru -WindowStyle Hidden
				}
			}
			if (-not $state.editor -and $elapsed -gt $editorLimit) { return "no editor process recognized after $editorLimit s" }
			# Once the scenario quit the editor, only the profiler's export runs: it has its own limit below.
			if ($state.editor -and -not $state.stopped -and -not $state.finishedAt -and $elapsed - $state.editorAt -gt $editorSeconds) { return "the editor ran over $editorSeconds s" }
			if ($DriveProfile -and $state.scenario -and $state.scenario.HasExited) {
				# The profiler exports after the app exits: wait for its trace (at most 150 s) before stopping anything.
				if (-not $state.finishedAt) { $state.finishedAt = $elapsed; Note "scenario finished (exit $($state.scenario.ExitCode)); waiting for the trace" }
				$text = (Get-Content $log -Raw -ErrorAction SilentlyContinue) + (Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue)
				if ($text -match 'profile written to|Perfetto trace:') { $state.stopped = $true; return 'trace written' }
				if ($elapsed - $state.finishedAt -lt 150) { return $null }
			}
			if ($state.scenario -and -not $state.stopped -and $state.scenario.HasExited) {
				Note "scenario finished (exit $($state.scenario.ExitCode)); stopping the editor"
				Stop-Process -Id $state.editor.ProcessId -Force -ErrorAction SilentlyContinue
				$state.stopped = $true
				return 'scenario done'
			}
			return $null
		}
		$result = Invoke-Guarded -FilePath python -ArgumentList $runArgs -WorkingDirectory $root -TimeoutSeconds $DeadlineSeconds -LogPath $log -OnTick $tickDrive
		Format-GuardResult $result | Set-Content (Join-Path $out 'guard.txt')
		Note (Format-GuardResult $result)
		# A scenario may end the editor itself (exosuitctl quit) and still have checks to record: it gets 20 s to finish.
		if ($state.scenario -and -not $state.scenario.HasExited -and $result.ExitCode -notin 124, 125) { [void]$state.scenario.WaitForExit(20000) }
		if ($state.scenario -and -not $state.scenario.HasExited) { Stop-Process -Id $state.scenario.Id -Force -ErrorAction SilentlyContinue }
		if ($state.scenario) { Get-Content (Join-Path $out 'scenario.log') -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ } }
		if ($result.ExitCode -in 124, 125) { Note "run ended by the guard (exit $($result.ExitCode))" }
		if ($DriveProfile) {
			$text = (Get-Content $log -Raw -ErrorAction SilentlyContinue) + (Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue)
			if ($text -match '(?:profile written to|Perfetto trace:) (\S+\.pftrace)') { $Matches[1] | Set-Content (Join-Path $out 'trace.txt'); Note "trace $($Matches[1])" }
			else { Note 'no trace was written' }
		}
		$code = if ($state.scenario -and $state.scenario.HasExited) { $state.scenario.ExitCode } else { 3 }
		Note "scenario exit $code"
		exit $code
	}
	# Parallel builds skew a capture; wait (bounded) for the machine to be quiet, and record the load either way.
	$quietDeadline = (Get-Date).AddMinutes(10)
	while (($load = Get-CpuLoad) -ge 30 -and (Get-Date) -lt $quietDeadline) { Note "CPU at $load%; waiting for a quiet machine"; Start-Sleep -Seconds 10 }
	Note "CPU at $load% before launch"
	"cpu_before_launch=$load" | Set-Content (Join-Path $out 'cpu.txt')
	Note "measuring $root ($Profile$(if ($Live) { ', live' }), file $File)"
	# All state of the run is its own (as gui_fixture.py sets it for -Drive): the editor's, the workspace services' and
	# exohost's, so the editor neither reaches the user's exohost nor writes under %LOCALAPPDATA%\Exosuit.
	$env:PRAGTICAL_PORTABLE = Join-Path $out 'state'
	$env:EXOSUIT_AGENT_STATE_HOME = Join-Path $out 'agent-state'
	$env:EXOSUIT_SCRATCH_HOME = Join-Path $out 'scratch'
	$env:EXOSUIT_EXOHOST_HOME = Join-Path $out 'exohost-home'
	$env:EXOSUIT_EXOHOST_SCAN = '0'
	$env:EXOSUIT_EXOHOST_TRAY = '0'
	$env:EXOSUIT_EXOHOST_LAUNCHER = Join-Path $root 'exohost\build\host\main.hl'
	$runArgs = @('scripts/run.py')
	if ($Live) { $runArgs += '--live' }
	$runArgs += @("--profile=$Profile", $root, (Join-Path $root $File))
	$scenarioJson = Join-Path $out 'scenario.json'
	$log = Join-Path $out 'run.log'
	$state = @{ editor = $null; editorAt = 0; scenario = $null; stopped = $false; quietSince = 0; lastLength = -1 }
	# hl.exe gets paths with forward slashes; compare with both kinds of separator made alike.
	# Instrumented runs use graphical/build-instrument.
	$appPattern = [regex]::Escape(($root -replace '\\', '/')) + '/graphical/build[^/]*/host/'
	$tick = {
		param($process, $elapsed, $tree)
		if (-not $state.editor) {
			$state.editor = Get-CimInstance Win32_Process -Filter "Name='hl.exe'" |
				Where-Object { $tree.Contains([int]$_.ProcessId) -and ($_.CommandLine -replace '\\', '/') -match $appPattern -and $_.CommandLine -notmatch 'haxeon[\\/]compiler|--output|--launch-plan' } |
				Select-Object -First 1
			if ($state.editor) {
				$state.editorAt = $elapsed
				Note "editor started: pid $($state.editor.ProcessId) after $([int]$elapsed) s"
				$state.scenario = Start-Process python -ArgumentList @('-I', (Join-Path $PSScriptRoot 'scenario.py'), $scenarioJson, '--wait-window', '120') `
					-RedirectStandardOutput (Join-Path $out 'scenario.log') -RedirectStandardError (Join-Path $out 'scenario.err') -PassThru -WindowStyle Hidden
			}
		}
		if (-not $state.editor -and $elapsed -gt $editorLimit) { return "no editor process recognized after $editorLimit s (build failed, or the editor runs from an unexpected path)" }
		if ($state.editor -and -not $state.stopped -and $elapsed - $state.editorAt -gt $editorSeconds) { return "the editor ran over $editorSeconds s" }
		if ($state.scenario -and -not $state.stopped -and $state.scenario.HasExited) {
			Note "scenario finished (exit $($state.scenario.ExitCode)); stopping the editor so the profiler exports"
			Stop-Process -Id $state.editor.ProcessId -Force -ErrorAction SilentlyContinue
			$state.stopped = $true
		}
		$text = (Get-Content $log -Raw -ErrorAction SilentlyContinue) + (Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue)
		if ($text -match 'profile written to|Perfetto trace:') {
			# Watch and live modes keep waiting for edits after the app exits.
			if ($text.Length -ne $state.lastLength) { $state.lastLength = $text.Length; $state.quietSince = $elapsed }
			elseif ($elapsed - $state.quietSince -ge 8) { return 'trace written' }
		}
		return $null
	}
	$result = Invoke-Guarded -FilePath python -ArgumentList $runArgs -WorkingDirectory $root -TimeoutSeconds $DeadlineSeconds -LogPath $log -OnTick $tick
	Format-GuardResult $result | Set-Content (Join-Path $out 'guard.txt')
	Note (Format-GuardResult $result)
	if ($state.scenario -and -not $state.scenario.HasExited) { Stop-Process -Id $state.scenario.Id -Force -ErrorAction SilentlyContinue }
	if ($result.ExitCode -in 124, 125) { $exit = $result.ExitCode }
} finally {
	# Compile servers and workspace agents of this checkout outlive the run; leave other checkouts' processes alone.
	if (-not $UiPreviewExecutable) {
		$parallel = Get-ParallelInstanceProcesses
		Get-CimInstance Win32_Process -Filter "Name='hl.exe'" | Where-Object { -not $parallel.Contains([int]$_.ProcessId) -and $_.CommandLine -and ($_.CommandLine -replace '\\', '/').Contains(($root -replace '\\', '/')) } |
			ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
	}
	$lock.ReleaseMutex()
	$lock.Dispose()
}
$text = (Get-Content (Join-Path $out 'run.log') -Raw -ErrorAction SilentlyContinue)
# Normal runs print "Perfetto trace: <path>", live runs "profile written to <path>".
$trace = if ($text -match '(?:profile written to|Perfetto trace:) (\S+\.pftrace)') { $Matches[1] } else { $null }
if (-not $trace) { Note 'no trace was written; see run.log and run.log.err'; exit $(if ($exit) { $exit } else { 1 }) }
$trace | Set-Content (Join-Path $out 'trace.txt')
$metricArgs = @('-I', (Join-Path $PSScriptRoot 'metrics.py'), $trace, '--json', (Join-Path $out 'metrics.json'))
if (Test-Path $scenarioJson) { $metricArgs += @('--scenario', $scenarioJson) }
$m = Invoke-Guarded -FilePath python -ArgumentList $metricArgs -WorkingDirectory $root -TimeoutSeconds 300 -LogPath (Join-Path $out 'metrics.txt')
Get-Content (Join-Path $out 'metrics.txt')
Note "metrics: $(Format-GuardResult $m)"
exit $(if ($exit) { $exit } elseif ($m.ExitCode -ne 0) { $m.ExitCode } else { 0 })
