#include "host_service_bridge.h"

#include <hilog/log.h>

#include <cmath>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <optional>
#include <string>
#include <vector>
#include <utility>

#define BRIDGE_LOG_TAG "migo-host"
#define BRIDGE_LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, 0xF000, BRIDGE_LOG_TAG, __VA_ARGS__)

namespace migo_ohos {
namespace {

/* Every service this header defines, one bit each. */
constexpr uint64_t kKnownServices = (1ULL << (MIGO_HOST_SERVICE_BLE_PERIPHERAL + 1)) - 1;

struct Bridge {
  DispatchEnv dispatch_env = nullptr;

  /* ArkTS thread only: installed before a session starts, read when one is
   * created and when a call arrives. */
  uint64_t services = 0;
  napi_ref call_handler = nullptr;
  napi_ref vibrate_handler = nullptr;
  napi_ref keep_screen_on_handler = nullptr;
  napi_ref game_log_handler = nullptr;
  /* The soft keyboard: all three or none (the C ABI refuses a subset). */
  napi_ref keyboard_show_handler = nullptr;
  napi_ref keyboard_hide_handler = nullptr;
  napi_ref keyboard_update_handler = nullptr;

  /* Held across every call into the session, so unbind cannot return -- and
   * the session be destroyed -- while one is on its way in. */
  std::mutex mutex;
  MigoSession *session = nullptr;
  /* The last report of each kind, given to the next session at bind. */
  std::optional<std::pair<uint32_t, MigoBatteryFlags>> battery;
  std::optional<MigoNetworkReport> network;
  std::optional<MigoSystemSettingFlags> system_settings;
  std::optional<MigoAppAuthorizeSetting> authorize;
};

Bridge g_bridge;

napi_value result_of(napi_env env, MigoResult result) {
  napi_value out = nullptr;
  napi_create_int32(env, static_cast<int32_t>(result), &out);
  return out;
}

/* A string argument of at most max_bytes UTF-8 bytes, empty allowed. */
std::optional<std::string> string_arg(napi_env env, napi_value value, size_t max_bytes) {
  napi_valuetype type = napi_undefined;
  if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) return std::nullopt;
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok || length > max_bytes) {
    return std::nullopt;
  }
  std::string out(length + 1, '\0');
  size_t written = 0;
  if (napi_get_value_string_utf8(env, value, out.data(), out.size(), &written) != napi_ok) return std::nullopt;
  out.resize(written);
  return out;
}

std::optional<double> number_arg(napi_env env, napi_value value) {
  napi_valuetype type = napi_undefined;
  double out = 0;
  if (napi_typeof(env, value, &type) != napi_ok || type != napi_number ||
      napi_get_value_double(env, value, &out) != napi_ok || !std::isfinite(out)) {
    return std::nullopt;
  }
  return out;
}

/* A whole number in [0, max]. */
std::optional<uint32_t> u32_arg(napi_env env, napi_value value, uint32_t max = UINT32_MAX) {
  const std::optional<double> number = number_arg(env, value);
  if (!number || *number < 0 || *number > max || std::floor(*number) != *number) return std::nullopt;
  return static_cast<uint32_t>(*number);
}

/* A call id: ArkTS holds it as the decimal string it was handed (a uint64 is no
 * ArkTS number), never "0" -- a command has no answer to give. */
std::optional<uint64_t> call_id_arg(napi_env env, napi_value value) {
  const std::optional<std::string> text = string_arg(env, value, 20);
  if (!text || text->empty() || (*text)[0] == '0') return std::nullopt;
  uint64_t out = 0;
  for (const char c : *text) {
    if (c < '0' || c > '9') return std::nullopt;
    const uint64_t digit = static_cast<uint64_t>(c - '0');
    if (out > (UINT64_MAX - digit) / 10) return std::nullopt;
    out = out * 10 + digit;
  }
  return out;
}

/* Replace a handler reference with `value` (a function, or undefined/null for
 * none). */
bool set_handler(napi_env env, napi_value value, napi_ref &slot) {
  napi_valuetype type = napi_undefined;
  if (napi_typeof(env, value, &type) != napi_ok) return false;
  napi_ref created = nullptr;
  if (type == napi_function) {
    if (napi_create_reference(env, value, 1, &created) != napi_ok) return false;
  } else if (type != napi_undefined && type != napi_null) {
    return false;
  }
  if (slot != nullptr) napi_delete_reference(env, slot);
  slot = created;
  return true;
}

/* Call an ArkTS handler from a dispatched task; false when there is no env or
 * handler, or the handler threw (its exception is cleared: it must not escape
 * into the next task). */
bool call_handler(napi_ref handler, size_t argc, const napi_value *argv) {
  napi_env env = g_bridge.dispatch_env != nullptr ? g_bridge.dispatch_env() : nullptr;
  if (env == nullptr || handler == nullptr) return false;
  napi_value function = nullptr;
  napi_value receiver = nullptr;
  if (napi_get_reference_value(env, handler, &function) != napi_ok || function == nullptr ||
      napi_get_undefined(env, &receiver) != napi_ok) {
    return false;
  }
  if (napi_call_function(env, receiver, function, argc, argv, nullptr) == napi_ok) return true;
  bool pending = false;
  if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
    napi_value exception = nullptr;
    napi_get_and_clear_last_exception(env, &exception);
  }
  return false;
}

napi_env current_env() { return g_bridge.dispatch_env != nullptr ? g_bridge.dispatch_env() : nullptr; }

void fail_call(MigoSession *session, uint64_t call_id, const char *reason) {
  MigoHostServiceResult result;
  std::memset(&result, 0, sizeof result);
  result.struct_size = static_cast<uint32_t>(sizeof result);
  result.abi_version = MIGO_ABI_VERSION_CURRENT;
  result.status = MIGO_HOST_SERVICE_STATUS_FAIL;
  result.message_utf8 = reason;
  result.message_length = static_cast<uint32_t>(std::strlen(reason));
  if (migo_session_complete_host_service_call(session, call_id, &result) != MIGO_OK) {
    BRIDGE_LOGE("a host-service call could not be failed");
  }
}

void MIGO_CALL on_host_service_call(void *user_data, MigoSession *session, const MigoHostServiceCall *call) {
  (void)user_data;
  if (call == nullptr) return;
  napi_env env = current_env();
  bool delivered = false;
  if (env != nullptr) {
    napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
    const std::string call_id = std::to_string(call->call_id);
    if (napi_create_string_utf8(env, call_id.c_str(), call_id.size(), &argv[0]) == napi_ok &&
        napi_create_uint32(env, call->service, &argv[1]) == napi_ok &&
        napi_create_uint32(env, call->method, &argv[2]) == napi_ok &&
        napi_create_string_utf8(env, call->payload_json_utf8 != nullptr ? call->payload_json_utf8 : "",
                                call->payload_json_utf8 != nullptr ? call->payload_length : 0,
                                &argv[3]) == napi_ok) {
      delivered = call_handler(g_bridge.call_handler, 4, argv);
    }
  }
  /* A call is owed exactly one answer: one ArkTS never saw is failed here. */
  if (!delivered && call->call_id != 0) {
    BRIDGE_LOGE("host service %{public}u.%{public}u did not reach ArkTS", call->service, call->method);
    fail_call(session, call->call_id, "the host's services are not running");
  }
}

void MIGO_CALL on_vibrate(void *user_data, MigoSession *session, MigoVibration vibration) {
  (void)user_data;
  (void)session;
  napi_env env = current_env();
  napi_value kind = nullptr;
  if (env == nullptr || napi_create_uint32(env, vibration, &kind) != napi_ok) return;
  call_handler(g_bridge.vibrate_handler, 1, &kind);
}

void MIGO_CALL on_keep_screen_on(void *user_data, MigoSession *session, uint8_t keep_on) {
  (void)user_data;
  (void)session;
  napi_env env = current_env();
  napi_value on = nullptr;
  if (env == nullptr || napi_get_boolean(env, keep_on != 0, &on) != napi_ok) return;
  call_handler(g_bridge.keep_screen_on_handler, 1, &on);
}

void MIGO_CALL on_game_log(void *user_data, MigoSession *session, const char *entry_json_utf8,
                           uint32_t entry_length) {
  (void)user_data;
  (void)session;
  napi_env env = current_env();
  napi_value entry = nullptr;
  if (env == nullptr || entry_json_utf8 == nullptr ||
      napi_create_string_utf8(env, entry_json_utf8, entry_length, &entry) != napi_ok) {
    return;
  }
  call_handler(g_bridge.game_log_handler, 1, &entry);
}

void MIGO_CALL on_show_keyboard(void *user_data, MigoSession *session, const MigoKeyboardShowOptions *options) {
  (void)user_data;
  (void)session;
  napi_env env = current_env();
  if (env == nullptr || options == nullptr) return;
  napi_value argv[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  if (napi_create_uint32(env, options->flags, &argv[0]) != napi_ok ||
      napi_create_uint32(env, options->max_length, &argv[1]) != napi_ok ||
      napi_create_uint32(env, options->confirm_type, &argv[2]) != napi_ok ||
      napi_create_uint32(env, options->keyboard_type, &argv[3]) != napi_ok ||
      napi_create_string_utf8(env, options->default_value_utf8 != nullptr ? options->default_value_utf8 : "",
                              options->default_value_utf8 != nullptr ? options->default_value_length : 0,
                              &argv[4]) != napi_ok) {
    return;
  }
  call_handler(g_bridge.keyboard_show_handler, 5, argv);
}

void MIGO_CALL on_hide_keyboard(void *user_data, MigoSession *session) {
  (void)user_data;
  (void)session;
  call_handler(g_bridge.keyboard_hide_handler, 0, nullptr);
}

void MIGO_CALL on_update_keyboard(void *user_data, MigoSession *session, const char *value_utf8,
                                  uint32_t value_length) {
  (void)user_data;
  (void)session;
  napi_env env = current_env();
  napi_value value = nullptr;
  if (env == nullptr ||
      napi_create_string_utf8(env, value_utf8 != nullptr ? value_utf8 : "", value_utf8 != nullptr ? value_length : 0,
                              &value) != napi_ok) {
    return;
  }
  call_handler(g_bridge.keyboard_update_handler, 1, &value);
}

/* Run `call` on the bound session; with none, there is no one to tell. */
template <typename Call>
MigoResult with_session(Call call) {
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return MIGO_OK;
  return call(g_bridge.session);
}

// ---- N-API -------------------------------------------------------------------------------------

constexpr size_t kMaxMessageBytes = 64 * 1024;

/* setHostServices(services: number, handler: (callId: string, service: number, method: number,
 * payload: string) => void): number -- before start; the services are bits of MIGO_HOST_SERVICE_*.
 * A command arrives with callId "0". */
napi_value SetHostServices(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<double> services = number_arg(env, args[0]);
  if (!services || *services < 0 || *services > static_cast<double>(kKnownServices) ||
      std::floor(*services) != *services) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const uint64_t mask = static_cast<uint64_t>(*services);
  if ((mask & ~kKnownServices) != 0 || !set_handler(env, args[1], g_bridge.call_handler)) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  g_bridge.services = g_bridge.call_handler != nullptr ? mask : 0;
  return result_of(env, MIGO_OK);
}

/* setDeviceHandlers(vibrate?: (kind: number) => void, keepScreenOn?: (on: boolean) => void,
 * gameLog?: (entry: string) => void): number -- before start. */
napi_value SetDeviceHandlers(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3 ||
      !set_handler(env, args[0], g_bridge.vibrate_handler) ||
      !set_handler(env, args[1], g_bridge.keep_screen_on_handler) ||
      !set_handler(env, args[2], g_bridge.game_log_handler)) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  return result_of(env, MIGO_OK);
}

/* setKeyboardHandlers(show: (flags: number, maxLength: number, confirmType: number, keyboardType: number,
 * value: string) => void, hide: () => void, update: (value: string) => void): number -- before start; all three
 * functions or all three null. */
napi_value SetKeyboardHandlers(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  napi_valuetype types[3] = {napi_undefined, napi_undefined, napi_undefined};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  for (size_t i = 0; i < 3; ++i) {
    if (napi_typeof(env, args[i], &types[i]) != napi_ok) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const bool all = types[0] == napi_function && types[1] == napi_function && types[2] == napi_function;
  const bool none = types[0] == napi_null && types[1] == napi_null && types[2] == napi_null;
  if ((!all && !none) || !set_handler(env, args[0], g_bridge.keyboard_show_handler) ||
      !set_handler(env, args[1], g_bridge.keyboard_hide_handler) ||
      !set_handler(env, args[2], g_bridge.keyboard_update_handler)) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  return result_of(env, MIGO_OK);
}

/* sendKeyboardEvent(type: number, value: string, heightCssPx: number): number -- MIGO_KEYBOARD_EVENT_*. */
napi_value SendKeyboardEvent(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> type = u32_arg(env, args[0], MIGO_KEYBOARD_EVENT_HEIGHT_CHANGE);
  const std::optional<std::string> value = string_arg(env, args[1], MIGO_HOST_SERVICE_PAYLOAD_MAX_BYTES);
  const std::optional<double> height = number_arg(env, args[2]);
  if (!type || !value || !height || *height < 0) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  MigoKeyboardEvent event;
  std::memset(&event, 0, sizeof event);
  event.struct_size = static_cast<uint32_t>(sizeof event);
  event.abi_version = MIGO_ABI_VERSION_CURRENT;
  event.event_type = *type;
  event.value_utf8 = value->c_str();
  event.value_length = static_cast<uint32_t>(value->size());
  event.height_css_px = *height;
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_send_keyboard_event(g_bridge.session, &event));
}

/* completeHostServiceCall(callId: string, status: number, payload: string, message: string,
 * errorCode: number | null): number */
napi_value CompleteHostServiceCall(napi_env env, napi_callback_info info) {
  size_t argc = 5;
  napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 5) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint64_t> call_id = call_id_arg(env, args[0]);
  const std::optional<uint32_t> status = u32_arg(env, args[1], MIGO_HOST_SERVICE_STATUS_FAIL);
  const std::optional<std::string> payload = string_arg(env, args[2], MIGO_HOST_SERVICE_PAYLOAD_MAX_BYTES);
  const std::optional<std::string> message = string_arg(env, args[3], kMaxMessageBytes);
  napi_valuetype code_type = napi_undefined;
  if (!call_id || !status || !payload || !message || napi_typeof(env, args[4], &code_type) != napi_ok) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  MigoHostServiceResult result;
  std::memset(&result, 0, sizeof result);
  result.struct_size = static_cast<uint32_t>(sizeof result);
  result.abi_version = MIGO_ABI_VERSION_CURRENT;
  result.status = *status;
  if (code_type != napi_null && code_type != napi_undefined) {
    const std::optional<double> code = number_arg(env, args[4]);
    if (!code || *code < INT32_MIN || *code > INT32_MAX || std::floor(*code) != *code) {
      return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
    result.flags = MIGO_HOST_SERVICE_RESULT_FLAG_ERROR_CODE;
    result.error_code = static_cast<int32_t>(*code);
  }
  result.message_utf8 = message->c_str();
  result.message_length = static_cast<uint32_t>(message->size());
  result.payload_json_utf8 = payload->c_str();
  result.payload_length = static_cast<uint32_t>(payload->size());
  return result_of(env, with_session([&](MigoSession *session) {
    return migo_session_complete_host_service_call(session, *call_id, &result);
  }));
}

/* updateHostServiceCall(callId: string, progress: string): number */
napi_value UpdateHostServiceCall(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint64_t> call_id = call_id_arg(env, args[0]);
  const std::optional<std::string> progress = string_arg(env, args[1], MIGO_HOST_SERVICE_PAYLOAD_MAX_BYTES);
  if (!call_id || !progress) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  return result_of(env, with_session([&](MigoSession *session) {
    return migo_session_update_host_service_call(session, *call_id, progress->c_str(),
                                                 static_cast<uint32_t>(progress->size()));
  }));
}

/* postHostServiceEvent(service: number, event: number, payload: string): number */
napi_value PostHostServiceEvent(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> service = u32_arg(env, args[0], MIGO_HOST_SERVICE_BLE_PERIPHERAL);
  const std::optional<uint32_t> event = u32_arg(env, args[1]);
  const std::optional<std::string> payload = string_arg(env, args[2], MIGO_HOST_SERVICE_PAYLOAD_MAX_BYTES);
  if (!service || !event || !payload) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  return result_of(env, with_session([&](MigoSession *session) {
    return migo_session_post_host_service_event(session, *service, *event, payload->c_str(),
                                                static_cast<uint32_t>(payload->size()));
  }));
}

/* setScopeState(scope: number, state: number): number */
napi_value SetScopeState(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> scope = u32_arg(env, args[0]);
  const std::optional<uint32_t> state = u32_arg(env, args[1], MIGO_SCOPE_STATE_DENIED);
  if (!scope || !state) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  return result_of(env, with_session([&](MigoSession *session) {
    return migo_session_set_scope_state(session, *scope, *state);
  }));
}

/* postSensorSample(kind: number, x: number, y: number, z: number, compassAccuracy: number): number */
napi_value PostSensorSample(napi_env env, napi_callback_info info) {
  size_t argc = 5;
  napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 5) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> kind = u32_arg(env, args[0]);
  const std::optional<double> x = number_arg(env, args[1]);
  const std::optional<double> y = number_arg(env, args[2]);
  const std::optional<double> z = number_arg(env, args[3]);
  const std::optional<uint32_t> accuracy = u32_arg(env, args[4]);
  if (!kind || !x || !y || !z || !accuracy) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  MigoSensorSample sample;
  std::memset(&sample, 0, sizeof sample);
  sample.struct_size = static_cast<uint32_t>(sizeof sample);
  sample.abi_version = MIGO_ABI_VERSION_CURRENT;
  sample.kind = *kind;
  sample.compass_accuracy = *accuracy;
  sample.values[0] = *x;
  sample.values[1] = *y;
  sample.values[2] = *z;
  /* A sample is now or never: none is kept for a later session. */
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_post_sensor_sample(g_bridge.session, &sample));
}

/* postBleCharacteristicValue(deviceId: string, serviceId: string, characteristicId: string, value: ArrayBuffer):
 * number -- a characteristic's value as read or notified, for content's onBLECharacteristicValueChange. */
napi_value PostBleCharacteristicValue(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<std::string> device = string_arg(env, args[0], 256);
  const std::optional<std::string> service = string_arg(env, args[1], 256);
  const std::optional<std::string> characteristic = string_arg(env, args[2], 256);
  bool is_buffer = false;
  void *data = nullptr;
  size_t length = 0;
  if (!device || !service || !characteristic || napi_is_arraybuffer(env, args[3], &is_buffer) != napi_ok ||
      !is_buffer || napi_get_arraybuffer_info(env, args[3], &data, &length) != napi_ok || length > 512) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  MigoBleCharacteristicValue value;
  std::memset(&value, 0, sizeof value);
  value.struct_size = static_cast<uint32_t>(sizeof value);
  value.abi_version = MIGO_ABI_VERSION_CURRENT;
  value.device_id_utf8 = device->c_str();
  value.device_id_length = static_cast<uint32_t>(device->size());
  value.service_id_utf8 = service->c_str();
  value.service_id_length = static_cast<uint32_t>(service->size());
  value.characteristic_id_utf8 = characteristic->c_str();
  value.characteristic_id_length = static_cast<uint32_t>(characteristic->size());
  value.value = static_cast<const uint8_t *>(data);
  value.value_length = static_cast<uint32_t>(length);
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_post_ble_characteristic_value(g_bridge.session, &value));
}

/* One camera frame's YUV 4:2:0, semi-planar (a full-size Y plane, then the chroma's pairs interleaved at half size,
 * each plane's rows row_stride bytes apart), as RGBA: BT.601 limited range, what camera pipelines produce. `vu` is
 * NV21's order (V first), the camera's preview format; otherwise NV12's. False when the buffer is too short. */
bool yuv420sp_to_rgba(const uint8_t *yuv, size_t length, uint32_t width, uint32_t height, uint32_t row_stride,
                      size_t chroma_offset, bool vu, std::vector<uint8_t> &rgba) {
  const size_t chroma_rows = (height + 1) / 2;
  if (row_stride < width || chroma_offset < static_cast<size_t>(row_stride) * height ||
      length < chroma_offset + static_cast<size_t>(row_stride) * (chroma_rows - 1) + ((width + 1) & ~1U)) {
    return false;
  }
  rgba.resize(static_cast<size_t>(width) * height * 4);
  auto clamp = [](int v) { return static_cast<uint8_t>(v < 0 ? 0 : v > 255 ? 255 : v); };
  for (uint32_t y = 0; y < height; ++y) {
    const uint8_t *luma = yuv + static_cast<size_t>(y) * row_stride;
    const uint8_t *chroma = yuv + chroma_offset + static_cast<size_t>(y / 2) * row_stride;
    uint8_t *out = rgba.data() + static_cast<size_t>(y) * width * 4;
    for (uint32_t x = 0; x < width; ++x) {
      const int c = (static_cast<int>(luma[x]) - 16) * 298;
      const uint8_t first = chroma[x & ~1U];
      const uint8_t second = chroma[(x & ~1U) + 1];
      const int u = static_cast<int>(vu ? second : first) - 128;
      const int v = static_cast<int>(vu ? first : second) - 128;
      out[0] = clamp((c + 409 * v + 128) >> 8);
      out[1] = clamp((c - 100 * u - 208 * v + 128) >> 8);
      out[2] = clamp((c + 516 * u + 128) >> 8);
      out[3] = 255;
      out += 4;
    }
  }
  return true;
}

/* How postCameraFrame's buffer is laid out: the camera's preview format. */
enum CameraFrameLayout : uint32_t { kNv21 = 0, kNv12 = 1, kRgba = 2 };

/* postCameraFrame(cameraId: number, width: number, height: number, rowStride: number, chromaOffset: number,
 * pixels: ArrayBuffer, layout: number): number -- a frame of the camera content listens to, from the image
 * receiver's buffer (ets/migo/MigoCameras.ets): YUV 4:2:0 semi-planar (layout 0 NV21, 1 NV12), converted here --
 * thirty a second is too many for ArkTS -- or RGBA (2), rows rowStride bytes apart, handed over as it is. */
napi_value PostCameraFrame(napi_env env, napi_callback_info info) {
  size_t argc = 7;
  napi_value args[7] = {};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 7) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> camera = u32_arg(env, args[0]);
  const std::optional<uint32_t> width = u32_arg(env, args[1], 8192);
  const std::optional<uint32_t> height = u32_arg(env, args[2], 8192);
  const std::optional<uint32_t> stride = u32_arg(env, args[3], 65536);
  const std::optional<uint32_t> chroma = u32_arg(env, args[4]);
  bool is_buffer = false;
  void *data = nullptr;
  size_t length = 0;
  const std::optional<uint32_t> layout = u32_arg(env, args[6], kRgba);
  if (!camera || !width || !height || !stride || !chroma || !layout || *width == 0 || *height == 0 ||
      napi_is_arraybuffer(env, args[5], &is_buffer) != napi_ok || !is_buffer ||
      napi_get_arraybuffer_info(env, args[5], &data, &length) != napi_ok) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  MigoCameraFrame frame;
  std::memset(&frame, 0, sizeof frame);
  frame.struct_size = static_cast<uint32_t>(sizeof frame);
  frame.abi_version = MIGO_ABI_VERSION_CURRENT;
  frame.camera_id = *camera;
  frame.width = *width;
  frame.height = *height;
  frame.format = MIGO_PIXEL_FORMAT_RGBA8;
  thread_local std::vector<uint8_t> rgba;
  if (*layout == kRgba) {
    if (*stride < *width * 4 || length < static_cast<size_t>(*stride) * (*height - 1) + *width * 4) {
      return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
    frame.row_stride = *stride;
    frame.pixels = static_cast<const uint8_t *>(data);
  } else {
    if (!yuv420sp_to_rgba(static_cast<const uint8_t *>(data), length, *width, *height, *stride, *chroma,
                          *layout == kNv21, rgba)) {
      return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
    frame.row_stride = *width * 4;
    frame.pixels = rgba.data();
  }
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_post_camera_frame(g_bridge.session, &frame));
}

/* postPointerEvent(type: number, button: number, x: number, y: number, timestampMs: number): number -- a mouse
 * button or motion (MIGO_POINTER_EVENT_*), x and y in the page's vp, which are content's CSS pixels. From the
 * page's onMouse (ets/migo/MigoDesktopInput.ets). */
napi_value PostPointerEvent(napi_env env, napi_callback_info info) {
  size_t argc = 5;
  napi_value args[5] = {};
  double values[5] = {};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 5) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  for (size_t i = 0; i < 5; ++i) {
    if (napi_get_value_double(env, args[i], &values[i]) != napi_ok || !std::isfinite(values[i])) {
      return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
  }
  if (values[0] < 0 || values[0] > MIGO_POINTER_EVENT_UP || values[1] < 0 || values[1] > MIGO_POINTER_BUTTON_MAX) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  MigoPointerEvent event;
  std::memset(&event, 0, sizeof event);
  event.struct_size = static_cast<uint32_t>(sizeof event);
  event.abi_version = MIGO_ABI_VERSION_CURRENT;
  event.event_type = static_cast<MigoPointerEventType>(values[0]);
  event.button = static_cast<uint32_t>(values[1]);
  event.x = static_cast<float>(values[2]);
  event.y = static_cast<float>(values[3]);
  event.timestamp_ms = values[4];
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_send_pointer_event(g_bridge.session, &event));
}

/* postWheelEvent(deltaMode: number, deltaX: number, deltaY: number, timestampMs: number): number -- a scroll in the
 * DOM's units and sign (MIGO_WHEEL_DELTA_MODE_*), from the page's onAxisEvent. */
napi_value PostWheelEvent(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4] = {};
  double values[4] = {};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  for (size_t i = 0; i < 4; ++i) {
    if (napi_get_value_double(env, args[i], &values[i]) != napi_ok || !std::isfinite(values[i])) {
      return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    }
  }
  if (values[0] < 0 || values[0] > MIGO_WHEEL_DELTA_MODE_PAGE) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  MigoWheelEvent event;
  std::memset(&event, 0, sizeof event);
  event.struct_size = static_cast<uint32_t>(sizeof event);
  event.abi_version = MIGO_ABI_VERSION_CURRENT;
  event.delta_mode = static_cast<MigoWheelDeltaMode>(values[0]);
  event.delta_x = values[1];
  event.delta_y = values[2];
  event.timestamp_ms = values[3];
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_ERROR_INVALID_STATE);
  return result_of(env, migo_session_send_wheel_event(g_bridge.session, &event));
}

/* postMemoryWarning(level: number): number -- MIGO_MEMORY_WARNING_MODERATE, _LOW or _CRITICAL (5, 10, 15). A
 * warning with no session running reaches nobody. */
napi_value PostMemoryWarning(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> level = u32_arg(env, args[0], MIGO_MEMORY_WARNING_CRITICAL);
  if (!level) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session == nullptr) return result_of(env, MIGO_OK);
  return result_of(env, migo_session_post_memory_warning(g_bridge.session, static_cast<MigoMemoryWarningLevel>(*level)));
}

/* setBatteryStatus(levelPercent: number, flags: number): number */
napi_value SetBatteryStatus(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> level = u32_arg(env, args[0], 100);
  const std::optional<uint32_t> flags = u32_arg(env, args[1]);
  if (!level || !flags) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session != nullptr) {
    const MigoResult rc = migo_session_set_battery_status(g_bridge.session, *level, *flags);
    if (rc != MIGO_OK) return result_of(env, rc);
  }
  g_bridge.battery = std::make_pair(*level, *flags);
  return result_of(env, MIGO_OK);
}

/* reportNetwork(type: number, flags: number, signalDbm: number): number */
napi_value ReportNetwork(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> type = u32_arg(env, args[0]);
  const std::optional<uint32_t> flags = u32_arg(env, args[1]);
  const std::optional<double> signal = number_arg(env, args[2]);
  if (!type || !flags || !signal || *signal > 0 || *signal < INT32_MIN || std::floor(*signal) != *signal) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  MigoNetworkReport report;
  std::memset(&report, 0, sizeof report);
  report.struct_size = static_cast<uint32_t>(sizeof report);
  report.abi_version = MIGO_ABI_VERSION_CURRENT;
  report.type = *type;
  report.flags = *flags;
  report.signal_strength_dbm = static_cast<int32_t>(*signal);
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session != nullptr) {
    const MigoResult rc = migo_session_report_network(g_bridge.session, &report);
    if (rc != MIGO_OK) return result_of(env, rc);
  }
  g_bridge.network = report;
  return result_of(env, MIGO_OK);
}

/* setSystemSettings(flags: number): number */
napi_value SetSystemSettings(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const std::optional<uint32_t> flags = u32_arg(env, args[0]);
  if (!flags) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session != nullptr) {
    const MigoResult rc = migo_session_set_system_settings(g_bridge.session, *flags);
    if (rc != MIGO_OK) return result_of(env, rc);
  }
  g_bridge.system_settings = *flags;
  return result_of(env, MIGO_OK);
}

/* setAppAuthorizeSetting(values: number[]): number -- MIGO_AUTHORIZATION_* for album, bluetooth,
 * camera, location, microphone, notification, notificationAlert, notificationBadge,
 * notificationSound, phoneCalendar, locationReducedAccuracy, in that order. */
napi_value SetAppAuthorizeSetting(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  bool is_array = false;
  uint32_t length = 0;
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
      napi_is_array(env, args[0], &is_array) != napi_ok || !is_array ||
      napi_get_array_length(env, args[0], &length) != napi_ok || length != 11) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  uint8_t values[11] = {};
  for (uint32_t i = 0; i < length; ++i) {
    napi_value element = nullptr;
    if (napi_get_element(env, args[0], i, &element) != napi_ok) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    const std::optional<uint32_t> value = u32_arg(env, element, MIGO_AUTHORIZATION_DENIED);
    if (!value) return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
    values[i] = static_cast<uint8_t>(*value);
  }
  MigoAppAuthorizeSetting setting;
  std::memset(&setting, 0, sizeof setting);
  setting.struct_size = static_cast<uint32_t>(sizeof setting);
  setting.abi_version = MIGO_ABI_VERSION_CURRENT;
  setting.album = values[0];
  setting.bluetooth = values[1];
  setting.camera = values[2];
  setting.location = values[3];
  setting.microphone = values[4];
  setting.notification = values[5];
  setting.notification_alert = values[6];
  setting.notification_badge = values[7];
  setting.notification_sound = values[8];
  setting.phone_calendar = values[9];
  setting.location_reduced_accuracy = values[10];
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  if (g_bridge.session != nullptr) {
    const MigoResult rc = migo_session_set_app_authorize_setting(g_bridge.session, &setting);
    if (rc != MIGO_OK) return result_of(env, rc);
  }
  g_bridge.authorize = setting;
  return result_of(env, MIGO_OK);
}

} // namespace

void host_bridge_init(DispatchEnv dispatch_env) { g_bridge.dispatch_env = dispatch_env; }

void host_bridge_install(MigoHostCallbacks &callbacks) {
  if (g_bridge.call_handler != nullptr && g_bridge.services != 0) {
    callbacks.host_services = g_bridge.services;
    callbacks.on_host_service_call = on_host_service_call;
  }
  if (g_bridge.vibrate_handler != nullptr) callbacks.on_vibrate = on_vibrate;
  if (g_bridge.keep_screen_on_handler != nullptr) callbacks.on_keep_screen_on = on_keep_screen_on;
  if (g_bridge.game_log_handler != nullptr) callbacks.on_game_log = on_game_log;
  if (g_bridge.keyboard_show_handler != nullptr && g_bridge.keyboard_hide_handler != nullptr &&
      g_bridge.keyboard_update_handler != nullptr) {
    callbacks.on_show_keyboard = on_show_keyboard;
    callbacks.on_hide_keyboard = on_hide_keyboard;
    callbacks.on_update_keyboard = on_update_keyboard;
  }
}

MigoResult host_bridge_bind(MigoSession *session) {
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  g_bridge.session = session;
  if (session == nullptr) return MIGO_OK;
  /* A kept report the session refuses is reported and dropped: the next report replaces it. */
  MigoResult first = MIGO_OK;
  auto note = [&first](MigoResult rc, const char *what) {
    if (rc == MIGO_OK) return;
    BRIDGE_LOGE("the kept %{public}s report was refused: %{public}d", what, static_cast<int>(rc));
    if (first == MIGO_OK) first = rc;
  };
  if (g_bridge.battery) {
    note(migo_session_set_battery_status(session, g_bridge.battery->first, g_bridge.battery->second), "battery");
  }
  if (g_bridge.network) note(migo_session_report_network(session, &*g_bridge.network), "network");
  if (g_bridge.system_settings) {
    note(migo_session_set_system_settings(session, *g_bridge.system_settings), "system settings");
  }
  if (g_bridge.authorize) note(migo_session_set_app_authorize_setting(session, &*g_bridge.authorize), "authorization");
  return first;
}

MigoResult host_bridge_post_event(MigoHostService service, uint32_t event, const char *json, uint32_t length) {
  return with_session([&](MigoSession *session) {
    return migo_session_post_host_service_event(session, service, event, json, length);
  });
}

MigoResult host_bridge_post_recorder_frame(const MigoRecorderFrame &frame) {
  return with_session([&](MigoSession *session) { return migo_session_post_recorder_frame(session, &frame); });
}

void host_bridge_unbind() {
  const std::lock_guard<std::mutex> lock(g_bridge.mutex);
  g_bridge.session = nullptr;
}

napi_status host_bridge_define(napi_env env, napi_value exports) {
  const napi_property_descriptor functions[] = {
      {"setHostServices", nullptr, SetHostServices, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setDeviceHandlers", nullptr, SetDeviceHandlers, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setKeyboardHandlers", nullptr, SetKeyboardHandlers, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"sendKeyboardEvent", nullptr, SendKeyboardEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"completeHostServiceCall", nullptr, CompleteHostServiceCall, nullptr, nullptr, nullptr, napi_default,
       nullptr},
      {"updateHostServiceCall", nullptr, UpdateHostServiceCall, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postHostServiceEvent", nullptr, PostHostServiceEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setScopeState", nullptr, SetScopeState, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postSensorSample", nullptr, PostSensorSample, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postBleCharacteristicValue", nullptr, PostBleCharacteristicValue, nullptr, nullptr, nullptr, napi_default,
       nullptr},
      {"postCameraFrame", nullptr, PostCameraFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postMemoryWarning", nullptr, PostMemoryWarning, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postPointerEvent", nullptr, PostPointerEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"postWheelEvent", nullptr, PostWheelEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setBatteryStatus", nullptr, SetBatteryStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"reportNetwork", nullptr, ReportNetwork, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setSystemSettings", nullptr, SetSystemSettings, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"setAppAuthorizeSetting", nullptr, SetAppAuthorizeSetting, nullptr, nullptr, nullptr, napi_default,
       nullptr},
  };
  return napi_define_properties(env, exports, sizeof functions / sizeof functions[0], functions);
}

} // namespace migo_ohos
