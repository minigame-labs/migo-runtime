/*
 * A mouse and its wheel over the game's surface, as the C ABI's pointer and wheel events: the page hands its onMouse
 * here, and the host's views over the game their onAxisEvent -- an axis event goes only to the topmost component under
 * the pointer, and does not bubble to the page. Not the XComponent's native mouse and axis callbacks: those hear no
 * button but the left one, and no axis at all (measured on the API 20 emulator). The mouse's left button reaches
 * content as touch too -- ArkUI turns it into touch -- which the C ABI leaves to the host: content written for a
 * phone listens for touch, content written for a PC platform for the mouse, and each hears what it listens for.
 */

import migohost from 'libmigohost.so';

// MIGO_POINTER_EVENT_*, MIGO_WHEEL_DELTA_MODE_*.
const POINTER_DOWN: number = 0;
const POINTER_MOVE: number = 1;
const POINTER_UP: number = 2;
const DELTA_PIXEL: number = 0;
const DELTA_LINE: number = 1;
/* A wheel's axis value is degrees, 15 a notch; a notch scrolls three lines, as every toolkit and browser does. */
const DEGREES_PER_NOTCH: number = 15;
const LINES_PER_NOTCH: number = 3;

/* DOM MouseEvent.button: 0 primary, 1 auxiliary, 2 secondary, 3 back, 4 forward. */
function domButton(button: MouseButton): number {
  switch (button) {
    case MouseButton.Middle:
      return 1;
    case MouseButton.Right:
      return 2;
    case MouseButton.Back:
      return 3;
    case MouseButton.Forward:
      return 4;
    default:
      return 0;
  }
}

/* The component's onMouse. x and y are the component's vp, which are content's CSS pixels. */
export function migoMouse(event: MouseEvent): void {
  let type: number;
  switch (event.action) {
    case MouseAction.Press:
      type = POINTER_DOWN;
      break;
    case MouseAction.Release:
    case MouseAction.CANCEL:
      type = POINTER_UP;
      break;
    case MouseAction.Move:
      type = POINTER_MOVE;
      break;
    default:
      return;
  }
  migohost.postPointerEvent(type, domButton(event.button), event.x, event.y, event.timestamp / 1000000);
}

/* The component's onAxisEvent: a wheel in lines, a touchpad's two-finger swipe in pixels. OpenHarmony's positive is a
 * scroll towards the top; the DOM's is the other way. A scroll is a BEGIN and its UPDATEs, each with its own step;
 * the END that closes it repeats the last one (measured), so it is not a scroll of its own. */
export function migoAxis(event: AxisEvent): void {
  if (event.action !== AxisAction.BEGIN && event.action !== AxisAction.UPDATE) {
    return;
  }
  const vertical: number = event.getVerticalAxisValue();
  const horizontal: number = event.getHorizontalAxisValue();
  if (vertical === 0 && horizontal === 0) {
    return;
  }
  if (event.sourceTool === SourceTool.TOUCHPAD) {
    migohost.postWheelEvent(DELTA_PIXEL, -horizontal, -vertical, event.timestamp / 1000000);
    return;
  }
  const lines: number = LINES_PER_NOTCH / DEGREES_PER_NOTCH;
  migohost.postWheelEvent(DELTA_LINE, -horizontal * lines, -vertical * lines, event.timestamp / 1000000);
}
