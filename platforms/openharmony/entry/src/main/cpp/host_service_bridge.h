/*
 * The host-service channel and the device reports, between the C ABI and
 * ArkTS (ets/migo/MigoHostServices.ets).
 *
 * What answers content's requests on OpenHarmony is ArkTS: the system's
 * pasteboard, its prompts, its window, its sensors and permissions are ArkTS
 * APIs (several have no NDK counterpart at all). So the native side carries
 * calls to ArkTS and answers back, and nothing else: a call arrives in a
 * dispatched task on the ArkTS thread and is handed to the handler
 * setHostServices installed; ArkTS answers it, from that thread, through
 * completeHostServiceCall. The reports ArkTS makes (battery, network, scope
 * states, sensor samples) go to the session it was told about; one made while
 * no session runs is kept and given to the next.
 */
#ifndef MIGO_OHOS_HOST_SERVICE_BRIDGE_H_
#define MIGO_OHOS_HOST_SERVICE_BRIDGE_H_

#include <napi/native_api.h>

#include <migo/migo.h>

namespace migo_ohos {

/* The env of the dispatched task running now, or null outside one. */
using DispatchEnv = napi_env (*)();

/* Once, at module init: where the bridge reads the env its callbacks run in. */
void host_bridge_init(DispatchEnv dispatch_env);

/* Fill the channel's part of a session's callbacks: host_services and
 * on_host_service_call when ArkTS declared services, and the device callbacks
 * (vibration, keeping the screen on, the game log, the soft keyboard) when
 * ArkTS installed their handlers. The callbacks ignore user_data. */
void host_bridge_install(MigoHostCallbacks &callbacks);

/* The session reports and answers go to, from creation until just before it is
 * destroyed; the kept reports are given to it here. */
MigoResult host_bridge_bind(MigoSession *session);
/* Before migo_session_destroy: waits out an answer on its way in, and every
 * later one is dropped (its content is gone with the session). */
void host_bridge_unbind();

/* For the host's native services (the recorder): post one of a service's events
 * or a recorder frame to the bound session, from any thread. MIGO_OK with no
 * session -- there is no content to tell. */
MigoResult host_bridge_post_event(MigoHostService service, uint32_t event, const char *json, uint32_t length);
MigoResult host_bridge_post_recorder_frame(const MigoRecorderFrame &frame);

/* The N-API functions: setHostServices, setDeviceHandlers, setKeyboardHandlers, sendKeyboardEvent,
 * completeHostServiceCall, updateHostServiceCall, postHostServiceEvent,
 * setScopeState, postSensorSample, postBleCharacteristicValue, setBatteryStatus, reportNetwork,
 * setAppAuthorizeSetting. */
napi_status host_bridge_define(napi_env env, napi_value exports);

} // namespace migo_ohos

#endif // MIGO_OHOS_HOST_SERVICE_BRIDGE_H_
