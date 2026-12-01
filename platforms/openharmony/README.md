# OpenHarmony host

An ordinary DevEco project that consumes migo's C SDK: it sees only the public
headers in `include/migo/` and links `libmigo_capi.a` into its own
`libmigohost.so`. That is the same relationship the Android NativeActivity host
has with the Android C SDK, and keeping it that way is what makes this a test of
the SDK rather than an extension of it.

The surface is an ArkUI `XComponent`. Its `OnSurfaceCreated` callback hands over
an `OHNativeWindow*`, which is exactly what
`MigoOpenHarmonyNativeWindowDescriptor` carries — no translation, only ownership
discipline: the host keeps its reference, the engine takes its own, and the host
must not destroy the window until the release observer reports `RELEASED`.

## Build and run

From a release: unpack `migo-<version>-capi-ohos-<arch>.tar.gz`, copy its
`lib/libmigo_capi.a` to `entry/src/main/cpp/libs/<OHOS_ARCH>/` (`arm64-v8a` for
devices, `x86_64` for the emulator) and its `include/migo/` to
`entry/src/main/cpp/migo-include/migo/`, then open the project in DevEco Studio
and build the HAP.

From the source tree:

```sh
bash scripts/build-ohos-host.sh --arch x86_64   # stage the SDK, build the HAP
bash scripts/run-ohos-host.sh --shot /tmp/s.jpeg # install, launch, screenshot
```

`x86_64` is the emulator's architecture. `--arch aarch64` builds for real
hardware; `entry/build-profile.json5` filters ABIs, so building for an
architecture whose archive has not been staged fails the CMake existence check
with a clear message rather than linking something stale.

### When building from WSL2 with DevEco on Windows

The engine is built in WSL and DevEco, hvigor, hdc and the emulator all live on
Windows. Two constraints follow, and both were found by hitting them:

- **hvigor rejects a UNC project path** outright (`Invalid project path`), so
  the project cannot be built in place on `\\wsl.localhost`.
  `build-ohos-host.sh` copies it to `C:\migo-ohos-host` (override with
  `MIGO_OHOS_WIN_DIR`) and builds there.
- **`cmd.exe` refuses a UNC working directory**, prints a warning and falls back
  to `C:\Windows`. Combined with a strict error mode that reads as a compile
  failure when nothing has been compiled yet, so every `cmd` invocation runs
  from a local directory.

`hdc`, not `adb`. They are different protocols with different daemons, so
`adb devices` showing nothing here is the expected result — and an Android phone
attached at the same time appears in `adb` and not in `hdc`.

## Host services

What content asks of the host (`include/migo/host_services.h`) is answered in
ArkTS, under `entry/src/main/ets/migo/`: the system's pasteboard, prompts,
window, permissions and settings are ArkTS APIs, several with no NDK
counterpart. `cpp/host_service_bridge.cpp` only carries calls across: a call
arrives in a dispatched task on the ArkTS thread and is handed to
`MigoHostServices`, which gives it to the provider that answers its service and
completes it through `MigoHostServiceReply`, exactly once.

- `MigoHostKit.install(context, uiContext, app)` -- once, before `start`. `app`
  is the application's own `MigoHostServiceProvider` for what only it can do
  (adverts, payment, sign-in, sharing, its mini programs, package updates);
  it takes precedence, and `MigoBuiltInHostServices` answers what the system
  offers: the clipboard, toasts, loading indicators, modals and action sheets,
  the screen (brightness, orientation, screenshots, recording, privacy mode),
  content's `authorize()` (the scope's system permissions, asked of the player)
  and the settings pages, the motion sensors (accelerometer, gyroscope, device
  motion and compass, in the C ABI's units and axes, device motion's W3C angles
  turned with the display), the location, and images and media through the
  system's own pickers (gallery, camera, documents), its save confirmation for
  the gallery (no permission: the player decides each time), re-encoding for
  compressImage and a full-screen viewer for the previews -- a picked file is
  copied before it is handed over, never the player's original; and
  createVideo's players, the system's media player (AVPlayer) on a surface of
  its own in `MigoVideoOverlay`, which the page lays over the game, with the
  host's own controls; and Bluetooth, as a central (the adapter, scanning,
  pairing, iBeacons, BLE GATT) and as a peripheral (GATT servers and
  advertising), failing in the common platform's codes; and
  getRecorderManager's microphone, native (`cpp/recorder.cpp`: the system's
  audio capturer, and its audio codec for AAC -- ADTS framed, so content's
  frames are each a playable packet -- or MP3; PCM and WAV raw), the
  duration kept in real time; and createCamera, the system's camera
  previewing in `MigoCameraOverlay` (covering its view), with photos,
  zoom, video through the system's recorder (its cover the first frame)
  and content's frames from a second preview stream, YUV turned into
  RGBA natively. A service no provider
  answers is not declared, and content's API for it fails as on a platform
  without it.
- A physical keyboard, a mouse and its wheel (a tablet's, a 2-in-1's): keys
  from the surface's native key callback (the surface takes focus), as the
  DOM's code and key (`cpp/key_mapping.cpp`; a printable key's character is
  the US layout's, as the native event carries none); the mouse from the
  page's `onMouse` and the wheel from the views over the game
  (`MigoDesktopInput`): the native mouse callback hears only the left button
  and the native axis callback nothing. The system's memory warnings
  (`MigoHostKit`, the application's environment callback) reach content as
  onMemoryWarning, at the common platform's levels.
- The soft keyboard (`MigoKeyboard`): a text field along the bottom, above the
  system keyboard (a non-modal custom dialog, so the game keeps its touches),
  with content's confirm key, number pad, length and hold; the system
  keyboard's height is reported in CSS pixels, and the field closing -- confirm,
  back, losing focus, the keyboard put away, `hideKeyboard` -- completes it.
- The device callbacks (vibration, keeping the screen on, the game log) and the
  reports the engine reads without asking -- battery, network, the Bluetooth,
  location and Wi-Fi switches, the app's authorisations -- run for the app's
  life (`MigoDeviceReports`); the bridge keeps the last report of each and gives
  it to every session.
- The numbers are `MigoHostServiceNumbers.ets`, generated from
  `contracts/runtime/host-services.json` by `scripts/gen-ohos-host-services.py`
  under the C header's names; `scripts/test-host-services-contract.sh` checks
  it.
- The native module is typed (`cpp/types/libmigohost`, linked by `ohpm install`
  before hvigor), so ArkTS checks every call into it.

Reading the pasteboard needs `ohos.permission.READ_PASTEBOARD`, which the
system grants only by ACL: without it the system hands the app an empty
pasteboard, and `getClipboardData` fails as permission denied rather than
answer "" for text that is there. The emulator's microphone hands over one
buffer and then fails every read, so a recording there holds a few
milliseconds; its camera previews but takes no second stream, no photo and no
video (migo-conformance's emulator ledger), so those are owed a device run. Bluetooth is measured only where the emulator has none: its
calls fail as unavailable, with the codes content expects.

## The Performance+ product

`--product external-frames` builds the other product: the engine has no
JavaScript of its own, and content's JavaScript runs in ArkWeb's renderer --
which a phone gives the JIT an app's own engine is not given -- inside the
Performance+ producer (`platforms/apple/WebContent/PerformancePlus/src`, the same
producer iOS runs, staged into rawfile `pplus/`). The engine renders what the
producer sends, on the same `XComponent`.

```sh
bash scripts/build-ohos-host.sh --arch x86_64 --product external-frames
bash scripts/run-ohos-host.sh --shot /tmp/s.jpeg
```

What the host adds, all compiled only in this product (`MIGO_OHOS_PERFORMANCE_PLUS`):

- a 128-bit launch nonce for the session, from `getrandom`, which every packet
  the producer sends must carry;
- the engine's frame endpoint (`ws://127.0.0.1:<port>/`), started once content
  is loaded on an attached surface;
- the content origin, `migo-content://content/`, an ArkWeb scheme handler
  (`performance_plus_origin.cpp`): the game's files contained in its package
  and its scripts as the engine evaluates them, the producer under the reserved
  `/__migo/`, and the endpoints a Worker reaches the engine through when the
  socket is not the way -- synchronous calls, frames and service messages too
  large for it, parked answers. Same paths, answers and bounds as iOS's; the
  pure decisions are `content_origin_rules.cpp`, tested on the gates' own host.
  Every answer carries `Cross-Origin-Opener-Policy: same-origin`,
  `Cross-Origin-Embedder-Policy: require-corp` and
  `Cross-Origin-Resource-Policy: same-origin`, and ArkWeb honours them on the
  custom scheme: the page and its Worker are cross-origin isolated, so content
  has `SharedArrayBuffer` -- as the embedded product's V8 gives it -- and a
  `performance.now()` that ticks every 5 us (measured on the emulator: 1482
  distinct values in 10 ms, against 78 without them). WebKit does not isolate a
  custom scheme, so iOS's Performance+ has neither;
- the page: a `Web` component beneath the game's surface, made only once the
  endpoint is up, with the configuration injected at document start and every
  navigation off the content origin refused; the producer reports on
  `migoPerformancePlus` into hilog (tag `migo-producer`). Content's console
  reaches `migo-console` through the engine, as in the other product.

Stopping closes the content origin first: no request enters the library for a
session that is being destroyed, and when one is still inside, the destroy is
made from the thread whose call returns last rather than by blocking the UI.

Not yet carried, and said in hilog rather than left to look like a frozen game:
a surface recreated under a running producer (its packets carry the generation
they were configured with), and an ArkWeb renderer that exits (iOS rebuilds the
producer after a WebContent termination; this host logs it).

`scripts/test-ohos-host-contract.sh` holds the values the host shares with the
producer, the engine and iOS -- the report channel, the endpoints, the socket
ceiling and frame bound, the window and device answers -- and the lifecycle
rules above.

## Content

The HAP ships content as rawfiles, `entry/src/main/resources/rawfile/content/<name>/`,
and copies the one a launch runs into the app's files directory before the engine
starts. It cannot be pushed there from outside: the sandbox path is visible only
to this process, and neither `hdc shell` nor `hdc file send` can write it, even
for a debug HAP and with `-b`. Shipping it inside the package is also what a real
application does.

The default content is the **touch probe** (`content/touchprobe/`): the whole
screen is one colour, and it changes only when input arrives — red before any
touch, green while a finger is down, blue once every finger has lifted. Nothing
else in it changes over time, so any pixel difference between two frames is
attributable to input having crossed the C ABI, the engine, and reached JS.

Any other content is built in with `scripts/build-ohos-host.sh --content DIR`
(DIR holds `content/<name>/...`) and chosen at launch:

```sh
hdc shell aa start -a EntryAbility -b com.migo.ohoshost --ps content <name>
```

A name the HAP does not carry runs the touch probe, and says so on the console.
The host's settings for a content — the network it grants and what it is launched
with — go in `settings/<name>/network-policy.json` and `launch-options.json`,
beside the content rather than inside it: they are the host's to give.

Content's console reaches hilog, one line per line written, under the tag
`migo-console` and readable in a release build:

```sh
hdc shell hilog -x | grep migo-console
```

That is the only window a native host has into content-side behaviour, and the
one a test lane reads its verdicts from (migo-conformance `run-ohos-capi.sh`).
hilog throttles a chatty process; for a lane turn that off first with
`hdc shell hilog -Q pidoff` and `hdc shell hilog -Q domainoff`.

The engine's own diagnostics (the C ABI's `MIGO_CAPI_LOG`) are a launch
parameter away, `--ps log <trace|debug|info|warn|error>`: the host sets the
variable before it creates the engine, as the Android C host does from its
`log-level` file.

## Verified

On an API 20 emulator (Mate 70 Pro profile, 1316×2598):

- surface attach (generation 1), content load, `content is ready`
- rendering — the probe's red fills the display
- a full touch lifecycle: red before the tap, blue after the finger lifts,
  confirmed by sampling the rendered pixel rather than by reading a log

The Performance+ product, on the same emulator: the producer loads through the
content origin (`engine-ready`, then `ready`), the probe's red comes from
content running in ArkWeb, and a tap turns it green while held and blue once
lifted, with content's `[touchprobe]` lines in `migo-console`.

Not verified: `aarch64` on real hardware, and multi-finger input — `hdc` cannot
synthesise a second pointer, the same limitation `adb` has on Android. Nothing
about the Performance+ product's speed: the emulator is x86_64 with a JIT
everywhere, and whether ArkWeb's renderer gets one on a HarmonyOS NEXT phone is
the question this product exists to answer there.
