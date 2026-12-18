// CoreRenderTests - render-path checks over the verbatim upstream engine
// (yang_core), using the upstream sample modules. Port-written: upstream's
// self-test runs inside a fake Win32 host; these cover the same engine
// surface the macOS plugin calls, plus the payload options the panel relies
// on (includePaths for jump-to-source, includeNetconf for the request
// builder).
//
// Usage: ytv_core_tests <path-to-tests-dir>

#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "../src/version.h"
#include "yang_core.hpp"

namespace fs = std::filesystem;
using namespace yang2html;

static int gChecks = 0;
static int gFailures = 0;

#define CHECK(cond, what)                                      \
    do {                                                       \
        ++gChecks;                                             \
        if (!(cond)) {                                         \
            ++gFailures;                                       \
            std::printf("[FAIL] %s (line %d)\n", what, __LINE__); \
        }                                                      \
    } while (0)

static std::string slurp(const fs::path& p) {
    std::ifstream in(p, std::ios::binary);
    return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

static bool contains(const std::string& hay, const char* needle) { return hay.find(needle) != std::string::npos; }

int main(int argc, char** argv) {
    if (argc < 2) {
        std::printf("usage: %s <tests-dir>\n", argv[0]);
        return 2;
    }
    fs::path testsDir(argv[1]);
    fs::path sampleDir = testsDir / "sample";
    std::vector<SearchDir> dirs{{sampleDir, 3}};

    CHECK(std::strcmp(version(), YTV_VERSION_STR) == 0, "version() matches version.h");

    // ── ietf-interfaces: a real-world module with an import ──────────────
    {
        fs::path src = sampleDir / "ietf-interfaces@2018-02-20.yang";
        RenderResult r = render(slurp(src), src, dirs);
        CHECK(r.ok, "ietf-interfaces renders");
        CHECK(r.module == "ietf-interfaces", "module name parsed");
        CHECK(r.error.empty(), "no error on success");
        CHECK(!r.html.empty() && !r.json.empty(), "html + json payload produced");
        CHECK(contains(r.json, "oper-status"), "leaf oper-status in payload");
        CHECK(contains(r.json, "interfaces"), "container interfaces in payload");
        // default options: shareable page - no local paths, no NETCONF data
        CHECK(!contains(r.html, "\"paths\":"), "no file paths by default");
        CHECK(!contains(r.html, "\"nc\":"), "no NETCONF data by default");

        // the options the docked panel turns on
        RenderOptions ro;
        ro.includePaths = true;
        ro.includeNetconf = true;
        RenderResult rp = render(slurp(src), src, dirs, ro);
        CHECK(rp.ok, "renders with panel options");
        CHECK(contains(rp.html, "\"paths\":"), "includePaths embeds source paths");
        CHECK(contains(rp.html, src.filename().u8string().c_str()), "source file name in page");
        CHECK(contains(rp.html, "\"nc\":"), "includeNetconf embeds builder data");
        CHECK(contains(rp.html, "urn:ietf:params:xml:ns:yang:ietf-interfaces"), "module namespace in page");

        // determinism: the plugin's unchanged-page detection hashes the html
        RenderResult r2 = render(slurp(src), src, dirs, ro);
        CHECK(r2.ok && r2.html == rp.html, "render is deterministic");
    }

    // ── acme-olt: submodule include + grouping resolution across files ───
    {
        fs::path src = sampleDir / "acme-olt.yang";
        RenderResult r = render(slurp(src), src, dirs);
        CHECK(r.ok, "acme-olt renders");
        CHECK(r.module == "acme-olt", "module name acme-olt");
        CHECK(contains(r.json, "onu-id"), "submodule grouping (ont-list) inlined");
        CHECK(contains(r.json, "rx-octets"), "local grouping (counters) inlined");
        CHECK(contains(r.json, "xgspon"), "feature parsed");
    }

    // ── unsaved buffer: relative/empty source path must not break ────────
    {
        std::string text = "module tiny { namespace \"urn:t\"; prefix t; leaf x { type string; } }";
        RenderResult r = render(text, fs::path("new 1"), {});
        CHECK(r.ok, "unsaved buffer renders");
        CHECK(r.module == "tiny", "module name from text");
    }

    // ── syntax error: message + 1-based line for the caret jump ──────────
    {
        std::string text = "module broken {\n  namespace \"urn:b\";\n  prefix b;\n  leaf x { type }\n}";
        RenderResult r = render(text, fs::path("broken.yang"), {});
        CHECK(!r.ok, "broken module fails");
        CHECK(!r.error.empty(), "error message set");
        CHECK(r.errorLine > 0, "error line set");
        CHECK(r.html.empty(), "no page on failure");
    }

    // ── errorHtml: escapes markup (shown in the browser fallback) ────────
    {
        std::string h = errorHtml("bad <tag> & stuff");
        CHECK(contains(h, "&lt;tag&gt;") || !contains(h, "<tag>"), "errorHtml escapes <>");
    }

    std::printf("%d checks, %d failures\n", gChecks, gFailures);
    return gFailures == 0 ? 0 : 1;
}
