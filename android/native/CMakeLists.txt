cmake_minimum_required(VERSION 3.24)
project(exosuit_android LANGUAGES C CXX ASM)

# One configure per ABI builds every native library the Haxe module loads, straight from haxeon/ and native-packages/:
#   libhaxeon (HashLink runtime + JIT + our JNI), libnativekit, libnativekit_gpu, libnativekit_ui (with TLS),
#   libnoisekit, libtextmate_regex, libterminalkit
# Results are collected in ${CMAKE_BINARY_DIR}/libs. Needs ANDROID_PLATFORM android-28 or newer.
get_filename_component(REPO_ROOT "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(HAXEON_ROOT "${REPO_ROOT}/haxeon")
set(LIBS_DIR "${CMAKE_BINARY_DIR}/libs")

# haxeon's Android host project builds the runtime (libhaxeon). Haxeon dropped its NativeKit and UIKit switches when the
# host moved to native/android, so this project builds them and links them in as that host used to.
add_subdirectory("${HAXEON_ROOT}/native/android/cpp" haxeon-android)
target_sources(haxeon PRIVATE "${CMAKE_CURRENT_LIST_DIR}/exosuit_jni.c")

# NativeKit does TLS through Java's javax.net.ssl on Android (system trust store), so nothing here builds a TLS library.
set(NK_BUILD_GPU ON CACHE BOOL "" FORCE)
set(NK_BUILD_SHARED ON CACHE BOOL "" FORCE)
set(NK_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(NK_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
add_subdirectory("${HAXEON_ROOT}/vendor/nativekit" nativekit)
target_link_libraries(haxeon PRIVATE nativekit)
# With NativeKit built, the runtime's native trace sink records its trace points, as on the desktop.
target_include_directories(haxeon PRIVATE "${HAXEON_ROOT}/vendor/nativekit/include")
target_compile_definitions(haxeon PRIVATE HAXEON_WITH_NATIVEKIT)
set(NKUI_NATIVEKIT_DIR "${HAXEON_ROOT}/vendor/nativekit" CACHE PATH "" FORCE)
# The UI package keeps its native project in packages/ui/native.
add_subdirectory("${HAXEON_ROOT}/packages/ui/native" uikit)

# Exosuit's native packages.
add_subdirectory("${REPO_ROOT}/native-packages/noise" noisekit)
add_subdirectory("${REPO_ROOT}/native-packages/oniguruma" textmate_regex)
add_subdirectory("${REPO_ROOT}/native-packages/terminal" terminalkit)

foreach(target haxeon nativekit nativekit_gpu nativekit_ui noisekit textmate_regex terminalkit)
    set_target_properties(${target} PROPERTIES LIBRARY_OUTPUT_DIRECTORY "${LIBS_DIR}")
endforeach()
