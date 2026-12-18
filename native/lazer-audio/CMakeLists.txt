cmake_minimum_required(VERSION 3.21)
project(lazer_audio LANGUAGES C CXX)

option(LAZER_AUDIO_BUILD_PROBE "Build the remaining CoreAudio policy probes" OFF)
option(LAZER_AUDIO_TEST_ALLOW_ALSA_NULL
    "Allow the test-only ALSA null PCM route (requires a Linux probe build)" OFF)

option(LAZER_ANDROID_BUILD_ENGINE "Build the complete Android AAudio playback engine" OFF)
if(ANDROID AND NOT LAZER_ANDROID_BUILD_ENGINE)
    option(LAZER_ANDROID_BUILD_UAC2 "Build Android UAC2 USB direct-output native transport" OFF)
    option(LAZER_ANDROID_BUILD_DSD "Build the Android DSD decoder" OFF)
    if(NOT LAZER_ANDROID_BUILD_UAC2 AND NOT LAZER_ANDROID_BUILD_DSD)
        message(FATAL_ERROR
            "No Android native target was requested. Set LAZER_ANDROID_BUILD_UAC2=ON and/or "
            "LAZER_ANDROID_BUILD_DSD=ON.")
    endif()
    foreach(_lazer_android_abi IN ITEMS "${ANDROID_ABI}" "${CMAKE_ANDROID_ARCH_ABI}")
        if(_lazer_android_abi AND NOT _lazer_android_abi MATCHES "^(arm64-v8a|armeabi-v7a|x86_64)$")
            message(FATAL_ERROR
                "The Android native audio targets support arm64-v8a, armeabi-v7a and x86_64; "
                "requested ${_lazer_android_abi}.")
        endif()
    endforeach()
    find_package(Threads REQUIRED)

    if(LAZER_ANDROID_BUILD_UAC2)
        include(cmake/AndroidUac2.cmake)

        add_library(lazer-uac2 SHARED
            src/android_uac2_jni.cpp
            src/android_uac2_control.cpp
            src/android_uac2_iso_transport.cpp
            src/android_uac2_packetizer.cpp
            src/dop_packer.cpp)
        target_include_directories(lazer-uac2 PRIVATE
            "${CMAKE_CURRENT_LIST_DIR}/src"
            "${_lazer_libusb_root}/libusb")
        target_link_libraries(lazer-uac2 PRIVATE usb-1.0 Threads::Threads log)
        target_compile_features(lazer-uac2 PRIVATE cxx_std_20)
        set_target_properties(lazer-uac2 PROPERTIES
            CXX_EXTENSIONS OFF
            POSITION_INDEPENDENT_CODE ON)
    endif()

    if(LAZER_ANDROID_BUILD_DSD)
        if(ANDROID_PLATFORM MATCHES "^android-([0-9]+)$")
            set(_lazer_android_api "${CMAKE_MATCH_1}")
        elseif(ANDROID_PLATFORM MATCHES "^([0-9]+)$")
            set(_lazer_android_api "${CMAKE_MATCH_1}")
        elseif(CMAKE_ANDROID_API MATCHES "^[0-9]+$")
            set(_lazer_android_api "${CMAKE_ANDROID_API}")
        else()
            message(FATAL_ERROR "Set ANDROID_PLATFORM to android-24 or newer for the Android DSD target.")
        endif()
        if(_lazer_android_api LESS 24)
            message(FATAL_ERROR "The Android DSD FFmpeg SDK requires API 24 or newer.")
        endif()

        # FFmpeg is required only by the DSD decoder. USB transport-only builds remain independent
        # of this external SDK and its configure-time downloads.
        set(LAZER_FFMPEG_ROOT "" CACHE PATH "Directory holding the prebuilt FFmpeg include/ lib/ bin/")
        list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_LIST_DIR}/cmake")
        find_package(LazerFFmpeg REQUIRED)
        include(CheckCXXSourceCompiles)
        set(CMAKE_REQUIRED_INCLUDES ${LAZER_FFMPEG_INCLUDE_DIRS})
        unset(LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS CACHE)
        check_cxx_source_compiles("\
            #include <libavutil/channel_layout.h>\n\
            #include <libavutil/samplefmt.h>\n\
            #include <libswresample/swresample.h>\n\
            #include <type_traits>\n\
            int main() {\n\
                static_assert(AV_SAMPLE_FMT_DSD >= 0);\n\
                AVChannelLayout layout = AV_CHANNEL_LAYOUT_STEREO;\n\
                using SetOpts2 = decltype(&swr_alloc_set_opts2);\n\
                static_assert(std::is_pointer<SetOpts2>::value);\n\
                return layout.nb_channels != 2;\n\
            }" LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS)
        unset(CMAKE_REQUIRED_INCLUDES)
        if(NOT LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS)
            message(FATAL_ERROR
                "The native HiFi engine requires FFmpeg with AV_SAMPLE_FMT_DSD, AVChannelLayout, and "
                "swr_alloc_set_opts2. Do not use a distro/Homebrew FFmpeg without those APIs; configure "
                "with -DLAZER_FFMPEG_ROOT=<DSD-capable FFmpeg prefix> or FFMPEG_ROOT.")
        endif()

        add_library(lazer-audio-dsd SHARED
            src/common.cpp
            src/dff_dsf_reader.cpp
            src/source.cpp
            src/dop_packer.cpp
            src/native_dsd_packer.cpp
            src/dsd_pcm_decoder.cpp
            src/android_dsd_jni.cpp)
        target_include_directories(lazer-audio-dsd PRIVATE
            "${CMAKE_CURRENT_LIST_DIR}/include"
            "${CMAKE_CURRENT_LIST_DIR}/src"
            ${LAZER_FFMPEG_INCLUDE_DIRS})
        target_link_libraries(lazer-audio-dsd PRIVATE ${LAZER_FFMPEG_LIBRARIES} Threads::Threads)
        target_compile_features(lazer-audio-dsd PRIVATE cxx_std_20)
        set_target_properties(lazer-audio-dsd PROPERTIES
            CXX_EXTENSIONS OFF
            POSITION_INDEPENDENT_CODE ON)
    endif()

    if((ANDROID_STL AND NOT ANDROID_STL STREQUAL "c++_static") OR
       (CMAKE_ANDROID_STL_TYPE AND NOT CMAKE_ANDROID_STL_TYPE STREQUAL "c++_static"))
        message(FATAL_ERROR
            "Android native audio targets currently expect the Android c++_static runtime; "
            "configure with -DANDROID_STL=c++_static.")
    endif()
    message(STATUS "Building Android native audio targets: UAC2=${LAZER_ANDROID_BUILD_UAC2}, DSD=${LAZER_ANDROID_BUILD_DSD}")
    return()
endif()

# FFmpeg stays outside the repository. Windows consumes the supplied import-library bundle;
# Linux/macOS use pkg-config unless -DLAZER_FFMPEG_ROOT=<dir> or FFMPEG_ROOT points to a shared
# development package with lib/pkgconfig metadata. All desktop builds require DSD-capable FFmpeg.
set(LAZER_FFMPEG_ROOT "" CACHE PATH "Directory holding the prebuilt FFmpeg include/ lib/ bin/")
list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_LIST_DIR}/cmake")
find_package(LazerFFmpeg REQUIRED)
include(CheckCXXSourceCompiles)
set(CMAKE_REQUIRED_INCLUDES ${LAZER_FFMPEG_INCLUDE_DIRS})
unset(LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS CACHE)
check_cxx_source_compiles("\
    #include <libavutil/channel_layout.h>\n\
    #include <libavutil/samplefmt.h>\n\
    #include <libswresample/swresample.h>\n\
    #include <type_traits>\n\
    int main() {\n\
        static_assert(AV_SAMPLE_FMT_DSD >= 0);\n\
        AVChannelLayout layout = AV_CHANNEL_LAYOUT_STEREO;\n\
        using SetOpts2 = decltype(&swr_alloc_set_opts2);\n\
        static_assert(std::is_pointer<SetOpts2>::value);\n\
        return layout.nb_channels != 2;\n\
    }" LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS)
unset(CMAKE_REQUIRED_INCLUDES)
if(NOT LAZER_FFMPEG_HAS_REQUIRED_DSD_APIS)
    message(FATAL_ERROR
        "The native HiFi engine requires FFmpeg with AV_SAMPLE_FMT_DSD, AVChannelLayout, and "
        "swr_alloc_set_opts2. Do not use a distro/Homebrew FFmpeg without those APIs; configure "
        "with -DLAZER_FFMPEG_ROOT=<DSD-capable FFmpeg prefix> or FFMPEG_ROOT.")
endif()

set(LAZER_AUDIO_PLATFORM_SOURCES "")
set(LAZER_AUDIO_PLATFORM_LIBRARIES "")
if(WIN32)
    list(APPEND LAZER_AUDIO_PLATFORM_SOURCES
        src/output_asio.cpp
        src/output_wasapi.cpp
        src/wasapi_pcm_format_policy.cpp
        src/device_catalog_wasapi.cpp
        src/endpoint_volume_wasapi.cpp
        src/pcm_format_probe_wasapi.cpp)
    list(APPEND LAZER_AUDIO_PLATFORM_LIBRARIES ole32 mmdevapi user32 advapi32)
elseif(ANDROID)
    include(cmake/AndroidUac2.cmake)
    list(APPEND LAZER_AUDIO_PLATFORM_SOURCES
        src/output_aaudio.cpp
        src/android_uac2_output.cpp
        src/android_uac2_control.cpp
        src/android_uac2_iso_transport.cpp
        src/android_uac2_packetizer.cpp)
    list(APPEND LAZER_AUDIO_PLATFORM_LIBRARIES aaudio android log usb-1.0 Threads::Threads)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    find_package(PkgConfig REQUIRED)
    pkg_check_modules(ALSA REQUIRED IMPORTED_TARGET alsa)
    list(APPEND LAZER_AUDIO_PLATFORM_SOURCES
        src/output_alsa.cpp
        src/device_catalog_alsa.cpp)
    list(APPEND LAZER_AUDIO_PLATFORM_LIBRARIES PkgConfig::ALSA)
elseif(IOS)
    message(FATAL_ERROR
        "The native audio engine is not built for iOS; use the Flutter platform audio plugin.")
elseif(APPLE)
    find_library(COREAUDIO_FRAMEWORK CoreAudio REQUIRED)
    find_library(COREFOUNDATION_FRAMEWORK CoreFoundation REQUIRED)
    find_library(AUDIOTOOLBOX_FRAMEWORK AudioToolbox REQUIRED)
    list(APPEND LAZER_AUDIO_PLATFORM_SOURCES
        src/output_coreaudio.cpp
        src/device_catalog_coreaudio.cpp
        src/coreaudio_format_policy.cpp)
    list(APPEND LAZER_AUDIO_PLATFORM_LIBRARIES
        ${COREAUDIO_FRAMEWORK}
        ${COREFOUNDATION_FRAMEWORK}
        ${AUDIOTOOLBOX_FRAMEWORK})
else()
    message(FATAL_ERROR "No local audio output backend is implemented for ${CMAKE_SYSTEM_NAME}")
endif()

set(LAZER_AUDIO_LIBRARY_TYPE SHARED)

add_library(lazer-audio ${LAZER_AUDIO_LIBRARY_TYPE}
    src/beat_grid.cpp
    src/common.cpp
    src/dff_dsf_reader.cpp
    src/engine.cpp
    src/source.cpp
    src/dop_packer.cpp
    src/native_dsd_packer.cpp
    src/dsp_chain.cpp
    src/ring_buffer.cpp
    src/pcm_output.cpp
    src/api.cpp
    ${LAZER_AUDIO_PLATFORM_SOURCES}
)

target_include_directories(lazer-audio PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/include"
    "${LAZER_FFMPEG_INCLUDE_DIR}")
target_link_libraries(lazer-audio PRIVATE ${LAZER_FFMPEG_LIBRARIES}
    ${LAZER_AUDIO_PLATFORM_LIBRARIES})
target_compile_features(lazer-audio PRIVATE cxx_std_20)
target_compile_definitions(lazer-audio PRIVATE LAZER_AUDIO_EXPORTS)
if(ANDROID)
    target_compile_definitions(lazer-audio PRIVATE LAZER_ANDROID_UAC2=1)
    target_include_directories(lazer-audio PRIVATE "${_lazer_libusb_root}/libusb")
    # FFmpeg's static SIMD objects refer directly to internal tables. Keep them
    # local to this DSO, both for PIC linkage and to avoid interposing other
    # plugins' FFmpeg/libc++ symbols. Only the app's stable C ABI is exported.
    target_link_options(lazer-audio PRIVATE
        "-Wl,--exclude-libs,ALL"
        "-Wl,--version-script=${CMAKE_CURRENT_LIST_DIR}/src/exports_android.map"
        "-Wl,-z,max-page-size=16384")
    set_property(TARGET lazer-audio APPEND PROPERTY LINK_DEPENDS
        "${CMAKE_CURRENT_LIST_DIR}/src/exports_android.map")
endif()
if(WIN32)
    target_compile_definitions(lazer-audio PRIVATE UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX)
endif()
if(MSVC)
    target_link_options(lazer-audio PRIVATE "/EXPORT:lazer_audio_abi_version")
endif()
set_target_properties(lazer-audio PROPERTIES CXX_EXTENSIONS OFF)
if(APPLE)
    set_target_properties(lazer-audio PROPERTIES BUILD_RPATH "@loader_path" INSTALL_RPATH "@loader_path")
elseif(UNIX AND NOT APPLE)
    set_target_properties(lazer-audio PROPERTIES BUILD_RPATH "\$ORIGIN" INSTALL_RPATH "\$ORIGIN")
endif()

# Same rule as the taskbar bridge: the app ships without a Visual C++ redistributable, so the CRT
# is linked statically. FFmpeg objects never cross that boundary; only the C ABI does.
if(MSVC)
    set_property(TARGET lazer-audio PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
    target_compile_options(lazer-audio PRIVATE /W4 /permissive- /EHsc)
endif()

# JNA loads the DLL by absolute path, but FFmpeg's DLLs must sit beside it or be found by the
# loader, so copy them into the build directory for local runs and jpackage staging.
if(LAZER_FFMPEG_RUNTIME_FILES)
    add_custom_command(TARGET lazer-audio POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${LAZER_FFMPEG_RUNTIME_FILES}
                "$<TARGET_FILE_DIR:lazer-audio>"
        VERBATIM)
endif()

# Only the CoreAudio policy probes remain: the Apple target is not implemented yet.
if(LAZER_AUDIO_BUILD_PROBE)
    # Keep CoreAudio's target-vs-HAL PCM format policy executable on non-Apple build hosts.
    # This validates negotiation decisions only; the HAL output adapter itself is Apple-only.
    add_executable(lazer-audio-coreaudio-policy-probe
        tools/lazer_audio_coreaudio_policy_probe.cpp
        src/coreaudio_format_policy.cpp)
    target_include_directories(lazer-audio-coreaudio-policy-probe PRIVATE
        "${CMAKE_CURRENT_LIST_DIR}/include"
        "${CMAKE_CURRENT_LIST_DIR}/src"
        "${LAZER_FFMPEG_INCLUDE_DIR}")
    target_compile_features(lazer-audio-coreaudio-policy-probe PRIVATE cxx_std_20)
    if(WIN32)
        target_compile_definitions(lazer-audio-coreaudio-policy-probe PRIVATE
            UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX)
    endif()
    if(MSVC)
        set_property(TARGET lazer-audio-coreaudio-policy-probe PROPERTY
            MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
        target_compile_options(lazer-audio-coreaudio-policy-probe PRIVATE /W4 /permissive- /EHsc)
    endif()
    add_test(NAME lazer-audio-coreaudio-policy
        COMMAND $<TARGET_FILE:lazer-audio-coreaudio-policy-probe>)
    set_tests_properties(lazer-audio-coreaudio-policy PROPERTIES TIMEOUT 15)

    # Exercise the realtime callback's lock-free PCM queue, planar/interleaved layouts and byte
    # order on every host; the actual HAL IOProc still requires the Apple SDK and a macOS runner.
    add_executable(lazer-audio-coreaudio-queue-probe
        tools/lazer_audio_coreaudio_queue_probe.cpp)
    target_include_directories(lazer-audio-coreaudio-queue-probe PRIVATE
        "${CMAKE_CURRENT_LIST_DIR}/src")
    target_compile_features(lazer-audio-coreaudio-queue-probe PRIVATE cxx_std_20)
    if(MSVC)
        set_property(TARGET lazer-audio-coreaudio-queue-probe PROPERTY
            MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
        target_compile_options(lazer-audio-coreaudio-queue-probe PRIVATE /W4 /WX /permissive- /EHsc)
    endif()
    add_test(NAME lazer-audio-coreaudio-queue
        COMMAND $<TARGET_FILE:lazer-audio-coreaudio-queue-probe>)
    set_tests_properties(lazer-audio-coreaudio-queue PROPERTIES TIMEOUT 15)
endif()

if(LAZER_AUDIO_TEST_ALLOW_ALSA_NULL AND
    (NOT CMAKE_SYSTEM_NAME STREQUAL "Linux" OR NOT LAZER_AUDIO_BUILD_PROBE))
    message(FATAL_ERROR "LAZER_AUDIO_TEST_ALLOW_ALSA_NULL requires a Linux build with LAZER_AUDIO_BUILD_PROBE=ON")
endif()
