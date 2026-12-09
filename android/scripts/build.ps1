<#
Builds the Android app: the Haxe module (ExosuitApp on NativeKit), the native libraries for each ABI, and the APK/AAB.

  pwsh -NoProfile -File android/scripts/build.ps1 [-Abi x86_64,arm64-v8a] [-BuildType Debug|Release] [-Format Apk|Aab] [-SkipHaxe] [-SkipNative] [-SkipApk]

Output:
  Debug APK:   android/app/build/outputs/apk/debug/app-debug.apk
  Release APK: android/app/build/outputs/apk/release/app-release.apk (or app-release-unsigned.apk)
  Release AAB: android/app/build/outputs/bundle/release/app-release.aab
Needs the toolchain from scripts/bootstrap.ps1 and a built haxeon (the VM and haxeon-cli.hl in the directory `python scripts/haxeon_paths.py` prints).
#>
param(
    [ValidateSet('x86_64', 'arm64-v8a')][string[]]$Abi = @('x86_64', 'arm64-v8a'),
    [ValidateSet('Debug', 'Release')][string]$BuildType = 'Debug',
    [ValidateSet('Apk', 'Aab')][string]$Format = 'Apk',
    [switch]$SkipHaxe,
    [switch]$SkipNative,
    [switch]$SkipApk
)
. (Join-Path $PSScriptRoot 'env.ps1')
. (Join-Path $PSScriptRoot 'haxe-lib.ps1')
Assert-Toolchain

if ($BuildType -eq 'Release' -and -not $PSBoundParameters.ContainsKey('Abi')) {
    $Abi = @('arm64-v8a')
}
$isRelease = $BuildType -eq 'Release'
$stage = Join-Path $BuildRoot 'stage'
$assets = Join-Path $stage 'assets'

function Build-HaxeModule {
    $out = Join-Path $BuildRoot 'haxe'
    # Keep the output: the resident compiler's incremental state and the project file stay valid, so a rebuild retypes only edits.
    Invoke-HaxeCompile $out $assets -Release:$isRelease
    New-Item -ItemType Directory -Force (Join-Path $assets 'fonts') | Out-Null
    foreach ($font in 'IBMPlexSans-Regular.ttf', 'IBMPlexMono-Regular.ttf') {
        Copy-Item (Join-Path $HaxeonRoot "packages/ui/native/vendor/skribidi/example/data/$font") (Join-Path $assets 'fonts')
    }
}

function Test-Elf16KAlignment([string]$libsDir, [string]$abi) {
    $readelf = Join-Path $Ndk 'toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-readelf.exe'
    if (-not (Test-Path $readelf)) {
        Write-Warning "llvm-readelf not found at $readelf; skipping 16 KB alignment verification"
        return
    }
    $checked = 0
    foreach ($so in Get-ChildItem $libsDir -Filter '*.so') {
        $output = & $readelf -l $so.FullName 2>&1
        if ($LASTEXITCODE -ne 0) { throw "llvm-readelf failed on $($so.FullName)" }
        foreach ($line in $output) {
            if ($line -match '^\s*LOAD\s+.*0x([0-9a-fA-F]+)\s*$') {
                $align = [Convert]::ToInt64($Matches[1], 16)
                if ($align -lt 16384) {
                    throw "ELF 16 KB alignment check failed: $($so.Name) ($abi) has LOAD segment alignment 0x$($Matches[1]) (< 0x4000)"
                }
            }
        }
        $checked++
    }
    Write-Host "16 KB ELF alignment verified ($abi): $checked shared libraries OK"
}

function Build-Native([string]$abi) {
    $suffix = if ($isRelease) { "$abi-release" } else { $abi }
    $out = Join-Path $BuildRoot "native/$suffix"
    $libs = Join-Path $stage "jniLibs/$abi"
    $toolchain = (Join-Path $Ndk 'build/cmake/android.toolchain.cmake').Replace('\', '/')
    $livePatch = if ($isRelease) { 'OFF' } else { 'ON' }
    $configure = '"' + (Join-Path $AndroidRoot 'native').Replace('\', '/') + '" -B "' + $out.Replace('\', '/') + '" -G Ninja "-DCMAKE_MAKE_PROGRAM=' + $Ninja.Replace('\', '/') +
        '" "-DCMAKE_TOOLCHAIN_FILE=' + $toolchain + '" -DANDROID_ABI=' + $abi +
        ' -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_shared -DCMAKE_BUILD_TYPE=Release' +
        ' -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384"' +
        ' -DEXOSUIT_ALLOW_LIVE_PATCH=' + $livePatch
    Invoke-Guarded $Cmake $configure (Join-Path $out 'configure.log') 600
    Invoke-Guarded $Cmake ('--build "' + $out + '" --parallel 4') (Join-Path $out 'build.log') 1800
    New-Item -ItemType Directory -Force $libs | Out-Null
    Get-ChildItem (Join-Path $out 'libs') -Filter '*.so' | Copy-Item -Destination $libs -Force
    $triple = if ($abi -eq 'x86_64') { 'x86_64-linux-android' } else { 'aarch64-linux-android' }
    Copy-Item (Join-Path $Ndk "toolchains/llvm/prebuilt/windows-x86_64/sysroot/usr/lib/$triple/libc++_shared.so") $libs -Force
    Test-Elf16KAlignment $libs $abi
}

# NativeKit's Android host classes (NativeKitHost, ...) are built as the :nativekit module from a fresh copy.
function Copy-NativeKitJava {
    $source = Join-Path $HaxeonRoot 'vendor/nativekit/android/nativekit/src/main'
    $target = Join-Path $AndroidRoot 'nativekit/src/main'
    Remove-Item -Recurse -Force $target -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $target | Out-Null
    foreach ($item in 'java', 'res', 'AndroidManifest.xml') { Copy-Item (Join-Path $source $item) $target -Recurse }
}

if (-not $SkipHaxe) { Build-HaxeModule }
if (-not $SkipNative) { foreach ($abi in $Abi) { Build-Native $abi } }
if (-not $SkipApk) {
    Copy-NativeKitJava
    $env:GRADLE_OPTS = '-Dorg.gradle.daemon=false'
    $task = if ($Format -eq 'Aab') {
        if ($isRelease) { 'bundleRelease' } else { 'bundleDebug' }
    } else {
        if ($isRelease) { 'assembleRelease' } else { 'assembleDebug' }
    }
    $abiProp = $Abi -join ','
    Invoke-Guarded $env:ComSpec ('/d /s /c ""' + (Join-Path $AndroidRoot 'gradlew.bat') + '" -p "' + $AndroidRoot + '" --no-daemon "-Pexosuit.abis=' + $abiProp + '" ' + $task + '"') `
        (Join-Path $BuildRoot 'gradle.log') 1200 $AndroidRoot
    $variant = if ($isRelease) { 'release' } else { 'debug' }
    if ($Format -eq 'Aab') {
        $artifact = Join-Path $AndroidRoot "app/build/outputs/bundle/$variant/app-$variant.aab"
        Write-Host ("AAB: $artifact ({0:N1} MB)" -f ((Get-Item $artifact).Length / 1MB))
    } else {
        $artifact = Join-Path $AndroidRoot "app/build/outputs/apk/$variant/app-$variant.apk"
        if ($isRelease -and -not (Test-Path $artifact)) {
            $artifact = Join-Path $AndroidRoot "app/build/outputs/apk/$variant/app-$variant-unsigned.apk"
        }
        Write-Host ("APK: $artifact ({0:N1} MB)" -f ((Get-Item $artifact).Length / 1MB))
    }
}

# dev.ps1 reuses this APK for a new ui.hl as long as the non-Haxe sources still match (haxe-lib.ps1, Get-NativeStamp).
if (-not $isRelease -and $Format -eq 'Apk' -and -not $SkipNative -and -not $SkipApk -and -not $SkipHaxe) {
    [IO.File]::WriteAllText((Join-Path $BuildRoot 'native.stamp'), (Get-NativeStamp))
}
