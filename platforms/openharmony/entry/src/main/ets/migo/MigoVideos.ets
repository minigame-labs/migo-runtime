/*
 * createVideo's players (MIGO_HOST_SERVICE_VIDEO): the system's media player (AVPlayer) drawing into a surface of its
 * own, each where content put it -- x, y, width x height in content's coordinates, which are the page's vp (the
 * engine's CSS pixels are vp: the host starts it with the display's density as its scale) -- in MigoVideoOverlay,
 * which the page lays over the game. The AVPlayer, not ArkUI's Video component: that one reports positions in whole
 * seconds, loses a seek of less than one, and answers no seek once the clip has ended (measured on the API 20
 * emulator), and content's calls are answered by what the player did, to the millisecond.
 *
 * A call is answered once what it asked has happened -- PLAY when the player plays, PAUSE when it has paused, STOP
 * once it is paused back at the start, SEEK when the seek is done, the full-screen calls once the player fills the
 * page or is back -- and one asked before the source is open is done once it is. A player that cannot play its
 * source says so once (ERROR) and fails what is still waiting, as is every call of a player destroyed.
 *
 * The controls are the host's own, over the picture: a play button in the middle (showCenterPlayBtn) until it first
 * plays, and with `controls` a bar of play/pause, the position and length, a progress bar to seek with
 * (enableProgressGesture) and full screen.
 *
 * Not here yet: underGameView (the game's surface is opaque: a player under it would never be seen, so it is shown
 * over), and a full-screen direction other than the window's.
 */

import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { media } from '@kit.MediaKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { migoAxis } from './MigoDesktopInput';

import { MigoHostServiceReply, MigoHostServiceRequest, postHostServiceEvent } from './MigoHostServices';
import {
  MIGO_HOST_SERVICE_VIDEO, MIGO_VIDEO_CREATE, MIGO_VIDEO_DESTROY, MIGO_VIDEO_EVENT_ENDED, MIGO_VIDEO_EVENT_ERROR,
  MIGO_VIDEO_EVENT_PAUSE, MIGO_VIDEO_EVENT_PLAY, MIGO_VIDEO_EVENT_PROGRESS, MIGO_VIDEO_EVENT_TIME_UPDATE,
  MIGO_VIDEO_EVENT_WAITING, MIGO_VIDEO_EXIT_FULL_SCREEN, MIGO_VIDEO_PAUSE, MIGO_VIDEO_PLAY,
  MIGO_VIDEO_REQUEST_FULL_SCREEN, MIGO_VIDEO_SEEK, MIGO_VIDEO_SET, MIGO_VIDEO_STOP
} from './MigoHostServiceNumbers';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const DESTROYED: string = 'video destroyed';

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  return error.message !== undefined && error.message.length > 0 ? error.message : String(e);
}

/* The system's playback speed nearest content's rate. */
function speedOf(rate: number): media.PlaybackSpeed {
  const steps: number[] = [0.5, 0.75, 1, 1.25, 1.75, 2];
  const speeds: media.PlaybackSpeed[] = [media.PlaybackSpeed.SPEED_FORWARD_0_50_X,
    media.PlaybackSpeed.SPEED_FORWARD_0_75_X, media.PlaybackSpeed.SPEED_FORWARD_1_00_X,
    media.PlaybackSpeed.SPEED_FORWARD_1_25_X, media.PlaybackSpeed.SPEED_FORWARD_1_75_X,
    media.PlaybackSpeed.SPEED_FORWARD_2_00_X];
  let best: number = 2;
  for (let i = 0; i < steps.length; i++) {
    if (Math.abs(steps[i] - rate) < Math.abs(steps[best] - rate)) {
      best = i;
    }
  }
  return speeds[best];
}

function clock(seconds: number): string {
  const whole: number = Math.max(0, Math.floor(seconds));
  const minutes: number = Math.floor(whole / 60);
  const rest: number = whole % 60;
  return `${minutes < 10 ? '0' : ''}${minutes}:${rest < 10 ? '0' : ''}${rest}`;
}

/* One player: its options and state (traced, so the overlay follows them), its AVPlayer, and the calls waiting. */
@ObservedV2
export class MigoVideoModel {
  readonly id: number;
  @Trace x: number = 0;
  @Trace y: number = 0;
  @Trace width: number = 300;
  @Trace height: number = 225;
  @Trace poster: string = '';
  @Trace fit: string = 'contain';
  @Trace controls: boolean = true;
  @Trace centreButton: boolean = true;
  @Trace progressGesture: boolean = true;
  @Trace background: string = '#000000';
  @Trace fullScreen: boolean = false;
  @Trace playing: boolean = false;
  @Trace played: boolean = false;
  @Trace position: number = 0;
  @Trace duration: number = 0;
  /* The picture's own size, for fitting it in the player. */
  @Trace videoWidth: number = 0;
  @Trace videoHeight: number = 0;
  readonly surface: XComponentController = new XComponentController();
  src: string = '';
  muted: boolean = false;
  loop: boolean = false;
  autoplay: boolean = false;
  rate: number = 1;
  private player: media.AVPlayer | null = null;
  private fd: number = -1;
  private surfaceId: string = '';
  private ready: boolean = false;
  private released: boolean = false;
  private broken: string = '';
  private playWanted: boolean = false;
  private startAt: number = 0;
  private stopping: boolean = false;
  private waiting: boolean = false;
  private lastBuffered: number = -1;
  private plays: MigoHostServiceReply[] = [];
  private pauses: MigoHostServiceReply[] = [];
  private stops: MigoHostServiceReply[] = [];
  private seeks: MigoHostServiceReply[] = [];

  constructor(id: number, request: MigoHostServiceRequest) {
    this.id = id;
    const initial: Object | undefined = request['initialTime'];
    this.startAt = typeof initial === 'number' && (initial as number) > 0 ? initial as number : 0;
    this.set(request);
  }

  set(request: MigoHostServiceRequest): void {
    const num = (key: string): number | undefined => {
      const value: Object | undefined = request[key];
      return typeof value === 'number' && Number.isFinite(value as number) ? value as number : undefined;
    };
    const flag = (key: string): boolean | undefined => {
      const value: Object | undefined = request[key];
      return typeof value === 'boolean' ? value as boolean : undefined;
    };
    const text = (key: string): string | undefined => {
      const value: Object | undefined = request[key];
      return typeof value === 'string' ? value as string : undefined;
    };
    this.x = num('x') ?? this.x;
    this.y = num('y') ?? this.y;
    this.width = num('width') ?? this.width;
    this.height = num('height') ?? this.height;
    this.poster = text('poster') ?? this.poster;
    this.fit = text('objectFit') ?? this.fit;
    this.controls = flag('controls') ?? this.controls;
    this.centreButton = flag('showCenterPlayBtn') ?? this.centreButton;
    this.progressGesture = flag('enableProgressGesture') ?? this.progressGesture;
    this.background = text('backgroundColor') ?? this.background;
    this.autoplay = flag('autoplay') ?? this.autoplay;
    const muted: boolean | undefined = flag('muted');
    if (muted !== undefined && muted !== this.muted) {
      this.muted = muted;
      this.applyVolume();
    }
    const loop: boolean | undefined = flag('loop');
    if (loop !== undefined && loop !== this.loop) {
      this.loop = loop;
      if (this.ready && this.player !== null) {
        this.player.loop = loop;
      }
    }
    const rate: number | undefined = num('playbackRate');
    if (rate !== undefined && rate !== this.rate) {
      this.rate = rate;
      if (this.ready && this.player !== null) {
        this.player.setSpeed(speedOf(rate));
      }
    }
    const src: string | undefined = text('src');
    if (src !== undefined && src !== this.src) {
      this.src = src;
      this.open();
    }
  }

  // ---- the source ---------------------------------------------------------------------------

  /* A new player for the current source; the old one goes. */
  private open(): void {
    this.close();
    this.broken = '';
    this.ready = false;
    this.played = false;
    this.position = 0;
    this.duration = 0;
    if (this.src.length === 0) {
      return;
    }
    const src: string = this.src;
    media.createAVPlayer().then((player: media.AVPlayer) => {
      if (this.released || src !== this.src) {
        player.release();
        return;
      }
      this.player = player;
      this.listen(player);
      if (src.startsWith('/')) {
        const file: fileIo.File = fileIo.openSync(src, fileIo.OpenMode.READ_ONLY);
        this.fd = file.fd;
        player.fdSrc = { fd: file.fd };
      } else {
        player.url = src;
      }
    }).catch((e: BusinessError) => {
      this.failed(reasonOf(e));
    });
  }

  private close(): void {
    const player: media.AVPlayer | null = this.player;
    this.player = null;
    this.ready = false;
    this.playing = false;
    if (player !== null) {
      player.release().catch(() => {
      });
    }
    if (this.fd >= 0) {
      try {
        fileIo.closeSync(this.fd);
      } catch (_e) {
        // Already gone.
      }
      this.fd = -1;
    }
  }

  /* The surface the player draws into is up (MigoVideoView's XComponent). */
  surfaceReady(surfaceId: string): void {
    this.surfaceId = surfaceId;
    this.prepareIfReady();
  }

  private prepareIfReady(): void {
    const player: media.AVPlayer | null = this.player;
    if (player === null || this.surfaceId.length === 0 || player.state !== 'initialized') {
      return;
    }
    player.surfaceId = this.surfaceId;
    player.prepare().catch((e: BusinessError) => {
      this.failed(reasonOf(e));
    });
  }

  private listen(player: media.AVPlayer): void {
    player.on('stateChange', (state: media.AVPlayerState) => {
      if (player !== this.player) {
        return;
      }
      switch (state) {
        case 'initialized':
          this.prepareIfReady();
          break;
        case 'prepared':
          this.prepared(player);
          break;
        case 'playing':
          this.playing = true;
          this.played = true;
          this.waiting = false;
          MigoVideoModel.answer(this.plays);
          this.tell(MIGO_VIDEO_EVENT_PLAY);
          break;
        case 'paused':
          this.playing = false;
          if (this.stopping) {
            player.seek(0, media.SeekMode.SEEK_CLOSEST);
          } else {
            MigoVideoModel.answer(this.pauses);
            this.tell(MIGO_VIDEO_EVENT_PAUSE);
          }
          break;
        case 'completed':
          this.playing = false;
          this.playWanted = false;
          this.position = this.duration;
          this.tell(MIGO_VIDEO_EVENT_ENDED);
          break;
        default:
          break;
      }
    });
    player.on('timeUpdate', (milliseconds: number) => {
      if (player !== this.player) {
        return;
      }
      this.position = milliseconds / 1000;
      if (this.playing) {
        this.tell(MIGO_VIDEO_EVENT_TIME_UPDATE, { 'position': this.position, 'duration': this.duration });
      }
    });
    player.on('durationUpdate', (milliseconds: number) => {
      if (player === this.player && milliseconds > 0) {
        this.duration = milliseconds / 1000;
      }
    });
    player.on('seekDone', () => {
      if (player !== this.player) {
        return;
      }
      this.position = player.currentTime / 1000;
      if (this.stopping) {
        this.stopping = false;
        MigoVideoModel.answer(this.stops);
        return;
      }
      MigoVideoModel.answer(this.seeks);
    });
    player.on('videoSizeChange', (width: number, height: number) => {
      if (player === this.player) {
        this.videoWidth = width;
        this.videoHeight = height;
      }
    });
    player.on('bufferingUpdate', (type: media.BufferingInfoType, value: number) => {
      if (player !== this.player) {
        return;
      }
      if (type === media.BufferingInfoType.BUFFERING_START && this.playing && !this.waiting) {
        this.waiting = true;
        this.tell(MIGO_VIDEO_EVENT_WAITING);
      } else if (type === media.BufferingInfoType.BUFFERING_END) {
        this.waiting = false;
      } else if (type === media.BufferingInfoType.BUFFERING_PERCENT && value !== this.lastBuffered &&
        this.duration > 0) {
        this.lastBuffered = value;
        this.tell(MIGO_VIDEO_EVENT_PROGRESS, { 'buffered': value, 'duration': this.duration });
      }
    });
    player.on('error', (e: BusinessError) => {
      if (player === this.player) {
        this.failed(reasonOf(e));
      }
    });
  }

  private prepared(player: media.AVPlayer): void {
    this.ready = true;
    this.duration = player.duration / 1000;
    this.videoWidth = player.width;
    this.videoHeight = player.height;
    player.loop = this.loop;
    player.videoScaleType = this.fit === 'cover' ? media.VideoScaleType.VIDEO_SCALE_TYPE_FIT_CROP :
      this.fit === 'fill' ? media.VideoScaleType.VIDEO_SCALE_TYPE_FIT :
      media.VideoScaleType.VIDEO_SCALE_TYPE_SCALED_ASPECT;
    if (this.rate !== 1) {
      player.setSpeed(speedOf(this.rate));
    }
    this.applyVolume();
    // A local file is all there: the whole of it is buffered.
    if (this.src.startsWith('/') && this.duration > 0) {
      this.lastBuffered = 100;
      this.tell(MIGO_VIDEO_EVENT_PROGRESS, { 'buffered': 100, 'duration': this.duration });
    }
    if (this.startAt > 0) {
      player.seek(Math.round(this.startAt * 1000), media.SeekMode.SEEK_CLOSEST);
      this.startAt = 0;
    } else if (this.seeks.length > 0) {
      player.seek(Math.round(this.position * 1000), media.SeekMode.SEEK_CLOSEST);
    }
    if (this.playWanted || this.autoplay) {
      this.playWanted = false;
      player.play().catch((e: BusinessError) => this.failed(reasonOf(e)));
    }
  }

  private applyVolume(): void {
    if (this.ready && this.player !== null) {
      this.player.setVolume(this.muted ? 0 : 1);
    }
  }

  // ---- content's calls (and the controls') --------------------------------------------------

  /* Why a call cannot be done, or ''. */
  private refusal(): string {
    if (this.src.length === 0) {
      return 'no src';
    }
    return this.broken;
  }

  play(reply: MigoHostServiceReply | null): void {
    const refused: string = this.refusal();
    if (refused.length > 0) {
      reply?.fail(refused);
      return;
    }
    if (this.playing) {
      reply?.succeed();
      return;
    }
    if (reply !== null) {
      this.plays.push(reply);
    }
    if (!this.ready || this.player === null) {
      this.playWanted = true;
      return;
    }
    this.player.play().catch((e: BusinessError) => this.failed(reasonOf(e)));
  }

  pause(reply: MigoHostServiceReply | null): void {
    const refused: string = this.refusal();
    if (refused.length > 0) {
      reply?.fail(refused);
      return;
    }
    this.playWanted = false;
    if (!this.playing || this.player === null) {
      reply?.succeed();
      return;
    }
    if (reply !== null) {
      this.pauses.push(reply);
    }
    this.player.pause().catch((e: BusinessError) => this.failed(reasonOf(e)));
  }

  /* Stopped is paused back at the start: the player stays open, as content's next play expects. */
  stop(reply: MigoHostServiceReply): void {
    const refused: string = this.refusal();
    if (refused.length > 0) {
      reply.fail(refused);
      return;
    }
    this.playWanted = false;
    if (!this.ready || this.player === null) {
      reply.succeed();
      return;
    }
    this.stops.push(reply);
    this.stopping = true;
    if (this.playing) {
      this.player.pause().catch((e: BusinessError) => this.failed(reasonOf(e)));
    } else {
      this.player.seek(0, media.SeekMode.SEEK_CLOSEST);
    }
  }

  seek(seconds: number, reply: MigoHostServiceReply | null): void {
    const refused: string = this.refusal();
    if (refused.length > 0) {
      reply?.fail(refused);
      return;
    }
    const target: number = Math.max(0, seconds);
    if (reply !== null) {
      this.seeks.push(reply);
    }
    if (!this.ready || this.player === null) {
      this.position = target;
      return;
    }
    this.player.seek(Math.round(target * 1000), media.SeekMode.SEEK_CLOSEST);
  }

  /* The player fills the page, or goes back where content put it; answered once it has, a frame later. */
  setFullScreen(on: boolean, reply: MigoHostServiceReply | null): void {
    const refused: string = this.refusal();
    if (refused.length > 0) {
      reply?.fail(refused);
      return;
    }
    this.fullScreen = on;
    setTimeout(() => {
      reply?.succeed();
    }, 0);
  }

  /* The player goes: what still waits fails. */
  release(): void {
    this.released = true;
    for (const pending of [this.plays, this.pauses, this.stops, this.seeks]) {
      for (const reply of pending.splice(0)) {
        reply.fail(DESTROYED);
      }
    }
    this.close();
  }

  private failed(reason: string): void {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'video %{public}d cannot play %{public}s: %{public}s', this.id, this.src, reason);
    if (this.broken.length > 0 || this.released) {
      return;
    }
    this.broken = reason;
    this.playing = false;
    this.playWanted = false;
    for (const pending of [this.plays, this.pauses, this.stops, this.seeks]) {
      for (const reply of pending.splice(0)) {
        reply.fail(reason);
      }
    }
    this.tell(MIGO_VIDEO_EVENT_ERROR, { 'errMsg': `video:fail ${reason}` });
  }

  private static answer(pending: MigoHostServiceReply[]): void {
    for (const reply of pending.splice(0)) {
      reply.succeed();
    }
  }

  private tell(event: number, fields?: Record<string, Object>): void {
    const payload: Record<string, Object> = { 'videoId': this.id };
    if (fields !== undefined) {
      Object.keys(fields).forEach((key: string) => {
        payload[key] = fields[key];
      });
    }
    postHostServiceEvent(MIGO_HOST_SERVICE_VIDEO, event, payload);
  }
}

/* The players on screen, in the order they were created (a later one over an earlier). */
@ObservedV2
export class MigoVideoStage {
  @Trace players: MigoVideoModel[] = [];
}

export const MIGO_VIDEO_STAGE: MigoVideoStage = new MigoVideoStage();

/* The picture's share of the player along one side: all of it to fill or cover; the picture's shape fitted inside to
 * contain. */
function pictureShare(m: MigoVideoModel, horizontal: boolean): string {
  if (m.fit !== 'contain' || m.videoWidth <= 0 || m.videoHeight <= 0 || m.width <= 0 || m.height <= 0) {
    return '100%';
  }
  const picture: number = m.videoWidth / m.videoHeight;
  const box: number = m.width / m.height;
  const share: number = horizontal ? Math.min(1, picture / box) : Math.min(1, box / picture);
  return `${share * 100}%`;
}

@ComponentV2
struct MigoVideoView {
  @Require @Param model: MigoVideoModel;

  build() {
    Stack() {
      XComponent({ type: XComponentType.SURFACE, controller: this.model.surface })
        .width(pictureShare(this.model, true))
        .height(pictureShare(this.model, false))
        .onLoad(() => {
          this.model.surfaceReady(this.model.surface.getXComponentSurfaceId());
        })
      if (!this.model.played && this.model.poster.length > 0) {
        Image(this.model.poster.startsWith('/') ? fileUri.getUriFromPath(this.model.poster) : this.model.poster)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
      }
      if (!this.model.playing && !this.model.played && this.model.centreButton) {
        Text('▶')
          .fontSize(28)
          .fontColor(Color.White)
          .width(56)
          .height(56)
          .textAlign(TextAlign.Center)
          .borderRadius(28)
          .backgroundColor('#80000000')
          .accessibilityText('play')
          .accessibilityDescription('play')
          .onClick(() => {
            this.model.play(null);
          })
      }
      if (this.model.controls) {
        Row({ space: 8 }) {
          Text(this.model.playing ? '⏸' : '▶')
            .fontSize(16)
            .fontColor(Color.White)
            .accessibilityText(this.model.playing ? 'pause' : 'play')
            .onClick(() => {
              if (this.model.playing) {
                this.model.pause(null);
              } else {
                this.model.play(null);
              }
            })
          Text(clock(this.model.position)).fontSize(12).fontColor(Color.White)
          Slider({ value: this.model.position, min: 0, max: Math.max(this.model.duration, 0.001), step: 0.1 })
            .layoutWeight(1)
            .enabled(this.model.progressGesture)
            .onChange((value: number, mode: SliderChangeMode) => {
              if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                this.model.seek(value, null);
              }
            })
          Text(clock(this.model.duration)).fontSize(12).fontColor(Color.White)
          Text(this.model.fullScreen ? '✖' : '⤢')
            .fontSize(14)
            .fontColor(Color.White)
            .accessibilityText(this.model.fullScreen ? 'exit full screen' : 'full screen')
            .onClick(() => {
              this.model.setFullScreen(!this.model.fullScreen, null);
            })
        }
        .width('100%')
        .height(36)
        .padding({ left: 8, right: 8 })
        .backgroundColor('#66000000')
        .position({ x: 0, y: '100%' })
        .translate({ y: -36 })
      }
    }
    .position(this.model.fullScreen ? { x: 0, y: 0 } : { x: this.model.x, y: this.model.y })
    .width(this.model.fullScreen ? '100%' : this.model.width)
    .height(this.model.fullScreen ? '100%' : this.model.height)
    .backgroundColor(this.model.background)
    .clip(true)
  }
}

/* What the page lays over the game for the host's own views: createVideo's players. It takes no touch of its own:
 * the game under it gets every touch that does not land on a player. */
@ComponentV2
export struct MigoVideoOverlay {
  build() {
    Stack() {
      ForEach(MIGO_VIDEO_STAGE.players, (model: MigoVideoModel) => {
        MigoVideoView({ model: model })
      }, (model: MigoVideoModel) => String(model.id))
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.TopStart)
    .hitTestBehavior(HitTestMode.Transparent)
    // The wheel reaches only the topmost component under the pointer: over the game, that is this view.
    .onAxisEvent((event: AxisEvent) => {
      migoAxis(event);
    })
  }
}

export class MigoVideos {
  private readonly players: Map<number, MigoVideoModel> = new Map<number, MigoVideoModel>();

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    const value: Object | undefined = request['videoId'];
    const id: number = typeof value === 'number' ? value as number : -1;
    switch (method) {
      case MIGO_VIDEO_CREATE: {
        if (this.players.has(id)) {
          return;
        }
        const model: MigoVideoModel = new MigoVideoModel(id, request);
        this.players.set(id, model);
        MIGO_VIDEO_STAGE.players = [...MIGO_VIDEO_STAGE.players, model];
        return;
      }
      case MIGO_VIDEO_DESTROY: {
        const model: MigoVideoModel | undefined = this.players.get(id);
        if (model !== undefined) {
          this.players.delete(id);
          model.release();
          MIGO_VIDEO_STAGE.players = MIGO_VIDEO_STAGE.players.filter((p: MigoVideoModel) => p !== model);
        }
        return;
      }
      case MIGO_VIDEO_SET:
        this.players.get(id)?.set(request);
        return;
      default:
        break;
    }
    if (reply === null) {
      return;
    }
    const model: MigoVideoModel | undefined = this.players.get(id);
    if (model === undefined) {
      reply.fail('video not found');
      return;
    }
    switch (method) {
      case MIGO_VIDEO_PLAY:
        model.play(reply);
        return;
      case MIGO_VIDEO_PAUSE:
        model.pause(reply);
        return;
      case MIGO_VIDEO_STOP:
        model.stop(reply);
        return;
      case MIGO_VIDEO_SEEK: {
        const time: Object | undefined = request['time'];
        model.seek(typeof time === 'number' ? time as number : 0, reply);
        return;
      }
      case MIGO_VIDEO_REQUEST_FULL_SCREEN:
        model.setFullScreen(true, reply);
        return;
      case MIGO_VIDEO_EXIT_FULL_SCREEN:
        model.setFullScreen(false, reply);
        return;
      default:
        reply.fail('not supported');
    }
  }
}
