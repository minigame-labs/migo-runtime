# Native bridge for the OpenHarmony host.
#
# This links migo's C ABI static library into the module's own .so, which is
# how an OpenHarmony native dependency is consumed -- the same arrangement the
# Android C SDK uses, and the reason neither ships a versioned shared object.

cmake_minimum_required(VERSION 3.5.0)
project(migo_ohos_host)

# C++17: the content origin's rules use std::filesystem and std::string_view, and run on the gates' host as C++17 too.
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Signed content is the production default. The only opt-in is wired by the
# explicit Debug build profile below; reject an accidental release/toolchain
# override instead of silently shipping an unsigned-content host.
option(MIGO_OHOS_ALLOW_UNSIGNED_CONTENT
    "Allow unsigned content for the explicitly selected Debug profile" OFF)
if(MIGO_OHOS_ALLOW_UNSIGNED_CONTENT AND NOT CMAKE_BUILD_TYPE STREQUAL "Debug")
    message(FATAL_ERROR
        "MIGO_OHOS_ALLOW_UNSIGNED_CONTENT is permitted only for CMAKE_BUILD_TYPE=Debug")
endif()

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

# Staged by scripts/build-ohos-host.sh next to this file, one directory per ABI.
# Not committed: it is a build output, exactly like the Android host's
# jniLibs-static.
set(MIGO_LIB "${NATIVERENDER_ROOT_PATH}/libs/${OHOS_ARCH}/libmigo_capi.a")
if(NOT EXISTS "${MIGO_LIB}")
    message(FATAL_ERROR
        "missing ${MIGO_LIB}\n"
        "copy lib/libmigo_capi.a from migo-<version>-capi-ohos-<arch>.tar.gz here,\n"
        "or, in the source tree, build it with scripts/build-ohos-host.sh --arch <arch>")
endif()

include_directories(
    ${NATIVERENDER_ROOT_PATH}
    ${NATIVERENDER_ROOT_PATH}/include
    ${NATIVERENDER_ROOT_PATH}/migo-include
)

# content_origin_rules.cpp: the Performance+ content origin's rules, also compiled and run on the gates' own host
# (scripts/test-ohos-content-origin-rules.sh).
add_library(migohost SHARED napi_init.cpp host_service_bridge.cpp recorder.cpp key_mapping.cpp content_origin_rules.cpp)

# The product: scripts/build-ohos-host.sh --product external-frames writes migo_product.cmake into the copy it builds,
# turning the Performance+ host on (content runs in ArkWeb; docs/harmonyos-performance-plus-plan.md). Absent, the host
# is the embedded product's.
include(${CMAKE_CURRENT_SOURCE_DIR}/migo_product.cmake OPTIONAL)
if(MIGO_OHOS_PERFORMANCE_PLUS)
    target_compile_definitions(migohost PRIVATE MIGO_OHOS_PERFORMANCE_PLUS=1)
    # The content origin ArkWeb loads the producer and the game from (ArkWeb's NDK, libohweb.so).
    target_sources(migohost PRIVATE performance_plus_origin.cpp)
    target_link_libraries(migohost PUBLIC libohweb.so)
endif()

if(MIGO_OHOS_ALLOW_UNSIGNED_CONTENT)
    target_compile_definitions(migohost PRIVATE MIGO_OHOS_ALLOW_UNSIGNED_CONTENT=1)
endif()

# Two link options that are requirements, not tuning. Both were established by
# a failing link, and both fail in ways that name neither Skia nor this file.
#
# --gc-sections: skia-bindings carries a translation unit referencing
# JPEG/PDF/pathops symbols for features this Skia build disables. Without
# section garbage collection the link fails with about twenty undefined
# symbols.
#
# --allow-multiple-definition: Skia and V8 each embed parts of a C++ runtime, so
# std::runtime_error and std::logic_error are defined more than once. The linker takes the
# first definition -- and "because both were built against the same libc++ ABI", which this
# comment used to say, is false: on Android the same duplicates were measured as coming from
# two *different* libc++ implementations (Chromium's inside V8, and the NDK sysroot's), and
# OpenHarmony's arrangement is the same shape with the SDK's libc++ in that second role.
# It is safe for a narrower reason: no std exception object crosses the V8/Skia boundary,
# since each side throws and catches internally and the surface between them is a C ABI.
target_link_options(migohost PRIVATE
    -Wl,--gc-sections
    -Wl,--allow-multiple-definition
    # Without this --gc-sections cannot collect anything: in a shared library
    # every global symbol is an entry point, so skia-bindings' JPEG/PDF/pathops
    # wrappers stay live and their undefined references fail the link. The
    # module is reached through a constructor, not an exported symbol, so a
    # fully local map costs nothing.
    "-Wl,--version-script=${NATIVERENDER_ROOT_PATH}/migohost.map"
)

# libc++ is deliberately absent from this list: it arrives with the archive and
# with the platform, and naming it again is what the duplicate-symbol errors
# were. This mirrors the Android C SDK's -DANDROID_STL=c++_shared requirement.
target_link_libraries(migohost PUBLIC
    ${MIGO_LIB}
    libace_napi.z.so
    libace_ndk.z.so
    libnative_window.so
    # Audio playback is OHAudio (the package's link_libraries, build-ohos-sdk.sh): the
    # host links what the SDK it tests declares, so a library the package needs
    # cannot go missing here unnoticed (test-ohos-host-contract.sh).
    libohaudio.so
    # The host's recorder (recorder.cpp): the system's audio codec, for AAC; and the engine's
    # createVideoDecoder (the package's link_libraries): the demuxer and the video decoder.
    libnative_media_acodec.so
    libnative_media_avsource.so
    libnative_media_avdemuxer.so
    libnative_media_vdec.so
    libnative_media_venc.so
    libnative_media_avmuxer.so
    libnative_media_codecbase.so
    libnative_media_core.so
    # The engine asks the system which distribution and version it is (getSystemInfoSync().system).
    libdeviceinfo_ndk.z.so
    libEGL.so
    libGLESv3.so
    libhilog_ndk.z.so
    dl
    m
    pthread
)
