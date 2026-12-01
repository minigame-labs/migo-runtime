/*
 * The content origin's decisions, run against a real directory: the same cases as the iOS origin's
 * (platforms/apple/core/Tests/MigoAppleCoreTests/MigoWebKitOriginRulesTests.swift), plus the percent-decoding ArkWeb
 * leaves to the host. The interesting ones are those a textual check gets wrong: a `..` the path library folds, and a
 * symlink inside the package pointing out of it.
 *
 * Run: scripts/test-ohos-content-origin-rules.sh
 */
#include "content_origin_rules.h"

#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>

#include <unistd.h>

namespace fs = std::filesystem;
using namespace migo_origin;

static int failures = 0;

#define EXPECT(cond, what)                                                                    \
  do {                                                                                        \
    if (!(cond)) {                                                                            \
      std::fprintf(stderr, "FAIL %s:%d %s -- %s\n", __FILE__, __LINE__, #cond, std::string(what).c_str()); \
      ++failures;                                                                             \
    }                                                                                         \
  } while (0)

static void Write(const fs::path &path, const std::string &text) {
  fs::create_directories(path.parent_path());
  std::ofstream(path) << text;
}

static std::string Read(const std::string &path) {
  std::ifstream in(path);
  return std::string(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
}

static std::string Real(const fs::path &path) { return fs::weakly_canonical(path).string(); }

int main() {
  const fs::path base = fs::temp_directory_path() / ("migo-origin-" + std::to_string(::getpid()));
  fs::remove_all(base);
  const fs::path root = base / "package";
  const fs::path outside = base / "elsewhere";
  const fs::path engine = base / "engine";
  Write(root / "index.html", "<html></html>");
  Write(root / "assets/style.css", "body{}");
  Write(outside / "keys.txt", "secret");
  Write(engine / "page-entry.mjs", "export const x = 1;");

  /* The root request becomes the index. */
  for (const char *path : {"", "/"}) {
    Resolved r = Resolve(path, kHost, root.string());
    EXPECT(r.resolution == Resolution::kFile && r.path == Real(root / "index.html"), path);
  }
  /* A nested file resolves inside the package. */
  {
    Resolved r = Resolve("/assets/style.css", kHost, root.string());
    EXPECT(r.resolution == Resolution::kFile && r.path == Real(root / "assets/style.css"), r.path);
  }
  /* A traversal is refused, not clamped. */
  for (const char *path : {"/../elsewhere/keys.txt", "/assets/../../elsewhere/keys.txt", "/./../elsewhere/keys.txt",
                           "//etc/passwd"}) {
    EXPECT(Resolve(path, kHost, root.string()).resolution == Resolution::kOutsidePackage, path);
  }
  /* A symlink out of the package is refused. */
  fs::create_directory_symlink(outside, root / "escape");
  EXPECT(Resolve("/escape/keys.txt", kHost, root.string()).resolution == Resolution::kOutsidePackage, "escape");
  /* A package reached through a symlink still serves its own files. */
  fs::create_directory_symlink(root, base / "linked");
  {
    Resolved r = Resolve("/index.html", kHost, (base / "linked").string());
    EXPECT(r.resolution == Resolution::kFile && r.path == Real(root / "index.html"), r.path);
  }
  /* Another authority on the same scheme is not this origin; nor is none. */
  EXPECT(Resolve("/index.html", "elsewhere", root.string()).resolution == Resolution::kWrongHost, "elsewhere");
  EXPECT(Resolve("/index.html", "", root.string()).resolution == Resolution::kWrongHost, "no host");

  /* The reserved engine prefix: served from the engine root, not the content root. */
  {
    Resolved r = Resolve("/__migo/page-entry.mjs", kHost, root.string(), engine.string());
    EXPECT(r.resolution == Resolution::kFile && r.path == Real(engine / "page-entry.mjs"), r.path);
  }
  /* A content package cannot shadow the prefix: refused by name with no engine root, the engine's file with one. */
  Write(root / "__migo/page-entry.mjs", "globalThis.pwned = true;");
  EXPECT(Resolve("/__migo/page-entry.mjs", kHost, root.string()).resolution ==
             Resolution::kReservedPathWithoutEngineRoot,
         "decoy without engine root");
  {
    Resolved r = Resolve("/__migo/page-entry.mjs", kHost, root.string(), engine.string());
    EXPECT(r.resolution == Resolution::kFile && Read(r.path) == "export const x = 1;", Read(r.path));
  }
  /* A prefix lookalike is ordinary content, looked for in the content package. */
  {
    Resolved r = Resolve("/__migovault/a.js", kHost, root.string(), engine.string());
    EXPECT(r.resolution == Resolution::kFile && r.path == Real(root / "__migovault/a.js"), r.path);
  }
  /* A traversal out of the engine root is refused, and the prefix itself has no index. */
  EXPECT(Resolve("/__migo/../elsewhere/keys.txt", kHost, root.string(), engine.string()).resolution ==
             Resolution::kOutsidePackage,
         "engine traversal");
  EXPECT(Resolve("/__migo/", kHost, root.string(), engine.string()).resolution == Resolution::kOutsidePackage,
         "prefix index");

  /* Percent-decoding: what ArkWeb leaves to the host. A decoded traversal is still a traversal. */
  EXPECT(PercentDecodePath("/a%20b/c.js") == std::optional<std::string>("/a b/c.js"), "space");
  EXPECT(PercentDecodePath("/%E4%B8%AD.png") == std::optional<std::string>("/\xE4\xB8\xAD.png"), "utf-8");
  EXPECT(!PercentDecodePath("/a%2").has_value(), "truncated escape");
  EXPECT(!PercentDecodePath("/a%zz").has_value(), "bad escape");
  EXPECT(!PercentDecodePath("/a%00b").has_value(), "decoded NUL");
  {
    std::optional<std::string> decoded = PercentDecodePath("/%2e%2e/elsewhere/keys.txt");
    EXPECT(decoded && Resolve(*decoded, kHost, root.string()).resolution == Resolution::kOutsidePackage,
           "encoded traversal");
  }

  /* MIME types: the three that must be right, ordinary assets, and bytes rather than a guess. */
  EXPECT(MimeType("wasm") == "application/wasm" && MimeType("WASM") == "application/wasm", MimeType("WASM"));
  EXPECT(MimeType("js") == "text/javascript" && MimeType("mjs") == "text/javascript", MimeType("mjs"));
  EXPECT(MimeType("json") == "application/json", MimeType("json"));
  EXPECT(MimeType("png") == "image/png" && MimeType("html") == "text/html", MimeType("html"));
  EXPECT(MimeType("mp3").rfind("audio/", 0) == 0, MimeType("mp3"));
  EXPECT(MimeType("migoatlas") == "application/octet-stream" && MimeType("") == "application/octet-stream", "unknown");

  /* Ranges. */
  auto range = [](const char *header, int64_t size) {
    std::string h = header ? header : "";
    return ParseByteRange(header ? &h : nullptr, size);
  };
  using K = ByteRange::Kind;
  EXPECT(range(nullptr, 100) == (ByteRange{K::kWhole, 0, 0}), "no header");
  EXPECT(range("bytes=0-99", 1000) == (ByteRange{K::kPartial, 0, 100}), "a-b");
  EXPECT(range("bytes=500-", 1000) == (ByteRange{K::kPartial, 500, 500}), "a-");
  EXPECT(range("bytes=-200", 1000) == (ByteRange{K::kPartial, 800, 200}), "-n");
  EXPECT(range("bytes=900-5000", 1000) == (ByteRange{K::kPartial, 900, 100}), "end past the file");
  EXPECT(range("bytes=1000-", 1000) == (ByteRange{K::kUnsatisfiable, 0, 0}), "start at the end");
  EXPECT(range("bytes=4096-8191", 1000) == (ByteRange{K::kUnsatisfiable, 0, 0}), "start past the end");
  EXPECT(range("bytes=-5000", 1000) == (ByteRange{K::kPartial, 0, 1000}), "suffix longer than the file");
  for (const char *header : {"bytes=0-99,200-299", "items=0-99", "bytes=", "bytes=abc-def", "bytes=99-0", "nonsense",
                             "bytes=+5-9", "bytes=-0"}) {
    EXPECT(range(header, 1000) == (ByteRange{K::kWhole, 0, 0}), header);
  }
  EXPECT(range("bytes=0-", 0) == (ByteRange{K::kUnsatisfiable, 0, 0}), "empty file, start");
  EXPECT(range("bytes=-10", 0) == (ByteRange{K::kWhole, 0, 0}), "empty file, suffix");
  EXPECT(range("  BYTES=0-9 ", 100) == (ByteRange{K::kPartial, 0, 10}), "case and space");

  /* Headers. */
  auto header = [](const std::vector<std::pair<std::string, std::string>> &headers, const std::string &name) {
    for (const auto &[n, v] : headers) {
      if (n == name) return std::optional<std::string>(v);
    }
    return std::optional<std::string>();
  };
  {
    auto h = ResponseHeaders("mp3", 500, 500, 1000, true);
    EXPECT(header(h, "Content-Range") == std::optional<std::string>("bytes 500-999/1000"), "partial range");
    EXPECT(header(h, "Content-Length") == std::optional<std::string>("500"), "partial length");
    EXPECT(header(h, "Accept-Ranges") == std::optional<std::string>("bytes"), "partial accept");
  }
  {
    auto h = ResponseHeaders("mp3", 0, 1000, 1000, false);
    EXPECT(header(h, "Accept-Ranges") == std::optional<std::string>("bytes"), "whole accept");
    EXPECT(!header(h, "Content-Range").has_value(), "whole has no range");
    EXPECT(header(h, "Content-Length") == std::optional<std::string>("1000"), "whole length");
  }

  /* The origin is cross-origin isolated: every served file says so, and the set is exactly the three. */
  {
    auto h = ResponseHeaders("js", 0, 10, 10, false);
    EXPECT(header(h, "Cross-Origin-Opener-Policy") == std::optional<std::string>("same-origin"), "file COOP");
    EXPECT(header(h, "Cross-Origin-Embedder-Policy") == std::optional<std::string>("require-corp"), "file COEP");
    EXPECT(header(h, "Cross-Origin-Resource-Policy") == std::optional<std::string>("same-origin"), "file CORP");
    auto partial = ResponseHeaders("mp3", 500, 500, 1000, true);
    EXPECT(header(partial, "Cross-Origin-Embedder-Policy") == std::optional<std::string>("require-corp"), "range COEP");
    auto isolation = CrossOriginIsolationHeaders();
    EXPECT(isolation.size() == 3, "three isolation headers");
    EXPECT(header(isolation, "Cross-Origin-Opener-Policy") == std::optional<std::string>("same-origin"), "COOP");
  }

  /* A package script is a content module, named as the loader names it. */
  EXPECT(ContentModulePath("/game.js") == std::optional<std::string>("/game.js"), "js");
  EXPECT(ContentModulePath("/js/lib.mjs") == std::optional<std::string>("/js/lib.mjs"), "mjs");
  EXPECT(ContentModulePath("/js/old.cjs") == std::optional<std::string>("/js/old.cjs"), "cjs");
  EXPECT(ContentModulePath("/js/utils") == std::optional<std::string>("/js/utils.js"), "extensionless");
  EXPECT(!ContentModulePath("/__migo/producer-worker.mjs").has_value(), "engine module");
  EXPECT(!ContentModulePath("/img/bg.png").has_value(), "image");
  EXPECT(!ContentModulePath("/data/levels.json").has_value(), "json");
  EXPECT(!ContentModulePath("/js/").has_value(), "directory");
  EXPECT(!ContentModulePath("/GAME.JS").has_value(), "case-sensitive");

  /* The origin is a usable URL. */
  EXPECT(std::string(kBaseUrl) == std::string(kScheme) + "://" + std::string(kHost) + "/", "base URL");

  fs::remove_all(base);
  if (failures != 0) {
    std::fprintf(stderr, "content origin rules: %d failure(s)\n", failures);
    return 1;
  }
  std::printf("content origin rules: PASS\n");
  return 0;
}
