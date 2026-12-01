#include "key_mapping.h"

namespace migo_ohos {
namespace {

/* OH_NativeXComponent_KeyCode values (ace/xcomponent/native_xcomponent_key_event.h). */
constexpr int32_t kKey0 = 2000;
constexpr int32_t kKeyA = 2017;
constexpr int32_t kKeyF1 = 2090;
constexpr int32_t kNumpad0 = 2103;

struct Entry {
  int32_t key_code;
  const char *code;
  const char *key;
  const char *shifted;  // null: the same as key
};

constexpr Entry kKeys[] = {
    {2012, "ArrowUp", "ArrowUp", nullptr},
    {2013, "ArrowDown", "ArrowDown", nullptr},
    {2014, "ArrowLeft", "ArrowLeft", nullptr},
    {2015, "ArrowRight", "ArrowRight", nullptr},
    {2043, "Comma", ",", "<"},
    {2044, "Period", ".", ">"},
    {2045, "AltLeft", "Alt", nullptr},
    {2046, "AltRight", "Alt", nullptr},
    {2047, "ShiftLeft", "Shift", nullptr},
    {2048, "ShiftRight", "Shift", nullptr},
    {2049, "Tab", "Tab", nullptr},
    {2050, "Space", " ", nullptr},
    {2054, "Enter", "Enter", nullptr},
    {2055, "Backspace", "Backspace", nullptr},
    {2056, "Backquote", "`", "~"},
    {2057, "Minus", "-", "_"},
    {2058, "Equal", "=", "+"},
    {2059, "BracketLeft", "[", "{"},
    {2060, "BracketRight", "]", "}"},
    {2061, "Backslash", "\\", "|"},
    {2062, "Semicolon", ";", ":"},
    {2063, "Quote", "'", "\""},
    {2064, "Slash", "/", "?"},
    {2067, "ContextMenu", "ContextMenu", nullptr},
    {2068, "PageUp", "PageUp", nullptr},
    {2069, "PageDown", "PageDown", nullptr},
    {2070, "Escape", "Escape", nullptr},
    {2071, "Delete", "Delete", nullptr},
    {2072, "ControlLeft", "Control", nullptr},
    {2073, "ControlRight", "Control", nullptr},
    {2074, "CapsLock", "CapsLock", nullptr},
    {2075, "ScrollLock", "ScrollLock", nullptr},
    {2076, "MetaLeft", "Meta", nullptr},
    {2077, "MetaRight", "Meta", nullptr},
    {2078, "Fn", "Fn", nullptr},
    {2079, "PrintScreen", "PrintScreen", nullptr},
    {2080, "Pause", "Pause", nullptr},
    {2081, "Home", "Home", nullptr},
    {2082, "End", "End", nullptr},
    {2083, "Insert", "Insert", nullptr},
    {2102, "NumLock", "NumLock", nullptr},
    {2113, "NumpadDivide", "/", nullptr},
    {2114, "NumpadMultiply", "*", nullptr},
    {2115, "NumpadSubtract", "-", nullptr},
    {2116, "NumpadAdd", "+", nullptr},
    {2117, "NumpadDecimal", ".", nullptr},
    {2118, "NumpadComma", ",", nullptr},
    {2119, "NumpadEnter", "Enter", nullptr},
    {2120, "NumpadEqual", "=", nullptr},
    {2121, "NumpadParenLeft", "(", nullptr},
    {2122, "NumpadParenRight", ")", nullptr},
};

constexpr const char *kDigitCodes[] = {"Digit0", "Digit1", "Digit2", "Digit3", "Digit4",
                                       "Digit5", "Digit6", "Digit7", "Digit8", "Digit9"};
constexpr const char *kDigits[] = {"0", "1", "2", "3", "4", "5", "6", "7", "8", "9"};
constexpr const char *kShiftedDigits[] = {")", "!", "@", "#", "$", "%", "^", "&", "*", "("};
constexpr const char *kNumpadCodes[] = {"Numpad0", "Numpad1", "Numpad2", "Numpad3", "Numpad4",
                                        "Numpad5", "Numpad6", "Numpad7", "Numpad8", "Numpad9"};
constexpr const char *kLetterCodes[] = {"KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI",
                                        "KeyJ", "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR",
                                        "KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ"};
constexpr const char *kLower[] = {"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
                                  "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"};
constexpr const char *kUpper[] = {"A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
                                  "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z"};
constexpr const char *kFunctionKeys[] = {"F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"};

} // namespace

DomKey dom_key(int32_t key_code, bool shift) {
  if (key_code >= kKey0 && key_code < kKey0 + 10) {
    const int32_t i = key_code - kKey0;
    return {kDigitCodes[i], shift ? kShiftedDigits[i] : kDigits[i]};
  }
  if (key_code >= kKeyA && key_code < kKeyA + 26) {
    const int32_t i = key_code - kKeyA;
    return {kLetterCodes[i], shift ? kUpper[i] : kLower[i]};
  }
  if (key_code >= kKeyF1 && key_code < kKeyF1 + 12) {
    const int32_t i = key_code - kKeyF1;
    return {kFunctionKeys[i], kFunctionKeys[i]};
  }
  if (key_code >= kNumpad0 && key_code < kNumpad0 + 10) {
    const int32_t i = key_code - kNumpad0;
    return {kNumpadCodes[i], kDigits[i]};
  }
  for (const Entry &entry : kKeys) {
    if (entry.key_code == key_code) {
      return {entry.code, shift && entry.shifted != nullptr ? entry.shifted : entry.key};
    }
  }
  return {nullptr, nullptr};
}

} // namespace migo_ohos
