cmake_minimum_required(VERSION 3.21)
project(textmate_regex LANGUAGES C)

# Oniguruma is compiled into this toolkit on desktop and into the Emscripten
# host for browser builds. Keep its options local to this subdirectory.
cmake_policy(PUSH)
cmake_policy(SET CMP0077 NEW)
set(_textmate_saved_shared ${BUILD_SHARED_LIBS})
set(_textmate_had_shared_cache FALSE)
if(DEFINED CACHE{BUILD_SHARED_LIBS})
    set(_textmate_had_shared_cache TRUE)
    get_property(_textmate_saved_shared_cache CACHE BUILD_SHARED_LIBS PROPERTY VALUE)
endif()
set(CMAKE_POLICY_DEFAULT_CMP0077 NEW)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "Build Oniguruma statically for TextMate" FORCE)
set(BUILD_TEST OFF CACHE BOOL "" FORCE)
set(INSTALL_DOCUMENTATION OFF CACHE BOOL "" FORCE)
set(INSTALL_EXAMPLES OFF CACHE BOOL "" FORCE)
set(ENABLE_POSIX_API OFF CACHE BOOL "" FORCE)
# Oniguruma's configure checks (headers, type sizes, alloca, clock_gettime) cost one try_compile each, most of this
# tree's configure. With MSVC for x64 their results are known, so they are given here as the checks would cache them;
# other compilers and targets still run the checks.
# The results were taken from Oniguruma 6.9.10 (submodule revision f95747b46241). They are used only while the vendored
# copy still reports that version in src/oniguruma.h; after a submodule bump the real checks run instead.
set(_textmate_seed_version "6.9.10")
set(_textmate_onig_version "")
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/vendor/oniguruma/src/oniguruma.h")
    file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/vendor/oniguruma/src/oniguruma.h" _textmate_version_lines
        REGEX "^#define ONIGURUMA_VERSION_(MAJOR|MINOR|TEENY) +[0-9]+")
    set(_textmate_version_parts "")
    foreach(_textmate_part IN ITEMS MAJOR MINOR TEENY)
        foreach(_textmate_line IN LISTS _textmate_version_lines)
            if(_textmate_line MATCHES "^#define ONIGURUMA_VERSION_${_textmate_part} +([0-9]+)")
                list(APPEND _textmate_version_parts "${CMAKE_MATCH_1}")
            endif()
        endforeach()
    endforeach()
    string(REPLACE ";" "." _textmate_onig_version "${_textmate_version_parts}")
endif()
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC" AND CMAKE_C_COMPILER_ARCHITECTURE_ID STREQUAL "x64"
        AND _textmate_onig_version STREQUAL _textmate_seed_version)
    foreach(_textmate_check IN ITEMS
            HAVE_ALLOCA_H= HAVE_STDINT_H=1 HAVE_SYS_TIMES_H= HAVE_SYS_TIME_H= HAVE_TIME_H=1 HAVE_SYS_TYPES_H=1
            HAVE_UNISTD_H= HAVE_INTTYPES_H=1 HAVE_STDDEF_H=1
            HAVE_SIZEOF_INT=TRUE SIZEOF_INT=4 HAVE_SIZEOF_INTPTR_T=TRUE SIZEOF_INTPTR_T=8
            HAVE_SIZEOF_LONG=TRUE SIZEOF_LONG=4 HAVE_SIZEOF_LONG_LONG=TRUE SIZEOF_LONG_LONG=8
            HAVE_SIZEOF_VOIDP=TRUE SIZEOF_VOIDP=8 HAVE_SIZEOF_TIME_T=TRUE SIZEOF_TIME_T=8
            HAVE_ALLOCA=1 HAVE_CLOCK_GETTIME=)
        string(REGEX MATCH "^([A-Z_]+)=(.*)$" _textmate_matched "${_textmate_check}")
        if(NOT DEFINED CACHE{${CMAKE_MATCH_1}})
            set(${CMAKE_MATCH_1} "${CMAKE_MATCH_2}" CACHE INTERNAL "Known for MSVC x64")
        endif()
    endforeach()
endif()
add_subdirectory(vendor/oniguruma oniguruma)
set(BUILD_SHARED_LIBS ${_textmate_saved_shared})
if(_textmate_had_shared_cache)
    set(BUILD_SHARED_LIBS ${_textmate_saved_shared_cache} CACHE BOOL "" FORCE)
else()
    unset(BUILD_SHARED_LIBS CACHE)
endif()
unset(CMAKE_POLICY_DEFAULT_CMP0077)
cmake_policy(POP)
set_target_properties(onig PROPERTIES POSITION_INDEPENDENT_CODE ON)

if(EMSCRIPTEN)
    set(TEXTMATE_REGEX_LIBRARY_TYPE STATIC)
else()
    set(TEXTMATE_REGEX_LIBRARY_TYPE SHARED)
endif()
add_library(textmate_regex ${TEXTMATE_REGEX_LIBRARY_TYPE} src/textmate_regex.c)
target_compile_features(textmate_regex PRIVATE c_std_11)
target_compile_definitions(textmate_regex PRIVATE TEXTMATE_REGEX_BUILDING=1)
target_include_directories(textmate_regex PUBLIC include PRIVATE vendor/oniguruma/src)
target_link_libraries(textmate_regex PRIVATE onig)
set_target_properties(textmate_regex PROPERTIES C_VISIBILITY_PRESET hidden)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    include(CTest)
    if(BUILD_TESTING)
        add_executable(textmate_regex_contract tests/contract.c)
        target_link_libraries(textmate_regex_contract PRIVATE textmate_regex)
        target_compile_features(textmate_regex_contract PRIVATE c_std_11)
        add_test(NAME textmate_regex_contract COMMAND textmate_regex_contract)
    endif()
endif()
