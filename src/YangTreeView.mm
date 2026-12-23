// YangTreeView - Nextpad++ (macOS) plugin
// Plugins > YANG Tree View > Show YANG tree (⌘⌥Y)
// Renders the module in the active tab (unsaved edits included) as an
// interactive HTML tree, shown in a docked panel (WKWebView) or the default
// browser. macOS port of rogersacchelli/YangTreeView v1.2.1 (7c3d10e);
// src/plugin.cpp translated to the Nextpad++ macOS plugin API. The parser +
// HTML generator (yang_core) and the viewer page are upstream VERBATIM.
//
// Port notes (differences from the Windows build, all deliberate):
//  * Strings are UTF-8 throughout (no widen/narrow layer); the host's
//    Scintilla buffers are always UTF-8 on macOS.
//  * NPPM_DOOPEN and NPPM_MENUCOMMAND are asynchronous on this host, so
//    "jump to source" and "open request in new tab" wait for the buffer
//    switch with a short main-queue retry loop (NppDocShare pattern).
//  * NPPM_SETCURRENTLANGTYPE is not dispatched here; the new-tab XML type is
//    set with NPPM_SETBUFFERLANGTYPE on the current buffer id instead.
//  * NPPN_DARKMODECHANGED is not emitted; the panel restyles itself from
//    -viewDidChangeEffectiveAppearance (see DockPanelMac.mm).
//  * The page's "focus-editor" (Esc) sends NPPM_FOCUSEDITOR (host 1.1.5+);
//    older hosts return 0 and it stays a no-op.
//  * YANG_MODPATH uses ':' as separator (the upstream CLI already does on
//    non-Windows); ';' is still accepted.

#import <Cocoa/Cocoa.h>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <string>
#include <vector>

#include "DockPanelMac.hpp"
#include "udl_xml.h"
#include "version.h"
#include "yang_core.hpp"

#undef SendMessage

namespace fs = std::filesystem;
using namespace yang2html;

static const char kPluginName[] = "YANG Tree View";
static const char kIniName[] = "YangTreeView.ini";

NppData nppData;

static intptr_t npp(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, wParam, lParam);
}

// Routes to the CURRENT editor (both sentinel handles do on this host).
static intptr_t execute(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0) {
    return nppData._sendMessage(nppData._scintillaMainHandle, msg, wParam, lParam);
}

typedef const void* NppBuffer;
static NppBuffer currentBufferID() { return (NppBuffer)npp(NPPM_GETCURRENTBUFFERID); }

static const int IDM_FILE_NEW_CMD = 41001;  // menuCmdID.h: IDM_FILE(41000) + 1
static const int kLangTypeXml = 9;          // LangType L_XML (Windows enum value)

// ⌃⌥Y — the literal Windows chord (Ctrl+Alt+Y). Deliberately not ⌘⌥Y: that
// is a popular user-remap target (e.g. Summary on the dev machine), and the
// host drops a plugin default any existing menu item claims.
static ShortcutKey g_skShow = {true, true, false, false, 'Y'};
static FuncItem g_funcs[9];
static const int kShowTreeIdx = 0;  // also the docking dlgID the host reruns on restore
static const int kDockIdx = 3;      // "Use docked panel" (checkable)
static const int kFollowIdx = 4;    // "Panel follows active tab" (checkable)

// Settings, stored in YangTreeView.ini next to the search paths.
struct Settings {
    bool docked = true;  // panel=docked|browser: what Show YANG tree opens
    bool follow = true;  // follow=yes|no: refresh on save / follow the active .yang tab
};
static Settings g_set;
static bool g_ready = false;  // NPPN_READY received

// ------------------------------------------------------------------------- //
// helpers
// ------------------------------------------------------------------------- //

// Self-test mode (no interactive desktop): when YANGTREEVIEW_SELFTEST names a
// file, alerts are appended to it instead of shown (answer: Yes), and no
// browser is launched.
static const char* selftestLog() {
    const char* p = getenv("YANGTREEVIEW_SELFTEST");
    return (p && *p) ? p : nullptr;
}

static void logLine(const std::string& text) {
    if (const char* log = selftestLog()) {
        std::ofstream o(fs::path(log), std::ios::binary | std::ios::app);
        o << text << "\n";
    }
}

enum class Icon { info, warning, error, question };

// Returns true for "Yes" (question style shows Yes/No; the rest only OK).
static bool box(const std::string& text, Icon icon) {
    if (selftestLog()) {
        std::string line = text;
        for (auto& c : line)
            if (c == '\n' || c == '\r') c = ' ';
        logLine("[MessageBox] " + line);
        return true;
    }
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = @(kPluginName);
    a.informativeText = @(text.c_str()) ?: @"";
    a.alertStyle = (icon == Icon::error) ? NSAlertStyleCritical
                                         : (icon == Icon::warning ? NSAlertStyleWarning : NSAlertStyleInformational);
    if (icon == Icon::question) {
        [a addButtonWithTitle:@"Yes"];
        [a addButtonWithTitle:@"No"];
        return [a runModal] == NSAlertFirstButtonReturn;
    }
    [a addButtonWithTitle:@"OK"];
    [a runModal];
    return true;
}

static void msg(const std::string& text, Icon icon = Icon::info) { box(text, icon); }

static fs::path pluginsConfigDir() {
    char buf[4096] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof buf, (intptr_t)buf);
    return fs::path(buf);
}

static fs::path configIni() { return pluginsConfigDir() / kIniName; }

// Folder holding config.xml, userDefineLangs/ etc.
static fs::path nppSettingsDir() {
    char buf[4096] = {0};
    intptr_t n = npp(NPPM_GETNPPSETTINGSDIRPATH, sizeof buf, (intptr_t)buf);
    if (n > 0 && buf[0]) return fs::path(buf);
    // fallback: plugins config dir is <settings>/plugins/Config
    return pluginsConfigDir().parent_path().parent_path();
}

static const char kDefaultIni[] =
    "# YANG Tree View - search paths for imported / included modules, and settings\n"
    "#\n"
    "# One folder per line (searched recursively). The folder of the current\n"
    "# file is always searched (3 levels deep), and so is the YANG_MODPATH\n"
    "# environment variable (':' separated).\n"
    "#\n"
    "# Examples:\n"
    "# /Users/me/yang/openconfig/release/models\n"
    "# /Users/me/yang/nokia/7x50_YangModels\n"
    "# /Volumes/share/yang\n"
    "#\n"
    "# Settings (also in the Plugins > YANG Tree View menu; saving this file applies them):\n"
    "#   panel=docked   Show YANG tree opens the panel docked in Nextpad++\n"
    "#   panel=browser  Show YANG tree opens the default browser\n"
    "#   follow=yes     the panel refreshes on save and follows the active .yang tab\n"
    "#   follow=no      the panel only changes on Show YANG tree\n"
    "panel=docked\n"
    "follow=yes\n";

static std::string trimLower(std::string s) {
    while (!s.empty() && (s.back() == '\r' || s.back() == ' ' || s.back() == '\t')) s.pop_back();
    size_t b = s.find_first_not_of(" \t");
    s = b == std::string::npos ? "" : s.substr(b);
    for (auto& c : s) c = (char)tolower((unsigned char)c);
    return s;
}

// "panel=..." / "follow=..." (anything else is a search path, as upstream)
static bool settingLine(const std::string& line, std::string& key, std::string& value) {
    size_t eq = line.find('=');
    if (eq == std::string::npos) return false;
    key = trimLower(line.substr(0, eq));
    if (key != "panel" && key != "follow") return false;
    value = trimLower(line.substr(eq + 1));
    return true;
}

static std::vector<std::string> iniLines() {
    std::vector<std::string> out;
    std::ifstream in(configIni(), std::ios::binary);
    std::string line;
    while (std::getline(in, line)) {
        if (out.empty() && line.size() >= 3 && (unsigned char)line[0] == 0xEF) line.erase(0, 3);  // BOM
        out.push_back(line);
    }
    return out;
}

static void loadSettings() {
    g_set = Settings{};
    for (const auto& raw : iniLines()) {
        std::string t = trimLower(raw), k, v;
        if (t.empty() || t[0] == '#' || t[0] == ';' || !settingLine(t, k, v)) continue;
        bool no = v == "no" || v == "false" || v == "0" || v == "off";
        if (k == "panel") g_set.docked = v != "browser";
        else if (k == "follow") g_set.follow = !no;
    }
}

// Sets key=value in the ini, keeping everything else (creates it from the template).
static void saveSetting(const char* key, const char* value) {
    fs::path ini = configIni();
    std::error_code ec;
    std::vector<std::string> lines;
    if (fs::exists(ini, ec)) {
        lines = iniLines();
    } else {
        std::string t = kDefaultIni;
        for (size_t p = 0, q; p < t.size(); p = q + 1) {
            q = t.find('\n', p);
            if (q == std::string::npos) q = t.size();
            lines.push_back(t.substr(p, q - p));
        }
        if (!lines.empty() && lines.back().empty()) lines.pop_back();
    }
    bool done = false;
    for (auto& l : lines) {
        std::string t = trimLower(l), k, v;
        if (!t.empty() && t[0] != '#' && t[0] != ';' && settingLine(t, k, v) && k == key) {
            l = std::string(key) + "=" + value;
            done = true;
        }
    }
    if (!done) lines.push_back(std::string(key) + "=" + value);
    fs::create_directories(ini.parent_path(), ec);
    std::ofstream o(ini, std::ios::binary | std::ios::trunc);
    for (const auto& l : lines) {
        std::string t = l;
        while (!t.empty() && t.back() == '\r') t.pop_back();  // normalize old CRLF copies
        o << t << '\n';
    }
}

static std::vector<fs::path> iniPaths() {
    std::vector<fs::path> out;
    std::ifstream in(configIni(), std::ios::binary);
    if (!in) return out;
    std::string line;
    bool first = true;
    while (std::getline(in, line)) {
        if (first && line.size() >= 3 && (unsigned char)line[0] == 0xEF) line.erase(0, 3);  // BOM
        first = false;
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t')) line.pop_back();
        size_t s = line.find_first_not_of(" \t");
        if (s == std::string::npos) continue;
        line = line.substr(s);
        if (line[0] == '#' || line[0] == ';') continue;
        std::string k, v;
        if (settingLine(line, k, v)) continue;
        if (line.rfind("path=", 0) == 0) line = line.substr(5);
        if (line.size() >= 2 && line.front() == '"' && line.back() == '"') line = line.substr(1, line.size() - 2);
        out.push_back(fs::path(line));
    }
    return out;
}

static std::string sanitize(std::string s) {
    for (auto& c : s)
        if (strchr("<>:\"/\\|?* ", c) || (unsigned char)c < 32) c = '_';
    return s.empty() ? "module" : s;
}

// ------------------------------------------------------------------------- //
// commands
// ------------------------------------------------------------------------- //

static fs::path pagesDir() {
    const char* tmp = [NSTemporaryDirectory() fileSystemRepresentation];
    return fs::path(tmp ? tmp : "/tmp") / "yang2html";
}

static void openInBrowser(const fs::path& page) {
    if (selftestLog()) { logLine("[Browser] " + page.u8string()); return; }  // tests: no browser
    NSURL* url = [NSURL fileURLWithPath:@(page.u8string().c_str())];
    if (![[NSWorkspace sharedWorkspace] openURL:url])
        msg("Tree written to:\n" + page.u8string() + "\n\nbut no browser could be started.", Icon::warning);
}

static bool writeFile(const fs::path& out, const std::string& data) {
    std::error_code ec;
    fs::create_directories(out.parent_path(), ec);
    std::ofstream o(out, std::ios::binary | std::ios::trunc);
    if (!o) return false;
    o.write(data.data(), (std::streamsize)data.size());
    return (bool)o;
}

// Page shown in the panel when it is restored at startup but the active tab
// doesn't render (not YANG, or a syntax error). Upstream page with the macOS
// shortcut; the chrome.webview theme listener works through the panel shim.
static std::string placeholderHtml(const std::string& why) {
    std::string w;
    for (char c : why) {
        if (c == '<') w += "&lt;"; else if (c == '>') w += "&gt;"; else if (c == '&') w += "&amp;"; else w += c;
    }
    return "<!DOCTYPE html><html><head><meta charset='utf-8'><title>YANG Tree View</title><style>"
           ":root{--bg:#fff;--fg:#1d2330;--muted:#6b7280}html.dark{--bg:#1e1f22;--fg:#d7dae0;--muted:#8b919c}"
           "body{margin:0;padding:24px;background:var(--bg);color:var(--fg);font:13px/1.5 system-ui,sans-serif}"
           "kbd{font:12px Menlo,monospace;border:1px solid var(--muted);border-radius:3px;padding:0 4px}"
           "p.why{color:var(--muted);white-space:pre-wrap}</style><script>"
           "var r=document.documentElement,q=new URLSearchParams(location.search).get('theme');"
           "function s(d){r.classList.toggle('dark',!!d)}"
           "if(q)s(q==='dark');else try{var t=localStorage.getItem('yang2html-theme');"
           "s(t==='dark'||(!t&&matchMedia('(prefers-color-scheme: dark)').matches))}catch(e){}"
           "if(window.chrome&&chrome.webview)chrome.webview.addEventListener('message',function(e){"
           "if(e.data&&e.data.type==='theme')s(e.data.dark)});</script></head><body>"
           "<p>Open a YANG module and press <kbd>\xE2\x8C\x83\xE2\x8C\xA5Y</kbd> to show its tree here.</p>"
           "<p class='why'>" + w + "</p></body></html>";
}

static std::string currentFullPath() {
    char buf[4096] = {0};
    npp(NPPM_GETFULLCURRENTPATH, sizeof buf, (intptr_t)buf);
    return buf;
}

// Renders the active tab into <tmp>/yang2html/<name>.html.
// quiet: no alerts and no caret jump (automatic refresh, panel restored at startup).
// unchanged (optional): set when the page equals the one last shown in the panel.
static size_t g_shownHash = 0;  // hash of the page last shown in the panel
static size_t g_lastHash = 0;   // hash of the page last rendered
static fs::path g_shownPage;

static bool renderActiveTab(bool quiet, fs::path& out, std::string& caption, std::string* error = nullptr,
                            bool* unchanged = nullptr) {
    intptr_t len = execute(SCI_GETLENGTH);
    std::string text((size_t)len + 1, '\0');
    execute(SCI_GETTEXT, (uintptr_t)len + 1, (intptr_t)&text[0]);
    text.resize((size_t)len);
    // Host Scintilla documents are always UTF-8 on macOS; no codepage branch.

    fs::path src(currentFullPath());

    std::vector<SearchDir> dirs;
    if (src.is_absolute() && src.has_parent_path()) dirs.push_back({src.parent_path(), 3});
    for (const auto& p : iniPaths()) dirs.push_back({p, 50});
    if (const char* mp = getenv("YANG_MODPATH")) {
        std::string s(mp), cur;
        for (size_t i = 0; i <= s.size(); ++i) {
            if (i == s.size() || s[i] == ':' || s[i] == ';') {
                if (!cur.empty()) dirs.push_back({fs::path(cur), 50});
                cur.clear();
            } else {
                cur += s[i];
            }
        }
    }

    RenderOptions ro;
    ro.includePaths = true;    // lets the panel open a node's file at its line
    ro.includeNetconf = true;  // NETCONF request builder in the panel
    RenderResult r = render(text, src, dirs, ro);

    if (!r.ok) {
        if (error) *error = r.error;
        if (!quiet) {
            if (r.errorLine > 0) execute(SCI_GOTOLINE, (uintptr_t)(r.errorLine - 1));
            msg("Could not parse this YANG module:\n\n" + r.error, Icon::error);
        }
        return false;
    }

    std::string stem = src.stem().u8string();
    if (stem.empty()) stem = r.module;
    out = pagesDir() / (sanitize(stem) + ".html");
    caption = r.module;
    size_t h = std::hash<std::string>{}(r.html);
    if (unchanged) *unchanged = (h == g_shownHash && out == g_shownPage);
    if (unchanged && *unchanged) return true;  // the panel already shows exactly this
    if (!writeFile(out, r.html)) {
        if (error) *error = "cannot write " + out.u8string();
        if (!quiet) msg("Cannot write " + out.u8string(), Icon::error);
        return false;
    }
    g_lastHash = h;
    return true;
}

static void onPanelMessage(const std::string& m);

static void configureDock() {
    static bool done = false;
    if (done) return;
    done = true;
    dock::Config c;
    c.npp = nppData;
    c.dlgId = kShowTreeIdx;
    c.pagesDir = pagesDir();
    c.log = logLine;
    c.onMessage = onPanelMessage;
    dock::configure(c);
}

static fs::path g_lastPage;  // for pop-out / the browser fallback

// Messages posted by the page in the panel.
static bool g_following = true;  // automatic refresh; off while we open a file ourselves
static bool g_closing = false;   // the host is closing its files (no refreshes)

// Runs fn on the main queue after the host finished an async command
// (NPPM_DOOPEN / NPPM_MENUCOMMAND), as soon as `ready` reports true.
// Gives up silently after `tries` x 50 ms (NppDocShare retry pattern).
static void afterAsyncHost(std::function<bool()> ready, std::function<void()> fn, int tries = 20) {
    if (ready()) { fn(); return; }
    if (tries <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        afterAsyncHost(ready, fn, tries - 1);
    });
}

static void scrollToLine(int line) {
    int l = line - 1;
    execute(SCI_ENSUREVISIBLEENFORCEPOLICY, (uintptr_t)l);  // unfold
    // show the line in the upper third of the view, caret on it
    int onScreen = (int)execute(SCI_LINESONSCREEN);
    int vis = (int)execute(SCI_VISIBLEFROMDOCLINE, (uintptr_t)l);
    execute(SCI_SETFIRSTVISIBLELINE, (uintptr_t)std::max(0, vis - onScreen / 3));
    execute(SCI_GOTOLINE, (uintptr_t)l);
}

// "goto<TAB>path<TAB>line" from the details pane: open the file at that line.
static void gotoSource(const std::string& path, int line) {
    fs::path p(path);
    std::error_code ec;
    if (!p.is_absolute() || line < 1 || !fs::is_regular_file(p, ec)) return;
    if (fs::equivalent(fs::path(currentFullPath()), p, ec)) {
        scrollToLine(line);
        return;
    }
    g_following = false;  // keep the panel on the module being browsed
    npp(NPPM_DOOPEN, 0, (intptr_t)p.c_str());  // async on this host
    std::string want = p.u8string();
    afterAsyncHost(
        [want] {
            std::error_code e;
            return fs::equivalent(fs::path(currentFullPath()), fs::path(want), e);
        },
        [line] {
            scrollToLine(line);
            g_following = true;
        });
    // If the open never lands (file vanished), re-enable following anyway.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        g_following = true;
    });
}

// "newdoc<TAB>text" (NETCONF request builder): a new tab with the text, as XML.
static void openInNewTab(const std::string& text) {
    NppBuffer before = currentBufferID();
    npp(NPPM_MENUCOMMAND, 0, IDM_FILE_NEW_CMD);  // async on this host
    std::string body = text;
    afterAsyncHost(
        [before] { return currentBufferID() != before; },
        [body] {
            // the page uses \n; follow the new document's line endings
            int eol = (int)execute(SCI_GETEOLMODE);  // 0 CRLF, 1 CR, 2 LF
            std::string t;
            for (char c : body) {
                if (c == '\r') continue;
                if (c == '\n') t += eol == 0 ? "\r\n" : eol == 1 ? "\r" : "\n";
                else t += c;
            }
            execute(SCI_SETTEXT, 0, (intptr_t)t.c_str());
            npp(NPPM_SETBUFFERLANGTYPE, (uintptr_t)currentBufferID(), kLangTypeXml);
        });
}

static void onPanelMessage(const std::string& m) {
    if (m.rfind("newdoc\t", 0) == 0) {
        openInNewTab(m.substr(7));
    } else if (m.rfind("goto\t", 0) == 0) {
        size_t t2 = m.find('\t', 5);
        if (t2 != std::string::npos) gotoSource(m.substr(5, t2 - 5), atoi(m.c_str() + t2 + 1));
    } else if (m == "popout") {
        if (!g_lastPage.empty()) openInBrowser(g_lastPage);
    } else if (m == "focus-editor") {
        // Host 1.1.5+ answers NPPM_FOCUSEDITOR (returns 1 and moves key
        // focus to the current editor); older hosts return 0 and Esc stays
        // a no-op in the panel, as before.
        npp(NPPM_FOCUSEDITOR);
    }
}

static bool g_restorePending = false;  // panel restored before NPPN_READY

static bool activeTabIsYangFile() {
    fs::path p(currentFullPath());
    std::string ext = p.extension().u8string();
    for (auto& c : ext) c = (char)tolower((unsigned char)c);
    return ext == ".yang";
}

// quiet: panel restored at startup - never an alert, a caret jump or the browser;
// if the active tab doesn't render, the panel shows a placeholder page instead.
// Save / tab switch while the panel is visible: re-render quietly. Keeps the last
// good tree (with a banner) on errors, and doesn't reload when nothing changed.
static void autoRefresh() {
    if (!g_ready || !g_set.follow || !g_following || g_closing || !dock::isVisible() || !activeTabIsYangFile()) return;
    try {
        fs::path out;
        std::string caption;
        std::string error;
        bool unchanged = false;
        if (!renderActiveTab(true, out, caption, &error, &unchanged)) {
            dock::postStatus("Not updated: " + error);
            return;
        }
        if (unchanged) { dock::postStatus(""); return; }
        g_lastPage = out;
        configureDock();
        if (dock::show(out, caption)) { g_shownHash = g_lastHash; g_shownPage = out; }
    } catch (...) {
    }
}

static void showTreeInPanel(bool quiet) {
    fs::path out;
    std::string caption;
    std::string error;
    if (!renderActiveTab(quiet, out, caption, &error)) {
        if (!quiet) return;
        out = pagesDir() / "_yangtreeview_start.html";
        caption.clear();
        if (!writeFile(out, placeholderHtml(activeTabIsYangFile() ? error : ""))) return;
    }
    g_lastPage = out;
    configureDock();
    if (dock::show(out, caption)) { g_shownHash = g_lastHash; g_shownPage = out; }
    else if (!quiet) openInBrowser(out);
}

// NPPN_READY: the buffers are loaded now, so render what a restored panel should show.
static void finishRestore() {
    if (!g_restorePending) return;
    g_restorePending = false;
    try {
        showTreeInPanel(true);
    } catch (...) {
    }
}

// ⌘⌥Y: show the tree in the docked panel (panel=browser: the browser).
static void cmdShowInBrowser();

static void cmdShowTree() {
    try {
        if (!g_set.docked) {                  // panel=browser
            if (g_ready) cmdShowInBrowser();  // (never open a browser at startup)
            return;
        }
        // Session restore safety: should the host ever rerun this command
        // before the files are loaded, show a placeholder and render at READY.
        // (This host restores panels after NPPN_READY, so normally g_ready
        // is already true here.)
        if (!g_ready) {
            g_restorePending = true;
            fs::path out = pagesDir() / "_yangtreeview_start.html";
            if (!writeFile(out, placeholderHtml(""))) return;
            g_lastPage = out;
            configureDock();
            dock::show(out, "");
            return;
        }
        showTreeInPanel(false);
    } catch (const std::exception& e) {
        msg(std::string("Unexpected error: ") + e.what(), Icon::error);
    } catch (...) {
        msg("Unexpected error.", Icon::error);
    }
}

static void cmdShowInBrowser() {
    try {
        fs::path out;
        std::string caption;
        if (renderActiveTab(false, out, caption)) openInBrowser(out);
    } catch (const std::exception& e) {
        msg(std::string("Unexpected error: ") + e.what(), Icon::error);
    } catch (...) {
        msg("Unexpected error.", Icon::error);
    }
}

static bool fileDefinesYang(const fs::path& p) {
    std::ifstream in(p, std::ios::binary);
    std::string s((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    for (auto& c : s) c = (char)tolower((unsigned char)c);
    return s.find("<userlang name=\"yang") != std::string::npos;
}

static void cmdInstallSyntax() {
    try {
        fs::path settings = nppSettingsDir();
        fs::path dir = settings / "userDefineLangs";
        fs::path target = dir / "YANG.xml";
        bool dark = npp(NPPM_ISDARKMODEENABLED) != 0;
        std::error_code ec;

        // other definitions of a "YANG" language confuse the Language menu
        std::string others;
        if (fs::is_directory(dir, ec))
            for (const auto& e : fs::directory_iterator(dir, ec)) {
                if (e.path() == target || e.path().extension() != ".xml") continue;
                if (fileDefinesYang(e.path())) others += "\n  " + e.path().u8string();
            }
        if (fs::exists(settings / "userDefineLang.xml", ec) && fileDefinesYang(settings / "userDefineLang.xml"))
            others += "\n  " + (settings / "userDefineLang.xml").u8string() +
                      "  (remove it via Language > User Defined Language > Define your language)";

        if (fs::exists(target, ec) &&
            !box("YANG syntax highlighting is already installed:\n" + target.u8string() + "\n\nReplace it with the " +
                     (dark ? "dark" : "light") + " colour scheme?",
                 Icon::question))
            return;

        fs::create_directories(dir, ec);
        {
            std::ofstream o(target, std::ios::binary | std::ios::trunc);
            if (!o) {
                msg("Cannot write " + target.u8string(), Icon::error);
                return;
            }
            const char* xml = dark ? kUdlDark : kUdlLight;
            o.write(xml, (std::streamsize)strlen(xml));
        }
        std::string text = std::string("YANG syntax highlighting installed (") + (dark ? "dark" : "light") +
                           " colours):\n" + target.u8string() +
                           "\n\nRestart Nextpad++ to activate it. Files ending in .yang will then be "
                           "highlighted automatically, with folding on { } blocks.\n\n"
                           "Tip: after switching between light and dark mode, run this command again.";
        if (!others.empty())
            text += "\n\nNote: other YANG language definitions were found and may conflict:" + others;
        msg(text, others.empty() ? Icon::info : Icon::warning);
    } catch (const std::exception& e) {
        msg(std::string("Unexpected error: ") + e.what(), Icon::error);
    }
}

static void setCheck(int idx, bool on) {
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)g_funcs[idx]._cmdID, on ? 1 : 0);
}

static void applySettings() {
    setCheck(kDockIdx, g_set.docked);
    setCheck(kFollowIdx, g_set.follow);
    // browser mode: close the panel, so the host doesn't restore it at the next start
    if (!g_set.docked) dock::hide();
}

static void cmdToggleDock() {
    g_set.docked = !g_set.docked;
    saveSetting("panel", g_set.docked ? "docked" : "browser");
    applySettings();
}

static void cmdToggleFollow() {
    g_set.follow = !g_set.follow;
    saveSetting("follow", g_set.follow ? "yes" : "no");
    applySettings();
}

// NPPN_FILESAVED for YangTreeView.ini (edited via "Search paths..."): apply its settings.
static bool reloadSettingsIfIni(uintptr_t bufferId) {
    char buf[4096] = {0};
    if (npp(NPPM_GETFULLPATHFROMBUFFERID, bufferId, (intptr_t)buf) <= 0 || !buf[0]) return false;
    std::error_code ec;
    if (!fs::equivalent(fs::path(buf), configIni(), ec)) return false;
    loadSettings();
    applySettings();
    return true;
}

static void cmdSearchPaths() {
    fs::path ini = configIni();
    std::error_code ec;
    if (!fs::exists(ini, ec)) {
        fs::create_directories(ini.parent_path(), ec);
        std::ofstream o(ini, std::ios::binary);
        o << kDefaultIni;
    }
    npp(NPPM_DOOPEN, 0, (intptr_t)ini.c_str());
}

static void cmdAbout() {
    msg(std::string("YANG Tree View ") + YTV_VERSION_STR + " for Nextpad++ (macOS)\n"
        "Engine and viewer: upstream YangTreeView " YTV_UPSTREAM_STR " by Roger Sacchelli.\n\n"
        "Renders the YANG module in the active tab as an interactive, collapsible "
        "tree in a docked panel (\xE2\x8C\x83\xE2\x8C\xA5Y) or in your browser. In the "
        "panel, click a node's file : line to jump to its source.\n\n"
        "Groupings used via 'uses' are resolved from the module, its submodules and "
        "imported modules found in the file's folder, the folders listed under "
        "'Search paths and settings...', and YANG_MODPATH.\n\n"
        "Plugins > YANG Tree View > Install YANG syntax highlighting adds colouring "
        "and folding for .yang files.\n\n"
        "https://github.com/rogersacchelli/YangTreeView");
}

// ------------------------------------------------------------------------- //
// Nextpad++ plugin interface
// ------------------------------------------------------------------------- //

static void setItem(int i, const char* name, PFUNCPLUGINCMD fn, ShortcutKey* sk, bool checked = false) {
    strncpy(g_funcs[i]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
    g_funcs[i]._itemName[NPP_MENU_ITEM_SIZE - 1] = 0;
    g_funcs[i]._pFunc = fn;
    g_funcs[i]._init2Check = checked;
    g_funcs[i]._pShKey = sk;
}

NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    loadSettings();
    memset(g_funcs, 0, sizeof g_funcs);
    setItem(kShowTreeIdx, "Show YANG tree", cmdShowTree, &g_skShow);
    setItem(1, "Show YANG tree in browser", cmdShowInBrowser, nullptr);
    setItem(2, "", nullptr, nullptr);  // separator
    setItem(kDockIdx, "Use docked panel", cmdToggleDock, nullptr, g_set.docked);
    setItem(kFollowIdx, "Panel follows active tab", cmdToggleFollow, nullptr, g_set.follow);
    setItem(5, "", nullptr, nullptr);  // separator
    setItem(6, "Install YANG syntax highlighting", cmdInstallSyntax, nullptr);
    setItem(7, "Search paths and settings...", cmdSearchPaths, nullptr);
    setItem(8, "About", cmdAbout, nullptr);
}

NPP_EXPORT const char* getName(void) { return kPluginName; }

NPP_EXPORT FuncItem* getFuncsArray(int* nbF) {
    *nbF = (int)(sizeof g_funcs / sizeof g_funcs[0]);
    return g_funcs;
}

NPP_EXPORT void beNotified(SCNotification* n) {
    if (!n || (void*)n->nmhdr.hwndFrom != (void*)nppData._nppHandle) return;
    switch (n->nmhdr.code) {
        case NPPN_READY:
            g_ready = true;
            applySettings();  // menu checkmarks reflect the ini
            finishRestore();
            break;
        case NPPN_SHUTDOWN: dock::shutdown(); break;
        case NPPN_BEFORESHUTDOWN: g_closing = true; break;
        case NPPN_CANCELSHUTDOWN: g_closing = false; break;  // not emitted by this host today; harmless
        case NPPN_FILESAVED:
            if (reloadSettingsIfIni(n->nmhdr.idFrom)) break;
            autoRefresh();
            break;
        case NPPN_BUFFERACTIVATED: autoRefresh(); break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t /*message*/, uintptr_t /*wParam*/, intptr_t /*lParam*/) {
    return 1;
}
