<#
.SYNOPSIS
Runs gui_scenarios/render_cost.py through measure.ps1 -Drive with an ETW session on DXGI around it (its Present calls,
on the QueryPerformanceCounter clock), then writes the per-stage report (render_cost_report.py).

.EXAMPLE
pwsh -NoProfile -File docs/benchmarks/perf-harness/render_cost.ps1 -Name rc-main-1 [-Root <checkout>]

Output: runs/<Name>/ as measure.ps1 -Drive writes it, plus dxgi.etl/dxgi.csv and report.txt/report.json. A user-mode
ETW session needs Administrators or Performance Log Users; without either the run goes on without presents.
#>
param(
	[Parameter(Mandatory)][string]$Name,
	[string]$Root = '',
	[int]$DriveSeconds = 110,
	# sampling or instrument: also record the run with the profiler (measure.ps1 -DriveProfile); trace path in trace.txt.
	[string]$ProfileMode = '',
	# How long to wait for the machine-wide screen lock (other measurements queue on it).
	[int]$LockWaitMinutes = 40
)
$ErrorActionPreference = 'Stop'
$out = Join-Path $PSScriptRoot "runs\$Name"
$etl = Join-Path ([IO.Path]::GetTempPath()) "render-cost-$Name.etl"
$session = "render-cost-$PID"
Remove-Item $etl -ErrorAction SilentlyContinue
# DXGI's provider: Present start/stop per swapchain; tracerpt writes its stamps as FILETIME (wall clock).
logman start $session -p 'Microsoft-Windows-DXGI' 0xFFFFFFFF 5 -o $etl -ets | Out-Null
$traced = $LASTEXITCODE -eq 0
if (-not $traced) { Write-Host "no ETW session (logman exit $LASTEXITCODE): presents are not counted" }
try {
	$measureArgs = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'measure.ps1'), '-Name', $Name, '-Drive', 'render_cost', '-DriveSeconds', $DriveSeconds, '-LockWaitMinutes', $LockWaitMinutes)
	if ($Root) { $measureArgs += @('-Root', $Root) }
	if ($ProfileMode) { $measureArgs += @('-DriveProfile', $ProfileMode, '-DeadlineSeconds', 480) }
	& pwsh @measureArgs
	$code = $LASTEXITCODE
} finally {
	if ($traced) { logman stop $session -ets | Out-Null }
}
if ($traced -and (Test-Path $etl)) {
	Move-Item $etl (Join-Path $out 'dxgi.etl') -Force
	tracerpt (Join-Path $out 'dxgi.etl') -o (Join-Path $out 'dxgi.csv') -of CSV -y | Out-Null
}
python -I (Join-Path $PSScriptRoot 'render_cost_report.py') $out --json (Join-Path $out 'report.json') | Tee-Object (Join-Path $out 'report.txt')
exit $code
