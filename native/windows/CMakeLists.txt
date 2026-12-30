cmake_minimum_required(VERSION 3.25)
project(DeskFuseWindows LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(DFW_CORE_SOURCES
    src/common/bytes.cpp
    src/common/json.cpp
    src/common/crypto.cpp
    src/common/tls.cpp
    src/protocol/wire.cpp
    src/protocol/mux.cpp
    src/protocol/lan_discovery.cpp
    src/protocol/network_membership.cpp
    src/protocol/clipboard_collections.cpp
    src/app/clipboard_format.cpp
    src/app/clipboard_history.cpp
    src/app/engine.cpp
    src/app/system_audio.cpp
    src/app/file_shelf.cpp
    src/app/file_transfer.cpp
    src/app/screen_layout.cpp
    src/app/trackpad_actions.cpp
    src/app/remote_host.cpp
)

add_library(dfw-core STATIC ${DFW_CORE_SOURCES})
target_include_directories(dfw-core PUBLIC src)
add_library(dfw-sqlite STATIC third_party/sqlite/sqlite3.c)
target_include_directories(dfw-sqlite PUBLIC third_party/sqlite)
target_compile_definitions(dfw-sqlite PRIVATE SQLITE_THREADSAFE=1 SQLITE_OMIT_LOAD_EXTENSION=1)
target_link_libraries(dfw-core PUBLIC dfw-sqlite)

if(WIN32)
    find_package(OpenSSL REQUIRED)
    # Use the same public C API as the app-local NuGet runtime. No import
    # library dependency: missing QUIC support must not prevent TCP startup.
    include(FetchContent)
    FetchContent_Declare(msquic_sdk
        URL https://api.nuget.org/v3-flatcontainer/microsoft.native.quic.msquic.openssl/2.6.4/microsoft.native.quic.msquic.openssl.2.6.4.nupkg
        URL_HASH SHA256=370baf73845ac516a7acb53394ebf889ca947f7826a0e74f8f8c332b3627adb5
        DOWNLOAD_NAME msquic-sdk.zip)
    FetchContent_MakeAvailable(msquic_sdk)
    target_sources(dfw-core PRIVATE src/common/quic_client.cpp src/app/remote_apps.cpp)
    target_include_directories(dfw-core PRIVATE "${msquic_sdk_SOURCE_DIR}/build/native/include")
    target_link_libraries(dfw-core PUBLIC OpenSSL::SSL OpenSSL::Crypto ws2_32 iphlpapi crypt32 bcrypt user32 gdi32 advapi32
        ole32 shell32 uuid winmm dwmapi windowscodecs d3d11 dxgi mfplat mfuuid wmcodecdspuuid)
    target_compile_definitions(dfw-core PUBLIC _WIN32_WINNT=0x0A00 WIN32_LEAN_AND_MEAN NOMINMAX)
    add_library(dfw-platform-win STATIC src/platform/platform_win.cpp)
    target_include_directories(dfw-platform-win PUBLIC src)
    target_link_libraries(dfw-platform-win PUBLIC dfw-core ole32 windowscodecs shell32 shlwapi dxva2 wbemuuid oleaut32)
    add_library(dfw_native SHARED src/app/native_api.cpp src/app/remote_view.cpp)
    target_compile_definitions(dfw_native PRIVATE UNICODE _UNICODE DFW_NATIVE_EXPORTS)
    target_link_libraries(dfw_native PRIVATE dfw-platform-win shell32 ole32 uuid)
    add_executable(DeskFuseSelfTest src/app/selftest.cpp)
    target_link_libraries(DeskFuseSelfTest PRIVATE dfw-platform-win)
    if(MSVC)
        target_compile_options(dfw_native PRIVATE /utf-8)
        target_compile_options(dfw-core PRIVATE /utf-8)
        target_compile_options(dfw-platform-win PRIVATE /utf-8)
    else()
        target_compile_options(dfw_native PRIVATE -finput-charset=UTF-8 -fexec-charset=UTF-8)
    endif()
    if(MINGW)
        target_link_options(dfw_native PRIVATE -static)
        target_link_options(DeskFuseSelfTest PRIVATE -static)
    endif()
    add_executable(deskfuse-devhost src/app/devhost.cpp)
    target_link_libraries(deskfuse-devhost PRIVATE dfw-core)
    add_library(dfw-platform-dev STATIC src/platform/platform_dev.cpp)
    target_link_libraries(dfw-platform-dev PUBLIC dfw-core)
    target_link_libraries(deskfuse-devhost PRIVATE dfw-platform-dev)
    if(MINGW)
        target_link_options(deskfuse-devhost PRIVATE -static)
    endif()
else()
    find_package(OpenSSL REQUIRED)
    target_link_libraries(dfw-core PUBLIC OpenSSL::SSL OpenSSL::Crypto)
    add_library(dfw-platform-dev STATIC src/platform/platform_dev.cpp)
    target_include_directories(dfw-platform-dev PUBLIC src)
    target_link_libraries(dfw-platform-dev PUBLIC dfw-core)
    add_executable(deskfuse-devhost src/app/devhost.cpp)
    target_link_libraries(deskfuse-devhost PRIVATE dfw-platform-dev)
    if(MINGW)
        target_link_options(deskfuse-devhost PRIVATE -static)
    endif()
endif()

enable_testing()
add_executable(dfw-tests tests/wire_tests.cpp)
target_link_libraries(dfw-tests PRIVATE dfw-core)
if(MSVC)
    target_compile_options(dfw-tests PRIVATE /utf-8)
endif()
add_test(NAME dfw-tests COMMAND dfw-tests)
add_test(NAME dfw-file-shelf-setting COMMAND dfw-tests --file-shelf-setting)
