/*
 * createCamera (MIGO_HOST_SERVICE_CAMERA): the system's camera (Camera Kit) previewing into a surface of its own where
 * content put it -- x, y, width x height in content's coordinates, the page's vp -- in MigoCameraOverlay, which the
 * page lays over the game. The picture covers the view, as the reference's camera does, cropped rather than shrunk.
 *
 * One session holds the preview, a photo output, and -- while content listens
 * -- a second preview into an image receiver, whose frames the native bridge turns into content's RGBA
 * (postCameraFrame): YUV 4:2:0 (NV21) where the camera previews in it, as devices do, or RGBA, all the emulator's
 * camera offers. The sizes are Android's: frames nearest 320 x 240, 1280 x 720 or 1920 x 1080 for "small",
 * "medium" and "large", photos nearest 640 x 480, 1920 x 1080 or 3840 x 2160, video nearest 1920 x 1080, each of the
 * preview's shape where the camera offers one. A recording is the system's recorder (AVRecorder, H.264 in MP4, with
 * the microphone's sound when the app holds it) fed by a video output; its cover is its first frame. The session is a
 * photo session (NORMAL_PHOTO) and, while a recording is under way, a video session (NORMAL_VIDEO): the emulator's
 * camera takes no photo in a video session.
 *
 * Every operation on a camera runs after the one before it (a promise chain), so a SET that reopens the camera cannot
 * cross a photo or a recording. A camera the system takes away -- the app in the background, another app on the
 * device -- reports STOP and fails what was waiting ("camera suspended"); it opens again when the app is in front.
 * scope.camera is the engine's to ask; a CREATE without the permission behind it reports AUTH_CANCEL and fails.
 */

import { BusinessError } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { media } from '@kit.MediaKit';
import { display } from '@kit.ArkUI';
import { common, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

import { migoAxis } from './MigoDesktopInput';

import { MigoHostServiceReply, MigoHostServiceRequest, postHostServiceEvent } from './MigoHostServices';
import {
  MIGO_CAMERA_CLOSE_FRAME_CHANGE, MIGO_CAMERA_CREATE, MIGO_CAMERA_DESTROY, MIGO_CAMERA_EVENT_AUTH_CANCEL,
  MIGO_CAMERA_EVENT_STOP, MIGO_CAMERA_LISTEN_FRAME_CHANGE, MIGO_CAMERA_SET, MIGO_CAMERA_SET_ZOOM,
  MIGO_CAMERA_START_RECORD, MIGO_CAMERA_STOP_RECORD, MIGO_CAMERA_TAKE_PHOTO, MIGO_HOST_SERVICE_CAMERA
} from './MigoHostServiceNumbers';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const DESTROYED: string = 'camera destroyed';
const SUSPENDED: string = 'camera suspended';
const NOT_READY: string = 'camera not ready';
/* postCameraFrame's layouts. */
const FRAME_NV21: number = 0;
const FRAME_RGBA: number = 2;
/* How often, and how far apart, opening a camera is tried. */
const OPEN_ATTEMPTS: number = 12;
const OPEN_RETRY_MS: number = 250;
/* The longest side a preview stream takes. */
const MAX_PREVIEW_SIDE: number = 1920;

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  if (error.message !== undefined && error.message.length > 0) {
    return error.message;
  }
  return error.code !== undefined ? `the camera failed (${error.code})` : String(e);
}

function numberIn(request: MigoHostServiceRequest, key: string, fallback: number): number {
  const value: Object | undefined = request[key];
  return typeof value === 'number' && Number.isFinite(value as number) ? value as number : fallback;
}

function stringIn(request: MigoHostServiceRequest, key: string, fallback: string): string {
  const value: Object | undefined = request[key];
  return typeof value === 'string' ? value as string : fallback;
}

/* A profile's shape as it shows: a camera mounted sideways to the display shows its pictures turned a quarter. */
function shapeOf(profile: camera.Profile, sideways: boolean): number {
  return sideways ? profile.size.height / profile.size.width : profile.size.width / profile.size.height;
}

function sameSize(a: camera.Profile, b: camera.Profile): boolean {
  return a.size.width === b.size.width && a.size.height === b.size.height && a.format === b.format;
}

function pixelsOf(profile: camera.Profile): number {
  return profile.size.width * profile.size.height;
}

/* The profile nearest `pixels`, of those of `shape` if any are (within 1%). */
function nearest<T extends camera.Profile>(profiles: T[], pixels: number, shape: number, sideways: boolean): T | null {
  if (profiles.length === 0) {
    return null;
  }
  const shaped: T[] = profiles.filter((p: T) => Math.abs(shapeOf(p, sideways) / shape - 1) < 0.01);
  const pool: T[] = shaped.length > 0 ? shaped : profiles;
  let best: T = pool[0];
  for (const profile of pool) {
    if (Math.abs(pixelsOf(profile) - pixels) < Math.abs(pixelsOf(best) - pixels)) {
      best = profile;
    }
  }
  return best;
}

/* The display's rotation in degrees. */
function displayDegrees(): number {
  try {
    return display.getDefaultDisplaySync().rotation * 90;
  } catch (_e) {
    return 0;
  }
}

/* The session a camera runs: a photo session, or a video session while it records. */
type CameraSession = camera.PhotoSession | camera.VideoSession;

/* What the camera previews, takes and records, once chosen for its device and the view. */
class Choice {
  device: camera.CameraDevice;
  sideways: boolean;
  preview: camera.Profile;
  frames: camera.Profile;
  photo: camera.Profile;
  video: camera.VideoProfile | null;

  constructor(device: camera.CameraDevice, sideways: boolean, preview: camera.Profile, frames: camera.Profile,
    photo: camera.Profile, video: camera.VideoProfile | null) {
    this.device = device;
    this.sideways = sideways;
    this.preview = preview;
    this.frames = frames;
    this.photo = photo;
    this.video = video;
  }
}

/* A recording under way: its recorder, the output feeding it, and its file. */
class Recording {
  recorder: media.AVRecorder;
  output: camera.VideoOutput;
  file: fileIo.File;
  path: string;

  constructor(recorder: media.AVRecorder, output: camera.VideoOutput, file: fileIo.File, path: string) {
    this.recorder = recorder;
    this.output = output;
    this.file = file;
    this.path = path;
  }
}

/* One camera: where its preview is (traced, so the overlay follows it), what content set, and the session. */
@ObservedV2
export class MigoCameraModel {
  readonly id: number;
  @Trace x: number = 0;
  @Trace y: number = 0;
  @Trace width: number = 300;
  @Trace height: number = 150;
  /* The preview's shape as it shows (width / height), for the cover fit. */
  @Trace shape: number = 0;
  readonly surface: XComponentController = new XComponentController();

  private readonly context: common.UIAbilityContext;
  private readonly manager: camera.CameraManager;
  private readonly staging: (extension: string) => string;
  private readonly microphone: () => boolean;
  private position: string = 'back';
  private flash: string = 'auto';
  private size: string = 'small';
  private zoom: number = 1;
  private surfaceId: string = '';
  private create: MigoHostServiceReply | null = null;
  private listening: boolean = false;
  private suspended: boolean = false;
  private destroyed: boolean = false;
  private queue: Promise<void> = Promise.resolve();
  private choice: Choice | null = null;
  private input: camera.CameraInput | null = null;
  private session: CameraSession | null = null;
  private previewOutput: camera.PreviewOutput | null = null;
  private framesOutput: camera.PreviewOutput | null = null;
  private receiver: image.ImageReceiver | null = null;
  private photoOutput: camera.PhotoOutput | null = null;
  private recording: Recording | null = null;
  private photos: MigoHostServiceReply[] = [];
  private loggedFrame: boolean = false;
  /* The scene mode of the session running. */
  private mode: camera.SceneMode = camera.SceneMode.NORMAL_PHOTO;
  /* The camera could not add the frames' stream beside its preview. */
  private framesRefused: boolean = false;
  /* The recording's output while the session holds it. */
  private attachedVideo: camera.VideoOutput | null = null;
  private loggedArrival: boolean = false;
  private stage: string = '';

  constructor(id: number, request: MigoHostServiceRequest, context: common.UIAbilityContext,
    staging: (extension: string) => string, microphone: () => boolean, reply: MigoHostServiceReply | null) {
    this.id = id;
    this.context = context;
    this.manager = camera.getCameraManager(context);
    this.staging = staging;
    this.microphone = microphone;
    this.create = reply;
    this.place(request);
    this.position = stringIn(request, 'devicePosition', 'back') === 'front' ? 'front' : 'back';
    this.flash = stringIn(request, 'flash', 'auto');
    this.size = stringIn(request, 'size', 'small');
  }

  private place(request: MigoHostServiceRequest): void {
    this.x = numberIn(request, 'x', this.x);
    this.y = numberIn(request, 'y', this.y);
    this.width = Math.max(0, numberIn(request, 'width', this.width));
    this.height = Math.max(0, numberIn(request, 'height', this.height));
  }

  private tell(event: number): void {
    postHostServiceEvent(MIGO_HOST_SERVICE_CAMERA, event, { 'cameraId': this.id });
  }

  /* `operation`, after every operation before it. */
  private then(operation: () => Promise<void>): void {
    this.queue = this.queue.then(operation).catch((e: Object) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: %{public}s', this.id, reasonOf(e));
    });
  }

  // ---- opening ---------------------------------------------------------------------------------

  /* The preview's surface is up (MigoCameraView's XComponent): the camera opens into it. */
  surfaceReady(surfaceId: string): void {
    if (this.surfaceId === surfaceId) {
      return;
    }
    this.surfaceId = surfaceId;
    this.then(async () => {
      try {
        await this.open();
        this.create?.succeed();
      } catch (e) {
        this.create?.fail(reasonOf(e));
      }
      this.create = null;
    });
  }

  /* The device content asked for, and what it previews, takes and records. */
  private choose(): Choice {
    const mode: camera.SceneMode = this.recording !== null ? camera.SceneMode.NORMAL_VIDEO : camera.SceneMode.NORMAL_PHOTO;
    const wanted: camera.CameraPosition = this.position === 'front' ? camera.CameraPosition.CAMERA_POSITION_FRONT :
      camera.CameraPosition.CAMERA_POSITION_BACK;
    const device: camera.CameraDevice | undefined =
      this.manager.getSupportedCameras().find((d: camera.CameraDevice) => d.cameraPosition === wanted);
    if (device === undefined) {
      throw new Error(`the device has no ${this.position} camera`);
    }
    const sideways: boolean = (device.cameraOrientation + displayDegrees()) % 180 !== 0;
    const capability: camera.CameraOutputCapability = this.manager.getSupportedOutputCapability(device, mode);
    // What it records, whichever session it runs now.
    const videos: camera.VideoProfile[] =
      this.manager.getSupportedOutputCapability(device, camera.SceneMode.NORMAL_VIDEO).videoProfiles;
    const fitting: camera.Profile[] = capability.previewProfiles.filter((p: camera.Profile) =>
      Math.max(p.size.width, p.size.height) <= MAX_PREVIEW_SIDE);
    // YUV where the camera has it, as devices do; RGBA otherwise (the emulator's camera has nothing else).
    const yuv: camera.Profile[] =
      fitting.filter((p: camera.Profile) => p.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP);
    const previews: camera.Profile[] = yuv.length > 0 ? yuv :
      fitting.filter((p: camera.Profile) => p.format === camera.CameraFormat.CAMERA_FORMAT_RGBA_8888);
    if (previews.length === 0 || capability.photoProfiles.length === 0) {
      const offered: string = capability.previewProfiles.map((p: camera.Profile) =>
        `${p.format}:${p.size.width}x${p.size.height}`).join(' ');
      hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: previews %{public}s; %{public}d photo profile(s)', this.id,
        offered, capability.photoProfiles.length);
      throw new Error('the camera offers no preview');
    }
    // The preview of the view's shape (the largest of it), to cover the view with the least cropped.
    const box: number = this.width > 0 && this.height > 0 ? this.width / this.height : 4 / 3;
    let preview: camera.Profile = previews[0];
    for (const p of previews) {
      const off: number = Math.abs(Math.log(shapeOf(p, sideways) / box));
      const bestOff: number = Math.abs(Math.log(shapeOf(preview, sideways) / box));
      if (off < bestOff - 0.001 || (Math.abs(off - bestOff) <= 0.001 && pixelsOf(p) > pixelsOf(preview))) {
        preview = p;
      }
    }
    const shape: number = shapeOf(preview, sideways);
    const framePixels: number = this.size === 'large' ? 1920 * 1080 : this.size === 'medium' ? 1280 * 720 : 320 * 240;
    const photoPixels: number = this.size === 'large' ? 3840 * 2160 : this.size === 'medium' ? 1920 * 1080 : 640 * 480;
    const frames: camera.Profile = nearest<camera.Profile>(previews, framePixels, shape, sideways) ?? preview;
    const photo: camera.Profile =
      nearest<camera.Profile>(capability.photoProfiles, photoPixels, shape, sideways) ?? capability.photoProfiles[0];
    const video: camera.VideoProfile | null =
      nearest<camera.VideoProfile>(videos, 1920 * 1080, shape, sideways);
    hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: %{public}s, preview %{public}dx%{public}d, frames ' +
      '%{public}dx%{public}d, photo %{public}dx%{public}d, video %{public}s', this.id, device.cameraId,
      preview.size.width, preview.size.height, frames.size.width, frames.size.height, photo.size.width,
      photo.size.height, video === null ? 'none' : `${video.size.width}x${video.size.height}`);
    return new Choice(device, sideways, preview, frames, photo, video);
  }

  /* The session, from scratch: the input, the preview, the photo output, the frames while content listens, and the
   * recording's output while one is under way. */
  private async open(): Promise<void> {
    if (this.destroyed || this.surfaceId.length === 0) {
      return;
    }
    await this.close();
    this.stage = 'choosing';
    try {
      await this.build();
    } catch (e) {
      // Which step failed: the system's camera errors say little more than "fatal".
      hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d failed %{public}s: %{public}s', this.id, this.stage,
        reasonOf(e));
      await this.close();
      throw new Error(reasonOf(e));
    }
  }

  private async build(): Promise<void> {
    const choice: Choice = this.choose();
    this.choice = choice;
    this.shape = shapeOf(choice.preview, choice.sideways);
    this.stage = 'opening the input';
    const input: camera.CameraInput = this.manager.createCameraInput(choice.device);
    this.input = input;
    input.on('error', choice.device, (e: BusinessError) => {
      this.lost(input, e);
    });
    // The device a session just let go is the system's for a moment longer (measured on the emulator: a reopen
    // 130 ms after the close failed as a fatal error), so the open is tried again before it is given up.
    for (let attempt = 1;; attempt++) {
      try {
        await input.open();
        break;
      } catch (e) {
        if (attempt >= OPEN_ATTEMPTS) {
          throw new Error(reasonOf(e));
        }
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, OPEN_RETRY_MS));
      }
    }
    this.stage = 'making the outputs';
    this.previewOutput = this.manager.createPreviewOutput(choice.preview, this.surfaceId);
    this.previewOutput.on('frameStart', () => {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: the preview has its first frame', this.id);
    });
    if (this.listening && !this.framesRefused) {
      await this.makeFrames(choice);
    }
    const photo: camera.PhotoOutput = this.makePhoto(choice);
    const mode: camera.SceneMode = this.recording !== null ? camera.SceneMode.NORMAL_VIDEO : camera.SceneMode.NORMAL_PHOTO;
    const session: CameraSession = mode === camera.SceneMode.NORMAL_VIDEO ?
      this.manager.createSession(mode) as camera.VideoSession : this.manager.createSession(mode) as camera.PhotoSession;
    this.mode = mode;
    this.session = session;
    session.on('error', (e: BusinessError) => {
      this.lost(input, e);
    });
    this.stage = 'configuring the session';
    session.beginConfig();
    session.addInput(input);
    session.addOutput(this.previewOutput);
    if (this.framesOutput !== null) {
      session.addOutput(this.framesOutput);
    }
    session.addOutput(photo);
    if (this.recording !== null) {
      session.addOutput(this.recording.output);
      this.attachedVideo = this.recording.output;
    }
    this.stage = 'committing the session';
    await session.commitConfig();
    this.stage = 'starting the session';
    await session.start();
    this.stage = 'running';
    this.suspended = false;
    this.applyFlash();
    this.applyZoom();
  }

  /* The image receiver content's frames come through, and the preview output feeding it. */
  private async makeFrames(choice: Choice): Promise<void> {
    const receiver: image.ImageReceiver = image.createImageReceiver(choice.frames.size, image.ImageFormat.JPEG, 4);
    this.receiver = receiver;
    receiver.on('imageArrival', () => {
      this.frameArrived(receiver);
    });
    this.framesOutput = this.manager.createPreviewOutput(choice.frames, await receiver.getReceivingSurfaceId());
  }

  private makePhoto(choice: Choice): camera.PhotoOutput {
    const photo: camera.PhotoOutput = this.manager.createPhotoOutput(choice.photo);
    this.photoOutput = photo;
    photo.on('photoAvailable', (e: BusinessError, taken: camera.Photo) => {
      this.photoArrived(e, taken);
    });
    photo.on('captureEnd', (e: BusinessError, info: camera.CaptureEndInfo) => {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: capture %{public}d ended, %{public}d frame(s)', this.id,
        info.captureId, info.frameCount);
    });
    photo.on('frameShutter', (e: BusinessError, info: camera.FrameShutterInfo) => {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: capture %{public}d shutter', this.id, info.captureId);
    });
    photo.on('error', (e: BusinessError) => {
      // A capture the camera could not take: the photo it was for fails.
      hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d photo: %{public}s', this.id, reasonOf(e));
      this.photos.shift()?.fail(reasonOf(e));
    });
    return photo;
  }

  /* The outputs the session should have now -- the frames while content listens, the recording's while one is under
   * way, photos of content's size -- changed on the running session, its input left open: on the emulator a device
   * closed and opened again at once fails, for seconds. Another camera, or another preview, opens from scratch. */
  private async reconfigure(): Promise<void> {
    const session: CameraSession | null = this.session;
    const old: Choice | null = this.choice;
    if (session === null || this.input === null || old === null) {
      await this.open();
      return;
    }
    const choice: Choice = this.choose();
    const mode: camera.SceneMode = this.recording !== null ? camera.SceneMode.NORMAL_VIDEO : camera.SceneMode.NORMAL_PHOTO;
    if (choice.device.cameraId !== old.device.cameraId || !sameSize(choice.preview, old.preview) || mode !== this.mode) {
      await this.open();
      return;
    }
    const video: camera.VideoOutput | null = this.recording !== null ? this.recording.output : null;
    const changes: boolean = (this.framesOutput !== null && (!this.listening || !sameSize(choice.frames, old.frames))) ||
      (this.listening && this.framesOutput === null && !this.framesRefused) ||
      (this.photoOutput !== null && !sameSize(choice.photo, old.photo)) || this.attachedVideo !== video;
    if (!changes) {
      return;
    }
    this.choice = choice;
    const gone: camera.CameraOutput[] = [];
    let goneReceiver: image.ImageReceiver | null = null;
    let adding: boolean = false;
    try {
      this.stage = 'reconfiguring the session';
      await session.stop();
      session.beginConfig();
      if (this.framesOutput !== null && (!this.listening || !sameSize(choice.frames, old.frames))) {
        session.removeOutput(this.framesOutput);
        gone.push(this.framesOutput);
        goneReceiver = this.receiver;
        this.framesOutput = null;
        this.receiver = null;
      }
      adding = this.listening && this.framesOutput === null && !this.framesRefused;
      if (adding) {
        await this.makeFrames(choice);
        if (this.framesOutput !== null) {
          session.addOutput(this.framesOutput);
        }
      }
      if (this.photoOutput !== null && !sameSize(choice.photo, old.photo)) {
        session.removeOutput(this.photoOutput);
        gone.push(this.photoOutput);
        session.addOutput(this.makePhoto(choice));
      }
      if (this.attachedVideo !== null && this.attachedVideo !== video) {
        session.removeOutput(this.attachedVideo);
        this.attachedVideo = null;
      }
      if (video !== null && this.attachedVideo === null) {
        session.addOutput(video);
        this.attachedVideo = video;
      }
      this.stage = 'committing the session';
      await session.commitConfig();
      this.stage = 'starting the session';
      await session.start();
      this.stage = 'running';
      this.applyFlash();
      this.applyZoom();
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d failed %{public}s: %{public}s', this.id, this.stage,
        reasonOf(e));
      if (adding) {
        // A camera that cannot add the frames' stream to its preview goes on without them: content hears no frames
        // rather than losing its camera.
        hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: no frames beside the preview here', this.id);
        this.framesRefused = true;
        if (this.framesOutput !== null) {
          gone.push(this.framesOutput);
          this.framesOutput = null;
        }
        goneReceiver = this.receiver;
        this.receiver = null;
      }
      // A camera that cannot change a session it started (the emulator's cannot commit one again at all) gets a new
      // one, with what it should have now.
      await this.open();
    } finally {
      for (const output of gone) {
        try {
          await output.release();
        } catch (_e) {
          // Released already.
        }
      }
      try {
        await goneReceiver?.release();
      } catch (_e) {
        // Released already.
      }
    }
  }

  /* Everything the session holds let go, the recording's output aside. */
  private async close(): Promise<void> {
    // In the system's order (the Camera Kit guide's): the session stopped, the device closed, the outputs released,
    // the session last -- a session that cannot stop (one whose configuration failed) still lets its device go.
    const session: CameraSession | null = this.session;
    this.session = null;
    this.attachedVideo = null;
    if (session !== null) {
      try {
        await session.stop();
      } catch (_e) {
        // Not started.
      }
    }
    const input: camera.CameraInput | null = this.input;
    this.input = null;
    if (input !== null) {
      try {
        await input.close();
      } catch (_e) {
        // Closed with the device.
      }
    }
    const outputs: (camera.CameraOutput | null)[] = [this.previewOutput, this.framesOutput, this.photoOutput];
    this.previewOutput = null;
    this.framesOutput = null;
    this.photoOutput = null;
    for (const output of outputs) {
      try {
        await output?.release();
      } catch (_e) {
        // Released with the session.
      }
    }
    const receiver: image.ImageReceiver | null = this.receiver;
    this.receiver = null;
    if (receiver !== null) {
      try {
        await receiver.release();
      } catch (_e) {
        // Released already.
      }
    }
    if (session !== null) {
      try {
        await session.release();
      } catch (_e) {
        // Released already.
      }
    }
    for (const reply of this.photos) {
      reply.fail(this.destroyed ? DESTROYED : SUSPENDED);
    }
    this.photos = [];
  }

  /* The system took the camera away (the app in the background, another app): STOP, once. */
  private lost(input: camera.CameraInput, e: BusinessError): void {
    if (input !== this.input || this.stage !== 'running' || this.suspended || this.destroyed) {
      return;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d lost: %{public}d %{public}s', this.id, e.code, reasonOf(e));
    this.suspended = true;
    this.tell(MIGO_CAMERA_EVENT_STOP);
    this.then(async () => {
      await this.abandonRecording();
      await this.close();
    });
  }

  /* The app is in front again: a camera the system took away opens again. */
  resume(): void {
    if (!this.suspended || this.destroyed) {
      return;
    }
    this.then(async () => {
      if (this.suspended && !this.destroyed) {
        await this.open();
      }
    });
  }

  release(): void {
    this.destroyed = true;
    this.create?.fail(DESTROYED);
    this.create = null;
    this.then(async () => {
      await this.abandonRecording();
      await this.close();
    });
  }

  // ---- what content changes ----------------------------------------------------------------------

  set(request: MigoHostServiceRequest): void {
    this.place(request);
    const position: string = stringIn(request, 'devicePosition', this.position) === 'front' ? 'front' : 'back';
    const size: string = stringIn(request, 'size', this.size);
    const flash: string = stringIn(request, 'flash', this.flash);
    const reopen: boolean = position !== this.position || size !== this.size;
    this.position = position;
    this.size = size;
    if (flash !== this.flash) {
      this.flash = flash;
      this.then(async () => {
        this.applyFlash();
      });
    }
    if (reopen) {
      // Not under a recording: its output belongs to the camera it started on.
      this.then(async () => {
        if (this.recording === null && this.session !== null) {
          if (position !== (this.choice?.device.cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT ?
            'front' : 'back')) {
            this.zoom = 1;
          }
          await this.reconfigure();
        }
      });
    }
  }

  private applyFlash(): void {
    const session: CameraSession | null = this.session;
    if (session === null) {
      return;
    }
    const mode: camera.FlashMode = this.flash === 'on' ? camera.FlashMode.FLASH_MODE_OPEN :
      this.flash === 'torch' ? camera.FlashMode.FLASH_MODE_ALWAYS_OPEN :
        this.flash === 'off' ? camera.FlashMode.FLASH_MODE_CLOSE : camera.FlashMode.FLASH_MODE_AUTO;
    try {
      if (session.hasFlash() && session.isFlashModeSupported(mode)) {
        session.setFlashMode(mode);
      }
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d flash: %{public}s', this.id, reasonOf(e));
    }
  }

  private applyZoom(): void {
    if (this.zoom === 1 || this.session === null) {
      return;
    }
    try {
      this.session.setZoomRatio(this.zoom);
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d zoom: %{public}s', this.id, reasonOf(e));
    }
  }

  listen(on: boolean): void {
    if (this.listening === on) {
      return;
    }
    this.listening = on;
    // The frames' output joins the session or leaves it.
    this.then(async () => {
      if (this.session !== null && this.listening === on) {
        await this.reconfigure();
      }
    });
  }

  // ---- frames ------------------------------------------------------------------------------------

  private frameArrived(receiver: image.ImageReceiver): void {
    if (!this.loggedArrival) {
      this.loggedArrival = true;
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: the first frame arrived', this.id);
    }
    receiver.readNextImage().then(async (frame: image.Image) => {
      try {
        if (!this.listening || receiver !== this.receiver) {
          return;
        }
        const component: image.Component = await frame.getComponent(image.ComponentType.JPEG);
        const width: number = frame.size.width;
        const height: number = frame.size.height;
        const bytes: number = component.byteBuffer.byteLength;
        const rgba: boolean = this.choice?.frames.format === camera.CameraFormat.CAMERA_FORMAT_RGBA_8888;
        let stride: number = component.rowStride > 0 ? component.rowStride : width;
        if (rgba && stride < width * 4) {
          stride *= 4;  // a stride in pixels
        }
        // The chroma follows the luma's rows, which may be padded past the picture's height: the buffer is the luma
        // and half as much again.
        const chroma: number = rgba ? 0 : Math.max(height, Math.floor(bytes * 2 / (3 * stride))) * stride;
        if (!this.loggedFrame) {
          this.loggedFrame = true;
          hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d frames: %{public}dx%{public}d, stride %{public}d, ' +
            '%{public}d bytes, chroma at %{public}d', this.id, width, height, stride, bytes, chroma);
        }
        migohost.postCameraFrame(this.id, width, height, stride, chroma, component.byteBuffer,
          rgba ? FRAME_RGBA : FRAME_NV21);
      } finally {
        frame.release();
      }
    }).catch((e: Object) => {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d frame: %{public}s', this.id, reasonOf(e));
    });
  }

  // ---- photos ------------------------------------------------------------------------------------

  takePhoto(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const quality: string = stringIn(request, 'quality', 'normal');
    this.then(async () => {
      const photo: camera.PhotoOutput | null = this.photoOutput;
      if (this.destroyed) {
        reply.fail(DESTROYED);
        return;
      }
      if (this.suspended) {
        reply.fail(SUSPENDED);
        return;
      }
      if (photo === null || this.session === null) {
        reply.fail(NOT_READY);
        return;
      }
      const setting: camera.PhotoCaptureSetting = {
        quality: quality === 'high' ? camera.QualityLevel.QUALITY_LEVEL_HIGH :
          quality === 'low' ? camera.QualityLevel.QUALITY_LEVEL_LOW : camera.QualityLevel.QUALITY_LEVEL_MEDIUM
      };
      try {
        setting.rotation = photo.getPhotoRotation(displayDegrees());
      } catch (_e) {
        // The camera's own rotation.
      }
      this.photos.push(reply);
      try {
        await photo.capture(setting);
        hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: photo asked (quality %{public}d)', this.id,
          setting.quality ?? -1);
      } catch (e) {
        this.photos = this.photos.filter((r: MigoHostServiceReply) => r !== reply);
        reply.fail(reasonOf(e));
      }
    });
  }

  private photoArrived(e: BusinessError, taken: camera.Photo): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'camera %{public}d: photo arrived (%{public}s)', this.id,
      e === undefined || e === null ? 'ok' : reasonOf(e));
    const reply: MigoHostServiceReply | undefined = this.photos.shift();
    if (e !== undefined && e !== null && e.code !== undefined && e.code !== 0) {
      reply?.fail(reasonOf(e));
      return;
    }
    taken.main.getComponent(image.ComponentType.JPEG).then((component: image.Component) => {
      const path: string = this.staging('jpg');
      const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
      fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, component.byteBuffer);
      } finally {
        fileIo.closeSync(file);
      }
      return this.described(path);
    }).then((result: Record<string, Object>) => {
      reply?.succeed(result);
    }).catch((error: Object) => {
      reply?.fail(reasonOf(error));
    }).finally(() => {
      taken.release();
    });
  }

  /* The photo's path and its size as a viewer shows it: its pixels, turned by its EXIF orientation. */
  private async described(path: string): Promise<Record<string, Object>> {
    const source: image.ImageSource = image.createImageSource(path);
    try {
      const info: image.ImageInfo = await source.getImageInfo();
      let turned: boolean = false;
      try {
        const orientation: string = await source.getImageProperty(image.PropertyKey.ORIENTATION);
        turned = orientation.startsWith('Left') || orientation.startsWith('Right');
      } catch (_e) {
        // No EXIF orientation: the pixels are upright.
      }
      return {
        'tempImagePath': path,
        'width': turned ? info.size.height : info.size.width,
        'height': turned ? info.size.width : info.size.height
      };
    } finally {
      await source.release();
    }
  }

  // ---- zoom --------------------------------------------------------------------------------------

  setZoom(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const asked: number = numberIn(request, 'zoom', 1);
    this.then(async () => {
      const session: CameraSession | null = this.session;
      if (session === null) {
        reply.fail(this.destroyed ? DESTROYED : this.suspended ? SUSPENDED : NOT_READY);
        return;
      }
      try {
        // A camera that reports no range (the emulator's) zooms no further than 1.
        const range: number[] | undefined = session.getZoomRatioRange();
        const largest: number = range !== undefined && range.length > 1 ? range[1] : 1;
        const smallest: number = range !== undefined && range.length > 0 ? range[0] : 1;
        const zoom: number = Math.round(Math.min(Math.max(asked, 1, smallest), Math.max(largest, 1)) * 10) / 10;
        if (largest > 1) {
          session.setZoomRatio(zoom);
        }
        this.zoom = zoom;
        reply.succeed({ 'zoom': zoom });
      } catch (e) {
        reply.fail(reasonOf(e));
      }
    });
  }

  // ---- recording ---------------------------------------------------------------------------------

  startRecord(reply: MigoHostServiceReply): void {
    this.then(async () => {
      const choice: Choice | null = this.choice;
      if (this.destroyed || this.suspended || this.session === null || choice === null) {
        reply.fail(this.destroyed ? DESTROYED : this.suspended ? SUSPENDED : NOT_READY);
        return;
      }
      if (this.recording !== null) {
        reply.fail('already recording');
        return;
      }
      if (choice.video === null) {
        reply.fail('the camera does not record');
        return;
      }
      const video: camera.VideoProfile = choice.video;
      const path: string = this.staging('mp4');
      const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE |
      fileIo.OpenMode.TRUNC);
      let recorder: media.AVRecorder | null = null;
      try {
        recorder = await media.createAVRecorder();
        const front: boolean = this.position === 'front';
        const degrees: number = front ? (choice.device.cameraOrientation - displayDegrees() + 360) % 360 :
          (choice.device.cameraOrientation + displayDegrees()) % 360;
        const rate: number = Math.min(30, Math.max(1, video.frameRateRange.max > 0 ? video.frameRateRange.max : 30));
        const profile: media.AVRecorderProfile = {
          fileFormat: media.ContainerFormatType.CFT_MPEG_4,
          videoBitrate: Math.max(1000000, Math.round(video.size.width * video.size.height * rate * 0.1)),
          videoCodec: media.CodecMimeType.VIDEO_AVC,
          videoFrameWidth: video.size.width,
          videoFrameHeight: video.size.height,
          videoFrameRate: rate
        };
        const config: media.AVRecorderConfig = {
          videoSourceType: media.VideoSourceType.VIDEO_SOURCE_TYPE_SURFACE_YUV,
          profile: profile,
          url: `fd://${file.fd}`,
          metadata: { videoOrientation: String(degrees) }
        };
        if (this.microphone()) {
          config.audioSourceType = media.AudioSourceType.AUDIO_SOURCE_TYPE_MIC;
          profile.audioBitrate = 96000;
          profile.audioChannels = 1;
          profile.audioCodec = media.CodecMimeType.AUDIO_AAC;
          profile.audioSampleRate = 48000;
        }
        await recorder.prepare(config);
        const output: camera.VideoOutput = this.manager.createVideoOutput(video, await recorder.getInputSurface());
        this.recording = new Recording(recorder, output, file, path);
        await this.reconfigure();
        await output.start();
        await recorder.start();
        reply.succeed();
      } catch (e) {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'camera %{public}d recording: %{public}s', this.id, reasonOf(e));
        reply.fail(reasonOf(e));
        if (this.recording === null) {
          try {
            await recorder?.release();
          } catch (_e) {
            // Never prepared.
          }
          fileIo.closeSync(file);
          fileIo.unlink(path).catch(() => {});
        } else {
          await this.abandonRecording(true);
        }
      }
    });
  }

  stopRecord(reply: MigoHostServiceReply): void {
    this.then(async () => {
      const recording: Recording | null = this.recording;
      if (recording === null) {
        reply.fail(this.destroyed ? DESTROYED : this.suspended ? SUSPENDED : 'not recording');
        return;
      }
      this.recording = null;
      let failure: string = '';
      try {
        await recording.recorder.stop();
        await recording.output.stop();
      } catch (e) {
        failure = reasonOf(e);
      }
      // The output leaves the session before it is let go.
      if (!this.destroyed && !this.suspended) {
        try {
          await this.reconfigure();
        } catch (_e) {
          // Said by reconfigure; the recording is what is answered.
        }
      }
      await this.finishRecording(recording);
      if (failure.length > 0) {
        reply.fail(failure);
        return;
      }
      try {
        reply.succeed({ 'tempVideoPath': recording.path, 'tempThumbPath': await this.cover(recording.path) });
      } catch (e) {
        reply.fail(reasonOf(e));
      }
    });
  }

  /* The recorder, its output and its file let go. */
  private async finishRecording(recording: Recording): Promise<void> {
    try {
      await recording.recorder.release();
    } catch (_e) {
      // Released already.
    }
    try {
      await recording.output.release();
    } catch (_e) {
      // Released with the session.
    }
    try {
      fileIo.closeSync(recording.file);
    } catch (_e) {
      // Closed already.
    }
  }

  /* A recording that failed, or that the camera lost or content destroyed: stopped, and its file deleted. With
   * `keep`, the camera goes on without it: its output leaves the session before it is let go. */
  private async abandonRecording(keep: boolean = false): Promise<void> {
    const recording: Recording | null = this.recording;
    this.recording = null;
    if (recording === null) {
      return;
    }
    try {
      await recording.recorder.stop();
    } catch (_e) {
      // Not started.
    }
    if (keep && !this.suspended && !this.destroyed) {
      try {
        await this.reconfigure();
      } catch (_e) {
        // Said by reconfigure.
      }
    }
    await this.finishRecording(recording);
    fileIo.unlink(recording.path).catch(() => {});
  }

  /* The video's first frame as a JPEG beside it. */
  private async cover(path: string): Promise<string> {
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const generator: media.AVImageGenerator = await media.createAVImageGenerator();
      try {
        generator.fdSrc = { fd: file.fd };
        const frame: image.PixelMap = await generator.fetchFrameByTime(0,
          media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, { width: -1, height: -1 });
        const bytes: ArrayBuffer =
          await image.createImagePacker().packToData(frame, { format: 'image/jpeg', quality: 80 });
        const cover: string = this.staging('jpg');
        const out: fileIo.File = fileIo.openSync(cover, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
        fileIo.OpenMode.TRUNC);
        try {
          fileIo.writeSync(out.fd, bytes);
        } finally {
          fileIo.closeSync(out);
        }
        return cover;
      } finally {
        await generator.release();
      }
    } finally {
      fileIo.closeSync(file);
    }
  }
}

/* The cameras on screen, in the order they were created. */
@ObservedV2
export class MigoCameraStage {
  @Trace cameras: MigoCameraModel[] = [];
}

export const MIGO_CAMERA_STAGE: MigoCameraStage = new MigoCameraStage();

/* The picture's size along one side, as a share of the view: at least all of it, so the picture covers the view. */
function coverShare(m: MigoCameraModel, horizontal: boolean): string {
  if (m.shape <= 0 || m.width <= 0 || m.height <= 0) {
    return '100%';
  }
  const box: number = m.width / m.height;
  const share: number = horizontal ? Math.max(1, m.shape / box) : Math.max(1, box / m.shape);
  return `${share * 100}%`;
}

@ComponentV2
struct MigoCameraView {
  @Require @Param model: MigoCameraModel;

  build() {
    Stack() {
      XComponent({ type: XComponentType.SURFACE, controller: this.model.surface })
        .width(coverShare(this.model, true))
        .height(coverShare(this.model, false))
        .onLoad(() => {
          this.model.surfaceReady(this.model.surface.getXComponentSurfaceId());
        })
    }
    .position({ x: this.model.x, y: this.model.y })
    .width(this.model.width)
    .height(this.model.height)
    .backgroundColor(Color.Black)
    .clip(true)
  }
}

/* What the page lays over the game for createCamera's previews. Like MigoVideoOverlay, it takes no touch of its own. */
@ComponentV2
export struct MigoCameraOverlay {
  build() {
    Stack() {
      ForEach(MIGO_CAMERA_STAGE.cameras, (model: MigoCameraModel) => {
        MigoCameraView({ model: model })
      }, (model: MigoCameraModel) => String(model.id))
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

export class MigoCameras {
  private readonly cameras: Map<number, MigoCameraModel> = new Map<number, MigoCameraModel>();
  private readonly context: common.UIAbilityContext;
  private readonly granted: (permission: Permissions) => boolean;
  private staged: number = 0;

  constructor(context: common.UIAbilityContext, granted: (permission: Permissions) => boolean) {
    this.context = context;
    this.granted = granted;
  }

  /* A new path in the host's staging directory, on the session's volume so the engine can move it. */
  private stagingPath(extension: string): string {
    const directory: string = `${this.context.cacheDir}/migo-host`;
    if (!fileIo.accessSync(directory)) {
      fileIo.mkdirSync(directory, true);
    }
    this.staged++;
    return `${directory}/camera-${Date.now()}-${this.staged}.${extension}`;
  }

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    const id: number = numberIn(request, 'cameraId', -1);
    switch (method) {
      case MIGO_CAMERA_CREATE: {
        if (this.cameras.has(id)) {
          reply?.fail('camera exists');
          return;
        }
        if (!this.granted('ohos.permission.CAMERA')) {
          postHostServiceEvent(MIGO_HOST_SERVICE_CAMERA, MIGO_CAMERA_EVENT_AUTH_CANCEL, { 'cameraId': id });
          reply?.fail('auth deny');
          return;
        }
        let model: MigoCameraModel;
        try {
          model = new MigoCameraModel(id, request, this.context, (extension: string) => this.stagingPath(extension),
            () => this.granted('ohos.permission.MICROPHONE'), reply);
        } catch (e) {
          reply?.fail(reasonOf(e));
          return;
        }
        this.cameras.set(id, model);
        MIGO_CAMERA_STAGE.cameras = [...MIGO_CAMERA_STAGE.cameras, model];
        return;
      }
      case MIGO_CAMERA_DESTROY: {
        const model: MigoCameraModel | undefined = this.cameras.get(id);
        if (model !== undefined) {
          this.cameras.delete(id);
          model.release();
          MIGO_CAMERA_STAGE.cameras = MIGO_CAMERA_STAGE.cameras.filter((c: MigoCameraModel) => c !== model);
        }
        return;
      }
      case MIGO_CAMERA_SET:
        this.cameras.get(id)?.set(request);
        return;
      case MIGO_CAMERA_LISTEN_FRAME_CHANGE:
        this.cameras.get(id)?.listen(true);
        return;
      case MIGO_CAMERA_CLOSE_FRAME_CHANGE:
        this.cameras.get(id)?.listen(false);
        return;
      default:
        break;
    }
    if (reply === null) {
      return;
    }
    const model: MigoCameraModel | undefined = this.cameras.get(id);
    if (model === undefined) {
      reply.fail(DESTROYED);
      return;
    }
    switch (method) {
      case MIGO_CAMERA_TAKE_PHOTO:
        model.takePhoto(request, reply);
        return;
      case MIGO_CAMERA_START_RECORD:
        model.startRecord(reply);
        return;
      case MIGO_CAMERA_STOP_RECORD:
        model.stopRecord(reply);
        return;
      case MIGO_CAMERA_SET_ZOOM:
        model.setZoom(request, reply);
        return;
      default:
        reply.fail('not supported');
    }
  }

  /* The app is in front again. */
  resume(): void {
    this.cameras.forEach((model: MigoCameraModel) => {
      model.resume();
    });
  }
}
