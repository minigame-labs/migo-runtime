/*
 * The native UI content asks for: a toast or loading indicator, and a modal.
 *
 * Both are ArkUI custom dialogs rather than the system's toast and alert. The
 * system toast has no icon, cannot hold off touches (a toast's `mask`), and
 * can only be closed by id from API 18; the system alert closes when the player
 * taps outside it, which a modal here must not, and has no text field for an
 * editable one. A custom dialog does all of it, and both look as the reference
 * platform draws them: a dark rounded square with the icon over the title, and
 * a white card with the title, the content or a field, and up to two buttons.
 */

import { ComponentContent, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';

/* A toast's or loading indicator's look. */
class IndicatorLook {
  title: string;
  /* 'success', 'error', 'loading' or 'none'. */
  icon: string;
  /* A local image path shown instead of the icon, or ''. */
  image: string;

  constructor(title: string, icon: string, image: string) {
    this.title = title;
    this.icon = icon;
    this.image = image;
  }
}

@Builder
function indicatorBuilder(look: IndicatorLook) {
  Column({ space: 10 }) {
    if (look.image.length > 0) {
      Image(look.image).width(40).height(40).objectFit(ImageFit.Contain)
    } else if (look.icon === 'loading') {
      LoadingProgress().width(40).height(40).color(Color.White)
    } else if (look.icon === 'success') {
      Text('✓').fontSize(40).fontColor(Color.White)
    } else if (look.icon === 'error') {
      Text('✕').fontSize(36).fontColor(Color.White)
    }
    if (look.title.length > 0) {
      Text(look.title)
        .fontSize(15)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .maxLines(look.icon === 'none' && look.image.length === 0 ? 2 : 1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
  }
  .justifyContent(FlexAlign.Center)
  .padding(16)
  .constraintSize({ minWidth: 120, maxWidth: 240, minHeight: look.icon === 'none' ? 0 : 120 })
  .backgroundColor('#CC4C4C4C')
  .borderRadius(12)
}

/* The one toast or loading indicator on screen: showing another replaces it, as on the reference platform. */
export class MigoIndicator {
  private readonly ui: UIContext;
  private shown: ComponentContent<IndicatorLook> | null = null;
  private loading: boolean = false;
  private timer: number = -1;

  constructor(ui: UIContext) {
    this.ui = ui;
  }

  /* A toast for `durationMs`, or a loading indicator until hidden (durationMs < 0). `mask` holds off touches
   * to the game while it shows. */
  show(title: string, icon: string, image: string, mask: boolean, durationMs: number): void {
    this.close();
    const content: ComponentContent<IndicatorLook> =
      new ComponentContent(this.ui, wrapBuilder(indicatorBuilder), new IndicatorLook(title, icon, image));
    this.shown = content;
    this.loading = durationMs < 0;
    this.ui.getPromptAction().openCustomDialog(content, {
      isModal: mask,
      autoCancel: false,
      alignment: DialogAlignment.Center,
      maskColor: Color.Transparent,
      onWillDismiss: () => {
        // The back button does not close an indicator; hideToast/hideLoading do.
      }
    }).catch((e: Error) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'indicator not shown: %{public}s', e.message);
    });
    if (durationMs >= 0) {
      this.timer = setTimeout(() => {
        if (this.shown === content) {
          this.close();
        }
      }, durationMs);
    }
  }

  /* hideToast hides a toast, hideLoading a loading indicator; each leaves the other alone. */
  hide(loading: boolean): void {
    if (this.shown !== null && this.loading === loading) {
      this.close();
    }
  }

  private close(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    const content: ComponentContent<IndicatorLook> | null = this.shown;
    this.shown = null;
    if (content === null) {
      return;
    }
    this.ui.getPromptAction().closeCustomDialog(content).then(() => {
      content.dispose();
    }).catch((e: Error) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'indicator not closed: %{public}s', e.message);
    });
  }
}

/* A modal's request and where its answer goes. */
class ModalModel {
  title: string;
  content: string;
  editable: boolean;
  placeholder: string;
  showCancel: boolean;
  cancelText: string;
  cancelColor: string;
  confirmText: string;
  confirmColor: string;
  /* The field's text, kept as the player types. */
  text: string;
  answer: (confirm: boolean, text: string) => void;

  constructor(title: string, content: string, editable: boolean, placeholder: string, showCancel: boolean,
    cancelText: string, cancelColor: string, confirmText: string, confirmColor: string,
    answer: (confirm: boolean, text: string) => void) {
    this.title = title;
    this.content = content;
    this.editable = editable;
    this.placeholder = placeholder;
    this.showCancel = showCancel;
    this.cancelText = cancelText;
    this.cancelColor = cancelColor;
    this.confirmText = confirmText;
    this.confirmColor = confirmColor;
    this.text = editable ? content : '';
    this.answer = answer;
  }
}

@Builder
function modalBuilder(model: ModalModel) {
  Column() {
    Column({ space: 12 }) {
      if (model.title.length > 0) {
        Text(model.title).fontSize(17).fontWeight(FontWeight.Medium).fontColor('#000000')
          .textAlign(TextAlign.Center)
      }
      if (model.editable) {
        TextInput({ text: model.content, placeholder: model.placeholder })
          .width('100%')
          .onChange((value: string) => {
            model.text = value;
          })
      } else if (model.content.length > 0) {
        Text(model.content).fontSize(15).fontColor('#808080').textAlign(TextAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 24, right: 24, top: 28, bottom: 24 })

    Divider().color('#E5E5E5')
    Row() {
      if (model.showCancel) {
        Button(model.cancelText, { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(52)
          .backgroundColor(Color.White)
          .fontColor(model.cancelColor)
          .onClick(() => {
            model.answer(false, model.text);
          })
        Divider().vertical(true).height(52).color('#E5E5E5')
      }
      Button(model.confirmText, { type: ButtonType.Normal })
        .layoutWeight(1)
        .height(52)
        .backgroundColor(Color.White)
        .fontColor(model.confirmColor)
        .fontWeight(FontWeight.Medium)
        .onClick(() => {
          model.answer(true, model.text);
        })
    }
    .width('100%')
  }
  .width(300)
  .backgroundColor(Color.White)
  .borderRadius(12)
  .clip(true)
}

/* The options of content's showModal, with the reference platform's defaults. */
export class MigoModalOptions {
  title: string = '';
  content: string = '';
  editable: boolean = false;
  placeholderText: string = '';
  showCancel: boolean = true;
  cancelText: string = '取消';
  cancelColor: string = '#000000';
  confirmText: string = '确定';
  confirmColor: string = '#576B95';
}

/* Show a modal until the player taps one of its buttons; `answer` hears which, and the field's text, or `failed`
 * why it could not be shown. */
export function showModal(ui: UIContext, options: MigoModalOptions,
  answer: (confirm: boolean, text: string) => void, failed: (reason: string) => void): void {
  let content: ComponentContent<ModalModel> | null = null;
  let answered: boolean = false;
  const model: ModalModel = new ModalModel(options.title, options.content, options.editable,
    options.placeholderText, options.showCancel, options.cancelText, options.cancelColor, options.confirmText,
    options.confirmColor, (confirm: boolean, text: string) => {
      if (answered) {
        return;
      }
      answered = true;
      const shown: ComponentContent<ModalModel> | null = content;
      if (shown !== null) {
        ui.getPromptAction().closeCustomDialog(shown).then(() => {
          shown.dispose();
        }).catch((e: Error) => {
          hilog.error(LOG_DOMAIN, LOG_TAG, 'modal not closed: %{public}s', e.message);
        });
      }
      answer(confirm, text);
    });
  content = new ComponentContent(ui, wrapBuilder(modalBuilder), model);
  ui.getPromptAction().openCustomDialog(content, {
    isModal: true,
    autoCancel: false,
    alignment: DialogAlignment.Center,
    // Only a button answers: neither a tap outside nor the back button dismisses it.
    onWillDismiss: () => {
    }
  }).catch((e: Error) => {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'modal not shown: %{public}s', e.message);
    if (!answered) {
      answered = true;
      failed(e.message);
    }
  });
}
