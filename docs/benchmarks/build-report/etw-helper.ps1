<#
.SYNOPSIS
Starts and stops a kernel ETW trace (xperf) when a non-elevated build-report run asks for one.

.DESCRIPTION
Run this once in an elevated PowerShell 7 window. It watches a queue folder for request files written by
cold-e2e.ps1 (or by hand):

  <Queue>\<name>.start   start a kernel trace named <name>      -> <Queue>\<name>.started or <name>.failed
  <Queue>\<name>.stop    stop and merge it into <Queue>\<name>\trace.etl -> <Queue>\<name>.stopped or .failed
  <Queue>\quit           stop any running trace and exit

<name> must match [A-Za-z0-9._-]+. The trace file always lands inside the queue folder; a request cannot name
another path. A trace that runs longer than -MaxTraceMinutes is stopped on its own, and the helper exits after
-IdleHours without a request.

The kernel flags record exact process and thread lifetimes, every context switch and what readied each thread
(lock and I/O waits), disk and file I/O with file names, hard faults, image loads and 1 ms CPU samples with stacks.

.EXAMPLE
# In an elevated pwsh:
pwsh -NoProfile -File docs\benchmarks\build-report\etw-helper.ps1
#>
param(
	[string]$Queue = (Join-Path ([IO.Path]::GetTempPath()) 'exosuit-build-reports\etw'),
	[int]$MaxTraceMinutes = 45,
	[double]$IdleHours = 6
)
$ErrorActionPreference = 'Stop'
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
	throw 'etw-helper.ps1 must run elevated (kernel tracing needs administrator rights)'
}
$xperf = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Windows Performance Toolkit\xperf.exe'
if (-not (Test-Path $xperf)) { throw "xperf not found at $xperf (install the Windows Performance Toolkit)" }
New-Item -ItemType Directory -Force $Queue | Out-Null
$Queue = (Resolve-Path $Queue).Path
# File I/O completions (FILE_IO) and CPU-sample stacks multiply the trace's size (a 13 s idle probe: 263 MB, 950k
# stack frames, 560k FileIoOpEnd). They are opt-in: a .start file may hold the words "stacks" and/or "fileio-complete".
$kernelFlags = 'PROC_THREAD+LOADER+CSWITCH+DISPATCHER+DISK_IO+DISK_IO_INIT+HARD_FAULTS+FILENAME+FILE_IO_INIT+PROFILE'
$active = $null   # @{ name; started; raw }

function Write-Status([string]$Text) { Write-Host "$(Get-Date -Format 'HH:mm:ss') $Text" }

function Stop-Trace([string]$Reason) {
	if (-not $script:active) { return }
	$name = $script:active.name
	$folder = Join-Path $Queue $name
	$final = Join-Path $folder 'trace.etl'
	Write-Status "stopping $name ($Reason)"
	$output = & $xperf -stop -d $final 2>&1 | Out-String
	$code = $LASTEXITCODE
	$output | Set-Content -Encoding utf8 (Join-Path $folder 'xperf-stop.log')
	Remove-Item $script:active.raw -ErrorAction SilentlyContinue
	if ($code -eq 0 -and (Test-Path $final)) {
		"$final`n$Reason" | Set-Content -Encoding utf8 (Join-Path $Queue "$name.stopped")
		Write-Status "stopped $name -> $final ($([math]::Round((Get-Item $final).Length / 1MB)) MB)"
	} else {
		"xperf -stop exit $code`n$output" | Set-Content -Encoding utf8 (Join-Path $Queue "$name.failed")
		Write-Status "stop of $name failed (exit $code)"
	}
	$script:active = $null
}

Write-Status "watching $Queue (Ctrl+C or a 'quit' file to end)"
$lastRequest = Get-Date
try {
	while ($true) {
		if (Test-Path (Join-Path $Queue 'quit')) {
			Remove-Item (Join-Path $Queue 'quit')
			Stop-Trace 'quit requested'
			break
		}
		if ($active -and ((Get-Date) - $active.started).TotalMinutes -gt $MaxTraceMinutes) {
			Stop-Trace "ran past $MaxTraceMinutes minutes"
		}
		if (-not $active -and ((Get-Date) - $lastRequest).TotalHours -gt $IdleHours) {
			Write-Status "no request for $IdleHours h; exiting"
			break
		}
		foreach ($request in @(Get-ChildItem $Queue -File -Filter '*.start') + @(Get-ChildItem $Queue -File -Filter '*.stop')) {
			$lastRequest = Get-Date
			$name = $request.BaseName
			$kind = $request.Extension
			$options = @((Get-Content -Raw $request.FullName -ErrorAction SilentlyContinue) -split '\s+' | Where-Object { $_ })
			Remove-Item $request.FullName
			if ($name -notmatch '^[A-Za-z0-9._-]+$') { Write-Status "ignored request with bad name '$name'"; continue }
			if ($kind -eq '.start') {
				if ($active) {
					"a trace is already running: $($active.name)" | Set-Content -Encoding utf8 (Join-Path $Queue "$name.failed")
					continue
				}
				$folder = Join-Path $Queue $name
				New-Item -ItemType Directory -Force $folder | Out-Null
				$raw = Join-Path $folder 'kernel.raw.etl'
				$flags = $kernelFlags
				if ($options -contains 'fileio-complete') { $flags += '+FILE_IO' }
				$arguments = @('-on', $flags)
				if ($options -contains 'stacks') { $arguments += @('-stackwalk', 'Profile') }
				$arguments += @('-BufferSize', '1024', '-MinBuffers', '256', '-MaxBuffers', '2048', '-f', $raw)
				Write-Status "starting $name ($flags$(if ($options -contains 'stacks') { ', stacks' }))"
				$output = & $xperf @arguments 2>&1 | Out-String
				$code = $LASTEXITCODE
				$output | Set-Content -Encoding utf8 (Join-Path $folder 'xperf-start.log')
				if ($code -eq 0) {
					$active = @{ name = $name; started = Get-Date; raw = $raw }
					(Get-Date).ToUniversalTime().ToString('o') | Set-Content -Encoding utf8 (Join-Path $Queue "$name.started")
					Write-Status "started $name"
				} else {
					"xperf -on exit $code`n$output" | Set-Content -Encoding utf8 (Join-Path $Queue "$name.failed")
					Write-Status "start of $name failed (exit $code): $output"
				}
			} elseif ($kind -eq '.stop') {
				if (-not $active -or $active.name -ne $name) {
					"no running trace named $name" | Set-Content -Encoding utf8 (Join-Path $Queue "$name.failed")
					continue
				}
				Stop-Trace 'stop requested'
			}
		}
		Start-Sleep -Milliseconds 250
	}
} finally {
	Stop-Trace 'helper exiting'
	Write-Status 'helper exited'
}
