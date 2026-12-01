/*
 * libmigohost.so: the OpenHarmony host's native module (cpp/napi_init.cpp and cpp/host_service_bridge.cpp, where
 * each function's contract is documented). Every function returning a number returns a MigoResult: 0 is MIGO_OK.
 */

/* The engine. */
export const start: (filesDir: string, cacheDir: string, contentId: string, scaleFactor: number,
  networkPolicyJson: string, launchOptionsJson: string) => number;
export const stop: () => number;
export const setForeground: (foreground: boolean) => number;
export const setExitHandler: (handler: () => void) => number;
export const setRestartHandler: (handler: () => void) => number;
export const setLogLevel: (level: string) => number;
export const setHostAppId: (appId: string) => number;

/* The Performance+ product. */
export const performancePlus: () => boolean;
export const registerContentScheme: () => number;
export const setProducer: (producerRoot: string, onConfig: (script: string) => void) => number;
export const attachProducerWeb: (webTag: string) => number;

/* The host-service channel (ets/migo/MigoHostServices.ets). A call id is a decimal string; a command's is "0". */
export const setHostServices: (services: number,
  handler: (callId: string, service: number, method: number, payload: string) => void) => number;
export const setDeviceHandlers: (vibrate: ((kind: number) => void) | null,
  keepScreenOn: ((on: boolean) => void) | null, gameLog: ((entry: string) => void) | null) => number;
export const setKeyboardHandlers: (
  show: ((flags: number, maxLength: number, confirmType: number, keyboardType: number, value: string) => void) | null,
  hide: (() => void) | null, update: ((value: string) => void) | null) => number;
export const sendKeyboardEvent: (type: number, value: string, heightCssPx: number) => number;
export const completeHostServiceCall: (callId: string, status: number, payload: string, message: string,
  errorCode: number | null) => number;
export const updateHostServiceCall: (callId: string, progress: string) => number;
export const postHostServiceEvent: (service: number, event: number, payload: string) => number;

/* The recorder (cpp/recorder.cpp): every event and frame goes to the session from the native side. */
export const recorderStart: (recordingId: number, durationMs: number, sampleRate: number, channels: number,
  bitRate: number, format: string, frameBytes: number, directory: string) => number;
export const recorderPause: (recordingId: number) => number;
export const recorderResume: (recordingId: number) => number;
export const recorderStop: (recordingId: number) => number;

/* The device reports (ets/migo/MigoDeviceReports.ets). */
export const setScopeState: (scope: number, state: number) => number;
export const postPointerEvent: (type: number, button: number, x: number, y: number, timestampMs: number) => number;
export const postWheelEvent: (deltaMode: number, deltaX: number, deltaY: number, timestampMs: number) => number;
export const postMemoryWarning: (level: number) => number;
export const postCameraFrame: (cameraId: number, width: number, height: number, rowStride: number,
  chromaOffset: number, pixels: ArrayBuffer, layout: number) => number;
export const postBleCharacteristicValue: (deviceId: string, serviceId: string, characteristicId: string,
  value: ArrayBuffer) => number;
export const postSensorSample: (kind: number, x: number, y: number, z: number, compassAccuracy: number) => number;
export const setBatteryStatus: (levelPercent: number, flags: number) => number;
export const reportNetwork: (type: number, flags: number, signalDbm: number) => number;
export const setSystemSettings: (flags: number) => number;
export const setAppAuthorizeSetting: (values: number[]) => number;
