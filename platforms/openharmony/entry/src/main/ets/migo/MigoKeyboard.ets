/*
 * The soft keyboard content asks for (migo.showKeyboard): a text field along the bottom of the game, above the
 * system's keyboard, as the reference platform shows one -- an ArkUI custom dialog, so it rides above the keyboard
 * (keyboardAvoidMode) and leaves the game's touches alone (not modal).
 *
 * What the player types goes to the session as MIGO_KEYBOARD_EVENT_INPUT; the confirm key as CONFIRM (the field
 * stays when content asked to hold it); the field closing -- content's hideKeyboard, the confirm key, the back key,
 * the field losing focus, the system's keyboard going -- as COMPLETE with what was left, after a height of 0. The
 * system keyboard's height is reported in CSS pixels while the field shows. Text content sets (updateKeyboard) is
 * not an edit and is not echoed back.
 */

import { ComponentContent, UIContext, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import migohost from 'libmigohost.so';

const LOG_DOMAIN: number = 0xF000;
const LOG_TAG: string = 'migo-host';
const FIELD_KEY: string = 'migo-keyboard-field';

/* include/migo/input.h and session.h */
const MIGO_KEYBOARD_EVENT_INPUT: number = 0;
const MIGO_KEYBOARD_EVENT_CONFIRM: number = 1;
const MIGO_KEYBOARD_EVENT_COMPLETE: number = 2;
const MIGO_KEYBOARD_EVENT_HEIGHT_CHANGE: number = 3;
const MIGO_KEYBOARD_FLAG_MULTIPLE: number = 1;
const MIGO_KEYBOARD_FLAG_CONFIRM_HOLD: number = 2;
const MIGO_KEYBOARD_CONFIRM_NEXT: number = 1;
const MIGO_KEYBOARD_CONFIRM_SEARCH: number = 2;
const MIGO_KEYBOARD_CONFIRM_GO: number = 3;
const MIGO_KEYBOARD_CONFIRM_SEND: number = 4;
const MIGO_KEYBOARD_TYPE_NUMBER: number = 1;

/* A field of several lines shows this many, as the Android SDK's does. */
const VISIBLE_LINES: number = 4;

function enterKey(confirm: number): EnterKeyType {
  switch (confirm) {
    case MIGO_KEYBOARD_CONFIRM_NEXT:
      return EnterKeyType.Next;
    case MIGO_KEYBOARD_CONFIRM_SEARCH:
      return EnterKeyType.Search;
    case MIGO_KEYBOARD_CONFIRM_GO:
      return EnterKeyType.Go;
    case MIGO_KEYBOARD_CONFIRM_SEND:
      return EnterKeyType.Send;
    default:
      return EnterKeyType.Done;
  }
}

/* One showing of the field: its options, its text, and where its edits go. */
class FieldModel {
  text: string;
  multiline: boolean;
  number: boolean;
  maxLength: number;
  enter: EnterKeyType;
  /* Text content set, not yet seen come back through onChange: not an edit. */
  setByContent: string | null = null;
  edited: (value: string) => void;
  confirmed: (value: string, event: SubmitEvent) => void;
  blurred: () => void;
  /* The field is on screen: it takes the focus, which brings the system keyboard up. */
  appeared: () => void = () => {
  };

  constructor(text: string, multiline: boolean, number: boolean, maxLength: number, enter: EnterKeyType,
    edited: (value: string) => void, confirmed: (value: string, event: SubmitEvent) => void, blurred: () => void) {
    this.text = text;
    // The field reports its initial text through onChange as it is laid out: content's, not an edit.
    this.setByContent = text.length > 0 ? text : null;
    this.multiline = multiline;
    this.number = number;
    this.maxLength = maxLength;
    this.enter = enter;
    this.edited = edited;
    this.confirmed = confirmed;
    this.blurred = blurred;
  }
}

@Builder
function fieldBuilder(model: FieldModel) {
  Column() {
    if (model.multiline) {
      TextArea({ text: model.text })
        .key(FIELD_KEY)
        .width('100%')
        .height(VISIBLE_LINES * 22 + 16)
        .maxLength(model.maxLength > 0 ? model.maxLength : 0x7fffffff)
        .defaultFocus(true)
        .onChange((value: string) => {
          model.edited(value);
        })
        .onBlur(() => {
          model.blurred();
        })
        .onAppear(() => {
          model.appeared();
        })
    } else {
      TextInput({ text: model.text })
        .key(FIELD_KEY)
        .width('100%')
        .type(model.number ? InputType.Number : InputType.Normal)
        .enterKeyType(model.enter)
        .maxLength(model.maxLength > 0 ? model.maxLength : 0x7fffffff)
        .defaultFocus(true)
        .onChange((value: string) => {
          model.edited(value);
        })
        .onSubmit((_key: EnterKeyType, event: SubmitEvent) => {
          model.confirmed(event.text, event);
        })
        .onBlur(() => {
          model.blurred();
        })
        .onAppear(() => {
          model.appeared();
        })
    }
  }
  .width('100%')
  .padding(8)
  .backgroundColor('#F2F2F2')
}

export class MigoKeyboard {
  private readonly context: common.UIAbilityContext;
  private readonly ui: UIContext;
  private content: ComponentContent<FieldModel> | null = null;
  private model: FieldModel | null = null;
  private hold: boolean = false;
  /* The system keyboard's height in CSS pixels, last reported. */
  private height: number = 0;
  private heightListener: ((height: number) => void) | null = null;

  constructor(context: common.UIAbilityContext, ui: UIContext) {
    this.context = context;
    this.ui = ui;
  }

  install(): number {
    return migohost.setKeyboardHandlers(
      (flags: number, maxLength: number, confirmType: number, keyboardType: number, value: string) => {
        this.show(flags, maxLength, confirmType, keyboardType, value);
      },
      () => {
        this.finish(true);
      },
      (value: string) => {
        this.replaceText(value);
      });
  }

  private show(flags: number, maxLength: number, confirmType: number, keyboardType: number, value: string): void {
    const showing: boolean = this.content !== null;
    // A field already up is replaced by the one asked for now, without telling content it closed.
    this.close();
    const number: boolean = keyboardType === MIGO_KEYBOARD_TYPE_NUMBER;
    // Digits are one line, as a number keyboard's field is.
    const multiline: boolean = (flags & MIGO_KEYBOARD_FLAG_MULTIPLE) !== 0 && !number;
    this.hold = (flags & MIGO_KEYBOARD_FLAG_CONFIRM_HOLD) !== 0;
    const initial: string = maxLength > 0 ? value.substring(0, maxLength) : value;
    const model: FieldModel = new FieldModel(initial, multiline, number, maxLength, enterKey(confirmType),
      (edited: string) => {
        if (this.model !== model) {
          return;
        }
        if (model.setByContent !== null && edited === model.setByContent) {
          model.setByContent = null;
          return;
        }
        // Only a change is an edit: the field also reports its text unchanged (as it takes the focus, as the input
        // method commits).
        if (edited === model.text) {
          return;
        }
        model.text = edited;
        this.send(MIGO_KEYBOARD_EVENT_INPUT, edited, 0);
      },
      (confirmed: string, event: SubmitEvent) => {
        if (this.model !== model) {
          return;
        }
        this.send(MIGO_KEYBOARD_EVENT_CONFIRM, confirmed, 0);
        if (this.hold) {
          event.keepEditableState();
        } else {
          this.finish(true);
        }
      },
      () => {
        if (this.model === model) {
          this.finish(true);
        }
      });
    model.appeared = () => {
      if (this.model !== model) {
        return;
      }
      try {
        this.ui.getFocusController().requestFocus(FIELD_KEY);
      } catch (e) {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'keyboard field not focused: %{public}s', String(e));
      }
    };
    const content: ComponentContent<FieldModel> = new ComponentContent(this.ui, wrapBuilder(fieldBuilder), model);
    this.content = content;
    this.model = model;
    this.ui.getPromptAction().openCustomDialog(content, {
      isModal: false,
      autoCancel: false,
      alignment: DialogAlignment.Bottom,
      maskColor: Color.Transparent,
      onWillDismiss: () => {
        // The back key: the player put the keyboard away.
        if (this.content === content) {
          this.finish(true);
        }
      }
    }).catch((e: Error) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'keyboard field not shown: %{public}s', e.message);
    });
    if (!showing) {
      this.observeHeight(true);
    }
  }

  /* Content's own text: shown, not reported back as an edit. */
  private replaceText(value: string): void {
    const model: FieldModel | null = this.model;
    const content: ComponentContent<FieldModel> | null = this.content;
    if (model === null || content === null || value === model.text) {
      return;
    }
    model.setByContent = value;
    model.text = value;
    content.update(model);
  }

  /* The field goes; `report` tells content (a height of 0, then COMPLETE with what was left). */
  private finish(report: boolean): void {
    const model: FieldModel | null = this.model;
    if (model === null) {
      return;
    }
    this.close();
    this.observeHeight(false);
    if (!report) {
      return;
    }
    this.height = 0;
    this.send(MIGO_KEYBOARD_EVENT_HEIGHT_CHANGE, '', 0);
    this.send(MIGO_KEYBOARD_EVENT_COMPLETE, model.text, 0);
  }

  private close(): void {
    const content: ComponentContent<FieldModel> | null = this.content;
    this.content = null;
    this.model = null;
    if (content === null) {
      return;
    }
    this.ui.getPromptAction().closeCustomDialog(content).then(() => {
      content.dispose();
    }).catch((e: Error) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'keyboard field not closed: %{public}s', e.message);
    });
  }

  /* The system keyboard's height while the field shows; the keyboard going away closes the field. */
  private observeHeight(on: boolean): void {
    window.getLastWindow(this.context).then((win: window.Window) => {
      if (on && this.heightListener === null) {
        const listener = (pixels: number): void => {
          if (this.model === null) {
            return;
          }
          const css: number = pixels / this.ui.vp2px(1);
          if (css === this.height) {
            return;
          }
          const wasUp: boolean = this.height > 0;
          this.height = css;
          if (css === 0 && wasUp) {
            this.finish(true);
            return;
          }
          this.send(MIGO_KEYBOARD_EVENT_HEIGHT_CHANGE, '', css);
        };
        this.heightListener = listener;
        win.on('keyboardHeightChange', listener);
      } else if (!on && this.heightListener !== null) {
        win.off('keyboardHeightChange', this.heightListener);
        this.heightListener = null;
      }
    }).catch((e: BusinessError) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'keyboard height not observed: %{public}s', e.message);
    });
  }

  private send(type: number, value: string, height: number): void {
    // Refused only without a surface, when there is no content to tell.
    migohost.sendKeyboardEvent(type, value, height);
  }
}
