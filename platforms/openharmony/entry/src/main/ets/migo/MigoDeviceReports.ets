/*
 * What the engine reads without asking the host: the battery, the network, the
 * system switches and the app's authorisations. Each is reported now and again
 * whenever the system says it changed; the native bridge keeps the last report
 * of each and gives it to every session, so the reports run for the app's life,
 * not a session's.
 */

import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { batteryInfo, BusinessError, commonEventManager, power } from '@kit.BasicServicesKit';
import { access, wifiManager } from '@kit.ConnectivityKit';
import { geoLocationManager } from '@kit.LocationKit';
import { connection } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { radio } from '@kit.TelephonyKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';

/* include/migo/session.h and host_services.h */
const MIGO_BATTERY_FLAG_CHARGING: number = 1;
const MIGO_BATTERY_FLAG_LOW_POWER_MODE: number = 2;
const MIGO_NETWORK_NONE: number = 0;
const MIGO_NETWORK_WIFI: number = 1;
const MIGO_NETWORK_UNKNOWN: number = 2;
const MIGO_NETWORK_2G: number = 3;
const MIGO_NETWORK_3G: number = 4;
const MIGO_NETWORK_4G: number = 5;
const MIGO_NETWORK_5G: number = 6;
const MIGO_NETWORK_FLAG_CONNECTED: number = 1;
const MIGO_NETWORK_FLAG_SYSTEM_PROXY: number = 2;
const MIGO_SYSTEM_SETTING_FLAG_BLUETOOTH_ENABLED: number = 1;
const MIGO_SYSTEM_SETTING_FLAG_LOCATION_ENABLED: number = 2;
const MIGO_SYSTEM_SETTING_FLAG_WIFI_ENABLED: number = 4;
const MIGO_AUTHORIZATION_NOT_DETERMINED: number = 0;
const MIGO_AUTHORIZATION_AUTHORIZED: number = 1;
const MIGO_AUTHORIZATION_DENIED: number = 2;

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  return error.message !== undefined && error.message.length > 0 ? error.message : String(e);
}

/* A cellular connection's generation, from the first card slot's radio technology (the data card on a phone with
 * one; reading it needs GET_NETWORK_INFO, which the host declares). */
function cellularGeneration(): number {
  try {
    const tech: number = radio.getRadioTechSync(0).psRadioTech;
    switch (tech) {
      case radio.RadioTechnology.RADIO_TECHNOLOGY_GSM:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_1XRTT:
        return MIGO_NETWORK_2G;
      case radio.RadioTechnology.RADIO_TECHNOLOGY_WCDMA:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_HSPA:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_HSPAP:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_TD_SCDMA:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_EVDO:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_EHRPD:
        return MIGO_NETWORK_3G;
      case radio.RadioTechnology.RADIO_TECHNOLOGY_LTE:
      case radio.RadioTechnology.RADIO_TECHNOLOGY_LTE_CA:
        return MIGO_NETWORK_4G;
      case radio.RadioTechnology.RADIO_TECHNOLOGY_NR:
        return MIGO_NETWORK_5G;
      default:
        return MIGO_NETWORK_UNKNOWN;
    }
  } catch (_e) {
    return MIGO_NETWORK_UNKNOWN;
  }
}

export class MigoDeviceReports {
  private readonly context: common.UIAbilityContext;
  private readonly atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  private batterySubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private netConnection: connection.NetConnection | null = null;
  /* System permissions the player refused when this app asked: reported as denied, not "not determined". */
  private readonly refused: Set<string> = new Set<string>();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  /* Report everything now and subscribe to its changes. */
  start(): void {
    this.reportBattery();
    this.reportNetwork();
    this.reportSystemSettings();
    this.reportAuthorizations();
    this.subscribeBattery();
    this.subscribeNetwork();
    try {
      geoLocationManager.on('locationEnabledChange', () => {
        this.reportSystemSettings();
      });
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'location switch not observed: %{public}s', reasonOf(e));
    }
    try {
      wifiManager.on('wifiStateChange', () => {
        this.reportSystemSettings();
      });
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'wifi switch not observed: %{public}s', reasonOf(e));
    }
    this.observeBluetooth();
  }

  /* A permission was asked -- `refused` the ones the player refused -- or the player came back from the
   * settings. */
  permissionsChanged(refused: Permissions[]): void {
    for (const permission of refused) {
      this.refused.add(permission);
    }
    this.reportAuthorizations();
    this.reportSystemSettings();
    this.observeBluetooth();
  }

  // ---- battery --------------------------------------------------------------------------------

  private reportBattery(): void {
    // A device without a battery reports none: content's getBatteryInfo then fails as unsupported.
    if (!batteryInfo.isBatteryPresent) {
      return;
    }
    let flags: number = 0;
    if (batteryInfo.pluggedType !== batteryInfo.BatteryPluggedType.NONE) {
      flags |= MIGO_BATTERY_FLAG_CHARGING;
    }
    const mode: power.DevicePowerMode = power.getPowerMode();
    if (mode === power.DevicePowerMode.MODE_POWER_SAVE || mode === power.DevicePowerMode.MODE_EXTREME_POWER_SAVE) {
      flags |= MIGO_BATTERY_FLAG_LOW_POWER_MODE;
    }
    const level: number = Math.max(0, Math.min(100, Math.round(batteryInfo.batterySOC)));
    const rc: number = migohost.setBatteryStatus(level, flags);
    if (rc !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'battery report refused: %{public}d', rc);
    }
  }

  private subscribeBattery(): void {
    const info: commonEventManager.CommonEventSubscribeInfo = {
      events: [
        commonEventManager.Support.COMMON_EVENT_BATTERY_CHANGED,
        commonEventManager.Support.COMMON_EVENT_POWER_CONNECTED,
        commonEventManager.Support.COMMON_EVENT_POWER_DISCONNECTED,
        commonEventManager.Support.COMMON_EVENT_POWER_SAVE_MODE_CHANGED,
      ]
    };
    commonEventManager.createSubscriber(info).then((subscriber: commonEventManager.CommonEventSubscriber) => {
      this.batterySubscriber = subscriber;
      commonEventManager.subscribe(subscriber, (e: BusinessError) => {
        if (e && e.code !== 0) {
          hilog.error(LOG_DOMAIN, LOG_TAG, 'battery events: %{public}s', reasonOf(e));
          return;
        }
        this.reportBattery();
      });
    }).catch((e: BusinessError) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'battery events not subscribed: %{public}s', reasonOf(e));
    });
  }

  // ---- network --------------------------------------------------------------------------------

  private reportNetwork(): void {
    let type: number = MIGO_NETWORK_NONE;
    let flags: number = 0;
    try {
      const handle: connection.NetHandle = connection.getDefaultNetSync();
      if (handle.netId !== 0) {
        const capabilities: connection.NetCapabilities = connection.getNetCapabilitiesSync(handle);
        const bearers: connection.NetBearType[] = capabilities.bearerTypes;
        if (bearers.includes(connection.NetBearType.BEARER_WIFI) ||
          bearers.includes(connection.NetBearType.BEARER_ETHERNET)) {
          // A wired network is reported as Wi-Fi, as every desktop host does: content has no other word for it.
          type = MIGO_NETWORK_WIFI;
        } else if (bearers.includes(connection.NetBearType.BEARER_CELLULAR)) {
          type = cellularGeneration();
        } else {
          type = MIGO_NETWORK_UNKNOWN;
        }
        const caps: connection.NetCap[] = capabilities.networkCap ?? [];
        if (caps.includes(connection.NetCap.NET_CAPABILITY_VALIDATED) ||
          caps.includes(connection.NetCap.NET_CAPABILITY_INTERNET)) {
          flags |= MIGO_NETWORK_FLAG_CONNECTED;
        }
      }
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'network not read: %{public}s', reasonOf(e));
    }
    connection.getDefaultHttpProxy().then((proxy: connection.HttpProxy) => {
      if (type !== MIGO_NETWORK_NONE && proxy.host !== undefined && proxy.host.length > 0) {
        flags |= MIGO_NETWORK_FLAG_SYSTEM_PROXY;
      }
    }).catch((_e: BusinessError) => {
      // No proxy known: none reported.
    }).finally(() => {
      const rc: number = migohost.reportNetwork(type, flags, 0);
      if (rc !== 0) {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'network report refused: %{public}d', rc);
      }
    });
  }

  private subscribeNetwork(): void {
    const watched: connection.NetConnection = connection.createNetConnection();
    this.netConnection = watched;
    watched.on('netAvailable', () => {
      this.reportNetwork();
    });
    watched.on('netLost', () => {
      this.reportNetwork();
    });
    watched.on('netUnavailable', () => {
      this.reportNetwork();
    });
    watched.on('netCapabilitiesChange', () => {
      this.reportNetwork();
    });
    watched.register((e: BusinessError) => {
      if (e && e.code !== 0) {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'network changes not observed: %{public}s', reasonOf(e));
      }
    });
  }

  // ---- system switches ------------------------------------------------------------------------

  private reportSystemSettings(): void {
    let flags: number = 0;
    try {
      // Reading the adapter's state needs ACCESS_BLUETOOTH: without it the switch reads as off.
      if (this.granted('ohos.permission.ACCESS_BLUETOOTH') &&
        access.getState() === access.BluetoothState.STATE_ON) {
        flags |= MIGO_SYSTEM_SETTING_FLAG_BLUETOOTH_ENABLED;
      }
    } catch (_e) {
      // Off, as far as this app can tell.
    }
    try {
      if (geoLocationManager.isLocationEnabled()) {
        flags |= MIGO_SYSTEM_SETTING_FLAG_LOCATION_ENABLED;
      }
    } catch (_e) {
    }
    try {
      if (wifiManager.isWifiActive()) {
        flags |= MIGO_SYSTEM_SETTING_FLAG_WIFI_ENABLED;
      }
    } catch (_e) {
    }
    const rc: number = migohost.setSystemSettings(flags);
    if (rc !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'system settings report refused: %{public}d', rc);
    }
  }

  private bluetoothObserved: boolean = false;

  private observeBluetooth(): void {
    if (this.bluetoothObserved || !this.granted('ohos.permission.ACCESS_BLUETOOTH')) {
      return;
    }
    try {
      access.on('stateChange', () => {
        this.reportSystemSettings();
      });
      this.bluetoothObserved = true;
    } catch (e) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'bluetooth switch not observed: %{public}s', reasonOf(e));
    }
  }

  // ---- authorisations -------------------------------------------------------------------------

  private granted(permission: Permissions): boolean {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return this.atManager.checkAccessTokenSync(info.appInfo.accessTokenId, permission) ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_e) {
      return false;
    }
  }

  /* MIGO_AUTHORIZATION_* for `permissions`: authorized when any is granted, denied when the player refused one
   * this app asked for, and otherwise not determined -- the system does not tell an app which of the last two
   * a permission it does not hold is. */
  private authorization(permissions: Permissions[]): number {
    if (permissions.some((permission: Permissions) => this.granted(permission))) {
      return MIGO_AUTHORIZATION_AUTHORIZED;
    }
    if (permissions.some((permission: Permissions) => this.refused.has(permission))) {
      return MIGO_AUTHORIZATION_DENIED;
    }
    return MIGO_AUTHORIZATION_NOT_DETERMINED;
  }

  private reportAuthorizations(): void {
    let notification: number = MIGO_AUTHORIZATION_NOT_DETERMINED;
    try {
      notification = notificationManager.isNotificationEnabledSync() ? MIGO_AUTHORIZATION_AUTHORIZED :
        MIGO_AUTHORIZATION_DENIED;
    } catch (_e) {
    }
    const precise: boolean = this.granted('ohos.permission.LOCATION');
    const approximate: boolean = this.granted('ohos.permission.APPROXIMATELY_LOCATION');
    const values: number[] = [
      // album: saving goes through the system's own confirmation each time.
      MIGO_AUTHORIZATION_AUTHORIZED,
      this.authorization(['ohos.permission.ACCESS_BLUETOOTH']),
      this.authorization(['ohos.permission.CAMERA']),
      this.authorization(['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION']),
      this.authorization(['ohos.permission.MICROPHONE']),
      notification,
      notification,
      notification,
      notification,
      this.authorization(['ohos.permission.WRITE_CALENDAR']),
      // locationReducedAccuracy: the approximate location granted without the precise one.
      approximate && !precise ? MIGO_AUTHORIZATION_AUTHORIZED : MIGO_AUTHORIZATION_NOT_DETERMINED,
    ];
    const rc: number = migohost.setAppAuthorizeSetting(values);
    if (rc !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'authorisation report refused: %{public}d', rc);
    }
  }
}
