/*
 * The OpenHarmony host's services, installed once for the app's life: the
 * host-service channel with the built-in services (and the app's own provider
 * in front of them), the device callbacks, the soft keyboard, the device
 * reports and the system's memory warnings.
 */

import { AbilityConstant, common, Configuration, EnvironmentCallback, Permissions } from '@kit.AbilityKit';
import migohost from 'libmigohost.so';
import { UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { MigoBuiltInHostServices } from './MigoBuiltInHostServices';
import { MigoDeviceReports } from './MigoDeviceReports';
import { MigoHostServiceProvider, MigoHostServices } from './MigoHostServices';
import { MigoKeyboard } from './MigoKeyboard';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';

export class MigoHostKit {
  private static installed: MigoHostKit | null = null;
  private readonly builtIn: MigoBuiltInHostServices;
  private readonly reports: MigoDeviceReports;
  private readonly keyboard: MigoKeyboard;

  private constructor(context: common.UIAbilityContext, ui: UIContext) {
    this.reports = new MigoDeviceReports(context);
    this.keyboard = new MigoKeyboard(context, ui);
    this.builtIn = new MigoBuiltInHostServices(context, ui, (refused: Permissions[]) => {
      this.reports.permissionsChanged(refused);
    });
  }

  /* Before the engine starts. `app` answers the services only the app can (adverts, payment, sign-in, sharing,
   * its mini programs, ...); the built-in services answer the rest the system offers. Later calls keep the first
   * installation. */
  static install(context: common.UIAbilityContext, ui: UIContext, app: MigoHostServiceProvider | null): void {
    if (MigoHostKit.installed !== null) {
      return;
    }
    const kit: MigoHostKit = new MigoHostKit(context, ui);
    MigoHostKit.installed = kit;
    const providers: MigoHostServiceProvider[] = app === null ? [kit.builtIn] : [app, kit.builtIn];
    const services: number = MigoHostServices.install(providers);
    const devices: number = kit.builtIn.installDeviceHandlers();
    const keyboard: number = kit.keyboard.install();
    if (services !== 0 || devices !== 0 || keyboard !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'host services refused: %{public}d / %{public}d / %{public}d', services,
        devices, keyboard);
    }
    kit.reports.start();
    kit.watchMemory(context);
  }

  /* The system's memory warnings, as the common platform's levels (Android's onTrimMemory values): the engine frees
   * caches for the level and tells content (onMemoryWarning). */
  private watchMemory(context: common.UIAbilityContext): void {
    const callback: EnvironmentCallback = {
      onConfigurationUpdated: (_config: Configuration): void => {},
      onMemoryLevel: (level: AbilityConstant.MemoryLevel): void => {
        const warning: number = level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL ? 15 :
          level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ? 10 : 5;
        migohost.postMemoryWarning(warning);
      }
    };
    try {
      context.getApplicationContext().on('environment', callback);
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'memory warnings not watched: %{public}s', String(e));
    }
  }

  /* The app is in front again: what the player changed in the settings meanwhile is reported. */
  static foreground(): void {
    const kit: MigoHostKit | null = MigoHostKit.installed;
    if (kit === null) {
      return;
    }
    kit.builtIn.refreshScopeStates();
    kit.reports.permissionsChanged([]);
    kit.builtIn.resumeCameras();
  }
}
