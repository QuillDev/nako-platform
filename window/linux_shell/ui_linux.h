// Shared by the shell and its accessibility bridge.
#pragma once
#if !defined(__clang__) && defined(__GNUC__)
#include <stdint.h>
#define blood_f32x4_defined
typedef float blood_f32x4 __attribute__((vector_size(16)));
#define blood_f32x2_defined
typedef float blood_f32x2 __attribute__((vector_size(8)));
#define blood_u32x4_defined
typedef uint32_t blood_u32x4 __attribute__((vector_size(16)));
#ifdef __FLT16_MANT_DIG__
#define blood_f16x4_defined
typedef _Float16 blood_f16x4 __attribute__((vector_size(8)));
#define blood_f16x2_defined
typedef _Float16 blood_f16x2 __attribute__((vector_size(4)));
#else
#define blood_f16x4_defined
typedef uint16_t blood_f16x4 __attribute__((vector_size(8)));
#define blood_f16x2_defined
typedef uint16_t blood_f16x2 __attribute__((vector_size(4)));
#endif
#endif
#include "../shell/window_abi.h"
#include "../shell/linux_headers.h"
#if UI_LINUX_HAS_WAYLAND_PROTO && defined(__has_include)
#  if __has_include("third_party/text-input-unstable-v3-client-protocol.h")
#    define UI_LINUX_HAS_TEXT_INPUT 1
#  endif
#endif
#ifndef UI_LINUX_HAS_TEXT_INPUT
#  define UI_LINUX_HAS_TEXT_INPUT 0
#endif

// Optional AT-SPI D-Bus accessibility bridge (a11y_linux.c -> shell_linux.c).
typedef struct UiLinuxA11y UiLinuxA11y;
UiLinuxA11y *ui_linux_a11y_create(const char *title);
bool         ui_linux_a11y_update(
    UiLinuxA11y *a,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, bool focus_changed
);
bool         ui_linux_a11y_announce(UiLinuxA11y *a, const uint8_t *text, uint64_t text_len, bool polite);
void         ui_linux_a11y_destroy(UiLinuxA11y *a);

