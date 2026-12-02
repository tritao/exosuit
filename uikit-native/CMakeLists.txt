cmake_minimum_required(VERSION 3.21)

project(exosuit_ui_native VERSION 0.1.0 LANGUAGES C CXX)

if(NOT DEFINED HAXEON_NATIVE_OUTPUT_DIR OR HAXEON_NATIVE_OUTPUT_DIR STREQUAL "")
    set(HAXEON_NATIVE_OUTPUT_DIR "${CMAKE_BINARY_DIR}/native")
endif()
file(MAKE_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}")

# Exosuit's own native libraries beside DesktopUiHost. NativeKit and UIKit are not built here: the app loads the shared
# builds of the haxeon-nativekit and haxeon-ui packages, which every program that uses them shares. This package builds on
# NativeKit's (haxeon.json depends on haxeon-nativekit, so Haxeon configures this tree with that build directory in
# CMAKE_PREFIX_PATH, where find_package(NativeKitPackage) gives NativeKit::nativekit as that build made it).
# The plugin callback bridge is provided by the separate plugin-host package.
get_filename_component(EXOSUIT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
set(EXOSUIT_HAXEON_ROOT "${EXOSUIT_ROOT}/haxeon" CACHE PATH "Haxeon source directory")
if(NOT TARGET NativeKit::nativekit)
    find_package(NativeKitPackage CONFIG QUIET)
endif()
if(NOT TARGET NativeKit::nativekit)
    # Configured on its own, without Haxeon: build NativeKit here, as the nativekit package would.
    set(NK_BUILD_SHARED ON CACHE BOOL "Build shared NativeKit libraries")
    set(NK_BUILD_TESTS OFF CACHE BOOL "Disable dependency tests in the exosuit build" FORCE)
    set(NK_BUILD_EXAMPLES OFF CACHE BOOL "Disable dependency examples in the exosuit build" FORCE)
    set(NATIVEKIT_SOURCE_DIR "${EXOSUIT_HAXEON_ROOT}/vendor/nativekit")
    add_subdirectory("${NATIVEKIT_SOURCE_DIR}" nativekit)
endif()

# The icon Windows shows for Exosuit's taskbar group: a resource-only library that the shared NativeKit finds on the
# library path by its name (nativekit_application_icon.dll), so NativeKit itself is built without an application icon.
set(EXOSUIT_UI_RUNTIME_TARGETS exosuit_clipboard exosuit_artifact_preview)
if(WIN32)
    enable_language(RC)
    configure_file(windows/app-icon.rc.in "${CMAKE_CURRENT_BINARY_DIR}/app-icon.rc" @ONLY)
    add_library(nativekit_application_icon MODULE "${CMAKE_CURRENT_BINARY_DIR}/app-icon.rc")
    set_target_properties(nativekit_application_icon PROPERTIES LINKER_LANGUAGE C PREFIX "")
    if(MSVC)
        target_link_options(nativekit_application_icon PRIVATE /NOENTRY /NODEFAULTLIB)
    endif()
    list(APPEND EXOSUIT_UI_RUNTIME_TARGETS nativekit_application_icon)
endif()

add_library(exosuit_clipboard SHARED clipboard.cpp thumbnail.cpp)
target_include_directories(exosuit_clipboard PRIVATE "${EXOSUIT_HAXEON_ROOT}/packages/ui/native/vendor/nanovg/src")
if(WIN32)
    target_link_libraries(exosuit_clipboard PRIVATE windowscodecs ole32 gdi32 user32)
endif()
add_library(exosuit_artifact_preview SHARED artifact_preview.cpp)
add_executable(exosuit_artifact_preview_stub_test EXCLUDE_FROM_ALL artifact_preview.cpp tests/artifact_preview_stub.cpp)
# NativeKit carries the WebView2 SDK header in vendor/webview2 and leaves WebView2Loader.dll beside its own library, on the
# library path the app runs with.
set(EXOSUIT_WEBVIEW2_INCLUDE "${NATIVEKIT_SOURCE_DIR}/vendor/webview2/include")
if(WIN32 AND EXISTS "${EXOSUIT_WEBVIEW2_INCLUDE}/WebView2.h")
    target_compile_definitions(exosuit_artifact_preview PRIVATE EXOSUIT_WEBVIEW2=1)
    target_compile_features(exosuit_artifact_preview PRIVATE cxx_std_17)
    target_include_directories(exosuit_artifact_preview PRIVATE "${EXOSUIT_WEBVIEW2_INCLUDE}")
    target_link_libraries(exosuit_artifact_preview PRIVATE NativeKit::nativekit ole32 user32)
    add_library(exosuit_artifact_preview_test SHARED EXCLUDE_FROM_ALL artifact_preview.cpp)
    target_compile_features(exosuit_artifact_preview_test PRIVATE cxx_std_17)
    target_compile_definitions(exosuit_artifact_preview_test PRIVATE EXOSUIT_WEBVIEW2=1 EXOSUIT_PREVIEW_TESTING=1)
    target_include_directories(exosuit_artifact_preview_test PRIVATE "${EXOSUIT_WEBVIEW2_INCLUDE}")
    target_link_libraries(exosuit_artifact_preview_test PRIVATE NativeKit::nativekit ole32 user32)
    set_target_properties(exosuit_artifact_preview_test PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}" ARCHIVE_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}")
    add_executable(exosuit_artifact_preview_smoke EXCLUDE_FROM_ALL tests/artifact_preview_smoke.cpp)
    target_link_libraries(exosuit_artifact_preview_smoke PRIVATE exosuit_artifact_preview_test NativeKit::nativekit ws2_32 iphlpapi)
endif()
foreach(target_name IN LISTS EXOSUIT_UI_RUNTIME_TARGETS)
    set_target_properties("${target_name}" PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}"
        RUNTIME_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}"
        ARCHIVE_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}")
endforeach()

# Haxeon's coarse CMake artifact is a build stamp, not a loadable library;
# the runtime libraries loaded by generated FFI calls are the ones placed above
# and the shared NativeKit and UIKit builds.
add_custom_target(exosuit_ui_native
    DEPENDS ${EXOSUIT_UI_RUNTIME_TARGETS}
    COMMAND "${CMAKE_COMMAND}" -E touch "${HAXEON_NATIVE_OUTPUT_DIR}/exosuit-ui-native.hdll"
    BYPRODUCTS "${HAXEON_NATIVE_OUTPUT_DIR}/exosuit-ui-native.hdll"
    COMMENT "Building Exosuit's native UI libraries")


if(WIN32)
    add_executable(exosuit_clipboard_smoke EXCLUDE_FROM_ALL clipboard_smoke.cpp thumbnail.cpp)
    target_include_directories(exosuit_clipboard_smoke PRIVATE "${EXOSUIT_HAXEON_ROOT}/packages/ui/native/vendor/nanovg/src")
    target_link_libraries(exosuit_clipboard_smoke PRIVATE windowscodecs ole32 gdi32 user32)
endif()

if(WIN32)
    add_executable(exosuit_clipboard_isolation_smoke EXCLUDE_FROM_ALL clipboard_isolation_smoke.cpp thumbnail.cpp)
    target_include_directories(exosuit_clipboard_isolation_smoke PRIVATE "${EXOSUIT_HAXEON_ROOT}/packages/ui/native/vendor/nanovg/src")
    target_link_libraries(exosuit_clipboard_isolation_smoke PRIVATE windowscodecs ole32 gdi32 user32)
endif()
