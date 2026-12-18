// YangTreeView - docked viewer panel (macOS)
// WKWebView inside a Nextpad++ docking panel showing the same HTML page the
// browser mode opens, so look and behaviour are identical. macOS counterpart
// of the Windows dock_panel.{hpp,cpp} (WebView2); the panel API is kept
// name-compatible so plugin code reads the same as upstream.
//
// Differences from the WebView2 version, all deliberate:
//  * No runtimeVersion()/onFailure: WebKit is part of macOS, it cannot be
//    missing, and WKWebView creation is synchronous.
//  * No onAccelerator: macOS menu key equivalents (the plugin's ⌘⌥Y) fire
//    through the menu bar even while the web view has focus.
//  * No defer(): WKScriptMessageHandler already delivers on the main thread,
//    outside any WebKit event we must not re-enter.
//  * Pages load as file:// URLs from pagesDir (the template carries its own
//    clipboard/localStorage fallbacks for file pages); the Windows build
//    needed a virtual https host only because of WebView2 limitations.
#pragma once

#include <filesystem>
#include <functional>
#include <string>

#include "NppPluginInterfaceMac.h"

namespace dock {

namespace fs = std::filesystem;

struct Config {
    NppData npp{};               // host handles + sendMessage
    int dlgId = 0;               // FuncItem index the host reruns to restore the panel
    fs::path pagesDir;           // folder holding the rendered pages
    std::function<void(const std::string&)> log;        // diagnostics (may be empty)
    // A string posted by the page (chrome.webview.postMessage shim), e.g. "popout".
    std::function<void(const std::string& msg)> onMessage;
};

// Call once before the first show().
void configure(const Config& cfg);

// Shows the panel (registering it with the host the first time) and displays
// `page`, a file inside cfg.pagesDir. `caption` is accepted for upstream API
// parity; this host ignores the caption suffix (pszAddInfo).
// Returns false if the panel could not be created.
bool show(const fs::path& page, const std::string& caption);

void hide();
bool isVisible();

// Host theme changed: updates the panel background and tells the page.
void themeChanged();

// Banner text in the page (empty clears it), e.g. why an automatic refresh failed.
void postStatus(const std::string& text);

// NPPN_SHUTDOWN: drop the web view before the host tears down its windows.
void shutdown();

}  // namespace dock
