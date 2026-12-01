/*
 * OpenHarmony key codes (OH_NativeXComponent_KeyCode) as the DOM's KeyboardEvent.code and key, which is what
 * migo_session_send_key_event takes: translating them is the host's work (include/migo/input.h).
 */
#ifndef MIGO_OHOS_KEY_MAPPING_H_
#define MIGO_OHOS_KEY_MAPPING_H_

#include <cstdint>

namespace migo_ohos {

struct DomKey {
  /* The physical key ("KeyA", "ArrowLeft"); null for a key the DOM has no code for. */
  const char *code;
  /* What it produces with `shift` held ("a", "A", "ArrowLeft"). The native key event carries no character, so a
   * printable key's is the US layout's -- the layout OpenHarmony's physical keyboards default to. */
  const char *key;
};

DomKey dom_key(int32_t key_code, bool shift);

} // namespace migo_ohos

#endif // MIGO_OHOS_KEY_MAPPING_H_
