#include "content_origin_rules.h"

#include <algorithm>
#include <cctype>
#include <charconv>
#include <filesystem>
#include <system_error>

namespace migo_origin {
namespace {

namespace fs = std::filesystem;

bool StartsWith(std::string_view text, std::string_view prefix) {
  return text.size() >= prefix.size() && text.compare(0, prefix.size(), prefix) == 0;
}

bool EndsWith(std::string_view text, std::string_view suffix) {
  return text.size() >= suffix.size() && text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

std::string Lower(std::string_view text) {
  std::string out(text);
  std::transform(out.begin(), out.end(), out.begin(), [](unsigned char c) { return std::tolower(c); });
  return out;
}

std::string_view Trim(std::string_view text) {
  while (!text.empty() && (text.front() == ' ' || text.front() == '\t')) text.remove_prefix(1);
  while (!text.empty() && (text.back() == ' ' || text.back() == '\t')) text.remove_suffix(1);
  return text;
}

/* A non-negative decimal, the whole of `text`; nullopt for anything else, a sign included. */
std::optional<int64_t> ParseCount(std::string_view text) {
  if (text.empty() || !std::isdigit(static_cast<unsigned char>(text.front()))) return std::nullopt;
  int64_t value = 0;
  auto [end, error] = std::from_chars(text.data(), text.data() + text.size(), value);
  if (error != std::errc() || end != text.data() + text.size()) return std::nullopt;
  return value;
}

/* The path with every symlink resolved and `.`/`..` folded, or nullopt when the filesystem cannot answer. */
std::optional<fs::path> Canonical(const fs::path &path) {
  std::error_code error;
  fs::path out = fs::weakly_canonical(path, error);
  if (error) return std::nullopt;
  return out;
}

}  // namespace

Resolved Resolve(std::string_view request_path, std::string_view host, const std::string &root,
                 const std::string &engine_root, std::string_view index_path) {
  if (host != kHost) return {Resolution::kWrongHost, std::string()};
  std::string path(request_path);
  if (path.empty() || path == "/") path = "/" + std::string(index_path);
  /* The reserved prefix is decided before the root is chosen, so exactly one place can answer a `/__migo/` request and
   * the content root is never it. */
  std::string serving_root = root;
  if (StartsWith(path, kEngineAssetPrefix)) {
    if (engine_root.empty()) return {Resolution::kReservedPathWithoutEngineRoot, std::string()};
    serving_root = engine_root;
    path = path.substr(kEngineAssetPrefix.size() - 1);
    /* `/__migo/` itself: the engine root holds modules, not a page, so this is escape-shaped, not a listing. */
    if (path == "/") return {Resolution::kOutsidePackage, std::string()};
  }
  /* The root is resolved before the request is joined to it, so the comparison below is between two paths in one
   * namespace -- a root reached through a link still serves its own files. */
  std::optional<fs::path> resolved_root = Canonical(fs::path(serving_root));
  if (!resolved_root) return {Resolution::kOutsidePackage, std::string()};
  std::optional<fs::path> candidate = Canonical(*resolved_root / fs::path(path.substr(1)));
  if (!candidate) return {Resolution::kOutsidePackage, std::string()};
  std::string root_text = resolved_root->string();
  while (root_text.size() > 1 && root_text.back() == '/') root_text.pop_back();
  std::string candidate_text = candidate->string();
  std::string prefix = root_text == "/" ? root_text : root_text + "/";
  if (candidate_text != root_text && !StartsWith(candidate_text, prefix)) {
    return {Resolution::kOutsidePackage, std::string()};
  }
  return {Resolution::kFile, candidate_text};
}

std::optional<std::string> PercentDecodePath(std::string_view path) {
  std::string out;
  out.reserve(path.size());
  for (size_t i = 0; i < path.size(); ++i) {
    char c = path[i];
    if (c == '%') {
      if (i + 2 >= path.size()) return std::nullopt;
      auto hex = [](char h) -> int {
        if (h >= '0' && h <= '9') return h - '0';
        if (h >= 'a' && h <= 'f') return h - 'a' + 10;
        if (h >= 'A' && h <= 'F') return h - 'A' + 10;
        return -1;
      };
      int high = hex(path[i + 1]);
      int low = hex(path[i + 2]);
      if (high < 0 || low < 0) return std::nullopt;
      c = static_cast<char>(high * 16 + low);
      i += 2;
    }
    if (c == '\0') return std::nullopt;
    out.push_back(c);
  }
  return out;
}

std::optional<std::string> ContentModulePath(std::string_view request_path) {
  if (StartsWith(request_path, kEngineAssetPrefix)) return std::nullopt;
  if (EndsWith(request_path, ".js") || EndsWith(request_path, ".mjs") || EndsWith(request_path, ".cjs")) {
    return std::string(request_path);
  }
  size_t slash = request_path.rfind('/');
  std::string_view name = slash == std::string_view::npos ? request_path : request_path.substr(slash + 1);
  if (name.empty() || name.find('.') != std::string_view::npos) return std::nullopt;
  return std::string(request_path) + ".js";
}

std::string MimeType(std::string_view extension) {
  static constexpr std::pair<std::string_view, std::string_view> kTable[] = {
      /* The three that must be right for mini-game content whatever else is. */
      {"wasm", "application/wasm"}, {"js", "text/javascript"}, {"mjs", "text/javascript"},
      {"cjs", "text/javascript"}, {"json", "application/json"},
      /* The page and its text. */
      {"html", "text/html"}, {"htm", "text/html"}, {"css", "text/css"}, {"txt", "text/plain"},
      {"xml", "application/xml"}, {"csv", "text/csv"}, {"svg", "image/svg+xml"},
      /* Images. */
      {"png", "image/png"}, {"jpg", "image/jpeg"}, {"jpeg", "image/jpeg"}, {"gif", "image/gif"},
      {"webp", "image/webp"}, {"avif", "image/avif"}, {"bmp", "image/bmp"}, {"ico", "image/x-icon"},
      {"ktx2", "image/ktx2"},
      /* Sound and video. */
      {"mp3", "audio/mpeg"}, {"ogg", "audio/ogg"}, {"oga", "audio/ogg"}, {"wav", "audio/wav"},
      {"m4a", "audio/mp4"}, {"aac", "audio/aac"}, {"flac", "audio/flac"}, {"mp4", "video/mp4"},
      {"webm", "video/webm"},
      /* Fonts and models. */
      {"ttf", "font/ttf"}, {"otf", "font/otf"}, {"woff", "font/woff"}, {"woff2", "font/woff2"},
      {"glb", "model/gltf-binary"}, {"gltf", "model/gltf+json"},
  };
  std::string lowered = Lower(extension);
  for (const auto &[ext, mime] : kTable) {
    if (lowered == ext) return std::string(mime);
  }
  return "application/octet-stream";
}

ByteRange ParseByteRange(const std::string *header, int64_t size) {
  const ByteRange whole{ByteRange::Kind::kWhole, 0, 0};
  if (header == nullptr) return whole;
  std::string_view trimmed = Trim(*header);
  if (!StartsWith(Lower(trimmed.substr(0, std::min<size_t>(trimmed.size(), 6))), "bytes=")) return whole;
  std::string_view spec = Trim(trimmed.substr(6));
  if (spec.find(',') != std::string_view::npos) return whole;
  size_t dash = spec.find('-');
  if (dash == std::string_view::npos) return whole;
  std::string_view first = Trim(spec.substr(0, dash));
  std::string_view second = Trim(spec.substr(dash + 1));
  if (first.empty()) {
    std::optional<int64_t> count = ParseCount(second);
    if (!count || *count <= 0) return whole;
    if (size <= 0) return whole;
    /* A suffix longer than the file is the whole file, not an error. */
    int64_t length = std::min(*count, size);
    return {ByteRange::Kind::kPartial, size - length, length};
  }
  std::optional<int64_t> start = ParseCount(first);
  if (!start) return whole;
  if (*start >= size) return {ByteRange::Kind::kUnsatisfiable, 0, 0};
  if (second.empty()) return {ByteRange::Kind::kPartial, *start, size - *start};
  std::optional<int64_t> end = ParseCount(second);
  if (!end || *end < *start) return whole;
  int64_t last = std::min(*end, size - 1);
  return {ByteRange::Kind::kPartial, *start, last - *start + 1};
}

std::vector<std::pair<std::string, std::string>> CrossOriginIsolationHeaders() {
  return {
      {"Cross-Origin-Opener-Policy", "same-origin"},
      {"Cross-Origin-Embedder-Policy", "require-corp"},
      {"Cross-Origin-Resource-Policy", "same-origin"},
  };
}

std::vector<std::pair<std::string, std::string>> ResponseHeaders(std::string_view extension, int64_t start,
                                                                 int64_t length, int64_t total_size, bool partial) {
  std::vector<std::pair<std::string, std::string>> headers = {
      {"Content-Type", MimeType(extension)},
      {"Content-Length", std::to_string(length)},
      {"Accept-Ranges", "bytes"},
  };
  if (partial) {
    headers.emplace_back("Content-Range", "bytes " + std::to_string(start) + "-" +
                                              std::to_string(start + length - 1) + "/" + std::to_string(total_size));
  }
  for (auto &header : CrossOriginIsolationHeaders()) headers.push_back(std::move(header));
  return headers;
}

}  // namespace migo_origin
