#!/usr/bin/env bash
# macOS and Linux counterpart of build.ps1: the Haxe module, the native libraries per ABI, and the APK/AAB.
#
#   android/scripts/build.sh [--abi arm64-v8a[,x86_64]] [--debug|--release] [--apk|--aab] [--skip-haxe] [--skip-native] [--skip-apk]
#
# Output:
#   Debug APK:   android/app/build/outputs/apk/debug/app-debug.apk
#   Release APK: android/app/build/outputs/apk/release/app-release.apk (or app-release-unsigned.apk)
#   Release AAB: android/app/build/outputs/bundle/release/app-release.aab
# Logs: android/build/. Needs setup.sh's toolchain and a built haxeon (haxeon/scripts/bootstrap-tools.sh, then build-native.sh).
# Default ABI is arm64-v8a (target real phones by default; pass --abi x86_64 for x86_64 emulators).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANDROID_ROOT="$(cd "$HERE/.." && pwd)"
REPO_ROOT="$(cd "$ANDROID_ROOT/.." && pwd)"
HAXEON_ROOT="$REPO_ROOT/haxeon"
BUILD_ROOT="$ANDROID_ROOT/build"
. "$HERE/env.sh"

ABIS=arm64-v8a
BUILD_TYPE=debug
FORMAT=apk
SKIP_HAXE=0; SKIP_NATIVE=0; SKIP_APK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --abi) ABIS="$2"; shift ;;
        --release) BUILD_TYPE=release ;;
        --debug) BUILD_TYPE=debug ;;
        --aab) FORMAT=aab ;;
        --apk) FORMAT=apk ;;
        --skip-haxe) SKIP_HAXE=1 ;;
        --skip-native) SKIP_NATIVE=1 ;;
        --skip-apk) SKIP_APK=1 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

NDK_VERSION="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['ndk'])" "$ANDROID_ROOT/toolchain.json")"
NDK="$ANDROID_HOME/ndk/$NDK_VERSION"
[ -f "$NDK/build/cmake/android.toolchain.cmake" ] || { echo "NDK $NDK_VERSION is missing: run android/scripts/setup.sh" >&2; exit 1; }
command -v ninja >/dev/null || { echo "ninja is not on PATH: run android/scripts/setup.sh (it comes with the SDK cmake package)" >&2; exit 1; }
[ -x "${JAVA_HOME:-/nonexistent}/bin/java" ] || { echo "JAVA_HOME is not set: run android/scripts/setup.sh" >&2; exit 1; }
VM_DIR="$(python3 "$REPO_ROOT/scripts/haxeon_paths.py" "$HAXEON_ROOT" | head -n 1)"
HL="$VM_DIR/hl"; CLI="$VM_DIR/haxeon-cli.hl"
STAGE_ROOT="$BUILD_ROOT/stage"
# Clean stale legacy shared stage directories (pre-variant split) so Debug binaries can never leak into Release.
rm -rf "$STAGE_ROOT/assets" "$STAGE_ROOT/jniLibs"
STAGE="$STAGE_ROOT/$BUILD_TYPE"
ASSETS="$STAGE/assets"
mkdir -p "$BUILD_ROOT"

build_haxe() {
    local out="$BUILD_ROOT/haxe"
    [ -x "$HL" ] && [ -f "$CLI" ] || { echo "haxeon is not built ($HL / $CLI); see haxeon/scripts/build-native.sh" >&2; exit 1; }
    mkdir -p "$out" "$ASSETS/fonts"
    python3 - "$out/haxeon.toml" "$HAXEON_ROOT" "$REPO_ROOT" "$ANDROID_ROOT" <<'PY'
import json, os, sys
path, haxeon, repo, android = sys.argv[1:]
j = lambda *p: os.path.join(*p).replace("\\", "/")
deps = {
    "haxeon-ui": j(haxeon, "packages/ui"),
    "haxeon-platform": j(haxeon, "packages/platform"),
    "haxeon-gpu": j(haxeon, "packages/gpu"),
    "haxeon-http": j(haxeon, "packages/http"),
    "haxeon-editor": j(haxeon, "packages/editor"),
    "haxeon-compiler": j(haxeon, "embed"),
    "pluginhost": j(repo, "native-packages/plugin-host"),
    "noisekit": j(repo, "native-packages/noise"),
    "terminalsession": j(repo, "native-packages/terminal/session"),
    "textmateregex": j(repo, "native-packages/oniguruma"),
}
roots = [j(android, "haxe/src"), j(repo, "src"), j(repo, "graphical/src")]
lines = [
    'version = 1',
    'compat = ["haxe"]',
    'entry = "Main"',
    'sourceRoots = [' + ', '.join(json.dumps(r) for r in roots) + ']',
    'scopeSourceRoots = false',
    'target = "host"',
    'nullSafety = "off"',
    'outputDir = "output"',
    '',
    '[package]',
    'name = "exosuit-android"',
    '',
    '[dependencies]',
    *(f'{k} = {{ path = {json.dumps(v)} }}' for k, v in deps.items()),
    '',
]
text = "\n".join(lines)
# Rewriting an identical file would look like a project change to the resident compiler.
if not os.path.exists(path) or open(path).read() != text:
    open(path, "w").write(text)
PY
    HAXEON_HOME="$HAXEON_ROOT" HAXEON_SDK="$HAXEON_ROOT/out/sdk" DYLD_LIBRARY_PATH="$HAXEON_ROOT/out:${DYLD_LIBRARY_PATH:-}" LD_LIBRARY_PATH="$HAXEON_ROOT/out:${LD_LIBRARY_PATH:-}" \
        "$HL" "$CLI" build --compiler-only --project "$out/haxeon.toml" > "$out/compile.log" 2>&1 || { tail -40 "$out/compile.log" >&2; exit 1; }
    python3 - "$out/output/host/main.hl" "$ASSETS" "$BUILD_TYPE" <<'PY'
import shutil, sys
module, assets, build_type = sys.argv[1:]
# main.hl.functions: one "<index> TAB <name>" line per function. The loader gives each function its stable id, and
# exosuit_jni.c looks the entry names up after loading.
compiled = {}
for line in open(module + ".functions", encoding="utf-8"):
    if "\t" in line:
        name = line.rstrip("\n").split("\t", 1)[1]
        compiled[name] = compiled.get(name, 0) + 1
names = []
for name in ("UiBridge.init", "UiBridge.commandJSON", "UiBridge.takeHostRequest", "UiBridge.frame"):
    if compiled.get(name) != 1: sys.exit("Expected exactly one compiled entry " + name)
    names.append(name)
if build_type != "release":
    for name in ("UiBridge.liveRelease", "UiBridge.liveRebuild"):
        if compiled.get(name) == 1: names.append(name)
shutil.copy(module, assets + "/ui.hl")
# HLI 4 is a ~35-byte header required by hl_runtime_module_load to locate and run module initializers.
shutil.copy(module + ".hli", assets + "/ui.hli")
open(assets + "/ui.entries", "w").write("\n".join(names) + "\n")
PY
    for font in IBMPlexSans-Regular.ttf IBMPlexMono-Regular.ttf; do
        cp "$HAXEON_ROOT/packages/ui/native/vendor/skribidi/example/data/$font" "$ASSETS/fonts/"
    done
}

verify_16k_alignment() {
    local prebuilt="$1" libs="$2" abi="$3"
    local readelf="$prebuilt/bin/llvm-readelf"
    local extra=()
    if [ "$BUILD_TYPE" != "release" ]; then
        extra+=(--allow-missing-readelf)
    fi
    python3 "$HERE/verify-16k-elf.py" --readelf "$readelf" --lib-dir "$libs" --abi "$abi" ${extra[@]+"${extra[@]}"}
}

build_native() {
    local abi="$1"
    local suffix="$abi"
    local live_patch="ON"
    if [ "$BUILD_TYPE" = "release" ]; then
        suffix="${abi}-release"
        live_patch="OFF"
    fi
    local out="$BUILD_ROOT/native/$suffix" libs="$STAGE/jniLibs/$abi"
    mkdir -p "$out" "$libs"
    cmake "$ANDROID_ROOT/native" -B "$out" -G Ninja "-DCMAKE_MAKE_PROGRAM=$(command -v ninja)" \
        "-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake" -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-30 \
        -DANDROID_STL=c++_shared -DCMAKE_BUILD_TYPE=Release \
        -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON \
        -DEXOSUIT_ALLOW_LIVE_PATCH="$live_patch" > "$out/configure.log" 2>&1 || { tail -40 "$out/configure.log" >&2; exit 1; }
    cmake --build "$out" --parallel 4 > "$out/build.log" 2>&1 || { tail -60 "$out/build.log" >&2; exit 1; }
    cp -f "$out"/libs/*.so "$libs/"
    local triple=aarch64-linux-android
    [ "$abi" = x86_64 ] && triple=x86_64-linux-android
    local prebuilt; prebuilt="$(ls -d "$NDK"/toolchains/llvm/prebuilt/* | head -n 1)"
    cp -f "$prebuilt/sysroot/usr/lib/$triple/libc++_shared.so" "$libs/"
    verify_16k_alignment "$prebuilt" "$libs" "$abi"
}

copy_nativekit_java() {
    local source="$HAXEON_ROOT/vendor/nativekit/android/nativekit/src/main" target="$ANDROID_ROOT/nativekit/src/main"
    rm -rf "$target"; mkdir -p "$target"
    for item in java res AndroidManifest.xml; do cp -R "$source/$item" "$target/"; done
}

[ "$SKIP_HAXE" -eq 1 ] || build_haxe
if [ "$SKIP_NATIVE" -eq 0 ]; then for abi in ${ABIS//,/ }; do build_native "$abi"; done; fi
if [ "$SKIP_APK" -eq 0 ]; then
    copy_nativekit_java
    TASK=assembleDebug
    if [ "$FORMAT" = "aab" ]; then
        [ "$BUILD_TYPE" = "release" ] && TASK=bundleRelease || TASK=bundleDebug
    else
        [ "$BUILD_TYPE" = "release" ] && TASK=assembleRelease || TASK=assembleDebug
    fi
    GRADLE_OPTS="-Dorg.gradle.daemon=false" "$ANDROID_ROOT/gradlew" -p "$ANDROID_ROOT" --no-daemon "-Pexosuit.abis=$ABIS" "$TASK" > "$BUILD_ROOT/gradle.log" 2>&1 \
        || { tail -60 "$BUILD_ROOT/gradle.log" >&2; exit 1; }
    if [ "$FORMAT" = "aab" ]; then
        ls -lh "$ANDROID_ROOT/app/build/outputs/bundle/$BUILD_TYPE/app-$BUILD_TYPE.aab"
    else
        OUT_APK="$ANDROID_ROOT/app/build/outputs/apk/$BUILD_TYPE/app-$BUILD_TYPE.apk"
        [ -f "$OUT_APK" ] || OUT_APK="$ANDROID_ROOT/app/build/outputs/apk/$BUILD_TYPE/app-$BUILD_TYPE-unsigned.apk"
        ls -lh "$OUT_APK"
    fi
fi
