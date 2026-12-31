// The macOS shell: its glass, notifications and accessibility bridge.
#pragma once
#include "../shell/window_abi.h"

typedef uint32_t GlassStyle;
enum { GlassStyle_Regular = 0, GlassStyle_Clear = 1 };
_Static_assert(sizeof(GlassStyle) == 4, "GlassStyle: size");
_Static_assert(_Alignof(GlassStyle) == 4, "GlassStyle: align");

typedef uint32_t GlassAppearance;
enum { GlassAppearance_Dark = 0, GlassAppearance_Light = 1 };
_Static_assert(sizeof(GlassAppearance) == 4, "GlassAppearance: size");
_Static_assert(_Alignof(GlassAppearance) == 4, "GlassAppearance: align");

typedef struct GlassKnobs {
    float glass_opacity;
    float frost_opacity;
    float tint_alpha;
    float corner_radius;
    uint32_t tint_rgb;
    GlassStyle style;
    GlassAppearance appearance;
} GlassKnobs;
_Static_assert(sizeof(GlassKnobs) == 28, "GlassKnobs: size");
_Static_assert(_Alignof(GlassKnobs) == 4, "GlassKnobs: align");
_Static_assert(offsetof(GlassKnobs, glass_opacity) == 0, "GlassKnobs.glass_opacity: offset");
_Static_assert(offsetof(GlassKnobs, frost_opacity) == 4, "GlassKnobs.frost_opacity: offset");
_Static_assert(offsetof(GlassKnobs, tint_alpha) == 8, "GlassKnobs.tint_alpha: offset");
_Static_assert(offsetof(GlassKnobs, corner_radius) == 12, "GlassKnobs.corner_radius: offset");
_Static_assert(offsetof(GlassKnobs, tint_rgb) == 16, "GlassKnobs.tint_rgb: offset");
_Static_assert(offsetof(GlassKnobs, style) == 20, "GlassKnobs.style: offset");
_Static_assert(offsetof(GlassKnobs, appearance) == 24, "GlassKnobs.appearance: offset");
uint64_t blood_ui_set_glass(uint64_t host, const GlassKnobs *knobs, uint64_t count);
void *blood_mac_nswindow(uint64_t host);

// Default NSNotificationCenter names posted by UiWinDelegate when AppKit reports a failed
// full-screen transition via windowDidFailToEnterFullScreen: or windowDidFailToExitFullScreen:
// (AppKit defines no public NSWindow notification constants for those two delegate callbacks).
// Posted synchronously with `object = window` (and nil userInfo) after resetting in-flight
// shell flags and releasing the shell borrow.
#define UI_MAC_WINDOW_DID_FAIL_TO_ENTER_FULLSCREEN_NOTIFICATION \
    "BloodUiWindowDidFailToEnterFullScreenNotification"
#define UI_MAC_WINDOW_DID_FAIL_TO_EXIT_FULLSCREEN_NOTIFICATION \
    "BloodUiWindowDidFailToExitFullScreenNotification"

// Native macOS accessibility adapter internal C interface (a11y_mac.m -> shell_mac.m).
typedef struct UiMacA11y UiMacA11y;
typedef void (*UiA11yActionCb)(void *ctx, uint32_t action, uint64_t node_id);
UiMacA11y *ui_mac_a11y_create(void *ns_view_or_null, UiA11yActionCb cb, void *ctx);
void       ui_mac_a11y_set_ui_scale(UiMacA11y *a, float ui_scale);
bool       ui_mac_a11y_update(
    UiMacA11y *a,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, bool focus_changed
);
bool       ui_mac_a11y_announce(UiMacA11y *a, const uint8_t *text, uint64_t text_len, bool polite);
void       ui_mac_a11y_reset_cursor_rects(UiMacA11y *a);
void       ui_mac_a11y_set_cursor_override(UiMacA11y *a, bool active);
void       ui_mac_a11y_sync_cursor_rects(UiMacA11y *a);
void      *ui_mac_a11y_root_children(UiMacA11y *a);
void      *ui_mac_a11y_focused_element(UiMacA11y *a);
void      *ui_mac_a11y_hit_test(UiMacA11y *a, float screen_x, float screen_y);
uint64_t   ui_mac_a11y_node_count(UiMacA11y *a);
void       ui_mac_a11y_detach(UiMacA11y *a);
void       ui_mac_a11y_destroy(UiMacA11y *a);
