<#
.SYNOPSIS
Builds Exosuit on Windows with the Visual Studio 2026 toolchain.

.DESCRIPTION
Loads the x64 environment of the newest Visual Studio 2026 (18.x) install for the bootstrap, puts
its bundled CMake first on PATH, and pins the default CMake generator to Visual Studio 2026.
Then it runs the Haxeon toolchain bootstrap (pinned Haxe, ccache), which also builds Haxeon's
native preset (the HashLink VM with the Haxeon runtime and libffi in it, haxeon.exe and haxeon-cli.hl,
in haxeon/out/sdk/bin), and builds the agent, exohost and the graphical app.

Only the bootstrap runs in that environment. The apps build in the environment this script
started with, as scripts/run.py does from the same shell: Haxeon loads the newest Visual Studio's
environment itself, and its native packages build with Ninja through ccache (NativeCMakeProvider).
The environment is part of every native action's fingerprint (PATH, INCLUDE, LIB), so apps built
inside this script's Visual Studio environment were all rebuilt by the first scripts/run.py
(50 s on a fresh clone, 2026-12-06), before the window opened.

.PARAMETER Clean
Removes every ignored build directory in Exosuit, plus Haxeon's out/ and .tools/,
before building. Benchmark run data is kept. Required after switching toolchains,
because CMake refuses to reuse a build directory made by another generator.

.PARAMETER SkipBootstrap
Skips the Haxeon toolchain bootstrap and the native preset, and only builds the app.

.EXAMPLE
scripts/build-windows.ps1 -Clean
#>
param(
    [switch]$Clean,
    [switch]$SkipBootstrap
)

$ErrorActionPreference = "Stop"
# Remaining arguments go to scripts/build.py.
$BuildArguments = $args

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$HaxeonDir = Join-Path $RootDir "haxeon"

function Enter-VisualStudio2026 {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) {
        throw "vswhere.exe not found; install Visual Studio 2026 with the C++ desktop workload"
    }
    $install = & $vswhere -latest -version "[18.0,19.0)" -products * `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $install) {
        throw "Visual Studio 2026 with the MSVC x64 tools is not installed"
    }

    # vcvars64.bat only changes its own cmd process, so copy the environment it leaves.
    $vcvars = Join-Path $install "VC\Auxiliary\Build\vcvars64.bat"
    $environment = cmd /c "`"$vcvars`" >nul 2>&1 && set"
    if ($LASTEXITCODE -ne 0) { throw "$vcvars failed" }
    foreach ($line in $environment) {
        $separator = $line.IndexOf("=")
        if ($separator -gt 0) {
            [Environment]::SetEnvironmentVariable($line.Substring(0, $separator), $line.Substring($separator + 1))
        }
    }

    $cmakeDir = Join-Path $install "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
    $env:PATH = "$cmakeDir;$env:PATH"
    # Only builds that pick no generator use this, such as the apps' native packages with
    # HAXEON_CMAKE_GENERATOR=default; Haxeon's presets and native packages pick Ninja.
    # CMAKE_GENERATOR_INSTANCE is left unset because it breaks those Ninja configures.
    $env:CMAKE_GENERATOR = "Visual Studio 18 2026"

    Write-Host "Visual Studio $env:VSCMD_VER at $install"
    Write-Host "MSVC $env:VCToolsVersion, $((cmake --version | Select-Object -First 1))"
}

function Remove-BuildOutputs {
    $targets = @(
        git -C $RootDir clean -ndX |
            ForEach-Object { $_ -replace "^Would remove ", "" } |
            Where-Object { $_ -match "(^|/)(build[^/]*|__pycache__|\.ruff_cache)/$" } |
            ForEach-Object { Join-Path $RootDir $_ }
    ) + @((Join-Path $HaxeonDir "out"), (Join-Path $HaxeonDir ".tools"))
    foreach ($target in $targets) {
        if (Test-Path $target) {
            Write-Host "Removing $target"
            Remove-Item -Recurse -Force $target
        }
    }
}

function Invoke-Step([string]$Name, [scriptblock]$Command) {
    Write-Host "== $Name"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$Name failed with exit code $LASTEXITCODE" }
    Write-Host "== $Name done in $([int]$timer.Elapsed.TotalSeconds) s"
}

# The environment this script started with, which the app build gets back (see the description).
$StartEnvironment = @{}
foreach ($item in Get-ChildItem Env:) { $StartEnvironment[$item.Name] = $item.Value }
function Restore-StartEnvironment {
    foreach ($item in @(Get-ChildItem Env:)) {
        if (-not $StartEnvironment.ContainsKey($item.Name)) { Remove-Item "Env:$($item.Name)" }
    }
    foreach ($name in $StartEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $StartEnvironment[$name]) }
}

if ($Clean) {
    Remove-BuildOutputs
}
# The app builds' CLIs and scripts/run.py load the MSVC environment from this one (scripts/haxeon_cli.py keeps it): it is
# loaded beside the bootstrap, which leaves the processor mostly idle while it compiles the Haxeon CLI and worker.
$PrepareMsvc = $null
if ($IsWindows -or $env:OS -eq "Windows_NT") {
    $PrepareMsvc = Start-Process -FilePath python -NoNewWindow -PassThru `
        -ArgumentList "`"$(Join-Path $RootDir "scripts/haxeon_cli.py")`" --prepare-msvc-environment"
}
if (-not $SkipBootstrap) {
    Enter-VisualStudio2026
    # It configures and builds the windows-msvc preset's haxeon-native too, so nothing here runs the preset again.
    Invoke-Step "Haxeon toolchain bootstrap" { cmake -P (Join-Path $HaxeonDir "cmake/Bootstrap.cmake") }
    Restore-StartEnvironment
}
if ($PrepareMsvc) { $PrepareMsvc.WaitForExit() }
Invoke-Step "Exosuit build" { python (Join-Path $RootDir "scripts/build.py") @BuildArguments }
