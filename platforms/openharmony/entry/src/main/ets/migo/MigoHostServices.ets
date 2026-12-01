/*
 * The host-service channel, answered in ArkTS.
 *
 * Content's requests of the host (include/migo/host_services.h) reach this
 * module from the native bridge (cpp/host_service_bridge.cpp): a service, a
 * method and the request's options as JSON, on the ArkTS thread. Each service
 * is answered by one provider -- the app's own, for what only the app can do
 * (adverts, payment, sign-in, sharing, its own mini programs), or the host's
 * built-in one (MigoBuiltInHostServices) for what the system offers. A service
 * no provider answers is not declared, and content's API for it fails the way
 * it does on a platform without it.
 *
 * A call is answered exactly once through its MigoHostServiceReply; a command
 * has none. Install before the engine starts: the services a session is
 * created with are the ones declared then.
 */

import migohost from 'libmigohost.so';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';

/* include/migo/host_services.h: a call's outcome. */
export const MIGO_HOST_SERVICE_STATUS_OK: number = 0;
export const MIGO_HOST_SERVICE_STATUS_FAIL: number = 1;

/* A service's bit in the services a provider answers. */
export function hostServiceBit(service: number): number {
  return Math.pow(2, service);
}

/* Whether `services` (a set of bits) has `service`. Not `&`: a bit past 30 would not survive it. */
export function hasHostService(services: number, service: number): boolean {
  return Math.floor(services / hostServiceBit(service)) % 2 === 1;
}

/* A request's options. */
export type MigoHostServiceRequest = Record<string, Object>;

/* One call's answer, given exactly once; a second is ignored and logged. */
export class MigoHostServiceReply {
  private readonly callId: string;
  private answered: boolean = false;

  constructor(callId: string) {
    this.callId = callId;
  }

  /* Success, with the result's fields (none for an empty result). */
  succeed(result?: Record<string, Object>): void {
    this.finish(MIGO_HOST_SERVICE_STATUS_OK, result === undefined ? '' : JSON.stringify(result), '', null);
  }

  /* Failure: the reason without the API's name (content composes "<api>:fail <reason>"), and the API's numeric
   * code when it has one. */
  fail(reason: string, errorCode?: number): void {
    this.finish(MIGO_HOST_SERVICE_STATUS_FAIL, '', reason.length > 0 ? reason : 'fail',
      errorCode === undefined ? null : errorCode);
  }

  /* Progress on a call still in flight (a download's), any number of times before the answer. */
  progress(fields: Record<string, Object>): void {
    if (this.answered) {
      return;
    }
    const rc: number = migohost.updateHostServiceCall(this.callId, JSON.stringify(fields));
    if (rc !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'progress refused: %{public}d', rc);
    }
  }

  private finish(status: number, payload: string, message: string, errorCode: number | null): void {
    if (this.answered) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'a host-service call was answered twice');
      return;
    }
    this.answered = true;
    const rc: number = migohost.completeHostServiceCall(this.callId, status, payload, message, errorCode);
    if (rc !== 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'answer refused: %{public}d', rc);
    }
  }
}

/* What answers some of the host's services. */
export interface MigoHostServiceProvider {
  /* The services answered, as hostServiceBit bits. */
  services(): number;
  /* One request. `reply` is null for a command, which is answered by nothing. */
  call(service: number, method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void;
}

/* Post one of a service's events (an advert closing, the screen captured). */
export function postHostServiceEvent(service: number, event: number, payload: Record<string, Object>): void {
  const rc: number = migohost.postHostServiceEvent(service, event, JSON.stringify(payload));
  if (rc !== 0) {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'event %{public}d.%{public}d refused: %{public}d', service, event, rc);
  }
}

/* The channel: providers in order of precedence, each service answered by the first that has it. */
export class MigoHostServices {
  private readonly owners: Map<number, MigoHostServiceProvider> = new Map<number, MigoHostServiceProvider>();

  private constructor(providers: MigoHostServiceProvider[]) {
    for (const provider of providers) {
      const services: number = provider.services();
      for (let service = 0; service < 64; service++) {
        if (hasHostService(services, service) && !this.owners.has(service)) {
          this.owners.set(service, provider);
        }
      }
    }
  }

  /* Declare the providers' services to the next session, the first provider's before the later ones'. Returns
   * the native result (0 when installed). */
  static install(providers: MigoHostServiceProvider[]): number {
    const channel: MigoHostServices = new MigoHostServices(providers);
    let declared: number = 0;
    channel.owners.forEach((_provider: MigoHostServiceProvider, service: number) => {
      declared += hostServiceBit(service);
    });
    return migohost.setHostServices(declared,
      (callId: string, service: number, method: number, payload: string) => {
        channel.dispatch(callId, service, method, payload);
      });
  }

  private dispatch(callId: string, service: number, method: number, payload: string): void {
    const reply: MigoHostServiceReply | null = callId === '0' ? null : new MigoHostServiceReply(callId);
    const provider: MigoHostServiceProvider | undefined = this.owners.get(service);
    if (provider === undefined) {
      reply?.fail('not supported');
      return;
    }
    let request: MigoHostServiceRequest = {};
    try {
      if (payload.length > 0) {
        request = JSON.parse(payload) as MigoHostServiceRequest;
      }
    } catch (_e) {
      reply?.fail('the request is not JSON');
      return;
    }
    try {
      provider.call(service, method, request, reply);
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'host service %{public}d.%{public}d threw: %{public}s', service, method,
        String(e));
      reply?.fail('the host failed');
    }
  }
}
