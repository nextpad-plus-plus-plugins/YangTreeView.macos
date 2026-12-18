// YangTreeView - docked viewer panel (macOS, WKWebView)
// See DockPanelMac.hpp for the contract and the differences from the
// Windows WebView2 implementation this replaces.
//
// Flow: show() creates the panel NSView + WKWebView once, registers the view
// with NPPM_DMMREGASDCKDLG (lazy, DocShare/SemanticSearch pattern — works
// with session restore because the host reruns FuncItem[dlgID]), then
// NPPM_DMMSHOW and loadFileURL. The viewer template talks to its host
// through `window.chrome.webview` (WebView2's object); a WKUserScript
// injected at document start provides the same object backed by
// webkit.messageHandlers, so the template runs VERBATIM.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

#include "DockPanelMac.hpp"

@class YTVPanelView;

namespace dock {

static Config g_cfg;
static bool g_registered = false;
static bool g_shown = false;  // DMMSHOW'd and not closed/hidden

static void logLine(const std::string& s) {
    if (g_cfg.log) g_cfg.log("[Dock] " + s);
}

static intptr_t npp(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0) {
    if (!g_cfg.npp._sendMessage) return 0;
    return g_cfg.npp._sendMessage(g_cfg.npp._nppHandle, msg, wParam, lParam);
}

static bool darkMode() { return npp(NPPM_ISDARKMODEENABLED) != 0; }

// Background before the page paints (avoids a white flash in dark mode).
// Same colours as the Windows build and the page's own :root/--bg.
static NSColor* backgroundColor() {
    return darkMode() ? [NSColor colorWithSRGBRed:0x1e / 255.0 green:0x1f / 255.0 blue:0x22 / 255.0 alpha:1.0]
                      : [NSColor whiteColor];
}

static void deliverToPage(NSString* jsonObject);

}  // namespace dock

// ─────────────────────────────────────────────────────────────────────────
// Objective-C pieces
// ─────────────────────────────────────────────────────────────────────────

// JS → native: strings sent through the chrome.webview shim.
@interface YTVScriptBridge : NSObject <WKScriptMessageHandler>
@end

// Keeps our pages in the panel, opens external links in the default browser.
@interface YTVNavDelegate : NSObject <WKNavigationDelegate, WKUIDelegate>
@end

// Panel container: paints the theme background, hosts the web view, and
// receives the host's -panelWillClose when the user closes the panel.
@interface YTVPanelView : NSView
@end

static YTVPanelView* gPanelView = nil;
static WKWebView* gWebView = nil;
static YTVScriptBridge* gBridge = nil;
static YTVNavDelegate* gNavDelegate = nil;

@implementation YTVScriptBridge
- (void)userContentController:(WKUserContentController*)ucc didReceiveScriptMessage:(WKScriptMessage*)message {
    (void)ucc;
    if (![message.body isKindOfClass:[NSString class]]) return;
    std::string msg = [(NSString*)message.body UTF8String] ?: "";
    dock::logLine("message: " + msg);
    if (dock::g_cfg.onMessage) dock::g_cfg.onMessage(msg);  // main thread already
}
@end

@implementation YTVNavDelegate
- (void)webView:(WKWebView*)webView
    decidePolicyForNavigationAction:(WKNavigationAction*)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
    (void)webView;
    NSURL* url = action.request.URL;
    // Our own loads (loadFileURL => WKNavigationTypeOther) stay in the panel.
    if (url.isFileURL && action.navigationType == WKNavigationTypeOther) {
        handler(WKNavigationActionPolicyAllow);
        return;
    }
    // Anything the user clicks that leads outside goes to the default browser
    // (the Windows build does the same for non-virtual-host URLs).
    if ([url.scheme isEqualToString:@"http"] || [url.scheme isEqualToString:@"https"]) {
        [[NSWorkspace sharedWorkspace] openURL:url];
        handler(WKNavigationActionPolicyCancel);
        return;
    }
    handler(WKNavigationActionPolicyCancel);
}

// target=_blank and window.open: open externally, never spawn a web view.
- (WKWebView*)webView:(WKWebView*)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration*)configuration
               forNavigationAction:(WKNavigationAction*)action
                    windowFeatures:(WKWindowFeatures*)features {
    (void)webView; (void)configuration; (void)features;
    NSURL* url = action.request.URL;
    if ([url.scheme isEqualToString:@"http"] || [url.scheme isEqualToString:@"https"])
        [[NSWorkspace sharedWorkspace] openURL:url];
    return nil;
}

// Self-test hook (upstream parity): with YANGTREEVIEW_SELFTEST set, run
// YANGTREEVIEW_SELFTEST_SCRIPT once in the first page that finishes loading,
// e.g. to click goto links or drive the NETCONF form, and log the result.
- (void)webView:(WKWebView*)webView didFinishNavigation:(WKNavigation*)navigation {
    (void)navigation;
    static bool ran = false;
    const char* logFile = getenv("YANGTREEVIEW_SELFTEST");
    const char* script = getenv("YANGTREEVIEW_SELFTEST_SCRIPT");
    if (ran || !logFile || !*logFile || !script || !*script) return;
    ran = true;
    [webView evaluateJavaScript:@(script)
              completionHandler:^(id result, NSError* error) {
                dock::logLine(std::string("test script: ") +
                              (error ? std::string("ERROR ") + (error.description.UTF8String ?: "")
                                     : std::string([[NSString stringWithFormat:@"%@", result] UTF8String] ?: "")));
              }];
    dock::logLine("test script started");
}

// Rare (memory pressure, WebKit update): reload instead of showing a blank panel.
- (void)webViewWebContentProcessDidTerminate:(WKWebView*)webView {
    dock::logLine("web content process terminated - reloading");
    [webView reload];
}
@end

@implementation YTVPanelView
- (BOOL)isFlipped { return YES; }

// Host theme flips reach the view through the window appearance; re-query the
// host and restyle (replaces the Windows NPPN_DARKMODECHANGED, which this
// host does not emit).
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    dock::themeChanged();
}

// Host calls this when the user closes the docked panel (✕).
- (void)panelWillClose {
    dock::g_shown = false;
    dock::logLine("panel closed");
}
@end

// ─────────────────────────────────────────────────────────────────────────
// namespace dock implementation
// ─────────────────────────────────────────────────────────────────────────

namespace dock {

// The chrome.webview emulation the viewer template expects (WebView2 API):
//   postMessage(string)            page -> plugin
//   addEventListener('message',f)  plugin -> page, f({data:{type:...}})
static NSString* const kShimJS = @"(function(){"
                                  "if (window.chrome && window.chrome.webview) return;"
                                  "var ls = [];"
                                  "var wv = {"
                                  "  postMessage: function(m){ try { window.webkit.messageHandlers.ytv.postMessage(String(m)); } catch(e){} },"
                                  "  addEventListener: function(t,f){ if (t === 'message' && f) ls.push(f); },"
                                  "  removeEventListener: function(t,f){ var i = ls.indexOf(f); if (i >= 0) ls.splice(i,1); },"
                                  "  __deliver: function(d){ for (var i = 0; i < ls.length; i++) { try { ls[i]({data:d}); } catch(e){} } }"
                                  "};"
                                  "window.chrome = window.chrome || {};"
                                  "window.chrome.webview = wv;"
                                  "})();";

static void deliverToPage(NSString* jsonObject) {
    if (!gWebView) return;
    NSString* js = [NSString
        stringWithFormat:@"window.chrome && window.chrome.webview && window.chrome.webview.__deliver(%@);", jsonObject];
    [gWebView evaluateJavaScript:js completionHandler:nil];
}

static void applyBackground() {
    if (!gPanelView) return;
    gPanelView.layer.backgroundColor = backgroundColor().CGColor;
}

static bool ensurePanel() {
    if (gPanelView && g_registered) return true;

    if (!gPanelView) {
        gPanelView = [[YTVPanelView alloc] initWithFrame:NSMakeRect(0, 0, 440, 520)];
        gPanelView.wantsLayer = YES;

        WKWebViewConfiguration* config = [[WKWebViewConfiguration alloc] init];
        gBridge = [[YTVScriptBridge alloc] init];
        WKUserContentController* ucc = [[WKUserContentController alloc] init];
        [ucc addScriptMessageHandler:gBridge name:@"ytv"];
        [ucc addUserScript:[[WKUserScript alloc] initWithSource:kShimJS
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                               forMainFrameOnly:YES]];
        config.userContentController = ucc;

        gWebView = [[WKWebView alloc] initWithFrame:gPanelView.bounds configuration:config];
        gWebView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        gNavDelegate = [[YTVNavDelegate alloc] init];
        gWebView.navigationDelegate = gNavDelegate;
        gWebView.UIDelegate = gNavDelegate;
        if (@available(macOS 13.3, *)) {
            gWebView.inspectable = getenv("YANGTREEVIEW_DEVTOOLS") != nullptr;
        }
        // No white flash before the first page paints (standard KVC key for
        // local preview content; tolerated to disappear in a future WebKit).
        @try { [gWebView setValue:@NO forKey:@"drawsBackground"]; } @catch (id e) {}
        [gPanelView addSubview:gWebView];
        applyBackground();
    }

    if (!g_registered) {
        tTbData d;
        memset(&d, 0, sizeof(d));
        d.hClient = (__bridge void*)gPanelView;
        d.pszName = "YANG Tree View";
        d.dlgID = g_cfg.dlgId;  // FuncItem index the host reruns at session restore
        d.uMask = DWS_DF_CONT_RIGHT;
        d.pszModuleName = "YangTreeView";
        intptr_t h = npp(NPPM_DMMREGASDCKDLG, 0, (intptr_t)&d);
        g_registered = (h != 0);
        logLine(g_registered ? "panel registered" : "panel registration FAILED");
    }
    return g_registered;
}

void configure(const Config& cfg) { g_cfg = cfg; }

bool show(const fs::path& page, const std::string& caption) {
    (void)caption;  // host ignores pszAddInfo; the page header shows the module
    if (!ensurePanel()) return false;
    npp(NPPM_DMMSHOW, 0, (intptr_t)(__bridge void*)gPanelView);
    g_shown = true;
    applyBackground();

    // Same query contract as the Windows build: a cache-buster (the file is
    // rewritten on every render) and the initial theme (no flash).
    NSString* path = [NSString stringWithUTF8String:page.u8string().c_str()];
    NSURL* fileURL = [NSURL fileURLWithPath:path];
    NSURLComponents* comps = [NSURLComponents componentsWithURL:fileURL resolvingAgainstBaseURL:NO];
    comps.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"v"
                                    value:[NSString stringWithFormat:@"%.0f", NSDate.date.timeIntervalSince1970 * 1000]],
        [NSURLQueryItem queryItemWithName:@"theme" value:darkMode() ? @"dark" : @"light"],
    ];
    NSURL* url = comps.URL ?: fileURL;
    NSString* dir = [NSString stringWithUTF8String:g_cfg.pagesDir.u8string().c_str()];
    logLine("navigate " + std::string(url.absoluteString.UTF8String ?: ""));
    [gWebView loadFileURL:url allowingReadAccessToURL:[NSURL fileURLWithPath:dir isDirectory:YES]];
    return true;
}

void hide() {
    if (gPanelView && g_registered) npp(NPPM_DMMHIDE, 0, (intptr_t)(__bridge void*)gPanelView);
    g_shown = false;
}

bool isVisible() {
    if (!gPanelView || !g_registered || !g_shown) return false;
    return gPanelView.window != nil && !gPanelView.hiddenOrHasHiddenAncestor;
}

void themeChanged() {
    if (!gPanelView) return;
    bool dark = darkMode();
    logLine(std::string("theme ") + (dark ? "dark" : "light"));
    applyBackground();
    deliverToPage(dark ? @"{\"type\":\"theme\",\"dark\":true}" : @"{\"type\":\"theme\",\"dark\":false}");
}

void postStatus(const std::string& text) {
    logLine("status: " + text);
    if (!gWebView) return;
    NSString* s = [NSString stringWithUTF8String:text.c_str()] ?: @"";
    NSData* d = [NSJSONSerialization dataWithJSONObject:@{@"type" : @"status", @"text" : s} options:0 error:nil];
    if (!d) return;
    deliverToPage([[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
}

void shutdown() {
    // Break the WKUserContentController -> handler retain before teardown.
    if (gWebView) {
        [gWebView.configuration.userContentController removeScriptMessageHandlerForName:@"ytv"];
        [gWebView stopLoading];
    }
    g_shown = false;
    // The host strong-retains the registered view until it tears down its
    // windows; our references can go.
    gWebView = nil;
    gBridge = nil;
    gNavDelegate = nil;
}

}  // namespace dock
