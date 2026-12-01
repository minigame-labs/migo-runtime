/*
 * The motion sensors content listens to (MIGO_HOST_SERVICE_MOTION), read from the system's sensors and posted to
 * the session as typed samples (migohost.postSensorSample), in the C ABI's units and axes
 * (include/migo/host_services.h, MigoSensorKind):
 *
 *   accelerometer   g, gravity included -- the system's m/s^2 over standard gravity; its axes are already the
 *                   convention (x right, y up the screen, z out of it)
 *   gyroscope       rad/s about the same axes
 *   device motion   the W3C DeviceOrientation angles of the rotation vector, in degrees, in the display's current
 *                   rotation (as the Android SDK computes them, DeviceSensorManager.deviceOrientationAngles)
 *   compass         the heading from magnetic north, 0..360, at five readings a second, with the system's accuracy
 *
 * Device motion and the compass share one rotation-vector subscription.
 */

import { sensor } from '@kit.SensorServiceKit';
import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const STANDARD_GRAVITY: number = 9.80665;
/* Five readings a second, as the reference documents the compass. */
const COMPASS_PERIOD_MS: number = 200;

/* include/migo/host_services.h */
export const MIGO_SENSOR_ACCELEROMETER: number = 0;
export const MIGO_SENSOR_GYROSCOPE: number = 1;
export const MIGO_SENSOR_DEVICE_MOTION: number = 2;
export const MIGO_SENSOR_COMPASS: number = 3;
const MIGO_COMPASS_ACCURACY_UNKNOWN: number = 0;
const MIGO_COMPASS_ACCURACY_HIGH: number = 1;
const MIGO_COMPASS_ACCURACY_MEDIUM: number = 2;
const MIGO_COMPASS_ACCURACY_LOW: number = 3;
const MIGO_COMPASS_ACCURACY_UNRELIABLE: number = 5;

function present(id: sensor.SensorId): boolean {
  try {
    sensor.getSingleSensorSync(id);
    return true;
  } catch (_e) {
    return false;
  }
}

/* content's interval: 'game' (20 ms), 'ui' (60 ms) or 'normal' (200 ms), the system's frequencies by name. */
function frequency(interval: string): sensor.SensorFrequency {
  return interval === 'game' ? 'game' : interval === 'ui' ? 'ui' : 'normal';
}

function compassAccuracy(accuracy: sensor.SensorAccuracy): number {
  switch (accuracy) {
    case sensor.SensorAccuracy.ACCURACY_HIGH:
      return MIGO_COMPASS_ACCURACY_HIGH;
    case sensor.SensorAccuracy.ACCURACY_MEDIUM:
      return MIGO_COMPASS_ACCURACY_MEDIUM;
    case sensor.SensorAccuracy.ACCURACY_LOW:
      return MIGO_COMPASS_ACCURACY_LOW;
    case sensor.SensorAccuracy.ACCURACY_UNRELIABLE:
      return MIGO_COMPASS_ACCURACY_UNRELIABLE;
    default:
      return MIGO_COMPASS_ACCURACY_UNKNOWN;
  }
}

/* The rotation matrix (row-major 3x3) of a unit quaternion, as Android's getRotationMatrixFromVector computes it. */
function rotationMatrix(x: number, y: number, z: number, w: number): number[] {
  const xx: number = 2 * x * x;
  const yy: number = 2 * y * y;
  const zz: number = 2 * z * z;
  const xy: number = 2 * x * y;
  const zw: number = 2 * z * w;
  const xz: number = 2 * x * z;
  const yw: number = 2 * y * w;
  const yz: number = 2 * y * z;
  const xw: number = 2 * x * w;
  return [
    1 - yy - zz, xy - zw, xz + yw,
    xy + zw, 1 - xx - zz, yz - xw,
    xz - yw, yz + xw, 1 - xx - yy,
  ];
}

/* `r` with the device's axes turned to the display's rotation: the new x and y axes in the old ones, the z axis their
 * cross product -- Android's remapCoordinateSystem for the same turn. OpenHarmony counts the display's rotation in
 * quarter turns clockwise (0..3), Android's Surface.ROTATION_* counter-clockwise: OpenHarmony's 3 is Android's
 * ROTATION_90 (the window's LANDSCAPE, measured), its 1 is ROTATION_270. */
function remapForDisplay(r: number[], rotation: number): number[] {
  let ax: number[];
  let ay: number[];
  switch (rotation) {
    case 3:
      ax = [0, 1, 0];
      ay = [-1, 0, 0];
      break;
    case 2:
      ax = [-1, 0, 0];
      ay = [0, -1, 0];
      break;
    case 1:
      ax = [0, -1, 0];
      ay = [1, 0, 0];
      break;
    default:
      return r;
  }
  const az: number[] = [ax[1] * ay[2] - ax[2] * ay[1], ax[2] * ay[0] - ax[0] * ay[2], ax[0] * ay[1] - ax[1] * ay[0]];
  const axes: number[][] = [ax, ay, az];
  const out: number[] = new Array<number>(9).fill(0);
  for (let row = 0; row < 3; row++) {
    for (let column = 0; column < 3; column++) {
      const axis: number[] = axes[column];
      out[row * 3 + column] = r[row * 3] * axis[0] + r[row * 3 + 1] * axis[1] + r[row * 3 + 2] * axis[2];
    }
  }
  return out;
}

/* The W3C DeviceOrientation angles of `r`, in degrees: alpha [0, 360), beta [-180, 180), gamma [-90, 90) --
 * R = Rz(alpha) Rx(beta) Ry(gamma), decomposed as the specification does. */
export function deviceOrientationAngles(r: number[]): number[] {
  let alpha: number;
  let beta: number;
  let gamma: number;
  if (r[8] > 0) {
    alpha = Math.atan2(-r[1], r[4]);
    beta = Math.asin(r[7]);
    gamma = Math.atan2(-r[6], r[8]);
  } else if (r[8] < 0) {
    alpha = Math.atan2(r[1], -r[4]);
    beta = -Math.asin(r[7]);
    beta += beta >= 0 ? -Math.PI : Math.PI;
    gamma = Math.atan2(r[6], -r[8]);
  } else if (r[6] > 0) {
    alpha = Math.atan2(-r[1], r[4]);
    beta = Math.asin(r[7]);
    gamma = -Math.PI / 2;
  } else if (r[6] < 0) {
    alpha = Math.atan2(r[1], -r[4]);
    beta = -Math.asin(r[7]);
    beta += beta >= 0 ? -Math.PI : Math.PI;
    gamma = -Math.PI / 2;
  } else {
    // Gimbal lock: alpha and gamma turn about one axis; the whole turn is alpha.
    alpha = Math.atan2(r[3], r[0]);
    beta = r[7] > 0 ? Math.PI / 2 : -Math.PI / 2;
    gamma = 0;
  }
  if (alpha < 0) {
    alpha += 2 * Math.PI;
  }
  const degrees: number = 180 / Math.PI;
  return [(alpha * degrees) % 360, beta * degrees, gamma * degrees];
}

function post(kind: number, x: number, y: number, z: number, accuracy: number): void {
  // Refused only between sessions or with no surface attached: there is no one to tell.
  migohost.postSensorSample(kind, x, y, z, accuracy);
}

export class MigoMotion {
  private accelerometer: ((data: sensor.AccelerometerResponse) => void) | null = null;
  private gyroscope: ((data: sensor.GyroscopeResponse) => void) | null = null;
  private rotation: ((data: sensor.RotationVectorResponse) => void) | null = null;
  private motionOn: boolean = false;
  private compassOn: boolean = false;
  private motionInterval: sensor.SensorFrequency = 'normal';
  private lastCompassMs: number = 0;

  /* Why `kind` cannot start on this device, or '' when it can. */
  missing(kind: number): string {
    switch (kind) {
      case MIGO_SENSOR_ACCELEROMETER:
        return present(sensor.SensorId.ACCELEROMETER) ? '' : 'the device has no accelerometer';
      case MIGO_SENSOR_GYROSCOPE:
        return present(sensor.SensorId.GYROSCOPE) ? '' : 'the device has no gyroscope';
      case MIGO_SENSOR_DEVICE_MOTION:
      case MIGO_SENSOR_COMPASS:
        return present(sensor.SensorId.ROTATION_VECTOR) ? '' : 'the device has no rotation vector sensor';
      default:
        return 'not supported';
    }
  }

  /* Start `kind` at `interval` (a running one restarts at the new rate). Throws what the system threw. */
  start(kind: number, interval: string): void {
    const rate: sensor.SensorFrequency = frequency(interval);
    switch (kind) {
      case MIGO_SENSOR_ACCELEROMETER: {
        this.stop(kind);
        const listener = (data: sensor.AccelerometerResponse): void => {
          post(MIGO_SENSOR_ACCELEROMETER, data.x / STANDARD_GRAVITY, data.y / STANDARD_GRAVITY,
            data.z / STANDARD_GRAVITY, 0);
        };
        sensor.on(sensor.SensorId.ACCELEROMETER, listener, { interval: rate });
        this.accelerometer = listener;
        return;
      }
      case MIGO_SENSOR_GYROSCOPE: {
        this.stop(kind);
        const listener = (data: sensor.GyroscopeResponse): void => {
          post(MIGO_SENSOR_GYROSCOPE, data.x, data.y, data.z, 0);
        };
        sensor.on(sensor.SensorId.GYROSCOPE, listener, { interval: rate });
        this.gyroscope = listener;
        return;
      }
      case MIGO_SENSOR_DEVICE_MOTION:
        this.motionOn = true;
        this.motionInterval = rate;
        this.subscribeRotation();
        return;
      case MIGO_SENSOR_COMPASS:
        this.compassOn = true;
        this.lastCompassMs = 0;
        this.subscribeRotation();
        return;
      default:
        throw new Error('not supported');
    }
  }

  stop(kind: number): void {
    try {
      switch (kind) {
        case MIGO_SENSOR_ACCELEROMETER:
          if (this.accelerometer !== null) {
            sensor.off(sensor.SensorId.ACCELEROMETER, this.accelerometer);
            this.accelerometer = null;
          }
          return;
        case MIGO_SENSOR_GYROSCOPE:
          if (this.gyroscope !== null) {
            sensor.off(sensor.SensorId.GYROSCOPE, this.gyroscope);
            this.gyroscope = null;
          }
          return;
        case MIGO_SENSOR_DEVICE_MOTION:
          this.motionOn = false;
          this.subscribeRotation();
          return;
        case MIGO_SENSOR_COMPASS:
          this.compassOn = false;
          this.subscribeRotation();
          return;
        default:
          return;
      }
    } catch (e) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'sensor %{public}d not stopped: %{public}s', kind, String(e));
    }
  }

  /* One rotation-vector subscription for whichever of device motion and the compass runs, at device motion's rate
   * (the compass is held to its own five a second); none when neither does. */
  private subscribeRotation(): void {
    if (this.rotation !== null) {
      sensor.off(sensor.SensorId.ROTATION_VECTOR, this.rotation);
      this.rotation = null;
    }
    if (!this.motionOn && !this.compassOn) {
      return;
    }
    const listener = (data: sensor.RotationVectorResponse): void => {
      const r: number[] = rotationMatrix(data.x, data.y, data.z, data.w);
      if (this.motionOn) {
        let rotation: number = 0;
        try {
          rotation = display.getDefaultDisplaySync().rotation;
        } catch (_e) {
          // The natural orientation.
        }
        const angles: number[] = deviceOrientationAngles(remapForDisplay(r, rotation));
        post(MIGO_SENSOR_DEVICE_MOTION, angles[0], angles[1], angles[2], 0);
      }
      if (this.compassOn) {
        const now: number = Date.now();
        if (now - this.lastCompassMs >= COMPASS_PERIOD_MS) {
          this.lastCompassMs = now;
          // The azimuth of the device's y axis, as Android's getOrientation answers it.
          let heading: number = Math.atan2(r[1], r[4]) * 180 / Math.PI;
          if (heading < 0) {
            heading += 360;
          }
          post(MIGO_SENSOR_COMPASS, heading % 360, 0, 0, compassAccuracy(data.accuracy));
        }
      }
    };
    sensor.on(sensor.SensorId.ROTATION_VECTOR, listener, { interval: this.motionOn ? this.motionInterval : 'normal' });
    this.rotation = listener;
  }
}
