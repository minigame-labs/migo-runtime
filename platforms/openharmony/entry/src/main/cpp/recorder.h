/*
 * getRecorderManager's microphone (MIGO_HOST_SERVICE_RECORDER), native: the system's audio capturer (OHAudio) for the
 * samples and its audio codec (AVCodec) for AAC, because an app's ArkTS has neither a raw encoder nor a way to hand
 * content a recording's frames while it records. ArkTS forwards the service's commands (MigoBuiltInHostServices);
 * every event and frame goes straight to the session from the threads that make them.
 */
#ifndef MIGO_OHOS_RECORDER_H_
#define MIGO_OHOS_RECORDER_H_

#include <napi/native_api.h>

namespace migo_ohos {

/* recorderStart(recordingId, durationMs, sampleRate, channels, bitRate, format ('pcm' | 'wav' | 'aac' | 'mp3'),
 * frameBytes, directory): number; recorderPause/recorderResume/recorderStop(recordingId): number. */
napi_status recorder_define(napi_env env, napi_value exports);

/* The session is going: a recording under way stops, with no event. */
void recorder_abandon();

} // namespace migo_ohos

#endif // MIGO_OHOS_RECORDER_H_
