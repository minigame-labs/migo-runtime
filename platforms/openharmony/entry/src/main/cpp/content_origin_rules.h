/*
 * The content origin's decisions, separated from the ArkWeb types that deliver them.
 *
 * Content runs in the system Web engine on the Performance+ route, served from a custom scheme the host answers:
 * `migo-content://content/`. Path containment, MIME typing and `Range` parsing are the three places a content origin
 * goes wrong, and all three are pure functions of a string and a filesystem. They are here, compiled with nothing of
 * OpenHarmony's, so a test runs them on any host (scripts/test-ohos-content-origin-rules.sh): a traversal check that
 * has never been run is a traversal check.
 *
 * The same rules as the iOS origin (platforms/apple/core/Sources/MigoAppleCore/MigoWebKitOriginRules.swift), case for
 * case; the one place they differ is said where it is.
 */
#ifndef MIGO_OHOS_CONTENT_ORIGIN_RULES_H_
#define MIGO_OHOS_CONTENT_ORIGIN_RULES_H_

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace migo_origin {

/* The scheme content is served on, and its one authority: a request naming another host is refused rather than served
 * from the same root, because two hosts over one directory would be two origins sharing storage. */
inline constexpr std::string_view kScheme = "migo-content";
inline constexpr std::string_view kHost = "content";
inline constexpr std::string_view kBaseUrl = "migo-content://content/";

/* Where engine-supplied modules are served, separate from the content package. Reserved, not conventional: a request
 * under it is never resolved against the content root, even with no engine root configured, so a game that ships a
 * `__migo` directory gets it ignored rather than served -- it cannot replace the code that owns the frame channel. The
 * slashes are part of the constant: `/__migo` alone would also match `/__migovault/...`. */
inline constexpr std::string_view kEngineAssetPrefix = "/__migo/";

enum class Resolution {
  kFile,
  /* Outside the package. Refused rather than clamped: an escape answered with the index page is a different answer
   * than the one asked for, and content cannot tell that it got one. */
  kOutsidePackage,
  /* A different authority on the same scheme. */
  kWrongHost,
  /* Under the reserved prefix, with no engine root to serve it from: a host configuration mistake, not content
   * misbehaving. */
  kReservedPathWithoutEngineRoot,
};

struct Resolved {
  Resolution resolution;
  /* The file, symlinks resolved, when `resolution` is kFile. */
  std::string path;
};

/* Resolve a request path (percent-decoded, as the URL's path) against the package root, or the engine root under the
 * reserved prefix. Symlinks are resolved on both sides: on the root, so containment does not depend on how the root
 * was reached; on the candidate, because a symlink inside the package pointing out of it is the escape a textual check
 * misses. `engine_root` empty means none. `host` empty means the request named none. */
Resolved Resolve(std::string_view request_path, std::string_view host, const std::string &root,
                 const std::string &engine_root = std::string(), std::string_view index_path = "index.html");

/* A URL path, percent-decoded. nullopt for a malformed escape or a decoded NUL, which no file name has. */
std::optional<std::string> PercentDecodePath(std::string_view path);

/* The module path a game script is served under, as the engine's loader names it: `.js`, `.mjs` and `.cjs` as they
 * are, an extensionless name completed with `.js`; nullopt for the engine's own modules and for anything else. */
std::optional<std::string> ContentModulePath(std::string_view request_path);

/* The MIME type for a file extension (no dot, any case).
 *
 * Where this differs from iOS: there the system's own type table answers for ordinary assets; OpenHarmony's NDK has no
 * such table, so the formats mini-game content ships are listed. The three that must be right whatever else is --
 * WebAssembly, scripts, JSON -- are the same on both, and anything unlisted is bytes rather than a guess. */
std::string MimeType(std::string_view extension);

struct ByteRange {
  enum class Kind { kWhole, kPartial, kUnsatisfiable };
  Kind kind = Kind::kWhole;
  int64_t start = 0;
  int64_t length = 0;
  bool operator==(const ByteRange &other) const {
    return kind == other.kind && start == other.start && length == other.length;
  }
};

/* Parse `bytes=a-b`, `bytes=a-` and `bytes=-n`. Anything else is served whole rather than refused: an origin that
 * answers 416 to a header it merely does not recognise breaks a load that would have worked, and answering only the
 * first range of a multi-range request would be wrong rather than partial. A start past the end is unsatisfiable,
 * answered with the real length so a loader that guessed learns it. `header` nullptr means no header. */
ByteRange ParseByteRange(const std::string *header, int64_t size);

/* The headers every answer of the content origin carries, whatever it serves: the origin is cross-origin isolated.
 * `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp` make the producer's page
 * and its Worker `crossOriginIsolated`, which is what gives content `SharedArrayBuffer` -- as the embedded product's V8
 * has it -- and a clock that ticks every 5 us rather than every 100 (measured on the emulator, 2026-11-25: 1482 distinct
 * `performance.now()` values in 10 ms against 78). `Cross-Origin-Resource-Policy: same-origin` keeps every resource the
 * origin serves loadable under require-corp, and nothing else's. ArkWeb honours them on the custom scheme; WebKit does
 * not, so the Apple origin has no counterpart. */
std::vector<std::pair<std::string, std::string>> CrossOriginIsolationHeaders();

/* The response headers for a served file: its type, length and range, and the isolation headers. `Accept-Ranges` on
 * whole responses too: a media loader only issues ranges against a source that says it accepts them, so audio served
 * without it cannot seek. */
std::vector<std::pair<std::string, std::string>> ResponseHeaders(std::string_view extension, int64_t start,
                                                                 int64_t length, int64_t total_size, bool partial);

}  // namespace migo_origin

#endif  // MIGO_OHOS_CONTENT_ORIGIN_RULES_H_
