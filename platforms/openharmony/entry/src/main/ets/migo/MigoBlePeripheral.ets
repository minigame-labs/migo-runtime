/*
 * This device as a Bluetooth LE peripheral (MIGO_HOST_SERVICE_BLE_PERIPHERAL): createBLEPeripheralServer's GATT
 * servers, each a system GATT server (ble.createGattServer), and their advertising.
 *
 * Every call is answered once what it asked has happened, or failed in the central role's codes (10000 the adapter is
 * not open, 10001 Bluetooth is not available, ...), as the other hosts answer. A central's read of a characteristic
 * and its write are content's to answer (CHARACTERISTIC_READ_REQUEST / _WRITE_REQUEST with a callbackId, answered by
 * WRITE_CHARACTERISTIC_VALUE); the host answers only what content never sees: the rest of a long read from the value
 * content gave, a long write's parts until it is executed (then reported whole), and the descriptors -- a central
 * turning notifications or indications on or off (the client configuration descriptor) is reported as
 * CHARACTERISTIC_SUBSCRIBED / _UNSUBSCRIBED.
 *
 * The advertisement carries the device's own name when content asks for one: the system advertises no other.
 */

import { BusinessError } from '@kit.BasicServicesKit';
import { access, ble, constant } from '@kit.ConnectivityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { MigoHostServiceReply, MigoHostServiceRequest, postHostServiceEvent } from './MigoHostServices';
import {
  MIGO_BLE_PERIPHERAL_ADD_SERVICE, MIGO_BLE_PERIPHERAL_CREATE_SERVER,
  MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_READ_REQUEST, MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_SUBSCRIBED,
  MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_UNSUBSCRIBED, MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_WRITE_REQUEST,
  MIGO_BLE_PERIPHERAL_EVENT_CONNECTION_STATE_CHANGED, MIGO_BLE_PERIPHERAL_REMOVE_SERVICE,
  MIGO_BLE_PERIPHERAL_START_ADVERTISING, MIGO_BLE_PERIPHERAL_STOP_ADVERTISING,
  MIGO_BLE_PERIPHERAL_WRITE_CHARACTERISTIC_VALUE, MIGO_HOST_SERVICE_BLE_PERIPHERAL
} from './MigoHostServiceNumbers';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const NOT_OPENED: number = 10000;
const UNAVAILABLE: number = 10001;
const NO_SERVICE: number = 10004;
const NO_CHARACTERISTIC: number = 10005;
const SYSTEM_ERROR: number = 10008;
const INVALID_DATA: number = 10013;
/* The client characteristic configuration descriptor. */
const CCCD: string = '00002902-0000-1000-8000-00805F9B34FB';
const GATT_SUCCESS: number = 0;
/* The ATT error for an offset past the value (Invalid Offset). */
const GATT_INVALID_OFFSET: number = 7;

function words(code: number): string {
  switch (code) {
    case NOT_OPENED:
      return 'not init';
    case UNAVAILABLE:
      return 'not available';
    case NO_SERVICE:
      return 'no service';
    case NO_CHARACTERISTIC:
      return 'no characteristic';
    case INVALID_DATA:
      return 'invalid data';
    default:
      return 'system error';
  }
}

function fail(reply: MigoHostServiceReply, code: number, why?: string): void {
  reply.fail(why ?? words(code), code);
}

function hexOf(buffer: ArrayBuffer): string {
  const bytes: Uint8Array = new Uint8Array(buffer);
  let out: string = '';
  for (let i = 0; i < bytes.length; i++) {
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

/* An ArrayBuffer holding `values`. */
function bytesBuffer(values: number[]): ArrayBuffer {
  const out: ArrayBuffer = new ArrayBuffer(values.length);
  const view: Uint8Array = new Uint8Array(out);
  for (let i = 0; i < values.length; i++) {
    view[i] = values[i] ?? 0;
  }
  return out;
}

function upper(uuid: string): string {
  const u: string = uuid.toUpperCase();
  return /^[0-9A-F]{4}$/.test(u) ? `0000${u}-0000-1000-8000-00805F9B34FB` : u;
}

function objectOf(value: Object | undefined): Record<string, Object> {
  return value !== undefined && value !== null && typeof value === 'object' ? value as Record<string, Object> : {};
}

/* A request a central made that content answers, by its callbackId. */
class Pending {
  deviceId: string;
  transId: number;
  offset: number;

  constructor(deviceId: string, transId: number, offset: number) {
    this.deviceId = deviceId;
    this.transId = transId;
    this.offset = offset;
  }
}

class Server {
  readonly id: number;
  readonly gatt: ble.GattServer;
  /* Characteristic values by "service/characteristic", as content last set them. */
  readonly values: Map<string, ArrayBuffer> = new Map<string, ArrayBuffer>();
  /* Descriptor values by "service/characteristic/descriptor". */
  readonly descriptors: Map<string, ArrayBuffer> = new Map<string, ArrayBuffer>();
  /* The centrals subscribed to each characteristic, and whether they asked for indications. */
  readonly subscribers: Map<string, Map<string, boolean>> = new Map<string, Map<string, boolean>>();
  /* A long write's parts, by device, until it is executed. */
  readonly prepared: Map<string, number[]> = new Map<string, number[]>();
  readonly services: Set<string> = new Set<string>();
  advertising: number = -1;

  constructor(id: number, gatt: ble.GattServer) {
    this.id = id;
    this.gatt = gatt;
  }
}

export class MigoBlePeripheral {
  private readonly isOpen: () => boolean;
  private readonly servers: Map<number, Server> = new Map<number, Server>();
  private readonly pending: Map<number, Pending> = new Map<number, Pending>();
  private nextCallbackId: number = 1;

  /* `isOpen`: whether content has the adapter open (openBluetoothAdapter), which the reference requires first. */
  constructor(isOpen: () => boolean) {
    this.isOpen = isOpen;
  }

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (reply === null) {
      return;
    }
    try {
      this.dispatch(method, request, reply);
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'BLE peripheral %{public}d: %{public}s', method, String(e));
      fail(reply, SYSTEM_ERROR);
    }
  }

  private available(): boolean {
    try {
      return access.getState() === access.BluetoothState.STATE_ON;
    } catch (_e) {
      return false;
    }
  }

  private dispatch(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    if (!this.isOpen()) {
      fail(reply, NOT_OPENED);
      return;
    }
    const id: Object | undefined = request['serverId'];
    if (typeof id !== 'number') {
      fail(reply, INVALID_DATA, 'no serverId');
      return;
    }
    if (method === MIGO_BLE_PERIPHERAL_CREATE_SERVER) {
      this.create(id as number, reply);
      return;
    }
    const server: Server | undefined = this.servers.get(id as number);
    if (server === undefined) {
      fail(reply, SYSTEM_ERROR, 'no such server');
      return;
    }
    if (!this.available()) {
      fail(reply, UNAVAILABLE);
      return;
    }
    switch (method) {
      case MIGO_BLE_PERIPHERAL_ADD_SERVICE:
        this.addService(server, objectOf(request['service']), reply);
        return;
      case MIGO_BLE_PERIPHERAL_REMOVE_SERVICE: {
        const uuid: string = upper(typeof request['serviceId'] === 'string' ? request['serviceId'] as string : '');
        if (!server.services.has(uuid)) {
          fail(reply, NO_SERVICE);
          return;
        }
        server.gatt.removeService(uuid);
        server.services.delete(uuid);
        reply.succeed();
        return;
      }
      case MIGO_BLE_PERIPHERAL_START_ADVERTISING:
        this.advertise(server, request, reply);
        return;
      case MIGO_BLE_PERIPHERAL_STOP_ADVERTISING:
        this.stopAdvertising(server).then(() => reply.succeed()).catch(() => fail(reply, SYSTEM_ERROR));
        return;
      case MIGO_BLE_PERIPHERAL_WRITE_CHARACTERISTIC_VALUE:
        this.writeValue(server, request, reply);
        return;
      default:
        reply.fail('not supported');
    }
  }

  // ---- servers and services -------------------------------------------------------------------

  private create(id: number, reply: MigoHostServiceReply): void {
    if (!this.available()) {
      fail(reply, UNAVAILABLE);
      return;
    }
    if (this.servers.has(id)) {
      reply.succeed();
      return;
    }
    const server: Server = new Server(id, ble.createGattServer());
    this.servers.set(id, server);
    this.listen(server);
    reply.succeed();
  }

  private addService(server: Server, described: Record<string, Object>, reply: MigoHostServiceReply): void {
    const uuid: string = upper(typeof described['uuid'] === 'string' ? described['uuid'] as string : '');
    if (uuid.length === 0) {
      fail(reply, INVALID_DATA, 'no service uuid');
      return;
    }
    if (server.services.has(uuid)) {
      fail(reply, SYSTEM_ERROR, 'the service is served already');
      return;
    }
    const characteristics: ble.BLECharacteristic[] = [];
    const listed: Object | undefined = described['characteristics'];
    for (const item of Array.isArray(listed) ? listed as Object[] : []) {
      const c: Record<string, Object> = objectOf(item);
      const cuuid: string = upper(typeof c['uuid'] === 'string' ? c['uuid'] as string : '');
      const value: ArrayBuffer | null = bufferOf(typeof c['value'] === 'string' ? c['value'] as string : '');
      if (cuuid.length === 0 || value === null) {
        fail(reply, INVALID_DATA, "a characteristic's uuid or value is not one");
        return;
      }
      const p: Record<string, Object> = objectOf(c['properties']);
      const permission: Record<string, Object> = objectOf(c['permission']);
      const properties: ble.GattProperties = {
        read: p['read'] === true, write: p['write'] === true, writeNoResponse: p['writeNoResponse'] === true,
        notify: p['notify'] === true, indicate: p['indicate'] === true
      };
      const permissions: ble.GattPermissions = {
        read: permission['readable'] === true, readEncrypted: permission['readEncryptionRequired'] === true,
        write: permission['writeable'] === true, writeEncrypted: permission['writeEncryptionRequired'] === true
      };
      const descriptors: ble.BLEDescriptor[] = [];
      const listedDescriptors: Object | undefined = c['descriptors'];
      for (const d of Array.isArray(listedDescriptors) ? listedDescriptors as Object[] : []) {
        const descriptor: Record<string, Object> = objectOf(d);
        const duuid: string = upper(typeof descriptor['uuid'] === 'string' ? descriptor['uuid'] as string : '');
        const dvalue: ArrayBuffer | null =
          bufferOf(typeof descriptor['value'] === 'string' ? descriptor['value'] as string : '');
        if (duuid.length === 0 || dvalue === null) {
          fail(reply, INVALID_DATA, "a descriptor's uuid or value is not one");
          return;
        }
        const dp: Record<string, Object> = objectOf(descriptor['permission']);
        descriptors.push({
          serviceUuid: uuid, characteristicUuid: cuuid, descriptorUuid: duuid, descriptorValue: dvalue,
          permissions: { read: dp['read'] === true, write: dp['write'] === true }
        });
        server.descriptors.set(`${uuid}/${cuuid}/${duuid}`, dvalue);
      }
      // A characteristic that notifies or indicates has its client configuration, which centrals write to subscribe.
      if ((properties.notify === true || properties.indicate === true) &&
        !descriptors.some((d: ble.BLEDescriptor) => upper(d.descriptorUuid) === CCCD)) {
        descriptors.push({
          serviceUuid: uuid, characteristicUuid: cuuid, descriptorUuid: CCCD,
          descriptorValue: bytesBuffer([0, 0]), permissions: { read: true, write: true }
        });
      }
      characteristics.push({
        serviceUuid: uuid, characteristicUuid: cuuid, characteristicValue: value, descriptors: descriptors,
        properties: properties, permissions: permissions
      });
      server.values.set(`${uuid}/${cuuid}`, value);
    }
    server.gatt.addService({ serviceUuid: uuid, isPrimary: true, characteristics: characteristics });
    server.services.add(uuid);
    reply.succeed();
  }

  // ---- advertising ----------------------------------------------------------------------------

  private stopAdvertising(server: Server): Promise<void> {
    const id: number = server.advertising;
    server.advertising = -1;
    return id < 0 ? Promise.resolve() : ble.stopAdvertising(id);
  }

  private advertise(server: Server, request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const described: Record<string, Object> = objectOf(request['advertiseRequest']);
    const level: Object | undefined = request['powerLevel'];
    // dBm at the antenna for the reference's three levels, as Android's advertiser sets them.
    const txPower: number = level === 'low' ? -21 : level === 'high' ? -7 : -15;
    const data: ble.AdvertiseData = { serviceUuids: [], manufactureData: [], serviceData: [] };
    const beacon: Record<string, Object> = objectOf(described['beacon']);
    if (typeof beacon['uuid'] === 'string') {
      const uuidHex: string = (beacon['uuid'] as string).replace(/-/g, '');
      const major: number = typeof beacon['major'] === 'number' ? beacon['major'] as number : 0;
      const minor: number = typeof beacon['minor'] === 'number' ? beacon['minor'] as number : 0;
      const power: number = typeof beacon['measuredPower'] === 'number' ? beacon['measuredPower'] as number : -59;
      const uuid: ArrayBuffer | null = bufferOf(uuidHex);
      if (uuid === null || uuid.byteLength !== 16) {
        fail(reply, INVALID_DATA, 'the beacon uuid is not one');
        return;
      }
      // An iBeacon: Apple's manufacturer data, type 0x02, length 0x15, then uuid, major, minor, measured power.
      const payload: Uint8Array = new Uint8Array(23);
      payload[0] = 0x02;
      payload[1] = 0x15;
      payload.set(new Uint8Array(uuid), 2);
      payload[18] = (major >> 8) & 0xff;
      payload[19] = major & 0xff;
      payload[20] = (minor >> 8) & 0xff;
      payload[21] = minor & 0xff;
      payload[22] = power & 0xff;
      data.manufactureData.push({ manufactureId: 0x004C, manufactureValue: payload.buffer });
    } else {
      const uuids: Object | undefined = described['serviceUuids'];
      for (const u of Array.isArray(uuids) ? uuids as Object[] : []) {
        if (typeof u === 'string') {
          data.serviceUuids.push(upper(u as string));
        }
      }
      const manufacturers: Object | undefined = described['manufacturerData'];
      for (const m of Array.isArray(manufacturers) ? manufacturers as Object[] : []) {
        const entry: Record<string, Object> = objectOf(m);
        const idText: string = typeof entry['manufacturerId'] === 'string' ? entry['manufacturerId'] as string : '';
        const value: ArrayBuffer | null = bufferOf(typeof entry['manufacturerSpecificData'] === 'string' ?
          entry['manufacturerSpecificData'] as string : '');
        const manufacturer: number = parseInt(idText.replace(/^0x/i, ''), 16);
        if (!Number.isFinite(manufacturer) || value === null) {
          fail(reply, INVALID_DATA, 'manufacturer data is not one');
          return;
        }
        data.manufactureData.push({ manufactureId: manufacturer, manufactureValue: value });
      }
      const name: Object | undefined = described['deviceName'];
      data.includeDeviceName = typeof name === 'string' && (name as string).length > 0;
    }
    const params: ble.AdvertisingParams = {
      advertisingSettings: { connectable: described['connectable'] !== false, txPower: txPower },
      advertisingData: data
    };
    // What this server advertised is replaced.
    this.stopAdvertising(server).catch(() => {
    }).then(() => ble.startAdvertising(params)).then((id: number) => {
      server.advertising = id;
      reply.succeed();
    }).catch((e: BusinessError) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'advertising: %{public}s', e.message);
      fail(reply, SYSTEM_ERROR, 'the advertisement did not start');
    });
  }

  // ---- values and requests --------------------------------------------------------------------

  private writeValue(server: Server, request: MigoHostServiceRequest, reply: MigoHostServiceReply): void {
    const service: string = upper(typeof request['serviceId'] === 'string' ? request['serviceId'] as string : '');
    const characteristic: string =
      upper(typeof request['characteristicId'] === 'string' ? request['characteristicId'] as string : '');
    const key: string = `${service}/${characteristic}`;
    if (!server.services.has(service)) {
      fail(reply, NO_SERVICE);
      return;
    }
    if (!server.values.has(key)) {
      fail(reply, NO_CHARACTERISTIC);
      return;
    }
    const value: ArrayBuffer | null = bufferOf(typeof request['value'] === 'string' ? request['value'] as string : '');
    if (value === null) {
      fail(reply, INVALID_DATA);
      return;
    }
    server.values.set(key, value);
    const callbackId: Object | undefined = request['callbackId'];
    if (typeof callbackId === 'number') {
      const waiting: Pending | undefined = this.pending.get(callbackId as number);
      if (waiting !== undefined) {
        this.pending.delete(callbackId as number);
        server.gatt.sendResponse({
          deviceId: waiting.deviceId, transId: waiting.transId, status: GATT_SUCCESS, offset: waiting.offset,
          value: value.slice(Math.min(waiting.offset, value.byteLength))
        });
      }
    }
    const notifications: Promise<void>[] = [];
    if (request['needNotify'] === true) {
      server.subscribers.get(key)?.forEach((indicate: boolean, deviceId: string) => {
        notifications.push(server.gatt.notifyCharacteristicChanged(deviceId, {
          serviceUuid: service, characteristicUuid: characteristic, characteristicValue: value, confirm: indicate
        }));
      });
    }
    Promise.all(notifications).then(() => reply.succeed()).catch(() => fail(reply, SYSTEM_ERROR));
  }

  private listen(server: Server): void {
    server.gatt.on('characteristicRead', (read: ble.CharacteristicReadRequest) => {
      const service: string = upper(read.serviceUuid);
      const characteristic: string = upper(read.characteristicUuid);
      if (read.offset > 0) {
        // The rest of a long read: from the value content gave.
        const value: ArrayBuffer = server.values.get(`${service}/${characteristic}`) ?? new ArrayBuffer(0);
        server.gatt.sendResponse({
          deviceId: read.deviceId, transId: read.transId,
          status: read.offset > value.byteLength ? GATT_INVALID_OFFSET : GATT_SUCCESS, offset: read.offset,
          value: value.slice(Math.min(read.offset, value.byteLength))
        });
        return;
      }
      const callbackId: number = this.nextCallbackId++;
      this.pending.set(callbackId, new Pending(read.deviceId, read.transId, 0));
      postHostServiceEvent(MIGO_HOST_SERVICE_BLE_PERIPHERAL, MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_READ_REQUEST, {
        'serverId': server.id, 'serviceId': service, 'characteristicId': characteristic, 'callbackId': callbackId
      });
    });
    server.gatt.on('characteristicWrite', (write: ble.CharacteristicWriteRequest) => {
      const service: string = upper(write.serviceUuid);
      const characteristic: string = upper(write.characteristicUuid);
      if (write.isPrepared) {
        // A long write's part: held until it is executed, then reported whole.
        const parts: number[] = server.prepared.get(write.deviceId) ?? [];
        const bytes: Uint8Array = new Uint8Array(write.value);
        for (let i = 0; i < bytes.length; i++) {
          parts[write.offset + i] = bytes[i];
        }
        server.prepared.set(write.deviceId, parts);
        server.gatt.sendResponse({
          deviceId: write.deviceId, transId: write.transId, status: GATT_SUCCESS, offset: write.offset,
          value: write.value
        });
        return;
      }
      const held: number[] | undefined = server.prepared.get(write.deviceId);
      server.prepared.delete(write.deviceId);
      const whole: ArrayBuffer = held !== undefined && held.length > 0 ? bytesBuffer(held) : write.value;
      const event: Record<string, Object> = {
        'serverId': server.id, 'serviceId': service, 'characteristicId': characteristic, 'value': hexOf(whole)
      };
      if (write.needRsp) {
        const callbackId: number = this.nextCallbackId++;
        this.pending.set(callbackId, new Pending(write.deviceId, write.transId, write.offset));
        event['callbackId'] = callbackId;
      }
      postHostServiceEvent(MIGO_HOST_SERVICE_BLE_PERIPHERAL, MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_WRITE_REQUEST,
        event);
    });
    server.gatt.on('descriptorRead', (read: ble.DescriptorReadRequest) => {
      const key: string = `${upper(read.serviceUuid)}/${upper(read.characteristicUuid)}/${upper(read.descriptorUuid)}`;
      const value: ArrayBuffer = server.descriptors.get(key) ?? bytesBuffer([0, 0]);
      server.gatt.sendResponse({
        deviceId: read.deviceId, transId: read.transId, status: GATT_SUCCESS, offset: read.offset,
        value: value.slice(Math.min(read.offset, value.byteLength))
      });
    });
    server.gatt.on('descriptorWrite', (write: ble.DescriptorWriteRequest) => {
      const service: string = upper(write.serviceUuid);
      const characteristic: string = upper(write.characteristicUuid);
      const descriptor: string = upper(write.descriptorUuid);
      server.descriptors.set(`${service}/${characteristic}/${descriptor}`, write.value);
      if (descriptor === CCCD) {
        const bits: number = new Uint8Array(write.value)[0] ?? 0;
        const key: string = `${service}/${characteristic}`;
        const subscribers: Map<string, boolean> = server.subscribers.get(key) ?? new Map<string, boolean>();
        const was: boolean = subscribers.has(write.deviceId);
        if ((bits & 0x03) !== 0) {
          subscribers.set(write.deviceId, (bits & 0x02) !== 0);
        } else {
          subscribers.delete(write.deviceId);
        }
        server.subscribers.set(key, subscribers);
        const now: boolean = subscribers.has(write.deviceId);
        if (now !== was) {
          postHostServiceEvent(MIGO_HOST_SERVICE_BLE_PERIPHERAL,
            now ? MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_SUBSCRIBED :
              MIGO_BLE_PERIPHERAL_EVENT_CHARACTERISTIC_UNSUBSCRIBED,
            { 'serverId': server.id, 'serviceId': service, 'characteristicId': characteristic });
        }
      }
      if (write.needRsp) {
        server.gatt.sendResponse({
          deviceId: write.deviceId, transId: write.transId, status: GATT_SUCCESS, offset: write.offset,
          value: write.value
        });
      }
    });
    server.gatt.on('connectionStateChange', (change: ble.BLEConnectionChangeState) => {
      const connected: boolean = change.state === constant.ProfileConnectionState.STATE_CONNECTED;
      if (change.state !== constant.ProfileConnectionState.STATE_CONNECTED &&
        change.state !== constant.ProfileConnectionState.STATE_DISCONNECTED) {
        return;
      }
      if (!connected) {
        server.subscribers.forEach((subscribers: Map<string, boolean>) => {
          subscribers.delete(change.deviceId);
        });
        server.prepared.delete(change.deviceId);
      }
      postHostServiceEvent(MIGO_HOST_SERVICE_BLE_PERIPHERAL, MIGO_BLE_PERIPHERAL_EVENT_CONNECTION_STATE_CHANGED,
        { 'serverId': server.id, 'deviceId': change.deviceId, 'connected': connected });
    });
  }
}
