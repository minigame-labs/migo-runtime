#include "performance_plus_origin.h"

#include <hilog/log.h>
#include <migo/external_frames.h>
#include <migo/migo.h>
#include <web/arkweb_net_error_list.h>
#include <web/arkweb_scheme_handler.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <condition_variable>
#include <cstdio>
#include <ctime>
#include <deque>
#include <fcntl.h>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

#include "content_origin_rules.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xF000
#define LOG_TAG "migo-host"
#define LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, __VA_ARGS__)

namespace migo_pplus {
namespace {

using Headers = std::vector<std::pair<std::string, std::string>>;

/* The bounds a request body is read to, the wire format's own: a body larger than the format allows is refused here
 * rather than assembled and refused by the decoder, so an unbounded producer cannot make the host hold it. */
constexpr size_t kMaxFrameBytes = 4u * 1024u * 1024u;
constexpr size_t kMaxSyncCallBytes = MIGO_SERVICE_CALL_MAX_BYTES;
constexpr size_t kMaxServiceBytes = MIGO_SERVICE_MESSAGE_MAX_BYTES;
/* What one DidReceiveData carries when a file is streamed: bounded memory for a large asset, few calls for a small. */
constexpr size_t kStreamChunkBytes = 256u * 1024u;
constexpr int kBodyChunkBytes = 64 * 1024;

std::string Lower(std::string text) {
  std::transform(text.begin(), text.end(), text.begin(), [](unsigned char c) { return std::tolower(c); });
  return text;
}

uint64_t MonotonicNanos() {
  timespec now{};
  clock_gettime(CLOCK_MONOTONIC, &now);
  return static_cast<uint64_t>(now.tv_sec) * 1000000000ull + static_cast<uint64_t>(now.tv_nsec);
}

/* One thread and its queue. Each kind of work has its own, for the reason iOS gives: a synchronous call waits for the
 * frame it names to be admitted, and a large frame is admitted from the frame queue, so sharing one would put the
 * frame behind the call waiting for it; a service message can wait for the engine's work queue, and a call waiting
 * for that message must not queue behind it. */
class WorkQueue {
 public:
  explicit WorkQueue(const char *name) : name_(name), thread_([this] { Run(); }) {}
  ~WorkQueue() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stopping_ = true;
    }
    wake_.notify_all();
    thread_.join();
  }
  void Post(std::function<void()> work) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (stopping_) return;
      work_.push_back(std::move(work));
    }
    wake_.notify_one();
  }

 private:
  void Run() {
    for (;;) {
      std::function<void()> next;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        wake_.wait(lock, [this] { return stopping_ || !work_.empty(); });
        if (stopping_) return;
        next = std::move(work_.front());
        work_.pop_front();
      }
      next();
    }
  }
  const char *name_;
  std::mutex mutex_;
  std::condition_variable wake_;
  std::deque<std::function<void()>> work_;
  bool stopping_ = false;
  std::thread thread_;
};

/* One request, from ArkWeb's start to its stop. ArkWeb calls both on its IO thread, and calls stop either after the
 * answer finished or when the page stopped wanting it; the request and its handler are destroyed there. So every use
 * of the handler from a worker takes `mutex` and checks `stopped`: a check made without it can be true and stale by
 * the time the call lands. */
struct Exchange {
  /* Recursive: ArkWeb may call a body stream's init and read callbacks synchronously, from inside Init and Read,
   * which are called with this held. */
  std::recursive_mutex mutex;
  bool stopped = false;
  ArkWeb_ResourceRequest *request = nullptr;
  const ArkWeb_ResourceHandler *handler = nullptr;
  std::string method;
  std::string host;
  std::string path; /* percent-decoded */
  bool has_range = false;
  std::string range;
  /* A POST body, read before the answer is computed. */
  ArkWeb_HttpBodyStream *stream = nullptr;
  size_t body_limit = 0;
  std::vector<uint8_t> body;
  std::vector<uint8_t> chunk;
  std::function<void()> on_body;
  std::function<void(int, std::string)> on_body_failed;
};

/* Split `migo-content://<host><path>[?query][#fragment]` into host and path. */
bool SplitUrl(const std::string &url, std::string *host, std::string *path) {
  const std::string prefix = std::string(migo_origin::kScheme) + "://";
  if (url.compare(0, prefix.size(), prefix) != 0) return false;
  size_t start = prefix.size();
  size_t slash = url.find('/', start);
  size_t end = url.find_first_of("?#", start);
  if (slash == std::string::npos || (end != std::string::npos && end < slash)) {
    *host = url.substr(start, end == std::string::npos ? std::string::npos : end - start);
    *path = "/";
    return true;
  }
  *host = url.substr(start, slash - start);
  *path = url.substr(slash, end == std::string::npos ? std::string::npos : end - slash);
  return true;
}

std::string TakeString(char *value) {
  std::string out = value != nullptr ? std::string(value) : std::string();
  if (value != nullptr) OH_ArkWeb_ReleaseString(value);
  return out;
}

}  // namespace

class Origin {
 public:
  Origin()
      : files_("migo-origin-files"), frames_("migo-origin-frames"), sync_("migo-origin-sync"),
        service_("migo-origin-service") {}

  void UseSession(MigoSession *session, const std::string &engine_root) {
    std::lock_guard<std::mutex> lock(gate_mutex_);
    session_ = session;
    engine_root_ = engine_root;
    on_idle_ = nullptr;
    std::lock_guard<std::mutex> root(content_root_mutex_);
    content_root_.clear();
  }

  bool CloseSession(std::function<void()> on_idle) {
    std::lock_guard<std::mutex> lock(gate_mutex_);
    session_ = nullptr;
    if (in_flight_ == 0) {
      on_idle_ = nullptr;
      return true;
    }
    on_idle_ = std::move(on_idle);
    return false;
  }

  bool Attach(const std::string &web_tag) {
    if (handler_ == nullptr) {
      OH_ArkWeb_CreateSchemeHandler(&handler_);
      if (handler_ == nullptr) return false;
      OH_ArkWebSchemeHandler_SetUserData(handler_, this);
      OH_ArkWebSchemeHandler_SetOnRequestStart(handler_, &Origin::OnRequestStart);
      OH_ArkWebSchemeHandler_SetOnRequestStop(handler_, &Origin::OnRequestStop);
    }
    web_tag_ = web_tag;
    const std::string scheme(migo_origin::kScheme);
    return OH_ArkWeb_SetSchemeHandler(scheme.c_str(), web_tag_.c_str(), handler_);
  }

 private:
  static Origin *From(const ArkWeb_SchemeHandler *handler) {
    return static_cast<Origin *>(OH_ArkWebSchemeHandler_GetUserData(handler));
  }

  static void OnRequestStart(const ArkWeb_SchemeHandler *scheme_handler, ArkWeb_ResourceRequest *request,
                             const ArkWeb_ResourceHandler *handler, bool *intercept) {
    *intercept = true;
    Origin *origin = From(scheme_handler);
    auto exchange = std::make_shared<Exchange>();
    exchange->request = request;
    exchange->handler = handler;
    char *value = nullptr;
    OH_ArkWebResourceRequest_GetMethod(request, &value);
    exchange->method = TakeString(value);
    value = nullptr;
    OH_ArkWebResourceRequest_GetUrl(request, &value);
    const std::string url = TakeString(value);
    ArkWeb_RequestHeaderList *headers = nullptr;
    OH_ArkWebResourceRequest_GetRequestHeaders(request, &headers);
    if (headers != nullptr) {
      const int32_t count = OH_ArkWebRequestHeaderList_GetSize(headers);
      for (int32_t i = 0; i < count; ++i) {
        char *key = nullptr;
        char *val = nullptr;
        OH_ArkWebRequestHeaderList_GetHeader(headers, i, &key, &val);
        const std::string name = Lower(TakeString(key));
        const std::string text = TakeString(val);
        if (name == "range") {
          exchange->has_range = true;
          exchange->range = text;
        }
      }
      OH_ArkWebRequestHeaderList_Destroy(headers);
    }
    {
      std::lock_guard<std::mutex> lock(origin->exchanges_mutex_);
      origin->exchanges_[request] = exchange;
    }
    std::string raw_path;
    if (!SplitUrl(url, &exchange->host, &raw_path)) {
      origin->files_.Post([origin, exchange] { origin->Refuse(*exchange, 400, "not a migo-content URL"); });
      return;
    }
    std::optional<std::string> path = migo_origin::PercentDecodePath(raw_path);
    if (!path) {
      origin->files_.Post([origin, exchange] { origin->Refuse(*exchange, 400, "the path does not decode"); });
      return;
    }
    exchange->path = *path;
    origin->Route(exchange);
  }

  static void OnRequestStop(const ArkWeb_SchemeHandler *scheme_handler, const ArkWeb_ResourceRequest *request) {
    Origin *origin = From(scheme_handler);
    std::shared_ptr<Exchange> exchange;
    {
      std::lock_guard<std::mutex> lock(origin->exchanges_mutex_);
      auto found = origin->exchanges_.find(request);
      if (found != origin->exchanges_.end()) {
        exchange = found->second;
        origin->exchanges_.erase(found);
      }
    }
    if (!exchange) {
      OH_ArkWebResourceRequest_Destroy(request);
      return;
    }
    std::lock_guard<std::recursive_mutex> lock(exchange->mutex);
    exchange->stopped = true;
    /* The continuations hold the exchange; dropping them breaks the cycle a request stopped mid-body would leave. */
    exchange->on_body = nullptr;
    exchange->on_body_failed = nullptr;
    if (exchange->stream != nullptr) {
      origin->ForgetStream(exchange->stream);
      OH_ArkWebResourceRequest_DestroyHttpBodyStream(exchange->stream);
      exchange->stream = nullptr;
    }
    OH_ArkWebResourceRequest_Destroy(exchange->request);
    OH_ArkWebResourceHandler_Destroy(exchange->handler);
    exchange->request = nullptr;
    exchange->handler = nullptr;
  }

  void Route(const std::shared_ptr<Exchange> &exchange) {
    const std::string &path = exchange->path;
    const bool post = exchange->method == "POST";
    if (path == kSyncPath) {
      if (!post) return sync_.Post([this, exchange] { Refuse(*exchange, 405, "the sync endpoint takes POST"); });
      return ReadBody(exchange, kMaxSyncCallBytes, &sync_, [this, exchange] { AnswerSync(*exchange); });
    }
    if (path == kFramePath) {
      if (!post) return frames_.Post([this, exchange] { Refuse(*exchange, 405, "the frame endpoint takes POST"); });
      return ReadBody(exchange, kMaxFrameBytes, &frames_, [this, exchange] { DeliverFrame(*exchange); });
    }
    if (path == kServicePath) {
      if (!post) {
        return service_.Post([this, exchange] { Refuse(*exchange, 405, "the service endpoint takes POST"); });
      }
      return ReadBody(exchange, kMaxServiceBytes, &service_, [this, exchange] { AdmitService(*exchange); });
    }
    if (path.compare(0, kReplyPrefix.size(), kReplyPrefix) == 0) {
      return service_.Post([this, exchange] { TakeParked(*exchange); });
    }
    files_.Post([this, exchange] { ServeFile(*exchange); });
  }

  /* ---- the session ------------------------------------------------------------------------------------------- */

  /* The session, held for one request's engine calls. A worker enters the library only through one of these, and one
   * is only handed out while the session is open, so once CloseSession has run no call can enter the library for a
   * session the host is about to destroy. A call already inside is the library's to end: it holds its own pin, and
   * migo_session_destroy settles what it is blocked in. */
  class SessionUse {
   public:
    SessionUse(Origin *origin, MigoSession *session) : origin_(origin), session_(session) {}
    SessionUse(const SessionUse &) = delete;
    SessionUse &operator=(const SessionUse &) = delete;
    ~SessionUse() {
      if (session_ != nullptr) origin_->Leave();
    }
    MigoSession *get() const { return session_; }
    explicit operator bool() const { return session_ != nullptr; }

   private:
    Origin *origin_;
    MigoSession *session_;
  };

  SessionUse Enter() {
    std::lock_guard<std::mutex> lock(gate_mutex_);
    if (session_ == nullptr) return SessionUse(this, nullptr);
    ++in_flight_;
    return SessionUse(this, session_);
  }

  void Leave() {
    std::function<void()> on_idle;
    {
      std::lock_guard<std::mutex> lock(gate_mutex_);
      if (--in_flight_ == 0 && session_ == nullptr) {
        on_idle = std::move(on_idle_);
        on_idle_ = nullptr;
      }
    }
    /* Outside the lock: it destroys the session, and may close this gate again. */
    if (on_idle) on_idle();
  }

  /* ---- request bodies ------------------------------------------------------------------------------------------ */

  void ReadBody(const std::shared_ptr<Exchange> &exchange, size_t limit, WorkQueue *queue,
                std::function<void()> then) {
    std::lock_guard<std::recursive_mutex> lock(exchange->mutex);
    if (exchange->stopped) return;
    exchange->body_limit = limit;
    exchange->on_body = [queue, then] { queue->Post(then); };
    exchange->on_body_failed = [this, queue, exchange](int status, std::string why) {
      queue->Post([this, exchange, status, why] { Refuse(*exchange, status, why); });
    };
    OH_ArkWebResourceRequest_GetHttpBodyStream(exchange->request, &exchange->stream);
    if (exchange->stream == nullptr) {
      /* A POST with no body: an empty one. */
      std::function<void()> on_body = std::move(exchange->on_body);
      exchange->on_body = nullptr;
      exchange->on_body_failed = nullptr;
      on_body();
      return;
    }
    {
      std::lock_guard<std::mutex> streams(streams_mutex_);
      streams_[exchange->stream] = exchange;
    }
    OH_ArkWebHttpBodyStream_SetUserData(exchange->stream, this);
    OH_ArkWebHttpBodyStream_SetReadCallback(exchange->stream, &Origin::OnBodyRead);
    OH_ArkWebHttpBodyStream_Init(exchange->stream, &Origin::OnBodyInit);
  }

  std::shared_ptr<Exchange> StreamExchange(const ArkWeb_HttpBodyStream *stream) {
    std::lock_guard<std::mutex> lock(streams_mutex_);
    auto found = streams_.find(stream);
    if (found == streams_.end()) return nullptr;
    return found->second.lock();
  }

  void ForgetStream(const ArkWeb_HttpBodyStream *stream) {
    std::lock_guard<std::mutex> lock(streams_mutex_);
    streams_.erase(stream);
  }

  static void OnBodyInit(const ArkWeb_HttpBodyStream *stream, ArkWeb_NetError result) {
    auto *origin = static_cast<Origin *>(OH_ArkWebHttpBodyStream_GetUserData(stream));
    std::shared_ptr<Exchange> exchange = origin->StreamExchange(stream);
    if (!exchange) return;
    std::lock_guard<std::recursive_mutex> lock(exchange->mutex);
    if (exchange->stopped || exchange->stream != stream) return;
    if (result != ARKWEB_NET_OK) {
      origin->FinishBody(*exchange, 400, "the request body could not be opened");
      return;
    }
    const uint64_t size = OH_ArkWebHttpBodyStream_GetSize(stream);
    if (size > exchange->body_limit) {
      origin->FinishBody(*exchange, 413, "the request body is larger than this endpoint takes");
      return;
    }
    exchange->body.reserve(static_cast<size_t>(size));
    exchange->chunk.resize(kBodyChunkBytes);
    if (OH_ArkWebHttpBodyStream_IsEof(stream)) {
      origin->FinishBody(*exchange, 0, std::string());
      return;
    }
    OH_ArkWebHttpBodyStream_Read(stream, exchange->chunk.data(), kBodyChunkBytes);
  }

  static void OnBodyRead(const ArkWeb_HttpBodyStream *stream, uint8_t *buffer, int bytes_read) {
    auto *origin = static_cast<Origin *>(OH_ArkWebHttpBodyStream_GetUserData(stream));
    std::shared_ptr<Exchange> exchange = origin->StreamExchange(stream);
    if (!exchange) return;
    std::lock_guard<std::recursive_mutex> lock(exchange->mutex);
    if (exchange->stopped || exchange->stream != stream) return;
    if (bytes_read < 0) {
      origin->FinishBody(*exchange, 400, "the request body did not read");
      return;
    }
    if (exchange->body.size() + static_cast<size_t>(bytes_read) > exchange->body_limit) {
      origin->FinishBody(*exchange, 413, "the request body is larger than this endpoint takes");
      return;
    }
    exchange->body.insert(exchange->body.end(), buffer, buffer + bytes_read);
    if (bytes_read == 0 || OH_ArkWebHttpBodyStream_IsEof(stream)) {
      origin->FinishBody(*exchange, 0, std::string());
      return;
    }
    OH_ArkWebHttpBodyStream_Read(stream, exchange->chunk.data(), kBodyChunkBytes);
  }

  /* With exchange.mutex held: the body is complete (status 0) or refused. The stream goes either way. */
  void FinishBody(Exchange &exchange, int status, std::string why) {
    ForgetStream(exchange.stream);
    OH_ArkWebResourceRequest_DestroyHttpBodyStream(exchange.stream);
    exchange.stream = nullptr;
    exchange.chunk.clear();
    exchange.chunk.shrink_to_fit();
    /* Taken out before they run: they hold the exchange, which holds them. */
    std::function<void()> on_body = std::move(exchange.on_body);
    std::function<void(int, std::string)> on_body_failed = std::move(exchange.on_body_failed);
    exchange.on_body = nullptr;
    exchange.on_body_failed = nullptr;
    if (status == 0) {
      if (on_body) on_body();
    } else if (on_body_failed) {
      on_body_failed(status, std::move(why));
    }
  }

  /* ---- answers ------------------------------------------------------------------------------------------------- */

  /* Answer with `status`, `headers` and the pieces of a body, if ArkWeb still wants the answer. One lock for the whole
   * answer, so a stop cannot land between its parts. */
  void Finish(Exchange &exchange, int status, const Headers &headers,
              const std::vector<std::pair<const uint8_t *, size_t>> &pieces) {
    std::lock_guard<std::recursive_mutex> lock(exchange.mutex);
    if (exchange.stopped) return;
    ArkWeb_Response *response = nullptr;
    OH_ArkWeb_CreateResponse(&response);
    if (response == nullptr) {
      OH_ArkWebResourceHandler_DidFailWithError(exchange.handler, ARKWEB_ERR_FAILED);
      return;
    }
    OH_ArkWebResponse_SetStatus(response, status);
    for (const auto &[name, value] : headers) {
      if (Lower(name) == "content-type") OH_ArkWebResponse_SetMimeType(response, value.c_str());
      OH_ArkWebResponse_SetHeaderByName(response, name.c_str(), value.c_str(), true);
    }
    // Every answer, a refusal or a module as much as a file: a document or Worker script without them is not isolated.
    for (const auto &[name, value] : migo_origin::CrossOriginIsolationHeaders()) {
      OH_ArkWebResponse_SetHeaderByName(response, name.c_str(), value.c_str(), true);
    }
    OH_ArkWebResourceHandler_DidReceiveResponse(exchange.handler, response);
    for (const auto &[data, length] : pieces) {
      if (length > 0) OH_ArkWebResourceHandler_DidReceiveData(exchange.handler, data, static_cast<int64_t>(length));
    }
    OH_ArkWebResourceHandler_DidFinish(exchange.handler);
    OH_ArkWeb_DestroyResponse(response);
  }

  void Refuse(Exchange &exchange, int status, const std::string &why) {
    Finish(exchange, status, {{"Content-Type", "text/plain; charset=utf-8"}, {"Cache-Control", "no-store"}},
           {{reinterpret_cast<const uint8_t *>(why.data()), why.size()}});
  }

  /* Every verdict the engine reaches -- a failed call included -- is a 200 with the engine's answer: the verdict is
   * in the body and the producer reads it there. Another status means there is no answer, which the producer reports
   * as a transport failure. The header and the reply go as two pieces: joining them would copy a readback that can be
   * a whole screen. */
  void AnswerSync(Exchange &exchange) {
    SessionUse session = Enter();
    if (!session) return Refuse(exchange, 503, "no session is answering synchronous calls");
    uint8_t header[MIGO_SYNC_ANSWER_HEADER_BYTES] = {0};
    MigoSyncReply *reply = nullptr;
    const MigoResult result = migo_session_call_sync(session.get(), exchange.body.data(), exchange.body.size(),
                                                     MonotonicNanos(), header, sizeof header, &reply);
    if (result != MIGO_OK) {
      if (reply != nullptr) migo_sync_reply_release(reply);
      Refuse(exchange, 503, "no session is answering synchronous calls");
      return;
    }
    const uint8_t *bytes = nullptr;
    size_t length = 0;
    if (reply != nullptr && migo_sync_reply_bytes(reply, &bytes, &length) != MIGO_OK) {
      migo_sync_reply_release(reply);
      Refuse(exchange, 503, "the synchronous answer could not be read");
      return;
    }
    Finish(exchange, 200, {{"Content-Type", "application/octet-stream"}, {"Cache-Control", "no-store"}},
           {{header, sizeof header}, {bytes, length}});
    if (reply != nullptr) migo_sync_reply_release(reply);
  }

  /* 204 whatever the engine decided: the verdict comes back on the downlink, which the producer reads. */
  void DeliverFrame(Exchange &exchange) {
    SessionUse session = Enter();
    if (!session) return Refuse(exchange, 503, "no session is taking frames");
    MigoFrameIngressOutcome outcome{};
    outcome.struct_size = static_cast<uint32_t>(sizeof outcome);
    outcome.abi_version = MIGO_ABI_VERSION_CURRENT;
    const MigoResult result =
        migo_session_submit_external_frame(session.get(), exchange.body.data(), exchange.body.size(), &outcome);
    if (result != MIGO_OK) {
      Refuse(exchange, 400, "the engine refused the frame");
      return;
    }
    Finish(exchange, 204, {{"Content-Type", "application/octet-stream"}, {"Cache-Control", "no-store"}}, {});
  }

  void AdmitService(Exchange &exchange) {
    SessionUse session = Enter();
    if (!session) return Refuse(exchange, 503, "no session is admitting service messages");
    uint32_t refusal = 0;
    const MigoResult result =
        migo_session_submit_service(session.get(), exchange.body.data(), exchange.body.size(), &refusal);
    if (result != MIGO_OK) {
      Refuse(exchange, 503, "no session is admitting service messages");
    } else if (refusal != 0) {
      Refuse(exchange, 409, "the engine refused the message: " + std::to_string(refusal));
    } else {
      Finish(exchange, 204, {{"Content-Type", "application/octet-stream"}, {"Cache-Control", "no-store"}}, {});
    }
  }

  /* `/__migo/reply/<generation>/<request id>`: 404 for an answer that is not there -- taken already, or another
   * generation's. */
  void TakeParked(Exchange &exchange) {
    SessionUse session = Enter();
    if (!session) return Refuse(exchange, 503, "no session holds parked answers");
    if (exchange.method != "GET") {
      Refuse(exchange, 405, "a parked answer is taken with GET");
      return;
    }
    const std::string rest = exchange.path.substr(kReplyPrefix.size());
    unsigned long generation = 0;
    unsigned long request_id = 0;
    char tail = 0;
    if (std::sscanf(rest.c_str(), "%lu/%lu%c", &generation, &request_id, &tail) != 2 || generation > 0xFFFFFFFFul ||
        request_id > 0xFFFFFFFFul) {
      Refuse(exchange, 400, "a parked answer is named by generation and request id");
      return;
    }
    MigoOwnedBytes *owned = nullptr;
    if (migo_session_take_parked_reply(session.get(), static_cast<uint32_t>(generation),
                                       static_cast<uint32_t>(request_id), &owned) != MIGO_OK ||
        owned == nullptr) {
      Refuse(exchange, 404, "no parked answer " + std::to_string(generation) + "/" + std::to_string(request_id));
      return;
    }
    const uint8_t *bytes = nullptr;
    size_t length = 0;
    migo_owned_bytes_view(owned, &bytes, &length);
    Finish(exchange, 200, {{"Content-Type", "application/octet-stream"}, {"Cache-Control", "no-store"}},
           {{bytes, length}});
    migo_owned_bytes_release(owned);
  }

  /* ---- files --------------------------------------------------------------------------------------------------- */

  /* Where the session mounted its content; read once per session. */
  std::string ContentRoot(const SessionUse &session) {
    std::lock_guard<std::mutex> lock(content_root_mutex_);
    if (content_root_.empty()) {
      std::vector<char> buffer(4096);
      size_t length = 0;
      MigoResult result = migo_session_copy_content_root(session.get(), buffer.data(), buffer.size(), &length);
      if (result == MIGO_ERROR_INVALID_ARGUMENT && length + 1 > buffer.size()) {
        buffer.resize(length + 1);
        result = migo_session_copy_content_root(session.get(), buffer.data(), buffer.size(), &length);
      }
      if (result == MIGO_OK) content_root_.assign(buffer.data(), length);
    }
    return content_root_;
  }

  void ServeFile(Exchange &exchange) {
    SessionUse session = Enter();
    if (!session) return Refuse(exchange, 503, "no content is loaded");
    if (exchange.method != "GET" && exchange.method != "HEAD") {
      Refuse(exchange, 405, "content is read with GET");
      return;
    }
    const std::string root = ContentRoot(session);
    if (root.empty()) {
      Refuse(exchange, 503, "no content is loaded");
      return;
    }
    const migo_origin::Resolved resolved =
        migo_origin::Resolve(exchange.path, exchange.host, root, engine_root_);
    switch (resolved.resolution) {
      case migo_origin::Resolution::kReservedPathWithoutEngineRoot:
        /* 404 rather than 403: nothing was refused, there is nothing there. */
        return Refuse(exchange, 404, "/__migo/ is reserved for engine modules and this origin serves none");
      case migo_origin::Resolution::kWrongHost:
        return Refuse(exchange, 400, "this origin serves content and the request names " + exchange.host);
      case migo_origin::Resolution::kOutsidePackage:
        return Refuse(exchange, 403, "the path resolves outside the content package");
      case migo_origin::Resolution::kFile:
        break;
    }
    if (std::optional<std::string> module = migo_origin::ContentModulePath(exchange.path)) {
      return ServeModule(exchange, session, *module);
    }
    ServeBytes(exchange, resolved.path);
  }

  /* A game's script, as the engine evaluates it: the path goes to the engine, which resolves, contains and reads. A
   * module's source is computed, not a file, so there is no range to serve. */
  void ServeModule(Exchange &exchange, const SessionUse &session, const std::string &module_path) {
    MigoOwnedBytes *owned = nullptr;
    uint32_t status = 0;
    const MigoResult result =
        migo_session_read_content_module(session.get(), module_path.data(), module_path.size(), &owned, &status);
    if (result != MIGO_OK || owned == nullptr) {
      if (owned != nullptr) migo_owned_bytes_release(owned);
      return Refuse(exchange, 503, "the engine could not read the module");
    }
    const uint8_t *bytes = nullptr;
    size_t length = 0;
    migo_owned_bytes_view(owned, &bytes, &length);
    if (status == MIGO_CONTENT_MODULE_SERVED) {
      Finish(exchange, 200,
             {{"Content-Type", "text/javascript; charset=utf-8"},
              {"Content-Length", std::to_string(length)},
              {"Cache-Control", "no-store"}},
             {{bytes, length}});
    } else {
      const int http = status == MIGO_CONTENT_MODULE_NOT_FOUND ? 404
                       : status == MIGO_CONTENT_MODULE_REFUSED ? 403
                                                                : 500;
      Refuse(exchange, http, std::string(reinterpret_cast<const char *>(bytes), length));
    }
    migo_owned_bytes_release(owned);
  }

  /* A file, whole or the range asked for, streamed in bounded pieces so a large asset is never held whole. */
  void ServeBytes(Exchange &exchange, const std::string &path) {
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
      return Refuse(exchange, errno == ENOENT || errno == ENOTDIR ? 404 : 403, "the file could not be opened");
    }
    struct stat info {};
    if (::fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) {
      ::close(fd);
      return Refuse(exchange, 404, "not a file");
    }
    const int64_t size = static_cast<int64_t>(info.st_size);
    const migo_origin::ByteRange range =
        migo_origin::ParseByteRange(exchange.has_range ? &exchange.range : nullptr, size);
    if (range.kind == migo_origin::ByteRange::Kind::kUnsatisfiable) {
      ::close(fd);
      return Finish(exchange, 416,
                    {{"Content-Type", "text/plain; charset=utf-8"},
                     {"Content-Range", "bytes */" + std::to_string(size)}},
                    {});
    }
    const bool partial = range.kind == migo_origin::ByteRange::Kind::kPartial;
    const int64_t start = partial ? range.start : 0;
    const int64_t length = partial ? range.length : size;
    const size_t dot = path.find_last_of("./");
    const std::string extension = dot != std::string::npos && path[dot] == '.' ? path.substr(dot + 1) : std::string();
    const Headers headers = migo_origin::ResponseHeaders(extension, start, length, size, partial);

    std::lock_guard<std::recursive_mutex> lock(exchange.mutex);
    if (exchange.stopped) {
      ::close(fd);
      return;
    }
    ArkWeb_Response *response = nullptr;
    OH_ArkWeb_CreateResponse(&response);
    if (response == nullptr) {
      ::close(fd);
      OH_ArkWebResourceHandler_DidFailWithError(exchange.handler, ARKWEB_ERR_FAILED);
      return;
    }
    OH_ArkWebResponse_SetStatus(response, partial ? 206 : 200);
    for (const auto &[name, value] : headers) {
      if (name == "Content-Type") OH_ArkWebResponse_SetMimeType(response, value.c_str());
      OH_ArkWebResponse_SetHeaderByName(response, name.c_str(), value.c_str(), true);
    }
    OH_ArkWebResourceHandler_DidReceiveResponse(exchange.handler, response);
    OH_ArkWeb_DestroyResponse(response);
    if (exchange.method == "GET") {
      std::vector<uint8_t> buffer(static_cast<size_t>(std::min<int64_t>(length, kStreamChunkBytes)));
      int64_t offset = start;
      int64_t left = length;
      while (left > 0) {
        const size_t want = static_cast<size_t>(std::min<int64_t>(left, static_cast<int64_t>(buffer.size())));
        const ssize_t got = ::pread(fd, buffer.data(), want, offset);
        if (got <= 0) {
          ::close(fd);
          OH_ArkWebResourceHandler_DidFailWithError(exchange.handler, ARKWEB_ERR_FAILED);
          return;
        }
        OH_ArkWebResourceHandler_DidReceiveData(exchange.handler, buffer.data(), got);
        offset += got;
        left -= got;
      }
    }
    ::close(fd);
    OH_ArkWebResourceHandler_DidFinish(exchange.handler);
  }

  /* The gate: the session requests are answered for, how many requests are inside the library for it, and what to call
   * when the last of those leaves a closed gate. */
  std::mutex gate_mutex_;
  MigoSession *session_ = nullptr;
  size_t in_flight_ = 0;
  std::function<void()> on_idle_;
  std::mutex content_root_mutex_;
  std::string content_root_;
  std::string engine_root_;
  ArkWeb_SchemeHandler *handler_ = nullptr;
  std::string web_tag_;
  std::mutex exchanges_mutex_;
  std::map<const ArkWeb_ResourceRequest *, std::shared_ptr<Exchange>> exchanges_;
  std::mutex streams_mutex_;
  std::map<const ArkWeb_HttpBodyStream *, std::weak_ptr<Exchange>> streams_;
  /* Declared last so they are destroyed -- joined -- first, before anything their work touches. */
  WorkQueue files_;
  WorkQueue frames_;
  WorkQueue sync_;
  WorkQueue service_;
};

bool RegisterContentScheme() {
  static std::once_flag once;
  static bool registered = false;
  std::call_once(once, [] {
    const std::string scheme(migo_origin::kScheme);
    const int32_t options = ARKWEB_SCHEME_OPTION_STANDARD | ARKWEB_SCHEME_OPTION_SECURE |
                            ARKWEB_SCHEME_OPTION_CORS_ENABLED | ARKWEB_SCHEME_OPTION_FETCH_ENABLED |
                            ARKWEB_SCHEME_OPTION_CODE_CACHE_ENABLED;
    const int32_t result = OH_ArkWeb_RegisterCustomSchemes(scheme.c_str(), options);
    registered = result == 0;
    if (!registered) LOGE("registering the %{public}s scheme failed: %{public}d", scheme.c_str(), result);
  });
  return registered;
}

Origin *TheOrigin() {
  /* Deliberately never destroyed (TheOrigin's contract): a static object would be destroyed at exit while ArkWeb's IO
   * thread may still call back into it. */
  static Origin *origin = new Origin();
  return origin;
}

void UseSession(Origin *origin, MigoSession *session, const std::string &engine_root) {
  origin->UseSession(session, engine_root);
}

bool CloseSession(Origin *origin, std::function<void()> on_idle) { return origin->CloseSession(std::move(on_idle)); }

bool AttachOrigin(Origin *origin, const std::string &web_tag) { return origin != nullptr && origin->Attach(web_tag); }

}  // namespace migo_pplus
