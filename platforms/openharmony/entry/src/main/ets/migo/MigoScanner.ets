/*
 * scanCode (MIGO_HOST_SERVICE_SCAN_CODE) through the system's scanner (Scan Kit's startScanForResult): its own page
 * over the game, the camera, and -- unless content asks for the camera only -- its album button. What it read comes
 * back as the reference documents it: the text, the kind of code (named as the reference names it), the character
 * set, the path (none: no code here leads to a page of the game's) and the code's data in base64.
 *
 * The kinds content asks for (scanType: barCode, qrCode, datamatrix, pdf417) become the scanner's; none -- or none of
 * these -- is the reference's default, bar codes and QR codes, as on Android. A player who leaves the scanner is the
 * failure "cancel".
 */

import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { util } from '@kit.ArkTS';

import { MigoHostServiceReply, MigoHostServiceRequest } from './MigoHostServices';
import { MIGO_SCAN_CODE_SCAN_CODE } from './MigoHostServiceNumbers';

const CANCEL: string = 'cancel';

/* The reference's names for the kinds of code the scanner reads (the same names Android's decoder reports). */
const KIND_NAMES: Map<scanCore.ScanType, string> = new Map<scanCore.ScanType, string>([
  [scanCore.ScanType.AZTEC_CODE, 'AZTEC'],
  [scanCore.ScanType.CODABAR_CODE, 'CODABAR'],
  [scanCore.ScanType.CODE39_CODE, 'CODE_39'],
  [scanCore.ScanType.CODE93_CODE, 'CODE_93'],
  [scanCore.ScanType.CODE128_CODE, 'CODE_128'],
  [scanCore.ScanType.DATAMATRIX_CODE, 'DATA_MATRIX'],
  [scanCore.ScanType.EAN8_CODE, 'EAN_8'],
  [scanCore.ScanType.EAN13_CODE, 'EAN_13'],
  [scanCore.ScanType.ITF14_CODE, 'ITF'],
  [scanCore.ScanType.PDF417_CODE, 'PDF_417'],
  [scanCore.ScanType.QR_CODE, 'QR_CODE'],
  [scanCore.ScanType.UPC_A_CODE, 'UPC_A'],
  [scanCore.ScanType.UPC_E_CODE, 'UPC_E'],
  // The system's own two-dimensional code, which the reference has no name for: called what it is.
  [scanCore.ScanType.MULTIFUNCTIONAL_CODE, 'MULTIFUNCTIONAL_CODE'],
]);

function reasonOf(e: Object): string {
  const error: BusinessError = e as BusinessError;
  return error.message !== undefined && error.message.length > 0 ? error.message : String(e);
}

/* The scanner's kinds for content's scanType. */
export function scanTypesOf(requested: string[]): scanCore.ScanType[] {
  const kinds: scanCore.ScanType[] = [];
  const add = (kind: scanCore.ScanType): void => {
    if (!kinds.includes(kind)) {
      kinds.push(kind);
    }
  };
  for (const name of requested) {
    switch (name) {
      case 'barCode':
        add(scanCore.ScanType.ONE_D_CODE);
        break;
      case 'qrCode':
        add(scanCore.ScanType.QR_CODE);
        add(scanCore.ScanType.AZTEC_CODE);
        break;
      case 'datamatrix':
        add(scanCore.ScanType.DATAMATRIX_CODE);
        break;
      case 'pdf417':
        add(scanCore.ScanType.PDF417_CODE);
        break;
      default:
        break;
    }
  }
  if (kinds.length === 0) {
    add(scanCore.ScanType.ONE_D_CODE);
    add(scanCore.ScanType.QR_CODE);
    add(scanCore.ScanType.AZTEC_CODE);
  }
  return kinds;
}

export class MigoScanner {
  private readonly context: common.UIAbilityContext;
  private scanning: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  call(method: number, request: MigoHostServiceRequest, reply: MigoHostServiceReply | null): void {
    if (method !== MIGO_SCAN_CODE_SCAN_CODE) {
      reply?.fail('not supported');
      return;
    }
    // One scanner at a time, as the system shows one: a second call while it is up is refused, not queued.
    if (this.scanning) {
      reply?.fail('a scanner is already open');
      return;
    }
    const requested: Object | undefined = request['scanType'];
    const names: string[] = Array.isArray(requested) ?
      (requested as Object[]).filter((item: Object) => typeof item === 'string').map((item: Object) => item as string) :
      [];
    const onlyFromCamera: Object | undefined = request['onlyFromCamera'];
    const options: scanBarcode.ScanOptions = {
      scanTypes: scanTypesOf(names),
      enableMultiMode: false,
      enableAlbum: onlyFromCamera !== true,
    };
    this.scanning = true;
    scanBarcode.startScanForResult(this.context, options).then((result: scanBarcode.ScanResult) => {
      this.scanning = false;
      const text: string = result.originalValue ?? '';
      const data: Uint8Array = new util.TextEncoder().encodeInto(text);
      reply?.succeed({
        'result': text,
        'scanType': KIND_NAMES.get(result.scanType) ?? 'UNKNOWN',
        'charSet': 'UTF-8',
        'path': '',
        'rawData': new util.Base64Helper().encodeToStringSync(data),
      });
    }).catch((e: BusinessError) => {
      this.scanning = false;
      reply?.fail(e.code === scanCore.ScanErrorCode.SCAN_SERVICE_CANCELED ? CANCEL : reasonOf(e));
    });
  }
}
