/*
 * Bluetooth as a central (MIGO_HOST_SERVICE_BLUETOOTH): the adapter, scanning, pairing, iBeacons and BLE GATT, through
 * the system's Bluetooth kit (access, ble, connection). Every call is answered once what it asked has happened -- a
 * connection made and its services discovered, a write acknowledged, an RSSI read -- and a failure carries the
 * common mini-game platform's code and words, as the Linux and Windows hosts give them (10000 not init, 10001 not
 * available, ... -1 already connect; iBeacons 11000-11006). Binary values cross as lower-case hex; a characteristic's
 * value, read or notified, goes to the session typed (postBleCharacteristicValue).
 *
 * Device discovery and beacon discovery share one BLE scan: the system has one scan an app subscribes to.
 */

import { abilityAccessCtrl, bundleManager, common, PermissionRequestResult } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { access, ble, connection, constant } from '@kit.ConnectivityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

import { MigoHostServiceReply, MigoHostServiceRequest, postHostServiceEvent } from './MigoHostServices';
import {
  MIGO_BLUETOOTH_CLOSE_ADAPTER, MIGO_BLUETOOTH_CLOSE_BLE_CONNECTION, MIGO_BLUETOOTH_CREATE_BLE_CONNECTION,
  MIGO_BLUETOOTH_EVENT_ADAPTER_STATE_CHANGE, MIGO_BLUETOOTH_EVENT_BEACON_SERVICE_CHANGE,
  MIGO_BLUETOOTH_EVENT_BEACON_UPDATE, MIGO_BLUETOOTH_EVENT_BLE_CONNECTION_STATE_CHANGE,
  MIGO_BLUETOOTH_EVENT_BLE_MTU_CHANGE, MIGO_BLUETOOTH_EVENT_DEVICE_FOUND, MIGO_BLUETOOTH_GET_ADAPTER_STATE,
  MIGO_BLUETOOTH_GET_BEACONS, MIGO_BLUETOOTH_GET_BLE_DEVICE_CHARACTERISTICS, MIGO_BLUETOOTH_GET_BLE_DEVICE_RSSI,
  MIGO_BLUETOOTH_GET_BLE_DEVICE_SERVICES, MIGO_BLUETOOTH_GET_BLE_MTU, MIGO_BLUETOOTH_GET_CONNECTED_DEVICES,
  MIGO_BLUETOOTH_GET_DEVICES, MIGO_BLUETOOTH_IS_DEVICE_PAIRED, MIGO_BLUETOOTH_MAKE_PAIR,
  MIGO_BLUETOOTH_NOTIFY_BLE_CHARACTERISTIC_VALUE_CHANGE, MIGO_BLUETOOTH_OPEN_ADAPTER,
  MIGO_BLUETOOTH_READ_BLE_CHARACTERISTIC_VALUE, MIGO_BLUETOOTH_SET_BLE_MTU, MIGO_BLUETOOTH_START_BEACON_DISCOVERY,
  MIGO_BLUETOOTH_START_DEVICES_DISCOVERY, MIGO_BLUETOOTH_STOP_BEACON_DISCOVERY, MIGO_BLUETOOTH_STOP_DEVICES_DISCOVERY,
  MIGO_BLUETOOTH_WRITE_BLE_CHARACTERISTIC_VALUE, MIGO_HOST_SERVICE_BLUETOOTH
} from './MigoHostServiceNumbers';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';

const NOT_OPENED: number = 10000;
const UNAVAILABLE: number = 10001;
const NO_DEVICE: number = 10002;
const CONNECTION_FAILED: number = 10003;
const NO_SERVICE: number = 10004;
const NO_CHARACTERISTIC: number = 10005;
const NOT_CONNECTED: number = 10006;
const NOT_SUPPORTED: number = 10007;
const SYSTEM_ERROR: number = 10008;
const TIMED_OUT: number = 10012;
const INVALID_DATA: number = 10013;
const ALREADY_CONNECTED: number = -1;
const BEACON_UNSUPPORTED: number = 11000;
const BEACON_BLUETOOTH_UNAVAILABLE: number = 11001;
const BEACON_ALREADY_STARTED: number = 11003;
const BEACON_NOT_STARTED: number = 11004;
const BEACON_INVALID_DATA: number = 11006;
/* The ATT default, before any exchange. */
const DEFAULT_MTU: number = 23;
const BASE_UUID_TAIL: string = '-0000-1000-8000-00805F9B34FB';

function wordsOf(code: number): string {
  switch (code) {
    case NOT_OPENED:
      return 'not init';
    case UNAVAILABLE:
      return 'not available';
    case NO_DEVICE:
      return 'no device';
    case CONNECTION_FAILED:
      return 'connection fail';
    case NO_SERVICE:
      return 'no service';
    case NO_CHARACTERISTIC:
      return 'no characteristic';
    case NOT_CONNECTED:
      return 'no connection';
    case NOT_SUPPORTED:
      return 'property not support';
    case TIMED_OUT:
      return 'operate time out';
    case INVALID_DATA:
      return 'invalid data';
    case ALREADY_CONNECTED:
      return 'already connect';
    case BEACON_UNSUPPORTED:
      return 'unsupport';
    case BEACON_BLUETOOTH_UNAVAILABLE:
      return 'bluetooth service is unavailable';
    case BEACON_ALREADY_STARTED:
      return 'already start';
    case BEACON_NOT_STARTED:
      return 'not startBeaconDiscovery';
    case BEACON_INVALID_DATA:
      return 'invalid data';
    default:
      return 'system error';
  }
}

function fail(reply: MigoHostServiceReply, code: number): void {
  reply.fail(wordsOf(code), code);
}

function hexOf(buffer: ArrayBuffer, from: number = 0, to: number = -1): string {
  const bytes: Uint8Array = new Uint8Array(buffer);
  const end: number = to < 0 ? bytes.length : to;
  let out: string = '';
  for (let i = from; i < end; i++) {
    out += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
  }
  return out;
}

function bufferOf(hex: string): ArrayBuffer | null {
  if (hex.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(hex)) {
    return null;
  }
  const bytes: Uint8Array = new Uint8Array(hex.length / 2);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = parseInt(hex.substring(i * 2, i * 2 + 2), 16);
  }
  return bytes.buffer;
}

/* A UUID as content compares it: 128 bits, upper case. */
function fullUuid(uuid: string): string {
  const upper: string = uuid.toUpperCase();
  if (/^[0-9A-F]{4}$/.test(upper)) {
    return `0000${upper}${BASE_UUID_TAIL}`;
  }
  if (/^[0-9A-F]{8}$/.test(upper)) {
    return `${upper}${BASE_UUID_TAIL}`;
  }
  return upper;
}

/* A little-endian UUID of `size` bytes at `at`, as an advertisement carries it. */
function uuidAt(bytes: Uint8Array, at: number, size: number): string {
  let hex: string = '';
  for (let i = at + size - 1; i >= at; i--) {
    hex += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
  }
  if (size !== 16) {
    return fullUuid(hex);
  }
  const u: string = hex.toUpperCase();
  return `${u.substring(0, 8)}-${u.substring(8, 12)}-${u.substring(12, 16)}-${u.substring(16, 20)}-${u.substring(20)}`;
}

/* What an advertisement says: its manufacturer data (company identifier first), service UUIDs, local name and
 * service data. */
class Advertisement {
  manufacturer: string = '';
  services: string[] = [];
  localName: string = '';
  serviceData: Record<string, Object> = {};
  /* An iBeacon in it: uuid, major, minor, measured power at 1 m. */
  beacon: Beacon | null = null;

  static parse(buffer: ArrayBuffer): Advertisement {
    const ad: Advertisement = new Advertisement();
    const bytes: Uint8Array = new Uint8Array(buffer);
    let at: number = 0;
    while (at < bytes.length) {
      const length: number = bytes[at];
      if (length === 0 || at + 1 + length > bytes.length) {
        break;
      }
      const type: number = bytes[at + 1];
      const start: number = at + 2;
      const end: number = at + 1 + length;
      switch (type) {
        case 0x02:
        case 0x03:
          for (let i = start; i + 2 <= end; i += 2) {
            ad.services.push(uuidAt(bytes, i, 2));
          }
          break;
        case 0x04:
        case 0x05:
          for (let i = start; i + 4 <= end; i += 4) {
            ad.services.push(uuidAt(bytes, i, 4));
          }
          break;
        case 0x06:
        case 0x07:
          for (let i = start; i + 16 <= end; i += 16) {
            ad.services.push(uuidAt(bytes, i, 16));
          }
          break;
        case 0x08:
        case 0x09:
          ad.localName = util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(start, end));
          break;
        case 0x16:
          if (end - start >= 2) {
            ad.serviceData[uuidAt(bytes, start, 2)] = hexOf(buffer, start + 2, end);
          }
          break;
        case 0x20:
          if (end - start >= 4) {
            ad.serviceData[uuidAt(bytes, start, 4)] = hexOf(buffer, start + 4, end);
          }
          break;
        case 0x21:
          if (end - start >= 16) {
            ad.serviceData[uuidAt(bytes, start, 16)] = hexOf(buffer, start + 16, end);
          }
          break;
        case 0xFF:
          ad.manufacturer = hexOf(buffer, start, end);
          // Apple's company identifier (0x004C), then the iBeacon type (0x02) and its length (0x15).
          if (end - start === 25 && bytes[start] === 0x4C && bytes[start + 1] === 0x00 && bytes[start + 2] === 0x02 &&
            bytes[start + 3] === 0x15) {
            const uuid: string = uuidAt(new Uint8Array(Array.from(bytes.subarray(start + 4, start + 20)).reverse()),
              0, 16);
            const major: number = (bytes[start + 20] << 8) | bytes[start + 21];
            const minor: number = (bytes[start + 22] << 8) | bytes[start + 23];
            const power: number = bytes[start + 24] > 127 ? bytes[start + 24] - 256 : bytes[start + 24];
            ad.beacon = new Beacon(uuid, major, minor, power);
          }
          break;
        default:
          break;
      }
      at = end;
    }
    return ad;
  }
}

class Beacon {
  uuid: string;
  major: number;
  minor: number;
  measuredPower: number;
  rssi: number = 0;

  constructor(uuid: string, major: number, minor: number, measuredPower: number) {
    this.uuid = uuid;
    this.major = major;
    this.minor = minor;
    this.measuredPower = measuredPower;
  }

  key(): string {
    return `${this.uuid}/${this.major}/${this.minor}`;
  }

  /* Distance in metres from the signal's fall from its power at 1 m (the log-distance model, path-loss exponent 2),
   * and the reference's proximity bands from it. */
  describe(): Record<string, Object> {
    const accuracy: number = this.rssi === 0 ? -1 : Math.pow(10, (this.measuredPower - this.rssi) / 20);
    const proximity: number = accuracy < 0 ? 0 : accuracy < 0.5 ? 1 : accuracy < 4 ? 2 : 3;
    return {
      'uuid': this.uuid, 'major': this.major, 'minor': this.minor, 'proximity': proximity, 'accuracy': accuracy,
      'rssi': this.rssi
    };
  }
}

class SeenDevice {
  deviceId: string;
  name: string;
  rssi: number;
  ad: Advertisement;

  constructor(deviceId: string, name: string, rssi: number, ad: Advertisement) {
    this.deviceId = deviceId;
    this.name = name;
    this.rssi = rssi;
    this.ad = ad;
  }

  describe(): Record<string, Object> {
    return {
      'deviceId': this.deviceId, 'name': this.name.length > 0 ? this.name : this.ad.localName, 'RSSI': this.rssi,
      'advertisData': this.ad.manufacturer, 'advertisServiceUUIDs': this.ad.services, 'localName': this.ad.localName,
      'serviceData': this.ad.serviceData
    };
  }
}

/* One GATT connection: its client, its services once discovered, the calls waiting on it. */
class Link {
  readonly deviceId: string;
  readonly client: ble.GattClientDevice;
  name: string = '';
  services: ble.GattService[] = [];
  ready: boolean = false;
  mtu: number = DEFAULT_MTU;
  connecting: MigoHostServiceReply | null = null;
  timer: number = -1;
  mtuWaiting: MigoHostServiceReply[] = [];

  constructor(deviceId: string, client: ble.GattClientDevice) {
    this.deviceId = deviceId;
    this.client = client;
  }
}

export class MigoBluetooth {
  private readonly context: common.UIAbilityContext;
  private readonly atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  private opened: boolean = false;
  private discovering: boolean = false;
  private allowDuplicates: boolean = false;
  private wantedServices: string[] = [];
  private beaconing: boolean = false;
  private beaconUuids: string[] = [];
  private scanning: boolean = false;
  private readonly seen: Map<string, SeenDevice> = new Map<string, SeenDevice>();
  private readonly beacons: Map<string, Beacon> = new Map<string, Beacon>();
  private readonly links: Map<string, Link> = new Map<string, Link>();
  private stateListener: ((state: access.BluetoothState) => void) | null = null;
  private readonly onFound = (results: Array<ble.ScanResult>): void => {
    this.found(results);
  };

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  /* Whether content has the adapter open (either role): the peripheral role requires it too. */
  isOpen(): boolean {
    return this.opened;
  }

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (reply === null) {
      return;
    }
    try {
      this.dispatch(method, request, reply);
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'bluetooth %{public}d: %{public}s', method, String(e));
      fail(reply, SYSTEM_ERROR);
    }
  }

  private dispatch(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    switch (method) {
      case MIGO_BLUETOOTH_OPEN_ADAPTER:
        this.open(request, reply);
        return;
      case MIGO_BLUETOOTH_CLOSE_ADAPTER:
        this.close();
        reply.succeed();
        return;
      case MIGO_BLUETOOTH_START_BEACON_DISCOVERY:
        this.startBeacons(request, reply);
        return;
      case MIGO_BLUETOOTH_STOP_BEACON_DISCOVERY:
        if (!this.beaconing) {
          fail(reply, BEACON_NOT_STARTED);
          return;
        }
        this.beaconing = false;
        this.rescan();
        this.tellBeaconService();
        reply.succeed();
        return;
      case MIGO_BLUETOOTH_GET_BEACONS:
        reply.succeed({ 'beacons': Array.from(this.beacons.values()).map((b: Beacon) => b.describe()) });
        return;
      default:
        break;
    }
    // Everything else needs the adapter open.
    if (!this.opened) {
      fail(reply, NOT_OPENED);
      return;
    }
    switch (method) {
      case MIGO_BLUETOOTH_GET_ADAPTER_STATE:
        reply.succeed({ 'available': this.available(), 'discovering': this.discovering });
        return;
      case MIGO_BLUETOOTH_START_DEVICES_DISCOVERY:
        this.startDiscovery(request, reply);
        return;
      case MIGO_BLUETOOTH_STOP_DEVICES_DISCOVERY:
        this.discovering = false;
        this.rescan();
        this.tellAdapter();
        reply.succeed();
        return;
      case MIGO_BLUETOOTH_GET_DEVICES:
        reply.succeed({ 'devices': Array.from(this.seen.values()).map((d: SeenDevice) => d.describe()) });
        return;
      case MIGO_BLUETOOTH_GET_CONNECTED_DEVICES:
        this.connectedDevices(request, reply);
        return;
      case MIGO_BLUETOOTH_MAKE_PAIR:
        this.pair(request, reply);
        return;
      case MIGO_BLUETOOTH_IS_DEVICE_PAIRED: {
        const deviceId: string = this.textOf(request, 'deviceId');
        if (connection.getPairState(deviceId) === connection.BondState.BOND_STATE_BONDED) {
          reply.succeed();
        } else {
          reply.fail('not paired');
        }
        return;
      }
      case MIGO_BLUETOOTH_CREATE_BLE_CONNECTION:
        this.connect(request, reply);
        return;
      case MIGO_BLUETOOTH_CLOSE_BLE_CONNECTION:
        this.disconnect(request, reply);
        return;
      default:
        this.gatt(method, request, reply);
    }
  }

  // ---- the adapter ----------------------------------------------------------------------------

  private available(): boolean {
    try {
      return access.getState() === access.BluetoothState.STATE_ON;
    } catch (_e) {
      return false;
    }
  }

  private granted(): boolean {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return this.atManager.checkAccessTokenSync(info.appInfo.accessTokenId, 'ohos.permission.ACCESS_BLUETOOTH') ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_e) {
      return false;
    }
  }

  private open(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    if (this.textOf(request, 'mode') === 'peripheral') {
      // This device as a peripheral is createBLEPeripheralServer's (MIGO_HOST_SERVICE_BLE_PERIPHERAL).
      this.opened = true;
      this.answerOpen(reply);
      return;
    }
    const proceed = (): void => {
      this.opened = true;
      this.watchState();
      this.answerOpen(reply);
    };
    if (this.granted()) {
      proceed();
      return;
    }
    // The system asks the player for Bluetooth the first time an app uses it.
    this.atManager.requestPermissionsFromUser(this.context, ['ohos.permission.ACCESS_BLUETOOTH'])
      .then((result: PermissionRequestResult) => {
        if (result.authResults[0] === 0) {
          proceed();
        } else {
          fail(reply, UNAVAILABLE);
        }
      }).catch((_e: BusinessError) => {
        fail(reply, UNAVAILABLE);
      });
  }

  private answerOpen(reply: MigoHostServiceReply): void {
    if (this.available()) {
      reply.succeed();
    } else {
      fail(reply, UNAVAILABLE);
    }
  }

  private watchState(): void {
    if (this.stateListener !== null) {
      return;
    }
    const listener = (_state: access.BluetoothState): void => {
      if (!this.available()) {
        this.discovering = false;
        this.rescan();
      }
      this.tellAdapter();
    };
    try {
      access.on('stateChange', listener);
      this.stateListener = listener;
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'bluetooth state not observed: %{public}s', String(e));
    }
  }

  private close(): void {
    this.discovering = false;
    this.rescan();
    this.links.forEach((link: Link) => {
      this.drop(link, NOT_CONNECTED);
    });
    this.links.clear();
    this.seen.clear();
    if (this.stateListener !== null) {
      try {
        access.off('stateChange', this.stateListener);
      } catch (_e) {
        // Gone with the adapter.
      }
      this.stateListener = null;
    }
    this.opened = false;
  }

  private tellAdapter(): void {
    postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_ADAPTER_STATE_CHANGE,
      { 'available': this.available(), 'discovering': this.discovering });
  }

  // ---- scanning -------------------------------------------------------------------------------

  private startDiscovery(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    if (!this.available()) {
      fail(reply, UNAVAILABLE);
      return;
    }
    const services: Object | undefined = request['services'];
    this.wantedServices = Array.isArray(services) ?
      (services as Object[]).filter((s: Object) => typeof s === 'string').map((s: Object) => fullUuid(s as string)) : [];
    this.allowDuplicates = request['allowDuplicatesKey'] === true;
    this.discovering = true;
    if (!this.rescan()) {
      this.discovering = false;
      fail(reply, SYSTEM_ERROR);
      return;
    }
    this.tellAdapter();
    reply.succeed();
  }

  private startBeacons(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    if (this.beaconing) {
      fail(reply, BEACON_ALREADY_STARTED);
      return;
    }
    const uuids: Object | undefined = request['uuids'];
    if (!Array.isArray(uuids) || (uuids as Object[]).length === 0) {
      fail(reply, BEACON_INVALID_DATA);
      return;
    }
    if (!this.available() && request['ignoreBluetoothAvailable'] !== true) {
      fail(reply, BEACON_BLUETOOTH_UNAVAILABLE);
      return;
    }
    this.beaconUuids = (uuids as Object[]).filter((u: Object) => typeof u === 'string')
      .map((u: Object) => (u as string).toUpperCase());
    this.beacons.clear();
    this.beaconing = true;
    if (!this.rescan()) {
      this.beaconing = false;
      fail(reply, BEACON_UNSUPPORTED);
      return;
    }
    this.tellBeaconService();
    reply.succeed();
  }

  private tellBeaconService(): void {
    postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_BEACON_SERVICE_CHANGE,
      { 'available': this.available(), 'discovering': this.beaconing });
  }

  /* The one scan, running while device or beacon discovery wants it; false when it could not start. */
  private rescan(): boolean {
    const wanted: boolean = (this.discovering || this.beaconing) && this.available();
    try {
      if (this.scanning) {
        ble.stopBLEScan();
        ble.off('BLEDeviceFind', this.onFound);
        this.scanning = false;
      }
      if (!wanted) {
        return true;
      }
      ble.on('BLEDeviceFind', this.onFound);
      // Filtered here, not by the system: device discovery wants some services, beacon discovery any iBeacon.
      ble.startBLEScan([], { interval: 0, dutyMode: ble.ScanDuty.SCAN_MODE_LOW_LATENCY });
      this.scanning = true;
      return true;
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'BLE scan: %{public}s', String(e));
      return false;
    }
  }

  private found(results: Array<ble.ScanResult>): void {
    const fresh: Record<string, Object>[] = [];
    let beaconsChanged: boolean = false;
    for (const result of results) {
      const ad: Advertisement = Advertisement.parse(result.data);
      if (this.beaconing && ad.beacon !== null && this.beaconUuids.includes(ad.beacon.uuid)) {
        ad.beacon.rssi = result.rssi;
        this.beacons.set(ad.beacon.key(), ad.beacon);
        beaconsChanged = true;
      }
      if (!this.discovering) {
        continue;
      }
      if (this.wantedServices.length > 0 && !ad.services.some((s: string) => this.wantedServices.includes(s))) {
        continue;
      }
      const known: boolean = this.seen.has(result.deviceId);
      const device: SeenDevice = new SeenDevice(result.deviceId, result.deviceName, result.rssi, ad);
      this.seen.set(result.deviceId, device);
      if (!known || this.allowDuplicates) {
        fresh.push(device.describe());
      }
    }
    if (fresh.length > 0) {
      postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_DEVICE_FOUND, { 'devices': fresh });
    }
    if (beaconsChanged) {
      postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_BEACON_UPDATE,
        { 'beacons': Array.from(this.beacons.values()).map((b: Beacon) => b.describe()) });
    }
  }

  // ---- pairing --------------------------------------------------------------------------------

  private pair(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const deviceId: string = this.textOf(request, 'deviceId');
    if (deviceId.length === 0) {
      fail(reply, NO_DEVICE);
      return;
    }
    if (connection.getPairState(deviceId) === connection.BondState.BOND_STATE_BONDED) {
      reply.succeed();
      return;
    }
    const timeoutValue: Object | undefined = request['timeout'];
    const timeout: number = typeof timeoutValue === 'number' && (timeoutValue as number) > 0 ?
      timeoutValue as number : 20000;
    let settled: boolean = false;
    let timer: number = -1;
    const listener = (param: connection.BondStateParam): void => {
      if (settled || param.deviceId !== deviceId) {
        return;
      }
      if (param.state === connection.BondState.BOND_STATE_BONDED) {
        finish(true);
      } else if (param.state === connection.BondState.BOND_STATE_INVALID) {
        finish(false);
      }
    };
    const finish = (paired: boolean): void => {
      settled = true;
      clearTimeout(timer);
      connection.off('bondStateChange', listener);
      if (paired) {
        reply.succeed();
      } else {
        fail(reply, CONNECTION_FAILED);
      }
    };
    connection.on('bondStateChange', listener);
    timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        connection.off('bondStateChange', listener);
        fail(reply, TIMED_OUT);
      }
    }, timeout);
    connection.pairDevice(deviceId).catch((_e: BusinessError) => {
      if (!settled) {
        finish(false);
      }
    });
  }

  // ---- connections ----------------------------------------------------------------------------

  private connectedDevices(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const services: Object | undefined = request['services'];
    const wanted: string[] = Array.isArray(services) ?
      (services as Object[]).filter((s: Object) => typeof s === 'string').map((s: Object) => fullUuid(s as string)) : [];
    const devices: Record<string, Object>[] = [];
    this.links.forEach((link: Link) => {
      if (!link.ready) {
        return;
      }
      if (wanted.length > 0 &&
        !link.services.some((s: ble.GattService) => wanted.includes(fullUuid(s.serviceUuid)))) {
        return;
      }
      devices.push({ 'name': link.name, 'deviceId': link.deviceId });
    });
    reply.succeed({ 'devices': devices });
  }

  private connect(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    if (!this.available()) {
      fail(reply, UNAVAILABLE);
      return;
    }
    const deviceId: string = this.textOf(request, 'deviceId');
    if (deviceId.length === 0) {
      fail(reply, NO_DEVICE);
      return;
    }
    const existing: Link | undefined = this.links.get(deviceId);
    if (existing !== undefined) {
      fail(reply, existing.ready ? ALREADY_CONNECTED : CONNECTION_FAILED);
      return;
    }
    const client: ble.GattClientDevice = ble.createGattClientDevice(deviceId);
    const link: Link = new Link(deviceId, client);
    link.name = this.seen.get(deviceId)?.name ?? '';
    link.connecting = reply;
    this.links.set(deviceId, link);
    client.on('BLEConnectionStateChange', (change: ble.BLEConnectionChangeState) => {
      this.connectionChanged(link, change.state);
    });
    client.on('BLECharacteristicChange', (characteristic: ble.BLECharacteristic) => {
      migohost.postBleCharacteristicValue(deviceId, fullUuid(characteristic.serviceUuid),
        fullUuid(characteristic.characteristicUuid), characteristic.characteristicValue);
    });
    client.on('BLEMtuChange', (mtu: number) => {
      link.mtu = mtu;
      for (const waiting of link.mtuWaiting.splice(0)) {
        waiting.succeed({ 'mtu': mtu });
      }
      postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_BLE_MTU_CHANGE,
        { 'deviceId': deviceId, 'mtu': mtu });
    });
    const timeoutValue: Object | undefined = request['timeout'];
    if (typeof timeoutValue === 'number' && (timeoutValue as number) > 0) {
      link.timer = setTimeout(() => {
        if (link.connecting !== null) {
          this.drop(link, TIMED_OUT);
          this.links.delete(deviceId);
        }
      }, timeoutValue as number);
    }
    client.connect();
  }

  private connectionChanged(link: Link, state: constant.ProfileConnectionState): void {
    if (this.links.get(link.deviceId) !== link) {
      return;
    }
    if (state === constant.ProfileConnectionState.STATE_CONNECTED && !link.ready && link.connecting !== null) {
      // Connected once its services are known, as the reference answers createBLEConnection.
      link.client.getServices().then((services: ble.GattService[]) => {
        link.services = services;
        link.ready = true;
        clearTimeout(link.timer);
        const waiting: MigoHostServiceReply | null = link.connecting;
        link.connecting = null;
        waiting?.succeed();
        this.tellConnection(link.deviceId, true);
      }).catch((_e: BusinessError) => {
        this.drop(link, CONNECTION_FAILED);
        this.links.delete(link.deviceId);
      });
    } else if (state === constant.ProfileConnectionState.STATE_DISCONNECTED) {
      const wasReady: boolean = link.ready;
      this.drop(link, CONNECTION_FAILED);
      this.links.delete(link.deviceId);
      if (wasReady) {
        this.tellConnection(link.deviceId, false);
      }
    }
  }

  private tellConnection(deviceId: string, connected: boolean): void {
    postHostServiceEvent(MIGO_HOST_SERVICE_BLUETOOTH, MIGO_BLUETOOTH_EVENT_BLE_CONNECTION_STATE_CHANGE,
      { 'deviceId': deviceId, 'connected': connected });
  }

  /* A link goes: what waits on it fails with `code`, and its client is closed. */
  private drop(link: Link, code: number): void {
    clearTimeout(link.timer);
    const waiting: MigoHostServiceReply | null = link.connecting;
    link.connecting = null;
    if (waiting !== null) {
      fail(waiting, code);
    }
    for (const mtu of link.mtuWaiting.splice(0)) {
      fail(mtu, NOT_CONNECTED);
    }
    link.ready = false;
    try {
      link.client.disconnect();
    } catch (_e) {
      // Not connected.
    }
    try {
      link.client.close();
    } catch (_e) {
      // Already closed.
    }
  }

  private disconnect(request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const deviceId: string = this.textOf(request, 'deviceId');
    const link: Link | undefined = this.links.get(deviceId);
    if (link === undefined) {
      fail(reply, NOT_CONNECTED);
      return;
    }
    const wasReady: boolean = link.ready;
    this.links.delete(deviceId);
    this.drop(link, NOT_CONNECTED);
    // A disconnection content asked for is reported too, as the reference reports it.
    if (wasReady) {
      this.tellConnection(deviceId, false);
    }
    reply.succeed();
  }

  // ---- GATT -----------------------------------------------------------------------------------

  private gatt(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const deviceId: string = this.textOf(request, 'deviceId');
    const link: Link | undefined = this.links.get(deviceId);
    if (link === undefined || !link.ready) {
      fail(reply, NOT_CONNECTED);
      return;
    }
    switch (method) {
      case MIGO_BLUETOOTH_GET_BLE_DEVICE_SERVICES:
        reply.succeed({
          'services': link.services.map((s: ble.GattService) => {
            const service: Record<string, Object> = { 'uuid': fullUuid(s.serviceUuid), 'isPrimary': s.isPrimary };
            return service;
          })
        });
        return;
      case MIGO_BLUETOOTH_GET_BLE_DEVICE_RSSI:
        link.client.getRssiValue().then((rssi: number) => {
          reply.succeed({ 'RSSI': rssi });
        }).catch((_e: BusinessError) => {
          fail(reply, SYSTEM_ERROR);
        });
        return;
      case MIGO_BLUETOOTH_SET_BLE_MTU: {
        const mtu: Object | undefined = request['mtu'];
        if (typeof mtu !== 'number' || (mtu as number) < 22 || (mtu as number) > 512) {
          fail(reply, INVALID_DATA);
          return;
        }
        link.mtuWaiting.push(reply);
        link.client.setBLEMtuSize(mtu as number);
        return;
      }
      case MIGO_BLUETOOTH_GET_BLE_MTU:
        reply.succeed({ 'mtu': link.mtu });
        return;
      default:
        break;
    }
    const service: ble.GattService | undefined = link.services.find(
      (s: ble.GattService) => fullUuid(s.serviceUuid) === fullUuid(this.textOf(request, 'serviceId')));
    if (service === undefined) {
      fail(reply, NO_SERVICE);
      return;
    }
    if (method === MIGO_BLUETOOTH_GET_BLE_DEVICE_CHARACTERISTICS) {
      reply.succeed({
        'characteristics': service.characteristics.map((c: ble.BLECharacteristic) => {
          const p: ble.GattProperties = c.properties ?? {};
          const properties: Record<string, Object> = {
            'read': p.read === true, 'write': p.write === true, 'notify': p.notify === true,
            'indicate': p.indicate === true, 'writeNoResponse': p.writeNoResponse === true,
            'writeDefault': p.write === true
          };
          const described: Record<string, Object> = { 'uuid': fullUuid(c.characteristicUuid), 'properties': properties };
          return described;
        })
      });
      return;
    }
    const characteristic: ble.BLECharacteristic | undefined = service.characteristics.find(
      (c: ble.BLECharacteristic) => fullUuid(c.characteristicUuid) === fullUuid(this.textOf(request, 'characteristicId')));
    if (characteristic === undefined) {
      fail(reply, NO_CHARACTERISTIC);
      return;
    }
    const properties: ble.GattProperties = characteristic.properties ?? {};
    switch (method) {
      case MIGO_BLUETOOTH_READ_BLE_CHARACTERISTIC_VALUE:
        if (properties.read !== true) {
          fail(reply, NOT_SUPPORTED);
          return;
        }
        link.client.readCharacteristicValue(characteristic).then((read: ble.BLECharacteristic) => {
          migohost.postBleCharacteristicValue(deviceId, fullUuid(read.serviceUuid),
            fullUuid(read.characteristicUuid), read.characteristicValue);
          reply.succeed();
        }).catch((_e: BusinessError) => {
          fail(reply, SYSTEM_ERROR);
        });
        return;
      case MIGO_BLUETOOTH_WRITE_BLE_CHARACTERISTIC_VALUE: {
        const value: ArrayBuffer | null = bufferOf(this.textOf(request, 'value'));
        if (value === null) {
          fail(reply, INVALID_DATA);
          return;
        }
        const noResponse: boolean = this.textOf(request, 'writeType') === 'writeNoResponse' ||
          (this.textOf(request, 'writeType').length === 0 && properties.write !== true &&
            properties.writeNoResponse === true);
        if (noResponse ? properties.writeNoResponse !== true : properties.write !== true) {
          fail(reply, NOT_SUPPORTED);
          return;
        }
        const written: ble.BLECharacteristic = {
          serviceUuid: characteristic.serviceUuid, characteristicUuid: characteristic.characteristicUuid,
          characteristicValue: value, descriptors: characteristic.descriptors
        };
        link.client.writeCharacteristicValue(written,
          noResponse ? ble.GattWriteType.WRITE_NO_RESPONSE : ble.GattWriteType.WRITE).then(() => {
          reply.succeed();
        }).catch((_e: BusinessError) => {
          fail(reply, SYSTEM_ERROR);
        });
        return;
      }
      case MIGO_BLUETOOTH_NOTIFY_BLE_CHARACTERISTIC_VALUE_CHANGE: {
        const indicate: boolean = this.textOf(request, 'type') === 'indication' ||
          (properties.notify !== true && properties.indicate === true);
        if (indicate ? properties.indicate !== true : properties.notify !== true) {
          fail(reply, NOT_SUPPORTED);
          return;
        }
        const on: boolean = request['state'] === true;
        const change: Promise<void> = indicate ? link.client.setCharacteristicChangeIndication(characteristic, on) :
          link.client.setCharacteristicChangeNotification(characteristic, on);
        change.then(() => {
          reply.succeed();
        }).catch((_e: BusinessError) => {
          fail(reply, SYSTEM_ERROR);
        });
        return;
      }
      default:
        reply.fail('not supported');
    }
  }

  private textOf(request: MigoHostServiceRequest, key: string): string {
    const value: Object | undefined = request[key];
    return typeof value === 'string' ? value as string : '';
  }
}
