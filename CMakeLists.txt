cmake_minimum_required(VERSION 3.20)
project(YangTreeView VERSION 1.0.1 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla headers (read-only; NO host changes).
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

# Upstream code (rogersacchelli/YangTreeView 7c3d10e, v1.2.1): yang_core (the
# YANG parser + HTML tree generator), template_html.h / viewer_template.html
# (the entire UI), udl_xml.h (the YANG syntax-highlighting UDL) and
# cli_main.cpp are VERBATIM (one #ifdef __APPLE__ for the CLI's --open).
# DockPanelMac replaces the Windows WebView2 dock_panel with WKWebView;
# YangTreeView.mm is src/plugin.cpp translated to the macOS plugin API.
add_library(YangTreeView SHARED
    src/YangTreeView.mm
    src/DockPanelMac.mm
    src/yang_core.cpp)
target_include_directories(YangTreeView PRIVATE src ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(YangTreeView PRIVATE "-framework Cocoa" "-framework WebKit")
target_compile_options(YangTreeView PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(YangTreeView PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(YangTreeView PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# ── yang2html CLI (same engine without the editor; also the test renderer) ─
add_executable(yang2html src/cli_main.cpp src/yang_core.cpp)
target_include_directories(yang2html PRIVATE src)

# ── Tests ────────────────────────────────────────────────────────────────
enable_testing()

# Engine render checks over the upstream sample modules.
add_executable(ytv_core_tests tests/CoreRenderTests.cpp src/yang_core.cpp)
target_include_directories(ytv_core_tests PRIVATE src)
add_test(NAME ytv_core_tests COMMAND ytv_core_tests "${CMAKE_SOURCE_DIR}/tests")

# Upstream NETCONF request-builder checks (node half; skips cleanly if node
# is missing).
add_test(NAME ytv_netconf_node
         COMMAND "${CMAKE_SOURCE_DIR}/tests/run_netconf_node.sh" "$<TARGET_FILE:yang2html>")

# Install layout (loader rule: <folder>/<folder>.dylib).
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/YangTreeView"
    CACHE PATH "Install folder of the plugin")
install(TARGETS YangTreeView DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES "${CMAKE_SOURCE_DIR}/LICENSE" DESTINATION "${PLUGIN_INSTALL_DIR}")
