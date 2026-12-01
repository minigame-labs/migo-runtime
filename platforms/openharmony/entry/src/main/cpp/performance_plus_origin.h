/*
 * The Performance+ content origin on OpenHarmony: the custom scheme ArkWeb loads the producer and the game from, and
 * the endpoints the producer reaches the engine through when the frame socket is not the way.
 *
 * On this route content's JavaScript runs in ArkWeb's renderer, which has the JIT an app's own engine is not given on
 * a phone, and the engine renders what the producer sends (docs/harmonyos-performance-plus-plan.md). The page and its
 * Worker are served from `migo-content://content/`:
 *
 *   GET  /<path>                 the game's files, contained in the package the engine mounted; its scripts as the
 *                                engine evaluates them (migo_session_read_content_module); `Range` honoured
 *   GET  /__migo/<path>          the producer, from the engine root the host staged; never the game's files
 *   POST /__migo/sync            a synchronous call; 200 with the engine's answer, whatever its verdict
 *   POST /__migo/frame           a frame too large for the socket; 204, the verdict comes back on the socket
 *   POST /__migo/service         a service message too large for the socket
 *   GET  /__migo/reply/<g>/<id>  an answer too large for the socket, parked by the engine
 *
 * The same origin, answers and bounds as iOS's (platforms/apple/Sources/MigoApplePerformancePlus/
 * MigoPerformancePlusOrigin.swift and MigoAppleWebKit/MigoWebKitContentOrigin.swift); the decisions that are pure
 * functions are content_origin_rules.h, run on the gates' own host.
 */
#ifndef MIGO_OHOS_PERFORMANCE_PLUS_ORIGIN_H_
#define MIGO_OHOS_PERFORMANCE_PLUS_ORIGIN_H_

#include <functional>
#include <string>
#include <string_view>

#include "content_origin_rules.h"

struct MigoSession;

namespace migo_pplus {

/* Where the producer reaches the engine: the origin answers these paths, and the host hands the same ones to the
 * producer as URLs (`migo-content://content/__migo/sync`, ...; the reply prefix without its slash, as the producer
 * appends `/<generation>/<id>`). */
inline constexpr std::string_view kSyncPath = "/__migo/sync";
inline constexpr std::string_view kFramePath = "/__migo/frame";
inline constexpr std::string_view kServicePath = "/__migo/service";
inline constexpr std::string_view kReplyPrefix = "/__migo/reply/";
/* Under the reserved prefix, which content cannot serve or shadow. */
static_assert(kSyncPath.substr(0, migo_origin::kEngineAssetPrefix.size()) == migo_origin::kEngineAssetPrefix);
static_assert(kFramePath.substr(0, migo_origin::kEngineAssetPrefix.size()) == migo_origin::kEngineAssetPrefix);
static_assert(kServicePath.substr(0, migo_origin::kEngineAssetPrefix.size()) == migo_origin::kEngineAssetPrefix);
static_assert(kReplyPrefix.substr(0, migo_origin::kEngineAssetPrefix.size()) == migo_origin::kEngineAssetPrefix);

/* Register `migo-content` with ArkWeb as a standard, secure, CORS- and fetch-enabled scheme whose scripts may be code
 * cached. ArkWeb reads scheme registrations once, when its engine initialises: this must run before any Web
 * component exists, or the scheme is an unknown one and the page never loads. Idempotent. */
bool RegisterContentScheme();

class Origin;

/* The process's one origin. It lives as long as the process: ArkWeb calls back with it as user data for as long as any
 * request of the Web component is alive, which can outlast the session it answered for, so it is never destroyed --
 * only closed to its session (CloseSession), after which every request is answered 503. */
Origin *TheOrigin();

/* Answer for `session`, whose content is loaded, serving the package the engine mounted and the producer staged at
 * `engine_root`. */
void UseSession(Origin *origin, MigoSession *session, const std::string &engine_root);

/* Stop answering for the session. From now on no request enters the library for it; every one is answered 503.
 *
 * True when no request is inside the library for it, so the session may be destroyed now. Otherwise false, and
 * `on_idle` is called once, on the thread whose call was the last to return, when the last one has: destroy the
 * session then. Never waits -- a call can be blocked for as long as the producer said it would wait, which is
 * seconds -- and one blocked in a session that is being destroyed is woken by the destroy. */
bool CloseSession(Origin *origin, std::function<void()> on_idle);

/* Answer `migo-content` requests from the Web component tagged `web_tag` (its controller attached). */
bool AttachOrigin(Origin *origin, const std::string &web_tag);

}  // namespace migo_pplus

#endif  // MIGO_OHOS_PERFORMANCE_PLUS_ORIGIN_H_
