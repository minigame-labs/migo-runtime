/*
 * OpenHarmony native host for migo.
 *
 * The engine is reached only through the public C ABI under <migo/>; nothing
 * here includes an engine header. That is the same discipline the Android
 * NativeActivity host and the Linux/Win32 hosts follow, and it is what makes
 * this file a consumer of the SDK rather than part of it.
 *
 * The surface arrives from ArkUI's XComponent, whose OnSurfaceCreated callback
 * hands over an OHNativeWindow*. That pointer is exactly what
 * MigoOpenHarmonyNativeWindowDescriptor carries, so no translation is needed --
 * only ownership discipline: the host keeps its reference, the engine takes its
 * own, and the host must not destroy the window until the release observer
 * reports RELEASED.
 */

#include <ace/xcomponent/native_interface_xcomponent.h>
#include <arkui/ui_input_event.h> /* ARKUI_MODIFIER_KEY_* */
#include <hilog/log.h>
#include <napi/native_api.h>

#include <cmath>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <unordered_set>

#include <migo/migo.h>
/* migo.h is the engine/session umbrella and deliberately pulls in no platform
 * descriptor: including one would drag a platform SDK header into hosts that
 * have nothing to do with it. The typed descriptor is opted into here. */
#include <migo/platform/openharmony.h>

#include "host_service_bridge.h"
#include "key_mapping.h"
#include "recorder.h"

/* The Performance+ product (build-ohos-host.sh --product external-frames): content's JavaScript runs in ArkWeb, which
 * has the JIT an app's own engine is not given on a phone, and the engine renders what the producer there sends
 * (docs/harmonyos-performance-plus-plan.md). The engine has no JavaScript of its own in this product. */
#if defined(MIGO_OHOS_PERFORMANCE_PLUS) && MIGO_OHOS_PERFORMANCE_PLUS
#define MIGO_HOST_PERFORMANCE_PLUS 1
#include <cerrno>
#include <cstdio>
#include <string_view>
#include <sys/random.h>
#include <unistd.h>

#include <migo/external_frames.h>

#include "content_origin_rules.h"
#include "performance_plus_origin.h"
#else
#define MIGO_HOST_PERFORMANCE_PLUS 0
#endif

#define MIGO_LOG_TAG "migo-host"
#define LOGI(...)                                                              \
  OH_LOG_Print(LOG_APP, LOG_INFO, 0xF000, MIGO_LOG_TAG, __VA_ARGS__)
#define LOGE(...)                                                              \
  OH_LOG_Print(LOG_APP, LOG_ERROR, 0xF000, MIGO_LOG_TAG, __VA_ARGS__)
/* Content's console has a tag of its own, so a reader -- a developer, or a test
 * lane collecting verdict lines -- can take exactly it out of hilog. */
#define MIGO_CONSOLE_TAG "migo-console"

namespace {

enum class StartState : uint8_t {
  Stopped,
  Starting,
  Started,
  Stopping,
};

/* What a session is started with: start's arguments, kept by the host so a
 * restart can start the next session with them. */
struct StartParams {
  std::string files_dir;
  std::string cache_dir;
  std::string content_id;
  double scale_factor = 1.0;
  std::string network_policy;
  std::string launch_options;
};

struct Host {
  /* State is read by the N-API/UI callback and the asynchronous release
   * callback. No engine call is made while this mutex is held. */
  std::mutex state_mutex;
  /* The C ABI permits different Sessions to be driven concurrently, but the
   * host must serialize calls through one Session. Native XComponent events
   * are not guaranteed to share ArkTS's thread, so this is broader than a
   * surface-only lock. It is never held while waiting for GPU completion. */
  std::mutex api_mutex;
  napi_threadsafe_function dispatcher = nullptr;
  MigoEngine *engine = nullptr;
  MigoSession *session = nullptr;
  MigoSurfaceAttachment *attachment = nullptr;
  MigoSurfaceRelease *release = nullptr;
  /* The surface can arrive before the engine exists: ArkUI creates it when
   * the component is laid out, while the engine is created from the page's
   * onLoad. Whichever happens second performs the attach, so neither
   * ordering loses the window. */
  OH_NativeXComponent *pending_component = nullptr;
  void *pending_window = nullptr;
  uint64_t generation = 0;
  uint64_t detaching_generation = 0;
  uint64_t release_generation = 0;
  uint64_t release_callback_generation = 0;
  bool release_callback_seen = false;
  bool release_completion_claimed = false;
  bool detach_in_progress = false;
  bool teardown_claimed = false;
  StartState start_state = StartState::Stopped;
  /* Desired Ability level plus the last level successfully delivered to the
   * live Session. Keeping both makes a transient ABI failure retryable. */
  bool foreground = true;
  bool applied_foreground = true;
  bool foreground_state_valid = false;
  bool content_loaded = false;
  std::string files_dir;
  std::string cache_dir;
  std::string content_id;
  /* Physical pixels per CSS pixel. Kept because touch coordinates cross the
   * ABI in CSS pixels while the platform reports physical ones. */
  float scale_factor = 1.0f;
  /* What ArkTS asked to be called when content exits (setExitHandler): it
   * closes the Ability, as a host does. Created, used and released only on the
   * ArkTS thread, so no lock guards it. */
  napi_ref exit_handler = nullptr;
  /* The app id the host reports (setHostAppId): its bundle name. */
  std::string host_app_id;
  /* What the running session was started with, for a restart to start the
   * next one with. */
  StartParams session_params;
  /* The surface ArkUI has created and not yet destroyed, whether or not a
   * session is attached to it: a restart attaches the next session to it. */
  OH_NativeXComponent *live_component = nullptr;
  void *live_window = nullptr;
  /* Content asked to be launched again (on_restart_requested): the session is
   * stopping, and the next starts with these launch options once it has. */
  bool restart_pending = false;
  std::string restart_launch_options;
  /* What ArkTS asked to be called when content restarts (setRestartHandler):
   * the producer page goes. ArkTS thread only, like exit_handler. */
  napi_ref restart_handler = nullptr;
#if MIGO_HOST_PERFORMANCE_PLUS
  /* The session's 128-bit identity, the shared secret between the producer's
   * transport and the session: every packet carries it and ingress refuses a
   * packet that does not. Generated by the host, which owns both ends. */
  uint8_t launch_nonce[16] = {};
  /* What the game is launched with, as the session was created with it: the
   * producer's engine layer reads it too. */
  std::string launch_options;
  /* Where the producer is staged (setProducer). */
  std::string producer_root;
  /* Called with the producer's configuration once the frame endpoint is up
   * (setProducer). ArkTS thread only, like exit_handler. */
  napi_ref producer_handler = nullptr;
  /* Whether this session's producer has been configured. */
  bool producer_started = false;
#endif
};

Host g_host;
/* The env of the dispatched task running now, null outside one. Host callbacks
 * run inside run_dispatched_task on the ArkTS thread but are not handed an env;
 * the one that has to call back into ArkTS (on_exit_requested) reads it here. */
napi_env g_dispatch_env = nullptr;
std::mutex g_dispatcher_init_mutex;
constexpr size_t kMaxPathBytes = 4096;
constexpr size_t kMaxContentIdBytes = 255;
/* A host setting handed to the session as JSON (network policy, launch
 * options). Far above any real one; a bound so a bad caller cannot make the
 * host copy an unbounded string. */
constexpr size_t kMaxSettingJsonBytes = 64 * 1024;

struct DispatchedTask {
  MigoTaskFn function;
  void *context;
};

void run_dispatched_task(napi_env env, napi_value js_callback, void *context,
                         void *data) {
  (void)env;
  (void)js_callback;
  (void)context;
  std::unique_ptr<DispatchedTask> task(static_cast<DispatchedTask *>(data));
  /* Even when ArkTS is shutting down and env is null, invoke the Migo task
   * exactly once. Session teardown converts it into a cancellation wrapper
   * that only releases engine-owned storage and cannot touch user_data. */
  if (task != nullptr && task->function != nullptr) {
    g_dispatch_env = env;
    task->function(task->context);
    g_dispatch_env = nullptr;
  }
}

void finalize_dispatcher(napi_env env, void *finalize_data,
                         void *finalize_hint) {
  (void)env;
  (void)finalize_hint;
  Host *host = static_cast<Host *>(finalize_data);
  if (host != nullptr) {
    std::lock_guard<std::mutex> lock(host->state_mutex);
    host->dispatcher = nullptr;
  }
}

bool ensure_dispatcher(napi_env env) {
  std::lock_guard<std::mutex> init_lock(g_dispatcher_init_mutex);
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.dispatcher != nullptr) {
      return true;
    }
  }

  napi_value resource_name = nullptr;
  if (napi_create_string_utf8(env, "Migo host dispatcher", NAPI_AUTO_LENGTH,
                              &resource_name) != napi_ok) {
    return false;
  }
  napi_threadsafe_function dispatcher = nullptr;
  napi_status status = napi_create_threadsafe_function(
      env, nullptr, nullptr, resource_name,
      256, /* bounded: a stalled UI loop cannot retain unbounded callbacks */
      1, &g_host, finalize_dispatcher, &g_host, run_dispatched_task,
      &dispatcher);
  if (status != napi_ok || dispatcher == nullptr) {
    return false;
  }
  /* The dispatcher must not keep the ArkTS event loop alive after the page
   * and its native module would otherwise be collectible. */
  if (napi_unref_threadsafe_function(env, dispatcher) != napi_ok) {
    napi_release_threadsafe_function(dispatcher, napi_tsfn_abort);
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.dispatcher = dispatcher;
  }
  return true;
}

bool try_finalize_surface_release(Host *host);
void attach_surface(OH_NativeXComponent *component, void *window);
void attach_pending_surface_if_ready();
MigoResult finish_stop_if_ready();
MigoResult start_session(const StartParams &params);
MigoResult request_stop();

void on_surface_released(void *user_data, MigoSession *session,
                         uint64_t generation) {
  (void)session;
  Host *host = static_cast<Host *>(user_data);
  if (host == nullptr) {
    return;
  }

  bool accepted = false;
  {
    std::lock_guard<std::mutex> lock(host->state_mutex);
    /* The generation check also rejects a delayed edge from an older
     * attachment after a new detach has started. */
    const uint64_t expected = host->release_generation != 0
                                  ? host->release_generation
                                  : host->detaching_generation;
    if (!host->detach_in_progress || expected == 0 || generation != expected) {
      return;
    }
    host->release_callback_seen = true;
    host->release_callback_generation = generation;
    accepted = true;
  }

  /* Query is level-triggered and non-blocking. It is deliberately outside the
   * state mutex so an engine/render callback can never stall the UI callback.
   */
  bool finalized = false;
  if (accepted) {
    std::lock_guard<std::mutex> api_lock(host->api_mutex);
    finalized = try_finalize_surface_release(host);
  }
  if (finalized) {
    if (finish_stop_if_ready() == MIGO_ERROR_INVALID_STATE) {
      attach_pending_surface_if_ready();
    }
  }
}

bool try_finalize_surface_release(Host *host) {
  MigoSurfaceRelease *release = nullptr;
  uint64_t expected_generation = 0;
  {
    std::lock_guard<std::mutex> lock(host->state_mutex);
    if (host->release == nullptr || host->release_completion_claimed) {
      return false;
    }
    host->release_completion_claimed = true;
    release = host->release;
    expected_generation = host->release_generation;
  }

  MigoSurfaceReleaseStatus status;
  memset(&status, 0, sizeof status);
  status.struct_size = (uint32_t)sizeof status;
  status.abi_version = MIGO_ABI_VERSION_CURRENT;
  MigoResult rc = migo_surface_release_query(release, &status);
  if (rc != MIGO_OK) {
    LOGE("migo_surface_release_query failed: %{public}d", (int)rc);
    std::lock_guard<std::mutex> lock(host->state_mutex);
    if (host->release == release) {
      host->release_completion_claimed = false;
    }
    return false;
  }
  if (status.generation != expected_generation ||
      status.state != MIGO_SURFACE_RELEASE_RELEASED) {
    /* Keep ownership: a pending or mismatched observer is never destroyed.
     * The next host event can retry the authoritative query. */
    std::lock_guard<std::mutex> lock(host->state_mutex);
    if (host->release == release) {
      host->release_completion_claimed = false;
    }
    return false;
  }

  rc = migo_surface_release_destroy(release);
  if (rc != MIGO_OK) {
    LOGE("migo_surface_release_destroy failed: %{public}d", (int)rc);
    std::lock_guard<std::mutex> lock(host->state_mutex);
    if (host->release == release) {
      host->release_completion_claimed = false;
    }
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(host->state_mutex);
    if (host->release == release) {
      host->release = nullptr;
      host->release_generation = 0;
      host->release_callback_generation = 0;
      host->release_callback_seen = false;
      host->release_completion_claimed = false;
      host->detaching_generation = 0;
      host->detach_in_progress = false;
    }
  }
  LOGI("surface released");
  return true;
}

/*
 * Every user callback must be delivered through a host-owned dispatcher: the
 * engine produces these on its own worker threads. A bounded N-API thread-safe
 * function moves them onto the ArkTS event loop without blocking an engine
 * worker and without retaining an unbounded callback backlog.
 */
MigoResult dispatch_to_arkts(void *dispatcher_context, MigoTaskFn task,
                             void *task_context) {
  Host *host = static_cast<Host *>(dispatcher_context);
  if (task == nullptr) {
    return MIGO_ERROR_INVALID_ARGUMENT;
  }
  napi_threadsafe_function dispatcher = nullptr;
  if (host != nullptr) {
    std::lock_guard<std::mutex> lock(host->state_mutex);
    dispatcher = host->dispatcher;
  }
  if (dispatcher == nullptr) {
    return MIGO_ERROR_INVALID_STATE;
  }
  std::unique_ptr<DispatchedTask> pending(
      new (std::nothrow) DispatchedTask{task, task_context});
  if (pending == nullptr) {
    return MIGO_ERROR_INTERNAL;
  }
  napi_status status = napi_call_threadsafe_function(dispatcher, pending.get(),
                                                     napi_tsfn_nonblocking);
  if (status == napi_ok) {
    (void)pending.release();
    return MIGO_OK;
  }
  return status == napi_queue_full ? MIGO_ERROR_WOULD_BLOCK
                                   : MIGO_ERROR_INTERNAL;
}

void on_ready(void *user_data, MigoSession *session) {
  (void)user_data;
  (void)session;
  LOGI("content is ready");
}

void on_error(void *user_data, MigoSession *session, const MigoError *error) {
  (void)user_data;
  (void)session;
  /* Engine messages may contain a sandbox path. Keep production diagnostics
   * stable and non-sensitive; the numeric ABI code is sufficient for routing.
   */
  if (error != nullptr) {
    LOGE("engine error %{public}d", (int)error->code);
  } else {
    LOGE("engine error with no message");
  }
}

/* One line content wrote to its console, as one hilog line at the level it was
 * written at (0 debug, 1 log and info, 2 warn, 3 error). %{public}: these are
 * content's own words, not the host's -- nothing of the sandbox is in them -- and
 * a line hilog prints as <private> is worth nothing to the developer or the test
 * lane reading it. Without this callback content's console reached no log at
 * all on this platform. */
void on_console(void *user_data, MigoSession *session, uint32_t level,
                const char *message_utf8, uint32_t message_length) {
  (void)user_data;
  (void)session;
  if (message_utf8 == nullptr) {
    return;
  }
  const LogLevel hilog_level = level >= 3   ? LOG_ERROR
                               : level == 2 ? LOG_WARN
                               : level == 1 ? LOG_INFO
                                            : LOG_DEBUG;
  std::string line;
  try {
    line.assign(message_utf8, message_length);
  } catch (...) {
    return;
  }
  OH_LOG_Print(LOG_APP, hilog_level, 0xF001, MIGO_CONSOLE_TAG, "%{public}s",
               line.c_str());
}

/* Content exited (exitMiniProgram). Every conformance host says so with this
 * exact line and closes the game, as a host does: here, by calling what ArkTS
 * registered, which terminates the Ability -- whose teardown then stops the
 * engine through the page's onDestroy. */
void on_exit_requested(void *user_data, MigoSession *session) {
  (void)user_data;
  (void)session;
  LOGI("[host] exit requested");
  napi_env env = g_dispatch_env;
  if (env == nullptr || g_host.exit_handler == nullptr) {
    return;
  }
  napi_value handler = nullptr;
  napi_value receiver = nullptr;
  if (napi_get_reference_value(env, g_host.exit_handler, &handler) != napi_ok ||
      handler == nullptr || napi_get_undefined(env, &receiver) != napi_ok) {
    LOGE("exit handler unavailable");
    return;
  }
  if (napi_call_function(env, receiver, handler, 0, nullptr, nullptr) !=
      napi_ok) {
    LOGE("exit handler failed");
  }
}

#if MIGO_HOST_PERFORMANCE_PLUS
/* A frame larger than this goes to the content origin rather than the socket.
 * Apple's measured crossover (MigoFrameChannelPolicy.socketCeilingBytes); the
 * producer takes it from the host so neither side has a copy of a measured
 * number. Not yet measured on ArkWeb -- that needs a HarmonyOS NEXT phone. */
constexpr uint32_t kSocketCeilingBytes = 64 * 1024;

/* A cryptographic nonce, never all zero: the C ABI treats zero as "no
 * producer". */
bool fill_launch_nonce(uint8_t (&nonce)[16]) {
  for (;;) {
    size_t filled = 0;
    while (filled < sizeof nonce) {
      const ssize_t got = getrandom(nonce + filled, sizeof nonce - filled, 0);
      if (got < 0) {
        if (errno == EINTR) {
          continue;
        }
        return false;
      }
      filled += static_cast<size_t>(got);
    }
    for (uint8_t byte : nonce) {
      if (byte != 0) {
        return true;
      }
    }
  }
}

/* `text` as a JSON string literal. */
std::string json_string(const std::string &text) {
  std::string out;
  out.reserve(text.size() + 2);
  out.push_back('"');
  for (const unsigned char c : text) {
    switch (c) {
      case '"':
        out += "\\\"";
        break;
      case '\\':
        out += "\\\\";
        break;
      default:
        if (c < 0x20) {
          char escaped[8];
          std::snprintf(escaped, sizeof escaped, "\\u%04x", c);
          out += escaped;
        } else {
          out.push_back(static_cast<char>(c));
        }
    }
  }
  out.push_back('"');
  return out;
}

/* An f32 as the engine serialises it: the shortest decimal that reads back as
 * the same f32, so content reads the value it would read from the engine's own
 * answer on this device. */
std::string json_f32(float value) {
  char text[32];
  for (int precision = 1; precision <= 9; ++precision) {
    std::snprintf(text, sizeof text, "%.*g", precision, static_cast<double>(value));
    if (std::strtof(text, nullptr) == value) {
      break;
    }
  }
  return text;
}

/* What getWindowInfo answers, as the engine answers it for this host's surface
 * when it runs the content itself (HostWindowInfo): the surface is the window
 * and the screen, in CSS pixels, with no status bar and the whole window safe. */
std::string producer_window_info(uint32_t width, uint32_t height, float ratio) {
  const bool unscaled = !(ratio > 0.0f) || std::fabs(ratio - 1.0f) <= 1.1920929e-7f;
  const float divisor = unscaled ? 1.0f : ratio;
  const std::string w = json_f32(static_cast<float>(width) / divisor);
  const std::string h = json_f32(static_cast<float>(height) / divisor);
  return "{\"pixel_ratio\":" + json_f32(ratio) + ",\"screen_width\":" + w +
         ",\"screen_height\":" + h + ",\"window_width\":" + w +
         ",\"window_height\":" + h +
         ",\"status_bar_height\":0,\"screen_top\":0,\"safe_area\":{\"left\":0,"
         "\"top\":0,\"right\":0,\"bottom\":0}}";
}

/* What getDeviceInfo answers, as the engine answers it when the host reports
 * nothing more (default_device_info_json): the build's architecture and
 * platform, and the device's memory. */
std::string producer_device_info() {
#if defined(__aarch64__)
  const char *arch = "aarch64";
#elif defined(__x86_64__)
  const char *arch = "x86_64";
#else
#error "the OpenHarmony host is built for arm64 and x86_64"
#endif
  const long pages = sysconf(_SC_PHYS_PAGES);
  const long page_size = sysconf(_SC_PAGESIZE);
  const std::string memory =
      pages > 0 && page_size > 0
          ? std::to_string((static_cast<unsigned long long>(pages) *
                            static_cast<unsigned long long>(page_size)) >>
                           20)
          : std::string();
  return std::string("{\"abi\":\"") + arch + "\",\"deviceAbi\":\"" + arch +
         "\",\"brand\":\"\",\"model\":\"unknown\",\"system\":\"OpenHarmony\","
         "\"platform\":\"ohos\",\"cpuType\":\"\",\"memorySize\":\"" +
         memory + "\"}";
}

/* The one global the producer page reads, `globalThis.__migoPerformancePlusConfig`,
 * as iOS's host writes it (MigoPerformancePlusHost.configurationScript). The
 * 64- and 128-bit identities are strings: a JSON number is a double, and a
 * nonce rounded to 53 bits is another session's. */
std::string producer_config_script(uint16_t port, const std::string &path,
                                   const uint8_t (&nonce)[16],
                                   uint64_t generation, uint32_t width,
                                   uint32_t height, float ratio,
                                   const std::string &launch_options) {
  /* The nonce is little-endian bytes; the string is the number. */
  std::string nonce_hex = "0x";
  for (int i = 15; i >= 0; --i) {
    char byte[3];
    std::snprintf(byte, sizeof byte, "%02x", nonce[i]);
    nonce_hex += byte;
  }
  /* The origin's own paths, as URLs on the content origin. */
  const auto url = [](std::string_view path) {
    return std::string(migo_origin::kBaseUrl) + std::string(path.substr(1));
  };
  const std::string_view reply = migo_pplus::kReplyPrefix;
  std::string session = "{\"launchNonce\":" + json_string(nonce_hex) +
                        ",\"runtimeGeneration\":\"1\",\"surfaceGeneration\":" +
                        json_string(std::to_string(generation)) +
                        ",\"resourceEpoch\":\"0\",\"surfaceWidth\":" +
                        std::to_string(width) + ",\"surfaceHeight\":" +
                        std::to_string(height) + ",\"device\":{\"windowInfo\":" +
                        json_string(producer_window_info(width, height, ratio)) +
                        ",\"deviceInfo\":" + json_string(producer_device_info()) + "}";
  if (!launch_options.empty()) {
    session += ",\"launchOptions\":" + json_string(launch_options);
  }
  session += "}";
  return "globalThis.__migoPerformancePlusConfig = {\"frameChannelUrl\":" +
         json_string("ws://127.0.0.1:" + std::to_string(port) + path) +
         ",\"frameSchemeUrl\":" + json_string(url(migo_pplus::kFramePath)) +
         ",\"syncCallUrl\":" + json_string(url(migo_pplus::kSyncPath)) +
         ",\"serviceUrl\":" + json_string(url(migo_pplus::kServicePath)) +
         ",\"replyUrl\":" + json_string(url(reply.substr(0, reply.size() - 1))) +
         ",\"socketCeilingBytes\":" + std::to_string(kSocketCeilingBytes) +
         ",\"reportVerdicts\":false,\"gameEntry\":\"/game.js\",\"engineSession\":" +
         session + "};";
}

/* On the ArkTS thread: hand the producer's configuration to what setProducer
 * registered, which shows the producer page. */
void deliver_producer_config(void *context) {
  std::unique_ptr<std::string> script(static_cast<std::string *>(context));
  napi_env env = g_dispatch_env;
  if (env == nullptr || g_host.producer_handler == nullptr) {
    return;
  }
  napi_value handler = nullptr;
  napi_value receiver = nullptr;
  napi_value argument = nullptr;
  if (napi_get_reference_value(env, g_host.producer_handler, &handler) !=
          napi_ok ||
      handler == nullptr || napi_get_undefined(env, &receiver) != napi_ok ||
      napi_create_string_utf8(env, script->c_str(), script->size(),
                              &argument) != napi_ok) {
    LOGE("producer handler unavailable");
    return;
  }
  if (napi_call_function(env, receiver, handler, 1, &argument, nullptr) !=
      napi_ok) {
    LOGE("producer handler failed");
  }
}

/* With content loaded on an attached surface: start the engine's frame
 * endpoint, answer the content origin for this session, and give ArkTS what
 * the producer page needs. Once per session. */
void start_producer(MigoSession *session, uint64_t generation, uint32_t width,
                    uint32_t height, float ratio) {
  uint8_t nonce[16];
  std::string root;
  std::string launch_options;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.producer_started) {
      /* A surface recreated under a running producer: its packets carry the
       * generation they were configured with, and ingress refuses them. Said
       * rather than left to look like a frozen game. */
      LOGE("surface generation %{public}llu is not carried to the running "
           "producer",
           (unsigned long long)generation);
      return;
    }
    memcpy(nonce, g_host.launch_nonce, sizeof nonce);
    root = g_host.producer_root;
    launch_options = g_host.launch_options;
  }
  uint16_t port = 0;
  const MigoResult rc = migo_session_start_frame_endpoint(session, &port);
  if (rc != MIGO_OK) {
    LOGE("migo_session_start_frame_endpoint failed: %{public}d", (int)rc);
    return;
  }
  /* The endpoint serves only a handshake that names its path: a secret for
   * the producer's configuration, never for the log. */
  std::string path;
  {
    size_t length = 0;
    MigoResult sized =
        migo_session_copy_frame_endpoint_path(session, nullptr, 0, &length);
    if (sized == MIGO_ERROR_INVALID_ARGUMENT && length > 0) {
      path.assign(length + 1, '\0');
      sized = migo_session_copy_frame_endpoint_path(session, &path[0],
                                                    path.size(), &length);
      path.resize(length);
    }
    if (sized != MIGO_OK) {
      LOGE("migo_session_copy_frame_endpoint_path failed: %{public}d",
           (int)sized);
      (void)migo_session_stop_frame_endpoint(session);
      return;
    }
  }
  migo_pplus::UseSession(migo_pplus::TheOrigin(), session, root);
  std::unique_ptr<std::string> script(new (std::nothrow) std::string());
  if (script == nullptr) {
    LOGE("producer configuration: out of memory");
    return;
  }
  *script = producer_config_script(port, path, nonce, generation, width,
                                   height, ratio, launch_options);
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.producer_started = true;
  }
  if (dispatch_to_arkts(&g_host, deliver_producer_config, script.get()) !=
      MIGO_OK) {
    LOGE("the producer configuration could not be handed to ArkTS");
    return;
  }
  (void)script.release();
  LOGI("frame endpoint on port %{public}u; producer configured",
       (unsigned)port);
}
#endif

/* On the ArkTS thread, once the restarted session's predecessor is gone: the
 * next session, with the launch options the restart named, on the surface the
 * last one had. */
void run_restart(void *context) {
  std::unique_ptr<StartParams> params(static_cast<StartParams *>(context));
  if (g_dispatch_env == nullptr) {
    return;
  }
  const MigoResult rc = start_session(*params);
  if (rc != MIGO_OK) {
    LOGE("restart: the next session did not start: %{public}d", (int)rc);
    return;
  }
  LOGI("[host] restarted");
}

/* On the ArkTS thread, after the restart callback has returned: the session
 * is stopped from outside its own callback frame. */
void begin_restart(void *context) {
  (void)context;
  const MigoResult rc = request_stop();
  if (rc != MIGO_OK && rc != MIGO_ERROR_WOULD_BLOCK) {
    LOGE("restart: the session did not stop: %{public}d", (int)rc);
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.restart_pending = false;
    g_host.restart_launch_options.clear();
  }
}

/* Content asked to be launched again (restartMiniProgram) in a session whose
 * content runs outside the engine, which cannot replace it in place
 * (MigoOnRestartRequestedFn): the producer page goes, the session stops, and
 * the next starts with `launch_options` -- the options the game was last shown
 * with, its query the one the restart named. A session whose content runs in
 * the engine restarts in place and never calls this. */
void on_restart_requested(void *user_data, MigoSession *session,
                          const char *launch_options,
                          uint32_t launch_options_length) {
  (void)user_data;
  (void)session;
  if (launch_options == nullptr || launch_options_length > kMaxSettingJsonBytes) {
    LOGE("restart refused: launch options of %{public}u bytes",
         (unsigned)launch_options_length);
    return;
  }
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state != StartState::Started || g_host.restart_pending) {
      return;
    }
    g_host.restart_pending = true;
    g_host.restart_launch_options.assign(launch_options, launch_options_length);
  }
  LOGI("[host] restart requested");
  napi_env env = g_dispatch_env;
  if (env != nullptr && g_host.restart_handler != nullptr) {
    napi_value handler = nullptr;
    napi_value receiver = nullptr;
    if (napi_get_reference_value(env, g_host.restart_handler, &handler) != napi_ok ||
        handler == nullptr || napi_get_undefined(env, &receiver) != napi_ok ||
        napi_call_function(env, receiver, handler, 0, nullptr, nullptr) != napi_ok) {
      LOGE("restart handler failed");
    }
  }
  if (dispatch_to_arkts(&g_host, begin_restart, nullptr) != MIGO_OK) {
    LOGE("restart: the stop could not be dispatched");
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.restart_pending = false;
    g_host.restart_launch_options.clear();
  }
}

void attach_surface(OH_NativeXComponent *component, void *window) {
  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  /* A platform may recreate the component before the release edge's task is
   * scheduled. Retry only the non-blocking authoritative query here; never
   * sleep waiting for the driver. */
  try_finalize_surface_release(&g_host);
  /* Every early return says why. A silent one here is how a surface that
   * never attaches presents as an ordinary black screen -- the exact failure
   * mode this host exists to rule out. */
  if (window == nullptr) {
    LOGE("attach skipped: null window");
    return;
  }
  MigoSession *session = nullptr;
  uint64_t generation = 0;
  float scale_factor = 1.0f;
  bool content_loaded = false;
  std::string content_id;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state == StartState::Stopping) {
      LOGI("attach skipped: host teardown is in progress");
      return;
    }
    if (g_host.attachment != nullptr) {
      LOGI("attach skipped: already attached");
      return;
    }
    if (g_host.release != nullptr || g_host.detach_in_progress) {
      LOGI("surface arrived while the previous release is pending; deferring "
           "attach");
      g_host.pending_component = component;
      g_host.pending_window = window;
      return;
    }
    if (g_host.session == nullptr) {
      LOGI("surface arrived before the engine; deferring attach");
      g_host.pending_component = component;
      g_host.pending_window = window;
      return;
    }
    session = g_host.session;
    generation = ++g_host.generation;
    scale_factor = g_host.scale_factor;
    content_loaded = g_host.content_loaded;
    content_id = g_host.content_id;
  }

  uint64_t width = 0;
  uint64_t height = 0;
  if (OH_NativeXComponent_GetXComponentSize(component, window, &width,
                                            &height) != 0) {
    LOGE("OH_NativeXComponent_GetXComponentSize failed");
    return;
  }
  if (width == 0 || height == 0 || width > UINT32_MAX || height > UINT32_MAX) {
    LOGE("surface dimensions are outside the C ABI range");
    return;
  }
  LOGI("surface created %{public}llu x %{public}llu", (unsigned long long)width,
       (unsigned long long)height);

  MigoOpenHarmonyNativeWindowDescriptor native;
  memset(&native, 0, sizeof native);
  native.struct_size = (uint32_t)sizeof native;
  native.abi_version = MIGO_ABI_VERSION_CURRENT;
  native.platform_kind = MIGO_PLATFORM_OPENHARMONY_NATIVE_WINDOW;
  native.flags = 0;
  /* The engine takes its own reference; this one stays ours. */
  native.native_window = window;

  MigoSurfaceDescriptor surface;
  memset(&surface, 0, sizeof surface);
  surface.struct_size = (uint32_t)sizeof surface;
  surface.abi_version = MIGO_ABI_VERSION_CURRENT;
  /* Generations are monotonic per Session and never reused, so a stale
   * attachment can be told apart from the live one. */
  surface.generation = generation;
  surface.platform_kind = MIGO_PLATFORM_OPENHARMONY_NATIVE_WINDOW;
  surface.flags = 0;
  surface.width_pixels = (uint32_t)width;
  surface.height_pixels = (uint32_t)height;
  /* Physical pixels per CSS pixel. A wrong value here still renders, but puts
   * every touch in the wrong place -- the failure is silent and looks like an
   * input bug rather than a configuration one. */
  surface.scale_factor = scale_factor;
  surface.color_space = MIGO_COLOR_SPACE_SRGB;
  surface.alpha_mode = MIGO_ALPHA_MODE_OPAQUE;
  surface.preferred_presentation_mode = MIGO_PRESENTATION_MODE_DEFAULT;
  surface.capability_flags = 0;
  surface.platform_descriptor_size = (uint32_t)sizeof native;
  surface.platform_descriptor = &native;

  MigoSurfaceAttachment *attachment = nullptr;
  MigoResult rc = migo_session_attach_surface(session, &surface, &attachment);
  if (rc != MIGO_OK) {
    LOGE("migo_session_attach_surface failed: %{public}d", (int)rc);
    return;
  }
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.attachment = attachment;
    g_host.pending_component = nullptr;
    g_host.pending_window = nullptr;
  }
  LOGI("surface attached, generation %{public}llu",
       (unsigned long long)surface.generation);

  if (!content_loaded && !content_id.empty()) {
    MigoContentDescriptor content;
    memset(&content, 0, sizeof content);
    content.struct_size = (uint32_t)sizeof content;
    content.abi_version = MIGO_ABI_VERSION_CURRENT;
    content.flags = 0;
    content.content_id_utf8 = content_id.c_str();
    /* Not optional: the engine rejects a null entry with
     * MIGO_ERROR_INVALID_ARGUMENT. Both the Android and the Linux host name
     * game.js here, and mini-game content always has one. */
    content.entry_utf8 = "game.js";

    rc = migo_session_load_content(session, &content);
    if (rc != MIGO_OK) {
      LOGE("migo_session_load_content failed: %{public}d", (int)rc);
    } else {
      {
        std::lock_guard<std::mutex> lock(g_host.state_mutex);
        g_host.content_loaded = true;
      }
      LOGI("loading content %{public}s", content_id.c_str());
#if MIGO_HOST_PERFORMANCE_PLUS
      start_producer(session, surface.generation, (uint32_t)width,
                     (uint32_t)height, scale_factor);
#endif
    }
  }
}

void attach_pending_surface_if_ready() {
  OH_NativeXComponent *component = nullptr;
  void *window = nullptr;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.session == nullptr || g_host.attachment != nullptr ||
        g_host.release != nullptr || g_host.detach_in_progress) {
      return;
    }
    component = g_host.pending_component;
    window = g_host.pending_window;
  }
  if (component != nullptr && window != nullptr) {
    attach_surface(component, window);
  }
}

MigoResult detach_surface() {
  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  MigoSurfaceAttachment *attachment = nullptr;
  uint64_t generation = 0;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.attachment == nullptr) {
      return (g_host.detach_in_progress || g_host.release != nullptr)
                 ? MIGO_ERROR_WOULD_BLOCK
                 : MIGO_OK;
    }
    if (g_host.detach_in_progress || g_host.release != nullptr) {
      LOGI("surface detach already in progress");
      return MIGO_ERROR_WOULD_BLOCK;
    }
    attachment = g_host.attachment;
    generation = g_host.generation;
    g_host.detaching_generation = generation;
    g_host.release_callback_generation = 0;
    g_host.release_callback_seen = false;
    g_host.release_completion_claimed = false;
    g_host.detach_in_progress = true;
  }

  MigoSurfaceRelease *release = nullptr;
  MigoResult rc = migo_surface_begin_detach(attachment, &release);
  if (rc != MIGO_OK) {
    LOGE("migo_surface_begin_detach failed: %{public}d", (int)rc);
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.detaching_generation = 0;
    g_host.release_callback_generation = 0;
    g_host.release_callback_seen = false;
    g_host.release_completion_claimed = false;
    g_host.detach_in_progress = false;
    return rc;
  }

  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    /* MIGO_OK consumes the attachment. Publication is intentionally after
     * begin_detach: the release callback may have run synchronously while
     * begin_detach was dropping its last resource lease. */
    g_host.attachment = nullptr;
    g_host.release = release;
    g_host.release_generation = generation;
    if (release == nullptr) {
      LOGE("migo_surface_begin_detach returned no release observer");
      g_host.release_generation = 0;
      g_host.release_callback_generation = 0;
      g_host.release_callback_seen = false;
      g_host.release_completion_claimed = false;
      g_host.detaching_generation = 0;
      g_host.detach_in_progress = false;
    }
  }
  const bool finalized =
      release != nullptr && try_finalize_surface_release(&g_host);
  if (release == nullptr) {
    return MIGO_ERROR_INTERNAL;
  }
  return finalized ? MIGO_OK : MIGO_ERROR_WOULD_BLOCK;
}

MigoResult finish_stop_if_ready() {
  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  std::unique_ptr<StartParams> restart;
  MigoSession *session = nullptr;
  MigoEngine *engine = nullptr;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state != StartState::Stopping) {
      return MIGO_ERROR_INVALID_STATE;
    }
    if (g_host.teardown_claimed || g_host.attachment != nullptr ||
        g_host.release != nullptr || g_host.detach_in_progress) {
      return MIGO_ERROR_WOULD_BLOCK;
    }
    session = g_host.session;
    engine = g_host.engine;
    if (session == nullptr && engine == nullptr) {
      g_host.start_state = StartState::Stopped;
      return MIGO_OK;
    }
    g_host.teardown_claimed = true;
  }

#if MIGO_HOST_PERFORMANCE_PLUS
  /* No request of the producer's may enter the library for a session that is
   * about to be destroyed, and one already inside must have returned before
   * then: the gate counts them, the producer is ended so they return at once,
   * and the destroy is made from the thread whose call returns last -- never by
   * blocking this one, which can be the UI's. */
  if (session != nullptr &&
      !migo_pplus::CloseSession(migo_pplus::TheOrigin(),
                                [] { (void)finish_stop_if_ready(); })) {
    /* Woken now rather than at the deadline the producer gave, which can be a
     * minute: the page has gone, and the frame a call waits for with it. */
    const MigoResult ended = migo_session_end_producer(session);
    if (ended != MIGO_OK) {
      LOGE("migo_session_end_producer failed: %{public}d", (int)ended);
    }
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.teardown_claimed = false;
    LOGI("stop waits for the producer's calls into the engine to return");
    return MIGO_ERROR_WOULD_BLOCK;
  }
#endif

  if (session != nullptr) {
    /* Stop retracts input and hides content before closing the callback
     * gate. These level calls are best-effort cleanup: destruction is the
     * authority and must still be attempted if a worker has already gone. */
    MigoResult rc = migo_session_set_focus(session, 0);
    if (rc != MIGO_OK) {
      LOGE("stop focus transition failed: %{public}d", (int)rc);
    }
    rc = migo_session_set_visibility(session, 0);
    if (rc != MIGO_OK) {
      LOGE("stop visibility transition failed: %{public}d", (int)rc);
    }
    rc = migo_session_set_lifecycle(session, MIGO_LIFECYCLE_PAUSED);
    if (rc != MIGO_OK) {
      LOGE("stop lifecycle transition failed: %{public}d", (int)rc);
    }
    migo_ohos::recorder_abandon();
    migo_ohos::host_bridge_unbind();
    rc = migo_session_destroy(session);
    if (rc != MIGO_OK) {
      LOGE("migo_session_destroy failed: %{public}d", (int)rc);
      std::lock_guard<std::mutex> lock(g_host.state_mutex);
      g_host.teardown_claimed = false;
      return rc;
    }
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.session == session) {
      g_host.session = nullptr;
    }
  }

  if (engine != nullptr) {
    MigoResult rc = migo_engine_destroy(engine);
    if (rc != MIGO_OK) {
      LOGE("migo_engine_destroy failed: %{public}d", (int)rc);
      std::lock_guard<std::mutex> lock(g_host.state_mutex);
      g_host.teardown_claimed = false;
      return rc;
    }
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.engine == engine) {
      g_host.engine = nullptr;
    }
  }

  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.teardown_claimed = false;
    g_host.content_loaded = false;
    g_host.foreground_state_valid = false;
    g_host.pending_component = nullptr;
    g_host.pending_window = nullptr;
    g_host.files_dir.clear();
    g_host.cache_dir.clear();
    g_host.content_id.clear();
    g_host.generation = 0;
#if MIGO_HOST_PERFORMANCE_PLUS
    g_host.producer_started = false;
    g_host.launch_options.clear();
    memset(g_host.launch_nonce, 0, sizeof g_host.launch_nonce);
#endif
    g_host.start_state = StartState::Stopped;
    if (g_host.restart_pending) {
      g_host.restart_pending = false;
      restart.reset(new (std::nothrow) StartParams(g_host.session_params));
      if (restart != nullptr) {
        restart->launch_options = std::move(g_host.restart_launch_options);
        /* The surface stays where it was; the next session attaches to it. */
        g_host.pending_component = g_host.live_component;
        g_host.pending_window = g_host.live_window;
      }
      g_host.restart_launch_options.clear();
    }
  }
  LOGI("engine and session stopped");
  if (restart != nullptr) {
    /* Started from the ArkTS thread, as start is: this can be the render
     * thread's release callback or the content origin's last call. */
    if (dispatch_to_arkts(&g_host, run_restart, restart.get()) == MIGO_OK) {
      (void)restart.release();
    } else {
      LOGE("the restart could not be dispatched; the game stays stopped");
    }
  }
  return MIGO_OK;
}

void OnSurfaceCreatedCB(OH_NativeXComponent *component, void *window) {
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.live_component = component;
    g_host.live_window = window;
  }
  attach_surface(component, window);
}

void OnSurfaceChangedCB(OH_NativeXComponent *component, void *window) {
  std::unique_lock<std::mutex> api_lock(g_host.api_mutex);
  (void)try_finalize_surface_release(&g_host);

  MigoSurfaceAttachment *attachment = nullptr;
  uint64_t generation = 0;
  float scale_factor = 1.0f;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    attachment = g_host.attachment;
    generation = g_host.generation;
    scale_factor = g_host.scale_factor;
  }
  if (attachment == nullptr) {
    api_lock.unlock();
    {
      std::lock_guard<std::mutex> lock(g_host.state_mutex);
      g_host.live_component = component;
      g_host.live_window = window;
    }
    attach_surface(component, window);
    return;
  }

  uint64_t width = 0;
  uint64_t height = 0;
  if (OH_NativeXComponent_GetXComponentSize(component, window, &width,
                                            &height) != 0 ||
      width == 0 || height == 0 || width > UINT32_MAX || height > UINT32_MAX) {
    LOGE("surface change has invalid dimensions");
    return;
  }

  MigoSurfaceMetrics metrics;
  memset(&metrics, 0, sizeof metrics);
  metrics.struct_size = (uint32_t)sizeof metrics;
  metrics.abi_version = MIGO_ABI_VERSION_CURRENT;
  metrics.generation = generation;
  metrics.width_pixels = (uint32_t)width;
  metrics.height_pixels = (uint32_t)height;
  metrics.scale_factor = scale_factor;
  metrics.color_space = MIGO_COLOR_SPACE_SRGB;
  metrics.alpha_mode = MIGO_ALPHA_MODE_OPAQUE;
  metrics.preferred_presentation_mode = MIGO_PRESENTATION_MODE_DEFAULT;
  metrics.flags = 0;
  MigoResult rc = migo_surface_update(attachment, &metrics);
  if (rc != MIGO_OK && rc != MIGO_ERROR_STALE_SURFACE) {
    LOGE("migo_surface_update failed: %{public}d", (int)rc);
  }
}

void OnSurfaceDestroyedCB(OH_NativeXComponent *component, void *window) {
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.live_component == component && g_host.live_window == window) {
      g_host.live_component = nullptr;
      g_host.live_window = nullptr;
    }
    /* A Surface can be created and destroyed before ArkTS starts the Engine.
     * Clear only the matching deferred pair: a later Surface may already be
     * waiting while an older generation reports its destruction. */
    if (g_host.pending_component == component &&
        g_host.pending_window == window) {
      g_host.pending_component = nullptr;
      g_host.pending_window = nullptr;
    }
  }
  (void)detach_surface();
}

/*
 * Touch, translated rather than forwarded.
 *
 * Two things are easy to get wrong here and neither fails loudly:
 *   - Coordinates cross the ABI in CSS pixels, while OpenHarmony reports
 *     physical ones. Skipping the division renders correctly and puts every
 *     touch in the wrong place.
 *   - The event type belongs to the whole event; per-point types exist but a
 * mini-game content model expects one phase per delivery, which is what the
 * engine's MIGO_TOUCH_* values encode.
 */
void DispatchTouchEventCB(OH_NativeXComponent *component, void *window) {
  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  MigoSession *session = nullptr;
  float scale_factor = 1.0f;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state != StartState::Started) {
      return;
    }
    session = g_host.session;
    scale_factor = g_host.scale_factor;
  }
  if (session == nullptr) {
    return;
  }
  OH_NativeXComponent_TouchEvent event;
  memset(&event, 0, sizeof event);
  if (OH_NativeXComponent_GetTouchEvent(component, window, &event) != 0) {
    LOGE("OH_NativeXComponent_GetTouchEvent failed");
    return;
  }

  MigoTouchType type;
  switch (event.type) {
  case OH_NATIVEXCOMPONENT_DOWN:
    type = MIGO_TOUCH_START;
    break;
  case OH_NATIVEXCOMPONENT_MOVE:
    type = MIGO_TOUCH_MOVE;
    break;
  case OH_NATIVEXCOMPONENT_UP:
    type = MIGO_TOUCH_END;
    break;
  case OH_NATIVEXCOMPONENT_CANCEL:
    type = MIGO_TOUCH_CANCEL;
    break;
  default:
    return; /* UNKNOWN carries no phase the engine can act on. */
  }

  uint32_t count = event.numPoints;
  if (count > MIGO_TOUCH_MAX_POINTS)
    count = MIGO_TOUCH_MAX_POINTS;

  MigoTouchPoint points[MIGO_TOUCH_MAX_POINTS];
  memset(points, 0, sizeof points);
  const float inv_scale = (scale_factor > 0.0f) ? (1.0f / scale_factor) : 1.0f;

  /*
   * Two independent flags, and getting either wrong is silent.
   *
   * MIGO_TOUCH_FLAG_CHANGED selects `changedTouches`. For a move every point
   * changed at once; for the pointer-specific phases exactly one did, and
   * OpenHarmony names it in the event's own id field.
   *
   * MIGO_TOUCH_FLAG_REMOVED is what takes a point *out* of `touches`, and it
   * is a separate decision -- the engine's JS keeps every point that is not
   * flagged removed, regardless of the event phase. Sending a touchend whose
   * point carries only CHANGED delivers an end event in which the lifted
   * finger is still listed as on the surface, so content waiting for
   * `touches.length === 0` never sees it. That is the bug the probe caught:
   * it turned green on touchstart and stayed green after the finger lifted.
   *
   * Which point left is decided from the event's id, and the per-point `type`
   * field is deliberately not used for it. That field looks like the direct
   * answer and is not: on an UP event the emulator reports the lifted point's
   * own type as MOVE, not UP (logged below, API 20 / Mate 70 Pro emulator).
   * Testing it would remove nothing and reproduce exactly the bug this comment
   * describes. `isPressed` does go false on the same event and agrees with the
   * rule used here; it is left as a cross-check rather than the source of
   * truth because one signal deciding it keeps start and end symmetric.
   *
   * Multi-finger behaviour is unverified on a device: hdc cannot synthesise a
   * second pointer. The per-point lines below are what a real multi-touch
   * session would be read against.
   */
  const bool all_changed = (type == MIGO_TOUCH_MOVE);
  const bool phase_removes =
      (type == MIGO_TOUCH_END || type == MIGO_TOUCH_CANCEL);
  LOGI("touch type=%{public}u numPoints=%{public}u subject.id=%{public}d",
       (unsigned)type, event.numPoints, event.id);
  for (uint32_t i = 0; i < count; ++i) {
    const OH_NativeXComponent_TouchPoint &tp = event.touchPoints[i];
    const bool is_subject = (tp.id == event.id);
    points[i].id = (uint32_t)tp.id;
    points[i].x = tp.x * inv_scale;
    points[i].y = tp.y * inv_scale;
    points[i].pressure = tp.force;
    points[i].flags = 0;
    if (all_changed || is_subject)
      points[i].flags |= MIGO_TOUCH_FLAG_CHANGED;
    if (phase_removes && is_subject)
      points[i].flags |= MIGO_TOUCH_FLAG_REMOVED;
    LOGI("  point[%{public}u] id=%{public}d type=%{public}d pressed=%{public}d "
         "flags=0x%{public}x",
         i, tp.id, (int)tp.type, (int)tp.isPressed, (unsigned)points[i].flags);
  }

  /*
   * An event with no points still has to be delivered. The event itself
   * carries the pointer's id and position, so it is described here from its
   * own fields rather than dropped -- dropping an end leaves content believing
   * a finger is still down, and no later event corrects that.
   */
  if (count == 0) {
    LOGI("  event carries no points; describing it from the event fields");
    count = 1;
    points[0].id = (uint32_t)event.id;
    points[0].x = event.x * inv_scale;
    points[0].y = event.y * inv_scale;
    points[0].pressure = event.force;
    points[0].flags = MIGO_TOUCH_FLAG_CHANGED |
                      (phase_removes ? MIGO_TOUCH_FLAG_REMOVED : 0u);
  }

  MigoTouchEvent out;
  memset(&out, 0, sizeof out);
  out.struct_size = (uint32_t)sizeof out;
  out.abi_version = MIGO_ABI_VERSION_CURRENT;
  out.type = type;
  out.point_count = count;
  out.timestamp_ms = event.timeStamp / 1000000; /* ns -> ms */
  out.points = points;

  MigoResult rc = migo_session_send_touch(session, &out);
  if (rc != MIGO_OK) {
    /* WOULD_BLOCK is transient and the host decides whether to retry;
     * dropping an END silently would leave content believing a finger is
     * still down, with no later event to correct it. */
    LOGE("migo_session_send_touch(type=%{public}u) failed: %{public}d",
         (unsigned)type, (int)rc);
  }
}

/*
 * A physical keyboard (a tablet's or a 2-in-1's), as the C ABI's key events. The mouse and its wheel are the page's
 * (ets/migo/MigoDesktopInput.ets, postPointerEvent / postWheelEvent): the native mouse callback hears no button but
 * the left one and the native axis callback nothing at all (measured on the API 20 emulator), while the component's
 * own onMouse and onAxisEvent hear them all.
 */

/* The running session and its scale, or null. Called with g_host.api_mutex held. */
MigoSession *input_session(float *scale_factor) {
  std::lock_guard<std::mutex> lock(g_host.state_mutex);
  if (g_host.start_state != StartState::Started) {
    return nullptr;
  }
  *scale_factor = g_host.scale_factor > 0.0f ? g_host.scale_factor : 1.0f;
  return g_host.session;
}

/* The keys held down: a press of one already down is the system's auto-repeat (KeyboardEvent.repeat). */
std::unordered_set<int32_t> g_keys_down;

void DispatchKeyEventCB(OH_NativeXComponent *component, void *) {
  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  float scale = 1.0f;
  MigoSession *session = input_session(&scale);
  OH_NativeXComponent_KeyEvent *event = nullptr;
  if (session == nullptr || OH_NativeXComponent_GetKeyEvent(component, &event) != 0 || event == nullptr) {
    return;
  }
  OH_NativeXComponent_KeyAction action = OH_NATIVEXCOMPONENT_KEY_ACTION_UNKNOWN;
  OH_NativeXComponent_KeyCode code = KEY_UNKNOWN;
  int64_t timestamp = 0;
  uint64_t modifiers = 0;
  if (OH_NativeXComponent_GetKeyEventAction(event, &action) != 0 ||
      OH_NativeXComponent_GetKeyEventCode(event, &code) != 0) {
    return;
  }
  OH_NativeXComponent_GetKeyEventTimestamp(event, &timestamp);
  OH_NativeXComponent_GetKeyEventModifierKeyStates(event, &modifiers);
  const bool down = action == OH_NATIVEXCOMPONENT_KEY_ACTION_DOWN;
  if (!down && action != OH_NATIVEXCOMPONENT_KEY_ACTION_UP) {
    return;
  }
  // A Shift held is one the system reports or one this host saw go down: a release's modifier states can leave out
  // the Shift still held (measured: Shift+B's release reported "b").
  constexpr int32_t kShiftLeft = 2047;
  constexpr int32_t kShiftRight = 2048;
  const bool shift = (modifiers & ARKUI_MODIFIER_KEY_SHIFT) != 0 || g_keys_down.count(kShiftLeft) != 0 ||
                     g_keys_down.count(kShiftRight) != 0;
  const migo_ohos::DomKey dom = migo_ohos::dom_key(static_cast<int32_t>(code), shift);
  if (dom.code == nullptr) {
    return;  // a key the DOM names no code for (media keys, a phone's call keys)
  }
  MigoKeyEvent out;
  memset(&out, 0, sizeof out);
  out.struct_size = sizeof out;
  out.abi_version = MIGO_ABI_VERSION_1;
  out.event_type = down ? MIGO_KEY_EVENT_DOWN : MIGO_KEY_EVENT_UP;
  out.code_utf8 = dom.code;
  out.code_length = static_cast<uint32_t>(strlen(dom.code));
  out.key_utf8 = dom.key;
  out.key_length = static_cast<uint32_t>(strlen(dom.key));
  out.timestamp_ms = static_cast<double>(timestamp) / 1000000.0;
  if ((modifiers & ARKUI_MODIFIER_KEY_CTRL) != 0) out.modifiers |= MIGO_KEY_MODIFIER_CONTROL;
  if (shift) out.modifiers |= MIGO_KEY_MODIFIER_SHIFT;
  if ((modifiers & ARKUI_MODIFIER_KEY_ALT) != 0) out.modifiers |= MIGO_KEY_MODIFIER_ALT;
  if (down) {
    if (!g_keys_down.insert(static_cast<int32_t>(code)).second) out.flags |= MIGO_KEY_EVENT_FLAG_REPEAT;
  } else {
    g_keys_down.erase(static_cast<int32_t>(code));
  }
  const MigoResult rc = migo_session_send_key_event(session, &out);
  if (rc != MIGO_OK) {
    LOGE("migo_session_send_key_event(%{public}s) failed: %{public}d", dom.code, (int)rc);
  }
}

OH_NativeXComponent_Callback g_callbacks = {
    OnSurfaceCreatedCB,
    OnSurfaceChangedCB,
    OnSurfaceDestroyedCB,
    DispatchTouchEventCB,
};

std::string read_string_arg(napi_env env, napi_value value, size_t max_length) {
  size_t len = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok ||
      len == 0 || len > max_length) {
    return {};
  }
  std::string out;
  try {
    out.resize(len + 1, '\0');
  } catch (...) {
    return {};
  }
  size_t written = 0;
  if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &written) !=
      napi_ok) {
    return {};
  }
  out.resize(written);
  if (out.find('\0') != std::string::npos) {
    return {};
  }
  return out;
}

napi_value result_value(napi_env env, MigoResult result) {
  napi_value out = nullptr;
  napi_create_int32(env, (int32_t)result, &out);
  return out;
}

MigoResult apply_foreground_state(MigoSession *session, bool foreground) {
  MigoResult first_error = MIGO_OK;
  const auto record = [&first_error](MigoResult result) {
    if (first_error == MIGO_OK && result != MIGO_OK) {
      first_error = result;
    }
  };
  if (foreground) {
    record(migo_session_set_lifecycle(session, MIGO_LIFECYCLE_RUNNING));
    record(migo_session_set_visibility(session, 1));
    record(migo_session_set_focus(session, 1));
  } else {
    /* Retract input before hiding/pausing so content never retains a key or
     * pointer merely because the Ability went to the background. */
    record(migo_session_set_focus(session, 0));
    record(migo_session_set_visibility(session, 0));
    record(migo_session_set_lifecycle(session, MIGO_LIFECYCLE_PAUSED));
  }
  return first_error;
}

void rollback_start(MigoEngine *engine, MigoSession *session) {
  if (session != nullptr) {
    migo_ohos::recorder_abandon();
    migo_ohos::host_bridge_unbind();
    MigoResult rc = migo_session_destroy(session);
    if (rc != MIGO_OK) {
      LOGE("rollback migo_session_destroy failed: %{public}d", (int)rc);
    }
  }
  if (engine != nullptr) {
    MigoResult rc = migo_engine_destroy(engine);
    if (rc != MIGO_OK) {
      LOGE("rollback migo_engine_destroy failed: %{public}d", (int)rc);
    }
  }
  std::lock_guard<std::mutex> lock(g_host.state_mutex);
  g_host.engine = nullptr;
  g_host.session = nullptr;
  g_host.teardown_claimed = false;
  g_host.content_loaded = false;
  g_host.foreground_state_valid = false;
  g_host.files_dir.clear();
  g_host.cache_dir.clear();
  g_host.content_id.clear();
#if MIGO_HOST_PERFORMANCE_PLUS
  g_host.producer_started = false;
  g_host.launch_options.clear();
  memset(g_host.launch_nonce, 0, sizeof g_host.launch_nonce);
#endif
  g_host.start_state = StartState::Stopped;
}

/* start(filesDir: string, cacheDir: string, contentId: string,
 *       scaleFactor: number, networkPolicyJson: string,
 *       launchOptionsJson: string): number
 *
 * The two JSON strings are the host's settings for this content -- the network
 * it grants and what the game is launched with -- and an empty string is none:
 * no network, the default launch. */
/* Create the engine and the session for `params` and attach the surface if it
 * is already here. On the ArkTS thread: start, or a restart's dispatched
 * task. */
MigoResult start_session(const StartParams &params) {
  const std::string &files_dir = params.files_dir;
  const std::string &cache_dir = params.cache_dir;
  const std::string &content_id = params.content_id;
  const double scale_factor = params.scale_factor;
  const std::string &network_policy = params.network_policy;
  const std::string &launch_options = params.launch_options;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state == StartState::Stopped) {
      g_host.session_params = params;
    }
  }

#if MIGO_HOST_PERFORMANCE_PLUS
  /* Before anything is created: a session that cannot be given an identity
   * cannot be given a producer, and in this product the producer is the only
   * way content runs. */
  uint8_t launch_nonce[16];
  if (!fill_launch_nonce(launch_nonce)) {
    LOGE("no randomness for the session's launch nonce: %{public}d", errno);
    return MIGO_ERROR_INTERNAL;
  }
#endif

  std::string host_app_id;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.dispatcher == nullptr) {
      return MIGO_ERROR_INTERNAL;
    }
    if (g_host.start_state != StartState::Stopped) {
      return MIGO_ERROR_INVALID_STATE;
    }
#if MIGO_HOST_PERFORMANCE_PLUS
    /* setProducer comes first: without a producer nothing would run. */
    if (g_host.producer_root.empty() || g_host.producer_handler == nullptr) {
      LOGE("start refused: no producer (setProducer)");
      return MIGO_ERROR_INVALID_STATE;
    }
    memcpy(g_host.launch_nonce, launch_nonce, sizeof launch_nonce);
    g_host.launch_options = launch_options;
    g_host.producer_started = false;
#endif
    host_app_id = g_host.host_app_id;
    g_host.files_dir = files_dir;
    g_host.cache_dir = cache_dir;
    g_host.content_id = content_id;
    g_host.scale_factor = (float)scale_factor;
    g_host.content_loaded = false;
    g_host.foreground_state_valid = false;
    g_host.teardown_claimed = false;
    g_host.start_state = StartState::Starting;
  }

  MigoEngineConfig config;
  memset(&config, 0, sizeof config);
  config.struct_size = (uint32_t)sizeof config;
  config.abi_version = MIGO_ABI_VERSION_CURRENT;
  /* Production is always signed-content-only. The opt-in is deliberately a
   * compile definition supplied only by the Debug build profile. */
  config.flags = 0;
#if defined(MIGO_OHOS_ALLOW_UNSIGNED_CONTENT) &&                               \
    MIGO_OHOS_ALLOW_UNSIGNED_CONTENT
  config.flags = MIGO_ENGINE_FLAG_ALLOW_UNSIGNED_CONTENT;
#endif
  config.files_dir_utf8 = files_dir.c_str();
  config.cache_dir_utf8 = cache_dir.c_str();
  config.code_cache_dir_utf8 = cache_dir.c_str();

  MigoEngine *engine = nullptr;
  MigoResult rc = migo_engine_create(&config, &engine);
  if (rc != MIGO_OK) {
    LOGE("migo_engine_create failed: %{public}d", (int)rc);
    rollback_start(nullptr, nullptr);
    return rc;
  }

  MigoSessionConfig session_config;
  memset(&session_config, 0, sizeof session_config);
  session_config.struct_size = (uint32_t)sizeof session_config;
  session_config.abi_version = MIGO_ABI_VERSION_CURRENT;
  session_config.network_policy_json_utf8 =
      network_policy.empty() ? nullptr : network_policy.c_str();
  session_config.launch_options_json_utf8 =
      launch_options.empty() ? nullptr : launch_options.c_str();
#if MIGO_HOST_PERFORMANCE_PLUS
  memcpy(session_config.launch_nonce, launch_nonce, sizeof launch_nonce);
#endif

  MigoSession *session = nullptr;
  rc = migo_session_create(engine, &session_config, &session);
  if (rc != MIGO_OK) {
    LOGE("migo_session_create failed: %{public}d", (int)rc);
    rollback_start(engine, nullptr);
    return rc;
  }

  /* Callbacks install once, before the first attach: replacing them later
   * would race queued tasks against the function pointers they captured. */
  MigoHostCallbacks callbacks;
  memset(&callbacks, 0, sizeof callbacks);
  callbacks.struct_size = (uint32_t)sizeof callbacks;
  callbacks.abi_version = MIGO_ABI_VERSION_CURRENT;
  callbacks.user_data = &g_host;
  callbacks.dispatcher_data = &g_host;
  callbacks.dispatch = dispatch_to_arkts;
  callbacks.on_ready = on_ready;
  callbacks.on_error = on_error;
  callbacks.on_exit_requested = on_exit_requested;
  callbacks.on_restart_requested = on_restart_requested;
  callbacks.on_surface_released = on_surface_released;
  callbacks.on_console = on_console;
  /* The host-service channel and the device callbacks, answered in ArkTS
   * (ets/migo/MigoHostServices.ets) when it installed them. */
  migo_ohos::host_bridge_install(callbacks);
  rc = migo_session_set_host_callbacks(session, &callbacks);
  if (rc != MIGO_OK) {
    LOGE("migo_session_set_host_callbacks failed: %{public}d", (int)rc);
    rollback_start(engine, session);
    return rc;
  }
  /* ArkTS's reports go to this session from now on; what it reported before
   * any session ran (the battery, the network) is given to it here. A kept
   * report it refuses is logged and replaced by the next, not fatal. */
  (void)migo_ohos::host_bridge_bind(session);

  /* Say who the host is: content reads it as getAppBaseInfo().host.appId, and
   * on OpenHarmony that is the bundle name (setHostAppId), as the package name is
   * on Android. Everything else is left to the engine: the system's language, no
   * benchmark score. */
  if (!host_app_id.empty()) {
    MigoHostAppInfo app_info;
    memset(&app_info, 0, sizeof app_info);
    app_info.struct_size = (uint32_t)sizeof app_info;
    app_info.abi_version = MIGO_ABI_VERSION_CURRENT;
    app_info.app_id_utf8 = host_app_id.c_str();
    app_info.benchmark_level = -1;
    rc = migo_session_set_host_app_info(session, &app_info);
    if (rc != MIGO_OK) {
      LOGE("migo_session_set_host_app_info failed: %{public}d", (int)rc);
      rollback_start(engine, session);
      return rc;
    }
  }

  bool foreground = true;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    foreground = g_host.foreground;
  }
  rc = apply_foreground_state(session, foreground);
  if (rc != MIGO_OK) {
    LOGE("initial lifecycle transition failed: %{public}d", (int)rc);
    rollback_start(engine, session);
    return rc;
  }

  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.engine = engine;
    g_host.session = session;
    g_host.applied_foreground = foreground;
    g_host.foreground_state_valid = true;
    g_host.start_state = StartState::Started;
  }
  LOGI("engine and session created");

  /* If the surface won the race, attach it now. */
  OH_NativeXComponent *pending_component = nullptr;
  void *pending_window = nullptr;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    pending_component = g_host.pending_component;
    pending_window = g_host.pending_window;
  }
  if (pending_window != nullptr) {
    LOGI("attaching the surface that arrived first");
    attach_surface(pending_component, pending_window);
  }

  return MIGO_OK;
}

napi_value Start(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 6) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }

  const std::string files_dir =
      argc >= 1 ? read_string_arg(env, args[0], kMaxPathBytes) : std::string();
  const std::string cache_dir =
      argc >= 2 ? read_string_arg(env, args[1], kMaxPathBytes) : std::string();
  const std::string content_id =
      argc >= 3 ? read_string_arg(env, args[2], kMaxContentIdBytes)
                : std::string();
  if (files_dir.empty() || cache_dir.empty() || content_id.empty()) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  /* Empty is a valid "none" here, which read_string_arg also returns for a
   * value that is not a string or is too long: tell the two apart, so a setting
   * that was given and refused fails the start instead of silently becoming
   * none. */
  std::string setting_json[2];
  for (size_t i = 0; i < 2; ++i) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, args[4 + i], nullptr, 0, &len) !=
        napi_ok) {
      return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
    if (len == 0) {
      continue;
    }
    setting_json[i] = read_string_arg(env, args[4 + i], kMaxSettingJsonBytes);
    if (setting_json[i].empty()) {
      return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
  }
  const std::string &network_policy = setting_json[0];
  const std::string &launch_options = setting_json[1];
  double scale_factor = 0.0;
  if (napi_get_value_double(env, args[3], &scale_factor) != napi_ok ||
      !std::isfinite(scale_factor) || scale_factor <= 0.0 ||
      scale_factor > 16.0) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  StartParams params;
  params.files_dir = files_dir;
  params.cache_dir = cache_dir;
  params.content_id = content_id;
  params.scale_factor = scale_factor;
  params.network_policy = network_policy;
  params.launch_options = launch_options;
  return result_value(env, start_session(params));
}

/* setForeground(foreground: boolean): number */
napi_value SetForeground(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr) != napi_ok ||
      argc != 1) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  bool foreground = false;
  if (napi_get_value_bool(env, arg, &foreground) != napi_ok) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }

  std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
  MigoSession *session = nullptr;
  bool needs_apply = false;
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.foreground = foreground;
    if (g_host.start_state == StartState::Started) {
      session = g_host.session;
      needs_apply = !g_host.foreground_state_valid ||
                    g_host.applied_foreground != foreground;
    }
  }
  if (session == nullptr || !needs_apply) {
    return result_value(env, MIGO_OK);
  }
  const MigoResult result = apply_foreground_state(session, foreground);
  if (result == MIGO_OK) {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.session == session && g_host.foreground == foreground) {
      g_host.applied_foreground = foreground;
      g_host.foreground_state_valid = true;
    }
  }
  return result_value(env, result);
}

/* stop(): number
 *
 * MIGO_ERROR_WOULD_BLOCK means detach was accepted and the release observer
 * has not reached RELEASED yet. The release callback completes teardown; a
 * later call is also a safe, level-triggered poll if that notification was
 * rejected by the bounded dispatcher. */
/* Stop the session: retract the surface, and destroy the session and the
 * engine once it is released -- now, or from the callback that sees the
 * release (MIGO_ERROR_WOULD_BLOCK). Stop, and a restart's first half. */
MigoResult request_stop() {
  {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state == StartState::Stopped) {
      return MIGO_OK;
    }
    if (g_host.start_state == StartState::Starting) {
      return MIGO_ERROR_INVALID_STATE;
    }
    if (g_host.start_state == StartState::Started) {
      g_host.start_state = StartState::Stopping;
      g_host.pending_component = nullptr;
      g_host.pending_window = nullptr;
    }
  }

  MigoResult detach_result = detach_surface();
  if (detach_result != MIGO_OK && detach_result != MIGO_ERROR_WOULD_BLOCK) {
    return detach_result;
  }
  if (detach_result == MIGO_ERROR_WOULD_BLOCK) {
    std::lock_guard<std::mutex> api_lock(g_host.api_mutex);
    (void)try_finalize_surface_release(&g_host);
  }
  MigoResult result = finish_stop_if_ready();
  if (result == MIGO_ERROR_INVALID_STATE) {
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    if (g_host.start_state == StartState::Stopped) {
      result = MIGO_OK;
    }
  }
  return result;
}

napi_value Stop(napi_env env, napi_callback_info info) {
  size_t argc = 0;
  if (napi_get_cb_info(env, info, &argc, nullptr, nullptr, nullptr) !=
          napi_ok ||
      argc != 0) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  {
    /* A stop the page asks for is the end of the game: a restart that was on
     * its way does not start another session behind it. */
    std::lock_guard<std::mutex> lock(g_host.state_mutex);
    g_host.restart_pending = false;
    g_host.restart_launch_options.clear();
  }
  return result_value(env, request_stop());
}

/* setHostAppId(appId: string): number -- who the host is, for the next start:
 * content reads it as getAppBaseInfo().host.appId. The page passes its bundle
 * name, from the ability's context, as the Android C host passes its package
 * name. Up to 256 bytes; empty is refused. */
napi_value SetHostAppId(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 1) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::string app_id = read_string_arg(env, args[0], 256);
  if (app_id.empty()) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  std::lock_guard<std::mutex> lock(g_host.state_mutex);
  g_host.host_app_id = app_id;
  return result_value(env, MIGO_OK);
}

/* setLogLevel(level: string): number -- MIGO_CAPI_LOG for this process, before
 * the first start: the C ABI's opt-in engine diagnostics, at "trace", "debug",
 * "info", "warn" or "error". The engine reads the variable once, when the first
 * engine is created, so a later call changes nothing. The Android C host takes
 * the same switch from a file (<files>/log-level); an Ability takes it as a
 * launch parameter (`aa start ... --ps log warn`). */
napi_value SetLogLevel(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 1) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::string level = read_string_arg(env, args[0], 8);
  static const char *const kLevels[] = {"trace", "debug", "info", "warn",
                                        "error"};
  bool known = false;
  for (const char *candidate : kLevels) {
    known = known || level == candidate;
  }
  if (!known) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  setenv("MIGO_CAPI_LOG", level.c_str(), 1);
  LOGI("MIGO_CAPI_LOG=%{public}s", level.c_str());
  return result_value(env, MIGO_OK);
}

/* setExitHandler(handler: () => void): number -- what to call when content
 * exits. Replaces any earlier handler. */
napi_value SetExitHandler(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_valuetype type = napi_undefined;
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 1 || napi_typeof(env, args[0], &type) != napi_ok ||
      type != napi_function) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  napi_ref created = nullptr;
  if (napi_create_reference(env, args[0], 1, &created) != napi_ok) {
    return result_value(env, MIGO_ERROR_INTERNAL);
  }
  if (g_host.exit_handler != nullptr) {
    napi_delete_reference(env, g_host.exit_handler);
  }
  g_host.exit_handler = created;
  return result_value(env, MIGO_OK);
}

/* performancePlus(): boolean -- whether this is the Performance+ product, whose
 * content runs in ArkWeb (setProducer, registerContentScheme,
 * attachProducerWeb). The other product answers those calls with
 * MIGO_ERROR_UNSUPPORTED_CAPABILITY. */
napi_value PerformancePlus(napi_env env, napi_callback_info info) {
  (void)info;
  napi_value out = nullptr;
  napi_get_boolean(env, MIGO_HOST_PERFORMANCE_PLUS != 0, &out);
  return out;
}

/* registerContentScheme(): number -- make `migo-content` a scheme ArkWeb
 * loads. Before any Web component exists, which is when ArkWeb reads scheme
 * registrations: from the Ability's onCreate. */
napi_value RegisterContentScheme(napi_env env, napi_callback_info info) {
  (void)info;
#if MIGO_HOST_PERFORMANCE_PLUS
  return result_value(env, migo_pplus::RegisterContentScheme()
                               ? MIGO_OK
                               : MIGO_ERROR_INTERNAL);
#else
  return result_value(env, MIGO_ERROR_UNSUPPORTED_CAPABILITY);
#endif
}

/* setProducer(producerRoot: string, onConfig: (script: string) => void):
 * number -- where the producer is staged, and what to call with the script
 * that configures it once the engine's frame endpoint is up: the page shows
 * the producer with that script injected at document start. Before start;
 * replaces an earlier call's. */
napi_value SetProducer(napi_env env, napi_callback_info info) {
#if MIGO_HOST_PERFORMANCE_PLUS
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_valuetype type = napi_undefined;
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 2 || napi_typeof(env, args[1], &type) != napi_ok ||
      type != napi_function) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::string root = read_string_arg(env, args[0], kMaxPathBytes);
  if (root.empty() || root[0] != '/') {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  napi_ref created = nullptr;
  if (napi_create_reference(env, args[1], 1, &created) != napi_ok) {
    return result_value(env, MIGO_ERROR_INTERNAL);
  }
  if (g_host.producer_handler != nullptr) {
    napi_delete_reference(env, g_host.producer_handler);
  }
  g_host.producer_handler = created;
  std::lock_guard<std::mutex> lock(g_host.state_mutex);
  g_host.producer_root = root;
  return result_value(env, MIGO_OK);
#else
  (void)info;
  return result_value(env, MIGO_ERROR_UNSUPPORTED_CAPABILITY);
#endif
}

/* attachProducerWeb(webTag: string): number -- answer `migo-content` for the
 * Web component whose controller was made with `webTag`, from its
 * onControllerAttached: before its first load, after it exists. */
napi_value AttachProducerWeb(napi_env env, napi_callback_info info) {
#if MIGO_HOST_PERFORMANCE_PLUS
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 1) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::string tag = read_string_arg(env, args[0], 256);
  if (tag.empty()) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  return result_value(env, migo_pplus::AttachOrigin(migo_pplus::TheOrigin(), tag)
                               ? MIGO_OK
                               : MIGO_ERROR_INTERNAL);
#else
  (void)info;
  return result_value(env, MIGO_ERROR_UNSUPPORTED_CAPABILITY);
#endif
}

/* setRestartHandler(handler: () => void): number -- what to call when content
 * restarts in a session that cannot restart it in place: the page drops the
 * producer, whose session is ending; the host starts the next session itself
 * and hands its configuration to setProducer's handler. Replaces any earlier
 * handler. */
napi_value SetRestartHandler(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_valuetype type = napi_undefined;
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
      argc != 1 || napi_typeof(env, args[0], &type) != napi_ok ||
      type != napi_function) {
    return result_value(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  napi_ref created = nullptr;
  if (napi_create_reference(env, args[0], 1, &created) != napi_ok) {
    return result_value(env, MIGO_ERROR_INTERNAL);
  }
  if (g_host.restart_handler != nullptr) {
    napi_delete_reference(env, g_host.restart_handler);
  }
  g_host.restart_handler = created;
  return result_value(env, MIGO_OK);
}

napi_value Init(napi_env env, napi_value exports) {
  if (!ensure_dispatcher(env)) {
    LOGE("failed to create the bounded ArkTS dispatcher");
  }
  napi_property_descriptor desc[] = {
      {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default,
       nullptr},
      {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setForeground", nullptr, SetForeground, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"setExitHandler", nullptr, SetExitHandler, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"setRestartHandler", nullptr, SetRestartHandler, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"setLogLevel", nullptr, SetLogLevel, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"setHostAppId", nullptr, SetHostAppId, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"performancePlus", nullptr, PerformancePlus, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"registerContentScheme", nullptr, RegisterContentScheme, nullptr,
       nullptr, nullptr, napi_default, nullptr},
      {"setProducer", nullptr, SetProducer, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"attachProducerWeb", nullptr, AttachProducerWeb, nullptr, nullptr,
       nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  migo_ohos::host_bridge_init([]() -> napi_env { return g_dispatch_env; });
  if (migo_ohos::host_bridge_define(env, exports) != napi_ok ||
      migo_ohos::recorder_define(env, exports) != napi_ok) {
    LOGE("the host-service functions could not be defined");
  }

  /* Bind to the XComponent declared in the ArkTS page. Without this the
   * surface callbacks never fire and the engine is handed nothing to draw
   * on -- which presents as a silent black screen, not as an error.
   *
   * ArkUI calls this function more than once: once when the module itself is
   * registered, before any XComponent exists, and again once a component has
   * been bound to it. The first pass therefore finds nothing to unwrap, and
   * that is the normal path, not a fault. It used to be logged at error level,
   * so every healthy launch printed a failure -- on a platform where this log
   * is the only diagnostic channel a host has, a permanent false error is
   * worse than no message, because it teaches the reader to skip errors.
   *
   * The signal that matters is positive: "surface callbacks registered" must
   * appear. If it never does, nothing below will run and the screen stays
   * black with no error anywhere. */
  napi_value exportInstance = nullptr;
  if (napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ,
                              &exportInstance) == napi_ok) {
    OH_NativeXComponent *component = nullptr;
    if (napi_unwrap(env, exportInstance,
                    reinterpret_cast<void **>(&component)) == napi_ok &&
        component != nullptr) {
      char id[OH_XCOMPONENT_ID_LEN_MAX + 1] = {};
      uint64_t id_len = OH_XCOMPONENT_ID_LEN_MAX + 1;
      if (OH_NativeXComponent_GetXComponentId(component, id, &id_len) == 0) {
        LOGI("bound XComponent id=%{public}s", id);
      }
      int32_t reg =
          OH_NativeXComponent_RegisterCallback(component, &g_callbacks);
      if (reg != 0) {
        LOGE("OH_NativeXComponent_RegisterCallback failed: %{public}d", reg);
      } else {
        LOGI("surface callbacks registered");
      }
      if (OH_NativeXComponent_RegisterKeyEventCallback(component, DispatchKeyEventCB) != 0) {
        LOGE("the key callback could not be registered");
      }
    } else {
      LOGI("module registration pass: no XComponent bound yet");
    }
  } else {
    LOGI(
        "module registration pass: no native XComponent object on exports yet");
  }
  return exports;
}

} // namespace

extern "C" {
static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "migohost",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

__attribute__((constructor)) void RegisterMigoHostModule(void) {
  napi_module_register(&g_module);
}
}
