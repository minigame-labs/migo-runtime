/*
 * What the OpenHarmony host answers itself: the services the system offers.
 *
 *   clipboard    the system pasteboard (reading it needs ohos.permission.READ_PASTEBOARD, which the system grants
 *                only by ACL; without it the system hands over an empty pasteboard, and getClipboardData fails as permission
 *                denied)
 *   interaction  toasts, loading indicators, modals (MigoPrompts) and the system's action menu
 *   screen       the window's brightness, orientation and privacy mode; screenshots and screen recording as the
 *                window and display report them
 *   permission   content's authorize(): the scope's system permissions asked of the player
 *   setting      the system settings pages, answered once the player is back in the game
 *   motion       the accelerometer, gyroscope, device motion and compass (MigoMotion)
 *   location     the system's location: precise, or its fastest fix for a fuzzy one (rounded by the engine)
 *   image        the system's pickers, save confirmation and a viewer (MigoImages)
 *   video        createVideo's players over the game (MigoVideos, shown in the page's MigoVideoOverlay)
 *   recorder     getRecorderManager's microphone, native (cpp/recorder.cpp): this checks content's options and forwards
 *   camera       createCamera's previews over the game, photos, video, zoom and frames (MigoCameras, shown in the
 *                page's MigoCameraOverlay)
 *   bluetooth    the adapter, scanning, pairing, iBeacons and BLE GATT as a central (MigoBluetooth)
 *   ble_peripheral  this device as a BLE peripheral: GATT servers and advertising (MigoBlePeripheral)
 *   scan_code    scanCode through the system's scanner and its album (MigoScanner)
 *
 * and the device callbacks: vibration, keeping the screen on, the game log. The reports the engine reads without
 * asking (battery, network, system switches, the app's authorisations) are MigoDeviceReports'.
 */

import {
  abilityAccessCtrl, ApplicationStateChangeCallback, bundleManager, common, PermissionRequestResult, Permissions, Want
} from '@kit.AbilityKit';
import { BusinessError, pasteboard, settings } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { display, promptAction, UIContext, window } from '@kit.ArkUI';
import { geoLocationManager } from '@kit.LocationKit';
import { vibrator } from '@kit.SensorServiceKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

import {
  hostServiceBit, MigoHostServiceProvider, MigoHostServiceReply, MigoHostServiceRequest, postHostServiceEvent
} from './MigoHostServices';
import {
  MIGO_CLIPBOARD_GET_CLIPBOARD_DATA, MIGO_CLIPBOARD_SET_CLIPBOARD_DATA, MIGO_HOST_SERVICE_CLIPBOARD,
  MIGO_HOST_SERVICE_BLE_PERIPHERAL, MIGO_HOST_SERVICE_BLUETOOTH, MIGO_HOST_SERVICE_IMAGE, MIGO_HOST_SERVICE_INTERACTION, MIGO_HOST_SERVICE_LOCATION, MIGO_HOST_SERVICE_MOTION, MIGO_HOST_SERVICE_PERMISSION,
  MIGO_HOST_SERVICE_SCREEN, MIGO_HOST_SERVICE_SETTING, MIGO_HOST_SERVICE_VIDEO, MIGO_LOCATION_GET_FUZZY_LOCATION, MIGO_LOCATION_GET_LOCATION,
  MIGO_MOTION_START_ACCELEROMETER, MIGO_MOTION_START_COMPASS, MIGO_MOTION_START_DEVICE_MOTION,
  MIGO_MOTION_START_GYROSCOPE, MIGO_MOTION_STOP_ACCELEROMETER, MIGO_MOTION_STOP_COMPASS,
  MIGO_MOTION_STOP_DEVICE_MOTION, MIGO_MOTION_STOP_GYROSCOPE,
  MIGO_INTERACTION_HIDE_LOADING, MIGO_INTERACTION_HIDE_TOAST, MIGO_INTERACTION_SHOW_ACTION_SHEET,
  MIGO_INTERACTION_SHOW_LOADING, MIGO_INTERACTION_SHOW_MODAL, MIGO_INTERACTION_SHOW_TOAST,
  MIGO_PERMISSION_REQUEST_SCOPE, MIGO_SCREEN_EVENT_DEVICE_ORIENTATION_CHANGE, MIGO_SCREEN_EVENT_RECORDING_STATE_CHANGE, MIGO_SCREEN_EVENT_USER_CAPTURE_SCREEN,
  MIGO_SCREEN_GET_BRIGHTNESS, MIGO_SCREEN_GET_RECORDING_STATE, MIGO_SCREEN_SET_BRIGHTNESS,
  MIGO_SCREEN_SET_DEVICE_ORIENTATION, MIGO_SCREEN_SET_VISUAL_EFFECT_ON_CAPTURE, MIGO_SCREEN_START_CAPTURE_OBSERVER,
  MIGO_SCREEN_START_RECORDING_OBSERVER, MIGO_SCREEN_STOP_CAPTURE_OBSERVER, MIGO_SCREEN_STOP_RECORDING_OBSERVER,
  MIGO_SETTING_OPEN_APP_AUTHORIZE_SETTING, MIGO_SETTING_OPEN_SETTING, MIGO_SETTING_OPEN_SYSTEM_BLUETOOTH_SETTING
} from './MigoHostServiceNumbers';
import { MigoCameras } from './MigoCameras';
import {
  MIGO_HOST_SERVICE_CAMERA, MIGO_HOST_SERVICE_RECORDER, MIGO_HOST_SERVICE_SCAN_CODE, MIGO_RECORDER_EVENT_ERROR, MIGO_RECORDER_PAUSE, MIGO_RECORDER_RESUME, MIGO_RECORDER_START,
  MIGO_RECORDER_STOP
} from './MigoHostServiceNumbers';
import {
  MIGO_SENSOR_ACCELEROMETER, MIGO_SENSOR_COMPASS, MIGO_SENSOR_DEVICE_MOTION, MIGO_SENSOR_GYROSCOPE, MigoMotion
} from './MigoMotion';
import { MigoBlePeripheral } from './MigoBlePeripheral';
import { MigoBluetooth } from './MigoBluetooth';
import { MigoImages } from './MigoImages';
import { MigoScanner } from './MigoScanner';
import { MigoVideos } from './MigoVideos';
import { MigoIndicator, MigoModalOptions, showModal } from './MigoPrompts';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const GAME_LOG_TAG: string = 'migo-gamelog';

/* include/migo/host_services.h */
const MIGO_SCOPE_USER_LOCATION: number = 1;
const MIGO_SCOPE_USER_LOCATION_BACKGROUND: number = 2;
const MIGO_SCOPE_RECORD: number = 7;
const MIGO_SCOPE_WRITE_PHOTOS_ALBUM: number = 8;
const MIGO_SCOPE_CAMERA: number = 9;
const MIGO_SCOPE_BLUETOOTH: number = 10;
const MIGO_SCOPE_ADD_PHONE_CALENDAR: number = 12;
const MIGO_SCOPE_STATE_GRANTED: number = 1;
const MIGO_SCOPE_STATE_DENIED: number = 2;
/* include/migo/session.h */
const MIGO_VIBRATION_SHORT_LIGHT: number = 0;
const MIGO_VIBRATION_SHORT_MEDIUM: number = 1;
const MIGO_VIBRATION_LONG: number = 3;

/* The system permissions a scope stands for; a scope granted when any of them is. */
const SCOPE_PERMISSIONS: Map<number, Permissions[]> = new Map<number, Permissions[]>([
  [MIGO_SCOPE_USER_LOCATION, ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION']],
  [MIGO_SCOPE_RECORD, ['ohos.permission.MICROPHONE']],
  [MIGO_SCOPE_CAMERA, ['ohos.permission.CAMERA']],
  [MIGO_SCOPE_BLUETOOTH, ['ohos.permission.ACCESS_BLUETOOTH']],
  [MIGO_SCOPE_ADD_PHONE_CALENDAR, ['ohos.permission.READ_CALENDAR', 'ohos.permission.WRITE_CALENDAR']],
]);

/* The system settings application, by vendor: HarmonyOS's, then OpenHarmony's. */
const SETTINGS_ABILITIES: string[][] = [
  ['com.huawei.hmos.settings', 'com.huawei.hmos.settings.MainAbility'],
  ['com.ohos.settings', 'com.ohos.settings.MainAbility'],
];

function stringOf(request: MigoHostServiceRequest, key: string, fallback: string): string {
  const value: Object | undefined = request[key];
  return typeof value === 'string' ? value as string : fallback;
}

function numberOf(request: MigoHostServiceRequest, key: string, fallback: number): number {
  const value: Object | undefined = request[key];
  return typeof value === 'number' && Number.isFinite(value as number) ? value as number : fallback;
}

function boolOf(request: MigoHostServiceRequest, key: string, fallback: boolean): boolean {
  const value: Object | undefined = request[key];
  return typeof value === 'boolean' ? value as boolean : fallback;
}

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  return error.message !== undefined && error.message.length > 0 ? error.message : String(e);
}

export class MigoBuiltInHostServices implements MigoHostServiceProvider {
  private readonly context: common.UIAbilityContext;
  private readonly ui: UIContext;
  private readonly indicator: MigoIndicator;
  private readonly motion: MigoMotion = new MigoMotion();
  private readonly images: MigoImages;
  private readonly videos: MigoVideos = new MigoVideos();
  private readonly cameras: MigoCameras;
  private readonly scanner: MigoScanner;
  private readonly bluetooth: MigoBluetooth;
  private readonly peripheral: MigoBlePeripheral;
  private readonly atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  private screenshotListener: (() => void) | null = null;
  private recordingListener: ((captured: boolean) => void) | null = null;
  /* Called whenever a permission may have changed: asked (with the ones the player refused), or the player back
   * from the settings. */
  private readonly onPermissionsChanged: (refused: Permissions[]) => void;

  constructor(context: common.UIAbilityContext, ui: UIContext, onPermissionsChanged: (refused: Permissions[]) => void) {
    this.context = context;
    this.ui = ui;
    this.indicator = new MigoIndicator(ui);
    this.images = new MigoImages(context, ui);
    this.cameras = new MigoCameras(context, (permission: Permissions) => this.granted(permission));
    this.scanner = new MigoScanner(context);
    this.bluetooth = new MigoBluetooth(context);
    this.peripheral = new MigoBlePeripheral(() => this.bluetooth.isOpen());
    this.observeOrientation();
    this.onPermissionsChanged = onPermissionsChanged;
  }

  services(): number {
    let builtIn: number = 0;
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_CLIPBOARD);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_INTERACTION);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_SCREEN);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_PERMISSION);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_SETTING);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_MOTION);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_LOCATION);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_IMAGE);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_VIDEO);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_RECORDER);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_CAMERA);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_BLUETOOTH);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_BLE_PERIPHERAL);
    builtIn |= hostServiceBit(MIGO_HOST_SERVICE_SCAN_CODE);
    return builtIn;
  }

  call(service: number, method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    switch (service) {
      case MIGO_HOST_SERVICE_CLIPBOARD:
        this.clipboard(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_INTERACTION:
        this.interaction(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_SCREEN:
        this.screen(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_PERMISSION:
        this.permission(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_SETTING:
        this.setting(method, reply);
        return;
      case MIGO_HOST_SERVICE_MOTION:
        this.motionCall(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_LOCATION:
        this.location(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_IMAGE:
        this.images.call(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_VIDEO:
        this.videos.call(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_RECORDER:
        this.recorder(method, request);
        return;
      case MIGO_HOST_SERVICE_CAMERA:
        this.cameras.call(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_BLUETOOTH:
        this.bluetooth.call(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_BLE_PERIPHERAL:
        this.peripheral.call(method, request, reply);
        return;
      case MIGO_HOST_SERVICE_SCAN_CODE:
        this.scanner.call(method, request, reply);
        return;
      default:
        reply?.fail('not supported');
    }
  }

  /* The device callbacks, installed with the services. */
  installDeviceHandlers(): number {
    return migohost.setDeviceHandlers(
      (kind: number) => {
        this.vibrate(kind);
      },
      (on: boolean) => {
        this.keepScreenOn(on);
      },
      (entry: string) => {
        hilog.info(LOG_DOMAIN, GAME_LOG_TAG, '%{public}s', entry);
      });
  }

  // ---- clipboard ------------------------------------------------------------------------------

  private clipboard(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    if (method === MIGO_CLIPBOARD_SET_CLIPBOARD_DATA) {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, stringOf(request, 'data', ''));
      board.setData(data).then(() => {
        reply?.succeed();
      }).catch((e: BusinessError) => {
        reply?.fail(reasonOf(e));
      });
      return;
    }
    if (method === MIGO_CLIPBOARD_GET_CLIPBOARD_DATA) {
      board.getData().then((data: pasteboard.PasteData) => {
        // Without READ_PASTEBOARD the system hands an app an empty pasteboard rather than an error (measured on
        // the API 20 emulator): content set text and read back "". An empty answer is only true when the system
        // says there is nothing there.
        if (data.getRecordCount() === 0 && this.pasteboardHasData(board)) {
          reply?.fail('permission denied: reading the system pasteboard needs ohos.permission.READ_PASTEBOARD');
          return;
        }
        const text: string = data.getRecordCount() > 0 ? data.getPrimaryText() : '';
        const result: Record<string, Object> = { 'data': text === undefined || text === null ? '' : text };
        reply?.succeed(result);
      }).catch((e: BusinessError) => {
        reply?.fail(reasonOf(e));
      });
      return;
    }
    reply?.fail('not supported');
  }

  private pasteboardHasData(board: pasteboard.SystemPasteboard): boolean {
    try {
      return board.hasDataSync();
    } catch (_e) {
      return false;
    }
  }

  // ---- interaction ----------------------------------------------------------------------------

  private interaction(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    switch (method) {
      case MIGO_INTERACTION_SHOW_TOAST:
        this.indicator.show(stringOf(request, 'title', ''), stringOf(request, 'icon', 'success'),
          stringOf(request, 'image', ''), boolOf(request, 'mask', false),
          Math.max(0, numberOf(request, 'duration', 1500)));
        return;
      case MIGO_INTERACTION_HIDE_TOAST:
        this.indicator.hide(false);
        return;
      case MIGO_INTERACTION_SHOW_LOADING:
        this.indicator.show(stringOf(request, 'title', ''), 'loading', '', boolOf(request, 'mask', false), -1);
        return;
      case MIGO_INTERACTION_HIDE_LOADING:
        this.indicator.hide(true);
        return;
      case MIGO_INTERACTION_SHOW_MODAL:
        this.modal(request, reply);
        return;
      case MIGO_INTERACTION_SHOW_ACTION_SHEET:
        this.actionSheet(request, reply);
        return;
      default:
        reply?.fail('not supported');
    }
  }

  private modal(request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    const options: MigoModalOptions = new MigoModalOptions();
    options.title = stringOf(request, 'title', options.title);
    options.content = stringOf(request, 'content', options.content);
    options.editable = boolOf(request, 'editable', options.editable);
    options.placeholderText = stringOf(request, 'placeholderText', options.placeholderText);
    options.showCancel = boolOf(request, 'showCancel', options.showCancel);
    options.cancelText = stringOf(request, 'cancelText', options.cancelText);
    options.cancelColor = stringOf(request, 'cancelColor', options.cancelColor);
    options.confirmText = stringOf(request, 'confirmText', options.confirmText);
    options.confirmColor = stringOf(request, 'confirmColor', options.confirmColor);
    showModal(this.ui, options, (confirm: boolean, text: string) => {
      const result: Record<string, Object> = { 'confirm': confirm, 'cancel': !confirm };
      if (options.editable) {
        result['content'] = text;
      }
      reply?.succeed(result);
    }, (reason: string) => {
      reply?.fail(reason);
    });
  }

  private actionSheet(request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    const items: Object | undefined = request['itemList'];
    if (!Array.isArray(items) || (items as Object[]).length === 0) {
      reply?.fail('parameter error: itemList should not be empty');
      return;
    }
    const color: string = stringOf(request, 'itemColor', '#000000');
    const buttons: promptAction.Button[] = [];
    for (const item of items as Object[]) {
      const button: promptAction.Button = { text: String(item), color: color };
      buttons.push(button);
    }
    // The system's menu holds up to six items, as content's itemList does.
    if (buttons.length > 6) {
      reply?.fail('parameter error: itemList should not be large than 6');
      return;
    }
    this.ui.getPromptAction().showActionMenu({
      title: stringOf(request, 'alertText', ''),
      buttons: buttons as [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?]
    }).then((answer) => {
      const result: Record<string, Object> = { 'tapIndex': answer.index };
      reply?.succeed(result);
    }).catch((_e: BusinessError) => {
      // Dismissed without a choice.
      reply?.fail('cancel');
    });
  }

  // ---- screen ---------------------------------------------------------------------------------

  private screen(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    switch (method) {
      case MIGO_SCREEN_GET_BRIGHTNESS:
        this.getBrightness(reply);
        return;
      case MIGO_SCREEN_SET_BRIGHTNESS: {
        const value: number = numberOf(request, 'value', NaN);
        if (!(value >= 0 && value <= 1)) {
          reply?.fail('invalid value');
          return;
        }
        this.withWindow(reply, (win: window.Window) => win.setWindowBrightness(value));
        return;
      }
      case MIGO_SCREEN_SET_DEVICE_ORIENTATION: {
        const value: string = stringOf(request, 'value', '');
        if (value !== 'portrait' && value !== 'landscape') {
          reply?.fail('invalid value');
          return;
        }
        const orientation: window.Orientation =
          value === 'portrait' ? window.Orientation.PORTRAIT : window.Orientation.LANDSCAPE;
        this.withWindow(reply, (win: window.Window) => win.setPreferredOrientation(orientation));
        return;
      }
      case MIGO_SCREEN_START_CAPTURE_OBSERVER:
        this.observeScreenshots(true);
        return;
      case MIGO_SCREEN_STOP_CAPTURE_OBSERVER:
        this.observeScreenshots(false);
        return;
      case MIGO_SCREEN_GET_RECORDING_STATE: {
        try {
          const result: Record<string, Object> = { 'state': display.isCaptured() ? 'on' : 'off' };
          reply?.succeed(result);
        } catch (e) {
          reply?.fail(reasonOf(e));
        }
        return;
      }
      case MIGO_SCREEN_START_RECORDING_OBSERVER:
        this.observeRecording(true);
        return;
      case MIGO_SCREEN_STOP_RECORDING_OBSERVER:
        this.observeRecording(false);
        return;
      case MIGO_SCREEN_SET_VISUAL_EFFECT_ON_CAPTURE: {
        const effect: string = stringOf(request, 'visualEffect', '');
        if (effect !== 'none' && effect !== 'hidden') {
          reply?.fail('invalid visualEffect');
          return;
        }
        this.withWindow(reply, (win: window.Window) => win.setWindowPrivacyMode(effect === 'hidden'));
        return;
      }
      default:
        // setEnableDebug: this host has no debugging aids to show.
        reply?.fail('not supported');
    }
  }

  /* The screen's orientation, posted whenever it turns -- whether content asked (setDeviceOrientation) or the player
   * turned the device -- as the header says every host posts it. */
  private orientation: string = '';

  private observeOrientation(): void {
    const report = (): void => {
      let value: string;
      try {
        const orientation: display.Orientation = display.getDefaultDisplaySync().orientation;
        // The display turned 270 degrees clockwise is what the window's LANDSCAPE asks for (measured on the API 20
        // emulator): a device turned a quarter counter-clockwise, which is the reference's "landscape" and Android's
        // ROTATION_90. A quarter clockwise is "landscapeReverse"; upside down is still portrait to content.
        value = orientation === display.Orientation.LANDSCAPE_INVERTED ? 'landscape' :
          orientation === display.Orientation.LANDSCAPE ? 'landscapeReverse' : 'portrait';
      } catch (_e) {
        return;
      }
      if (value === this.orientation) {
        return;
      }
      const first: boolean = this.orientation.length === 0;
      this.orientation = value;
      // The orientation the game starts in is the window's shape, which the engine knows: only a turn is news.
      if (!first) {
        const payload: Record<string, Object> = { 'value': value };
        postHostServiceEvent(MIGO_HOST_SERVICE_SCREEN, MIGO_SCREEN_EVENT_DEVICE_ORIENTATION_CHANGE, payload);
      }
    };
    report();
    try {
      display.on('change', () => {
        report();
      });
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'orientation not observed: %{public}s', reasonOf(e));
    }
  }

  private getBrightness(reply: MigoHostServiceReply | null): void {
    window.getLastWindow(this.context).then((win: window.Window) => {
      const own: number = win.getWindowProperties().brightness;
      if (own >= 0 && own <= 1) {
        const result: Record<string, Object> = { 'value': own };
        reply?.succeed(result);
        return;
      }
      // The window follows the system: its brightness, 0 to 255.
      const system: number = Number(settings.getValueSync(this.context, settings.display.SCREEN_BRIGHTNESS_STATUS,
        '-1'));
      if (system >= 0 && system <= 255) {
        const result: Record<string, Object> = { 'value': system / 255 };
        reply?.succeed(result);
      } else {
        reply?.fail('the screen brightness is not available');
      }
    }).catch((e: BusinessError) => {
      reply?.fail(reasonOf(e));
    });
  }

  private withWindow(reply: MigoHostServiceReply | null, action: (win: window.Window) => Promise<void>): void {
    window.getLastWindow(this.context).then((win: window.Window) => action(win)).then(() => {
      reply?.succeed();
    }).catch((e: BusinessError) => {
      reply?.fail(reasonOf(e));
    });
  }

  private observeScreenshots(on: boolean): void {
    window.getLastWindow(this.context).then((win: window.Window) => {
      if (on && this.screenshotListener === null) {
        const listener = (): void => {
          postHostServiceEvent(MIGO_HOST_SERVICE_SCREEN, MIGO_SCREEN_EVENT_USER_CAPTURE_SCREEN, {});
        };
        this.screenshotListener = listener;
        win.on('screenshot', listener);
      } else if (!on && this.screenshotListener !== null) {
        win.off('screenshot', this.screenshotListener);
        this.screenshotListener = null;
      }
    }).catch((e: BusinessError) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'screenshot observer: %{public}s', reasonOf(e));
    });
  }

  private observeRecording(on: boolean): void {
    try {
      if (on && this.recordingListener === null) {
        const listener = (captured: boolean): void => {
          const payload: Record<string, Object> = { 'state': captured ? 'on' : 'off' };
          postHostServiceEvent(MIGO_HOST_SERVICE_SCREEN, MIGO_SCREEN_EVENT_RECORDING_STATE_CHANGE, payload);
        };
        display.on('captureStatusChange', listener);
        this.recordingListener = listener;
      } else if (!on && this.recordingListener !== null) {
        display.off('captureStatusChange', this.recordingListener);
        this.recordingListener = null;
      }
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'recording observer: %{public}s', reasonOf(e));
    }
  }

  // ---- permission -----------------------------------------------------------------------------

  private permission(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (method !== MIGO_PERMISSION_REQUEST_SCOPE) {
      reply?.fail('not supported');
      return;
    }
    const scope: number = numberOf(request, 'scopeId', -1);
    if (scope === MIGO_SCOPE_WRITE_PHOTOS_ALBUM) {
      // Saving to the gallery goes through the system's own confirmation each time; there is nothing to grant.
      this.decide(scope, true, reply);
      return;
    }
    const permissions: Permissions[] | undefined = SCOPE_PERMISSIONS.get(scope);
    if (permissions === undefined) {
      // Background location is granted only in the system settings, and the rest are not the system's to grant.
      if (scope === MIGO_SCOPE_USER_LOCATION_BACKGROUND &&
        this.granted('ohos.permission.LOCATION_IN_BACKGROUND')) {
        this.decide(scope, true, reply);
        return;
      }
      reply?.fail('auth deny');
      return;
    }
    this.atManager.requestPermissionsFromUser(this.context, permissions)
      .then((result: PermissionRequestResult) => {
        const granted: boolean = result.authResults.some((status: number) => status === 0);
        const refused: Permissions[] = permissions.filter((_p: Permissions, i: number) => result.authResults[i] !== 0);
        this.decide(scope, granted, reply, refused);
      }).catch((e: BusinessError) => {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'permission request failed: %{public}s', reasonOf(e));
        reply?.fail(reasonOf(e));
      });
  }

  /* Record the decision, then answer: content acting on a grant finds it recorded. */
  private decide(scope: number, granted: boolean, reply: MigoHostServiceReply | null,
    refused: Permissions[] = []): void {
    migohost.setScopeState(scope, granted ? MIGO_SCOPE_STATE_GRANTED : MIGO_SCOPE_STATE_DENIED);
    this.onPermissionsChanged(refused);
    if (granted) {
      reply?.succeed();
    } else {
      reply?.fail('auth deny');
    }
  }

  /* Whether this app holds `permission` now. */
  granted(permission: Permissions): boolean {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return this.atManager.checkAccessTokenSync(info.appInfo.accessTokenId, permission) ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_e) {
      return false;
    }
  }

  /* The app is in front again: a camera the system took away opens again. */
  resumeCameras(): void {
    this.cameras.resume();
  }

  /* Report every scope the system decides, as it stands now: after the player was in the settings. */
  refreshScopeStates(): void {
    SCOPE_PERMISSIONS.forEach((permissions: Permissions[], scope: number) => {
      if (permissions.some((permission: Permissions) => this.granted(permission))) {
        migohost.setScopeState(scope, MIGO_SCOPE_STATE_GRANTED);
      }
    });
  }

  // ---- setting --------------------------------------------------------------------------------

  private setting(method: number, reply: MigoHostServiceReply | null): void {
    let uri: string;
    switch (method) {
      case MIGO_SETTING_OPEN_SETTING:
      case MIGO_SETTING_OPEN_APP_AUTHORIZE_SETTING:
        uri = 'application_info_entry';
        break;
      case MIGO_SETTING_OPEN_SYSTEM_BLUETOOTH_SETTING:
        uri = 'bluetooth_entry';
        break;
      default:
        reply?.fail('not supported');
        return;
    }
    this.openSettings(uri, 0, reply);
  }

  /* Open the settings page and answer once the player is back in the game. */
  private openSettings(uri: string, vendor: number, reply: MigoHostServiceReply | null): void {
    if (vendor >= SETTINGS_ABILITIES.length) {
      reply?.fail('the system settings could not be opened');
      return;
    }
    const want: Want = {
      bundleName: SETTINGS_ABILITIES[vendor][0],
      abilityName: SETTINGS_ABILITIES[vendor][1],
      uri: uri,
      parameters: { 'pushParams': this.context.abilityInfo.bundleName }
    };
    const app: common.ApplicationContext = this.context.getApplicationContext();
    const back: ApplicationStateChangeCallback = {
      onApplicationForeground: () => {
        app.off('applicationStateChange', back);
        this.refreshScopeStates();
        this.onPermissionsChanged([]);
        reply?.succeed();
      },
      onApplicationBackground: () => {
      }
    };
    app.on('applicationStateChange', back);
    this.context.startAbility(want).catch((e: BusinessError) => {
      app.off('applicationStateChange', back);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'settings at %{public}s: %{public}s', SETTINGS_ABILITIES[vendor][0],
        reasonOf(e));
      this.openSettings(uri, vendor + 1, reply);
    });
  }

  // ---- recorder -------------------------------------------------------------------------------

  /* Every recorder method is a command, heard back through events: an option content got wrong is the ERROR event the
   * other hosts post, before anything is recorded. */
  private recorder(method: number, request: MigoHostServiceRequest): void {
    const id: number = numberOf(request, 'recordingId', 0);
    if (method === MIGO_RECORDER_PAUSE) {
      migohost.recorderPause(id);
      return;
    }
    if (method === MIGO_RECORDER_RESUME) {
      migohost.recorderResume(id);
      return;
    }
    if (method === MIGO_RECORDER_STOP) {
      migohost.recorderStop(id);
      return;
    }
    if (method !== MIGO_RECORDER_START) {
      return;
    }
    const duration: number = numberOf(request, 'duration', 60000);
    const rate: number = numberOf(request, 'sampleRate', 8000);
    const channels: number = numberOf(request, 'numberOfChannels', 2);
    const bitRate: number = numberOf(request, 'encodeBitRate', 48000);
    const frameKb: number = numberOf(request, 'frameSize', 0);
    const format: string = stringOf(request, 'format', 'aac').toLowerCase();
    // The sample rates the reference lists.
    const rates: number[] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000];
    const valid: boolean = ['aac', 'mp3', 'wav', 'pcm'].includes(format) && rates.includes(rate) &&
      (channels === 1 || channels === 2) && bitRate > 0 && duration >= 1 && duration <= 600000 && frameKb >= 0 &&
      frameKb <= 1024 && Number.isInteger(frameKb) && id >= 1;
    if (!valid) {
      postHostServiceEvent(MIGO_HOST_SERVICE_RECORDER, MIGO_RECORDER_EVENT_ERROR,
        { 'recordingId': id, 'errMsg': 'recorderManager.start:fail invalid audio parameters' });
      return;
    }
    // Into the host's staging directory, on the session's volume: the engine moves the file it is handed.
    const directory: string = `${this.context.cacheDir}/migo-host`;
    try {
      if (!fileIo.accessSync(directory)) {
        fileIo.mkdirSync(directory, true);
      }
    } catch (e) {
      postHostServiceEvent(MIGO_HOST_SERVICE_RECORDER, MIGO_RECORDER_EVENT_ERROR,
        { 'recordingId': id, 'errMsg': `recorderManager.start:fail ${reasonOf(e)}` });
      return;
    }
    migohost.recorderStart(id, duration, rate, channels, bitRate, format, frameKb * 1024, directory);
  }

  // ---- motion ---------------------------------------------------------------------------------

  private motionCall(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    // Each sensor's start and stop, in the order the header numbers them.
    const sensors: number[][] = [
      [MIGO_MOTION_START_ACCELEROMETER, MIGO_MOTION_STOP_ACCELEROMETER, MIGO_SENSOR_ACCELEROMETER],
      [MIGO_MOTION_START_GYROSCOPE, MIGO_MOTION_STOP_GYROSCOPE, MIGO_SENSOR_GYROSCOPE],
      [MIGO_MOTION_START_COMPASS, MIGO_MOTION_STOP_COMPASS, MIGO_SENSOR_COMPASS],
      [MIGO_MOTION_START_DEVICE_MOTION, MIGO_MOTION_STOP_DEVICE_MOTION, MIGO_SENSOR_DEVICE_MOTION],
    ];
    for (const entry of sensors) {
      if (method === entry[1]) {
        this.motion.stop(entry[2]);
        return;
      }
      if (method !== entry[0]) {
        continue;
      }
      const missing: string = this.motion.missing(entry[2]);
      if (missing.length > 0) {
        reply?.fail(missing);
        return;
      }
      try {
        this.motion.start(entry[2], stringOf(request, 'interval', 'normal'));
        reply?.succeed();
      } catch (e) {
        reply?.fail(reasonOf(e));
      }
      return;
    }
    reply?.fail('not supported');
  }

  // ---- location -------------------------------------------------------------------------------

  private location(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (method !== MIGO_LOCATION_GET_LOCATION && method !== MIGO_LOCATION_GET_FUZZY_LOCATION) {
      reply?.fail('not supported');
      return;
    }
    const fuzzy: boolean = method === MIGO_LOCATION_GET_FUZZY_LOCATION;
    const precise: boolean = !fuzzy && boolOf(request, 'isHighAccuracy', false);
    // A precise fix may take as long as content allows (highAccuracyExpireTime, ms); the system's default otherwise.
    const timeout: number = precise ? Math.max(1000, numberOf(request, 'highAccuracyExpireTime', 10000)) : 10000;
    const options: geoLocationManager.SingleLocationRequest = {
      locatingPriority: precise ? geoLocationManager.LocatingPriority.PRIORITY_ACCURACY :
        geoLocationManager.LocatingPriority.PRIORITY_LOCATING_SPEED,
      locatingTimeoutMs: timeout
    };
    try {
      if (!geoLocationManager.isLocationEnabled()) {
        reply?.fail('the location service is off');
        return;
      }
    } catch (e) {
      reply?.fail(reasonOf(e));
      return;
    }
    geoLocationManager.getCurrentLocation(options).then((where: geoLocationManager.Location) => {
      const result: Record<string, Object> = { 'latitude': where.latitude, 'longitude': where.longitude };
      if (!fuzzy) {
        result['speed'] = where.speed;
        result['accuracy'] = where.accuracy;
        result['altitude'] = where.altitude;
        result['verticalAccuracy'] = where.altitudeAccuracy ?? 0;
        result['horizontalAccuracy'] = where.accuracy;
      }
      reply?.succeed(result);
    }).catch((e: BusinessError) => {
      reply?.fail(reasonOf(e));
    });
  }

  // ---- device callbacks -----------------------------------------------------------------------

  private vibrate(kind: number): void {
    const attribute: vibrator.VibrateAttribute = { usage: 'physicalFeedback' };
    let effect: vibrator.VibrateEffect;
    if (kind === MIGO_VIBRATION_LONG) {
      // vibrateLong: 400 ms.
      effect = { type: 'time', duration: 400 };
    } else if (this.supportsTick()) {
      // vibrateShort: the system's short tick, at the intensity content asked for.
      const intensity: number = kind === MIGO_VIBRATION_SHORT_LIGHT ? 30 :
        kind === MIGO_VIBRATION_SHORT_MEDIUM ? 65 : 100;
      effect = { type: 'preset', effectId: 'haptic.clock.timer', count: 1, intensity: intensity };
    } else {
      effect = { type: 'time', duration: 15 };
    }
    vibrator.startVibration(effect, attribute).catch((e: BusinessError) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'vibration failed: %{public}s', reasonOf(e));
    });
  }

  private supportsTick(): boolean {
    try {
      return vibrator.isSupportEffectSync('haptic.clock.timer');
    } catch (_e) {
      return false;
    }
  }

  private keepScreenOn(on: boolean): void {
    window.getLastWindow(this.context).then((win: window.Window) => win.setWindowKeepScreenOn(on))
      .catch((e: BusinessError) => {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'keep screen on failed: %{public}s', reasonOf(e));
      });
  }
}
