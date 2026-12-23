# YANG Tree View for Nextpad++ (macOS)

Read YANG modules (RFC 6020 / RFC 7950) the way you think about them: as a
tree. Press **⌃⌥Y** to open an interactive, collapsible tree of the module in
the active tab in a panel docked next to your code (or in your browser).
Groupings are filled in from imports and submodules, and there's search,
schema paths, a details pane with jump-to-source, and a NETCONF request
builder.

macOS port of [YangTreeView](https://github.com/rogersacchelli/YangTreeView)
v1.2.1 by Roger Sacchelli (GPL-3.0, pinned `7c3d10e`). The YANG parser, the
HTML generator and the entire viewer page are upstream **verbatim** — the
panel UI is identical to the Windows plugin's, because it *is* the same page.

- **No runtime needed.** A single native dylib (arm64 + x86_64, macOS 11+);
  the panel uses the system WebKit.
- **Unsaved edits included.** It reads the text straight from the editor.
- **Groupings resolved** across `uses`, submodules (`include`) and imported
  modules.
- **Syntax highlighting** for `.yang` files with one click, in light or dark
  colours to match Nextpad++.

## Use

| Plugins → YANG Tree View → | |
|---|---|
| **Show YANG tree** `⌃⌥Y` | Render the active tab in the docked *YANG Tree View* panel (or the browser, see below) |
| **Show YANG tree in browser** | Render the active tab and open it in the default browser |
| **Use docked panel** ✓ | Off: *Show YANG tree* opens the browser |
| **Panel follows active tab** ✓ | Off: the panel only changes when you press `⌃⌥Y` |
| **Install YANG syntax highlighting** | Adds colouring and `{ }` folding for `.yang` files (restart Nextpad++ afterwards) |
| **Search paths and settings...** | Opens `YangTreeView.ini`: one folder per line, searched recursively for imported modules, plus the two settings above |
| **About** | Version info |

- **Finding imported modules:** the plugin looks for `name.yang` or
  `name@revision.yang` (newest revision wins) in the current file's folder
  (3 levels deep), the folders listed in *Search paths*, and the
  `YANG_MODPATH` environment variable (`:`-separated; `;` also accepted).
- **Settings** live in the same `YangTreeView.ini` as `panel=docked|browser`
  and `follow=yes|no`. The menu ticks write them; if you edit the file,
  saving it in Nextpad++ applies them.
- **Syntax errors:** an alert describes the problem and the cursor jumps to
  the line. While the panel is open, a save that no longer parses keeps the
  last good tree with a red note instead.
- **Docked panel:** jump to a node's source with the *file : line* link in
  the details pane (submodules and imported modules too); **↗** opens the
  same tree in your browser; the NETCONF builder's *Open in new tab* puts
  the request in a new document as XML. While visible, the panel refreshes
  on save and follows you to another `.yang` tab (*Panel follows active
  tab*). It reopens at startup if it was open when Nextpad++ closed.
- **NETCONF request builder:** select a node, open the **NETCONF** section
  of the details pane — operations, datastores and fields come from the
  model, with values checked as you type. The builder writes requests; it
  doesn't connect to devices (see the upstream README in `doc/` for the
  full description).

## Layout

- `src/yang_core.{hpp,cpp}` — the upstream parser + HTML generator,
  verbatim (portable C++17).
- `src/viewer_template.html` / `src/template_html.h` — the upstream viewer
  page, verbatim; regenerate the header with `tools/gen_template.py`.
- `src/udl_xml.h`, `udl/` — the upstream YANG UDL (light + dark), verbatim.
- `src/cli_main.cpp` — the upstream `yang2html` CLI (one `__APPLE__` branch
  for `--open`).
- `src/DockPanelMac.{hpp,mm}` — WKWebView docking panel, replacing the
  Windows WebView2 `dock_panel.cpp`. A `WKUserScript` provides the
  `window.chrome.webview` object the page expects, backed by
  `webkit.messageHandlers`, so the template needs no changes.
- `src/YangTreeView.mm` — `plugin.cpp` translated to the Nextpad++ macOS
  plugin API.
- `tests/` — engine render checks over the upstream samples
  (`ytv_core_tests`) and the upstream NETCONF builder checks run under
  node (`ytv_netconf_node`).

## Differences from the Windows build

- The panel is WKWebView (system WebKit) — no runtime to install, no
  browser fallback needed, and pages load as `file://` URLs instead of
  WebView2's virtual host.
- `NPPM_DOOPEN` / `NPPM_MENUCOMMAND` are asynchronous on this host, so
  jump-to-source and *Open in new tab* wait for the buffer switch with a
  short retry loop.
- The host doesn't emit `NPPN_DARKMODECHANGED`; the panel restyles itself
  from the view's appearance change and re-queries the host's dark mode.
- The in-panel refresh shortcut needs no special handling: macOS menu key
  equivalents (⌃⌥Y) fire even while the web view has focus.
- The page's Esc = "focus the editor" sends `NPPM_FOCUSEDITOR` (answered by
  Nextpad++ 1.1.5 and later; a no-op on older hosts, which return 0).
- `YANG_MODPATH` splits on `:` (and `;`).

## Build and test

```
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build
ctest --test-dir build               # engine render + NETCONF builder suites
./build/yang2html module.yang -p ~/yang/models [-o out.html] [--open]
cmake --install build                # ~/Library/Application Support/Nextpad++/plugins/YangTreeView
```

## Licence

GPL-3.0 (see LICENSE), © Roger Sacchelli; macOS port © 2026.
`doc/` keeps the upstream README and changelog.
