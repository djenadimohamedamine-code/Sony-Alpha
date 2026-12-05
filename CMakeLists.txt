cmake_minimum_required(VERSION 3.22)

# Compatibilite CMake 4.x avec d'eventuels sous-projets FetchContent plus anciens
set(CMAKE_POLICY_VERSION_MINIMUM 3.5 CACHE STRING "Minimum policy version for FetchContent subprojects")

project(SonyA7R3_Control
    VERSION 1.0.0
    DESCRIPTION "Broadcast Studio Controller for Sony Alpha 7R III (ILCE-7RM3) over Wi-Fi + OpenGL"
    LANGUAGES C CXX
)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

include(FetchContent)

# ==============================================================================
# 1. Dependances legeres via FetchContent
# ==============================================================================

# --- cpp-httplib (HTTP client + streaming Liveview) ---
set(HTTPLIB_USE_OPENSSL_IF_AVAILABLE OFF CACHE BOOL "" FORCE)
set(HTTPLIB_USE_ZLIB_IF_AVAILABLE OFF CACHE BOOL "" FORCE)
set(HTTPLIB_USE_BROTLI_IF_AVAILABLE OFF CACHE BOOL "" FORCE)
set(HTTPLIB_USE_ZSTD_IF_AVAILABLE OFF CACHE BOOL "" FORCE)
set(HTTPLIB_TEST OFF CACHE BOOL "" FORCE)
set(HTTPLIB_INSTALL OFF CACHE BOOL "" FORCE)
FetchContent_Declare(
    cpp-httplib
    GIT_REPOSITORY https://github.com/yhirose/cpp-httplib.git
    GIT_TAG        v0.69.0
    GIT_SHALLOW    TRUE
)

# --- nlohmann/json (JSON-RPC 1.0 Camera Remote API) ---
set(JSON_BuildTests OFF CACHE BOOL "" FORCE)
set(JSON_Install OFF CACHE BOOL "" FORCE)
FetchContent_Declare(
    nlohmann_json
    GIT_REPOSITORY https://github.com/nlohmann/json.git
    GIT_TAG        v3.12.0
    GIT_SHALLOW    TRUE
)

# --- GLFW (Fenetre OpenGL 3.3 Core & entrees) ---
set(GLFW_BUILD_DOCS OFF CACHE BOOL "" FORCE)
set(GLFW_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(GLFW_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(GLFW_INSTALL OFF CACHE BOOL "" FORCE)
FetchContent_Declare(
    glfw
    GIT_REPOSITORY https://github.com/glfw/glfw.git
    GIT_TAG        3.4
    GIT_SHALLOW    TRUE
)

# --- Dear ImGui (Branche docking pour console broadcast modulaire) ---
FetchContent_Declare(
    imgui
    GIT_REPOSITORY https://github.com/ocornut/imgui.git
    GIT_TAG        v1.93.1-docking
    GIT_SHALLOW    TRUE
)

# --- stb (stb_image.h pour decodage JPEG rapide) ---
FetchContent_Declare(
    stb
    GIT_REPOSITORY https://github.com/nothings/stb.git
    GIT_TAG        master
    GIT_SHALLOW    TRUE
)

FetchContent_MakeAvailable(cpp-httplib nlohmann_json glfw imgui stb)

# Cible statique Dear ImGui + backends GLFW / OpenGL3
add_library(imgui_lib STATIC
    ${imgui_SOURCE_DIR}/imgui.cpp
    ${imgui_SOURCE_DIR}/imgui_draw.cpp
    ${imgui_SOURCE_DIR}/imgui_tables.cpp
    ${imgui_SOURCE_DIR}/imgui_widgets.cpp
    ${imgui_SOURCE_DIR}/backends/imgui_impl_glfw.cpp
    ${imgui_SOURCE_DIR}/backends/imgui_impl_opengl3.cpp
)
target_include_directories(imgui_lib PUBLIC
    ${imgui_SOURCE_DIR}
    ${imgui_SOURCE_DIR}/backends
)
target_link_libraries(imgui_lib PUBLIC glfw)
target_compile_features(imgui_lib PUBLIC cxx_std_20)

# ==============================================================================
# 2. Cible principale
# ==============================================================================
find_package(OpenGL REQUIRED)

add_executable(SonyA7R3_Control
    src/main.cpp
    src/camera/LiveviewParser.cpp
    src/camera/RcpCameraManager.cpp
    src/camera/SonyBleController.cpp
    src/camera/SonyWifiController.cpp
    src/network/WindowsWifiSwitcher.cpp
    src/video/VideoEngine.cpp
    src/ui/UIController.cpp
)
set_target_properties(SonyA7R3_Control PROPERTIES OUTPUT_NAME "MIMO_ALPHA")

target_include_directories(SonyA7R3_Control PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${stb_SOURCE_DIR}
)

target_link_libraries(SonyA7R3_Control PRIVATE
    httplib::httplib
    nlohmann_json::nlohmann_json
    glfw
    imgui_lib
    OpenGL::GL
)

if(WIN32)
    target_compile_definitions(SonyA7R3_Control PRIVATE
        WIN32_LEAN_AND_MEAN
        NOMINMAX
        _WIN32_WINNT=0x0A00
    )
    target_link_libraries(SonyA7R3_Control PRIVATE
        ws2_32
        gdi32
        wlanapi
    )
endif()

if(MSVC)
    target_compile_options(SonyA7R3_Control PRIVATE /W4 /permissive- /utf-8 /EHsc)
    target_link_libraries(SonyA7R3_Control PRIVATE windowsapp)
else()
    target_compile_options(SonyA7R3_Control PRIVATE -Wall -Wextra -Wpedantic)
    if(MINGW)
        # Lie statiquement les runtimes GCC/C++ pour un executable portable sous Windows
        target_link_options(SonyA7R3_Control PRIVATE -static-libgcc -static-libstdc++)
    endif()
endif()
