/*
 * The page owns an XComponent and stages the bundled content.
 *
 * `libraryname` is what makes ArkUI load libmigohost.so and hand its native
 * module the XComponent instance; the native side then registers the surface
 * callbacks. Without it the component renders an empty surface and the native
 * code never learns a window exists -- which looks exactly like a rendering bug
 * rather than a wiring one.
 *
 * Content ships inside the HAP as rawfiles, `content/<name>/...`, and the one
 * this launch runs is copied into the app's files directory before the engine
 * starts. It cannot be pushed there from outside: the sandbox path is visible
 * only to this process, and neither hdc's shell nor its file transfer can write
 * it, even for a debug HAP. Shipping it in the package is also what a real
 * application does. The default is the touch probe; a launch names another with
 * `aa start ... --ps content <name>` (EntryAbility), which is how a test lane
 * runs any bundle it built into the HAP (scripts/build-ohos-host.sh --content).
 *
 * The host's settings for that content -- the network it grants, what the game
 * is launched with -- are rawfiles too, but under `settings/<name>/`, beside
 * the content rather than inside it: they are the host's to give, never
 * something the content's own files could claim.
 *
 * In the Performance+ product (migohost.performancePlus()) the game's
 * JavaScript runs in ArkWeb, not in the engine: the page also stages the
 * producer (rawfile `pplus/`) and, once the engine's frame endpoint is up,
 * shows it in a Web component beneath the game's surface, with the
 * configuration the native host wrote injected at document start. The Web
 * component draws nothing anyone sees -- the engine renders what the producer
 * sends, on the XComponent above it -- but it stays laid out at full size, so
 * its JavaScript is never throttled as a hidden page's would be.
 */

import migohost from 'libmigohost.so';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { display } from '@kit.ArkUI';
import { resourceManager } from '@kit.LocalizationKit';
import { util } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { MigoHostKit } from '../migo/MigoHostKit';
import { MigoVideoOverlay } from '../migo/MigoVideos';
import { MigoCameraOverlay } from '../migo/MigoCameras';
import { migoMouse } from '../migo/MigoDesktopInput';

const DEFAULT_CONTENT: string = 'touchprobe';
/* The Performance+ producer's Web component: the tag the native content origin is attached by, the engine's page
 * (under the reserved prefix, so content cannot provide it) and the one origin it may navigate within. */
const PRODUCER_WEB_TAG: string = 'migo-producer';
const CONTENT_ORIGIN: string = 'migo-content://content';
const PRODUCER_PAGE: string = `${CONTENT_ORIGIN}/__migo/producer-page.html`;
/* The name the producer reports under (platforms/apple/WebContent/PerformancePlus/src/host-channel.mjs). */
const PRODUCER_REPORT_CHANNEL: string = 'migoPerformancePlus';
const LOG_DOMAIN: number = 0xF000;
// A content id is a path segment here and the engine's game id: nothing that could leave its directory.
const CONTENT_ID_PATTERN: RegExp = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

/* The content this launch runs: what the launch asked for, if it is a content id the HAP carries. */
function chosenContent(rm: resourceManager.ResourceManager): string {
  const requested: string = AppStorage.get<string>('migoContent') ?? '';
  if (requested === '') {
    return DEFAULT_CONTENT;
  }
  if (!CONTENT_ID_PATTERN.test(requested) || !rm.isRawDir(`content/${requested}`)) {
    console.error(`[migo] no bundled content named ${requested}; running ${DEFAULT_CONTENT}`);
    return DEFAULT_CONTENT;
  }
  return requested;
}

/* Copy rawfile directory `from` into `to`, recursively. */
function copyRawDir(rm: resourceManager.ResourceManager, from: string, to: string): number {
  fileIo.mkdirSync(to, true);
  let copied: number = 0;
  for (const name of rm.getRawFileListSync(from)) {
    const source: string = `${from}/${name}`;
    const target: string = `${to}/${name}`;
    if (rm.isRawDir(source)) {
      copied += copyRawDir(rm, source, target);
      continue;
    }
    const bytes: Uint8Array = rm.getRawFileContentSync(source);
    const file = fileIo.openSync(target, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE
      | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(file.fd, bytes.buffer);
    fileIo.closeSync(file);
    copied++;
  }
  return copied;
}

/* A host setting for content `id` (`settings/<id>/<name>.json`), or '' for none. */
function hostSetting(rm: resourceManager.ResourceManager, id: string, name: string): string {
  const path: string = `settings/${id}/${name}.json`;
  try {
    const bytes: Uint8Array = rm.getRawFileContentSync(path);
    return util.TextDecoder.create('utf-8').decodeToString(bytes);
  } catch (_e) {
    return '';
  }
}

/* What the producer reports: its own warnings and its lifecycle (ready, failed, generation-lost), one JSON object a
 * call. Content's console does not come this way -- the producer hands it to the engine, which writes it to hilog in
 * order with the rest of what content does. */
class ProducerReports {
  postMessage(message: string): void {
    hilog.info(LOG_DOMAIN, 'migo-producer', '%{public}s', message);
  }
}

@Entry
@Component
struct Index {
  @State status: string = 'starting';
  /* The script that configures the producer; empty until the engine's frame endpoint is up, and the Web component
   * exists only once it is not, so the page is never loaded without it. */
  @State producerScript: string = '';
  private producerController: webview.WebviewController = new webview.WebviewController(PRODUCER_WEB_TAG);
  private producerReports: ProducerReports = new ProducerReports();

  /* Layout the engine expects: <filesDir>/migo/games/<id>/code/<entry>. Whatever an earlier launch staged
   * there is removed first, so a file the content no longer has cannot be read. */
  private stageContent(rm: resourceManager.ResourceManager, filesDir: string, id: string): void {
    const codeDir: string = `${filesDir}/migo/games/${id}/code`;
    if (fileIo.accessSync(codeDir)) {
      fileIo.rmdirSync(codeDir);
    }
    const copied: number = copyRawDir(rm, `content/${id}`, codeDir);
    console.info(`[migo] staged ${copied} content files for ${id}`);
  }

  /* The Performance+ producer, staged as content is: whatever an earlier launch staged is removed first. */
  private stageProducer(rm: resourceManager.ResourceManager, filesDir: string): string {
    const root: string = `${filesDir}/migo/pplus`;
    if (fileIo.accessSync(root)) {
      fileIo.rmdirSync(root);
    }
    const copied: number = copyRawDir(rm, 'pplus', root);
    console.info(`[migo] staged ${copied} producer files`);
    return root;
  }

  onPageShow(): void {
    MigoHostKit.foreground();
  }

  build() {
    Stack() {
      // Keyed by its configuration: each one is a producer of its own, so a restart's page is a new Web component
      // rather than the last one reused, even when the two configurations arrive in one frame.
      ForEach(this.producerScript.length > 0 ? [this.producerScript] : [], (script: string) => {
        Web({ src: PRODUCER_PAGE, controller: this.producerController })
          // Every document of this component: ArkWeb matches a rule naming the content origin against no document of a
          // custom scheme (measured: the producer reported no configuration), and this component can only ever hold
          // the content origin's documents -- onLoadIntercept below refuses every other navigation, and content runs
          // in the producer's Worker, which has no document to navigate.
          .javaScriptOnDocumentStart([{ script: script, scriptRules: ['*'] }])
          .javaScriptProxy({
            object: this.producerReports,
            name: PRODUCER_REPORT_CHANNEL,
            methodList: ['postMessage'],
            controller: this.producerController
          })
          .onControllerAttached(() => {
            // Before the first load, which is what the origin has to answer.
            const rc: number = migohost.attachProducerWeb(PRODUCER_WEB_TAG);
            if (rc !== 0) {
              console.error(`[migo] producer origin refused: ${rc}`);
            }
          })
          .onLoadIntercept((event) => {
            // The producer's page stays on the content origin: anywhere else would be handed the session's
            // identity and its endpoint by the injected configuration.
            const url: string = event.data.getRequestUrl();
            const contained: boolean = url.startsWith(`${CONTENT_ORIGIN}/`);
            if (!contained) {
              console.error('[migo] the producer page tried to leave the content origin');
            }
            return !contained;
          })
          .onRenderExited((event) => {
            hilog.error(LOG_DOMAIN, 'migo-producer', 'ArkWeb render process exited: %{public}d',
              event.renderExitReason);
          })
          .fileAccess(false)
          .domStorageAccess(false)
          .width('100%')
          .height('100%')
      }, (script: string) => script)

      XComponent({
        id: 'migo_surface',
        type: XComponentType.SURFACE,
        libraryname: 'migohost'
      })
        .onLoad(() => {
          // Started here rather than in aboutToAppear: onLoad fires once the
          // native module is loaded and bound to this component, so the native
          // side is guaranteed to exist before it is called into.
          try {
            const ctx = getContext(this) as common.UIAbilityContext;
            const rm: resourceManager.ResourceManager = ctx.resourceManager;
            const filesDir: string = ctx.filesDir;
            const cacheDir: string = ctx.cacheDir;
            const scaleFactor: number = display.getDefaultDisplaySync().densityPixels;
            const id: string = chosenContent(rm);
            this.stageContent(rm, filesDir, id);
            // The system's services for content (clipboard, prompts, the screen, permissions, settings, vibration,
            // the device reports), before the engine starts: a session declares the services installed then.
            // This host app answers none of the app's own (adverts, payment, sign-in, ...): it passes no provider.
            MigoHostKit.install(ctx, this.getUIContext(), null);
            // Content that exits closes the game, as a host does: the Ability goes, and its teardown stops the
            // engine (onDestroy below).
            migohost.setExitHandler(() => {
              ctx.terminateSelf();
            });
            // Who the host is (getAppBaseInfo().host.appId): its bundle name.
            if (migohost.setHostAppId(ctx.applicationInfo.name) !== 0) {
              console.error(`[migo] host app id refused: ${ctx.applicationInfo.name}`);
            }
            if (migohost.performancePlus()) {
              const producerRoot: string = this.stageProducer(rm, filesDir);
              const produced: number = migohost.setProducer(producerRoot, (script: string) => {
                // A new configuration is a new producer: a controller of its own for the Web component made for it.
                this.producerController = new webview.WebviewController(PRODUCER_WEB_TAG);
                this.producerScript = script;
              });
              // Content asked to start again (restartMiniProgram): the page goes now, with the session it served;
              // the host starts the next session and hands its configuration to the handler above.
              migohost.setRestartHandler(() => {
                this.producerScript = '';
              });
              if (produced !== 0) {
                console.error(`[migo] producer refused: ${produced}`);
              }
            }
            const logLevel: string = AppStorage.get<string>('migoLog') ?? '';
            if (logLevel.length > 0 && migohost.setLogLevel(logLevel) !== 0) {
              console.error(`[migo] log level refused: ${logLevel}`);
            }
            const rc: number = migohost.start(filesDir, cacheDir, id, scaleFactor,
              hostSetting(rm, id, 'network-policy'), hostSetting(rm, id, 'launch-options'));
            this.status = rc === 0 ? `engine started (${id})` : `start failed: ${rc}`;
            console.info(`[migo] start -> ${rc}`);
          } catch (_e) {
            this.status = 'content staging failed';
            console.error('[migo] content staging failed');
          }
        })
        .onDestroy(() => {
          // Stop is release-aware: -12 means the native release observer is
          // still pending and its callback will finish teardown asynchronously.
          const rc: number = migohost.stop();
          if (rc !== 0 && rc !== -12) {
            console.error(`[migo] stop failed: ${rc}`);
          }
        })
        .width('100%')
        .height('100%')
        // A physical keyboard's keys go to the focused component: the game's surface takes them.
        .focusable(true)
        .defaultFocus(true)

      // The host's own views over the game: createVideo's players.
      MigoVideoOverlay()
      MigoCameraOverlay()

      Text(this.status)
        .fontSize(14)
        .fontColor(Color.White)
        .backgroundColor('#80000000')
        .padding(6)
        .position({ x: 8, y: 8 })
    }
    .width('100%')
    .height('100%')
    // The mouse over the whole page: the game's surface fills it, at its origin, so the page's vp are the surface's,
    // and the host's views over the game let it through (HitTestMode.Transparent). The wheel goes only to the topmost
    // component under the pointer, so the views over the game forward it (MigoVideoOverlay, MigoCameraOverlay).
    .onMouse((event: MouseEvent) => {
      migoMouse(event);
    })
  }
}
