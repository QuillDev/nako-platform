// What a native window shell and its app exchange: events, displays, accessibility nodes and window
// calls. Layouts match `ui`'s host ABI. Drawing calls belong to whoever draws, see drawing.h.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifndef blood_f32x4_defined
#define blood_f32x4_defined
#if defined(__clang__)
typedef float blood_f32x4 __attribute__((ext_vector_type(4)));
#elif defined(__GNUC__)
typedef float blood_f32x4 __attribute__((vector_size(16)));
#elif defined(_MSC_VER) && defined(_M_ARM64)
#include <arm_neon.h>
typedef __n128 blood_f32x4;
#else
#error "blood_f32x4 requires Clang, GCC, or MSVC ARM64 vector ABI support"
#endif
#endif
typedef struct HostEvent {
    uint32_t kind;
    uint32_t mods;
    int32_t a;
    int32_t b;
    uint64_t t_ns;
} HostEvent;
_Static_assert(sizeof(HostEvent) == 24, "HostEvent: size");
_Static_assert(_Alignof(HostEvent) == 8, "HostEvent: align");
_Static_assert(offsetof(HostEvent, kind) == 0, "HostEvent.kind: offset");
_Static_assert(offsetof(HostEvent, mods) == 4, "HostEvent.mods: offset");
_Static_assert(offsetof(HostEvent, a) == 8, "HostEvent.a: offset");
_Static_assert(offsetof(HostEvent, b) == 12, "HostEvent.b: offset");
_Static_assert(offsetof(HostEvent, t_ns) == 16, "HostEvent.t_ns: offset");

typedef struct DisplayMetrics {
    blood_f32x4 frame;
    blood_f32x4 visible;
    blood_f32x4 safe_insets;
    float aux_top_left_w;
    float aux_top_right_w;
    float scale;
    uint32_t flags;
} DisplayMetrics;
_Static_assert(sizeof(DisplayMetrics) == 64, "DisplayMetrics: size");
_Static_assert(_Alignof(DisplayMetrics) == 16, "DisplayMetrics: align");
_Static_assert(offsetof(DisplayMetrics, frame) == 0, "DisplayMetrics.frame: offset");
_Static_assert(offsetof(DisplayMetrics, visible) == 16, "DisplayMetrics.visible: offset");
_Static_assert(offsetof(DisplayMetrics, safe_insets) == 32, "DisplayMetrics.safe_insets: offset");
_Static_assert(offsetof(DisplayMetrics, aux_top_left_w) == 48, "DisplayMetrics.aux_top_left_w: offset");
_Static_assert(offsetof(DisplayMetrics, aux_top_right_w) == 52, "DisplayMetrics.aux_top_right_w: offset");
_Static_assert(offsetof(DisplayMetrics, scale) == 56, "DisplayMetrics.scale: offset");
_Static_assert(offsetof(DisplayMetrics, flags) == 60, "DisplayMetrics.flags: offset");

typedef struct A11yNode {
    uint64_t id;
    uint64_t parent;
    float x;
    float y;
    float w;
    float h;
    uint32_t label_at;
    uint32_t label_len;
    uint32_t value_at;
    uint32_t value_len;
    uint32_t pos_in_set;
    uint32_t set_size;
    uint8_t role;
    uint8_t flags;
    uint16_t reserved;
    uint32_t pad;
} A11yNode;
_Static_assert(sizeof(A11yNode) == 64, "A11yNode: size");
_Static_assert(_Alignof(A11yNode) == 8, "A11yNode: align");
_Static_assert(offsetof(A11yNode, id) == 0, "A11yNode.id: offset");
_Static_assert(offsetof(A11yNode, parent) == 8, "A11yNode.parent: offset");
_Static_assert(offsetof(A11yNode, x) == 16, "A11yNode.x: offset");
_Static_assert(offsetof(A11yNode, y) == 20, "A11yNode.y: offset");
_Static_assert(offsetof(A11yNode, w) == 24, "A11yNode.w: offset");
_Static_assert(offsetof(A11yNode, h) == 28, "A11yNode.h: offset");
_Static_assert(offsetof(A11yNode, label_at) == 32, "A11yNode.label_at: offset");
_Static_assert(offsetof(A11yNode, label_len) == 36, "A11yNode.label_len: offset");
_Static_assert(offsetof(A11yNode, value_at) == 40, "A11yNode.value_at: offset");
_Static_assert(offsetof(A11yNode, value_len) == 44, "A11yNode.value_len: offset");
_Static_assert(offsetof(A11yNode, pos_in_set) == 48, "A11yNode.pos_in_set: offset");
_Static_assert(offsetof(A11yNode, set_size) == 52, "A11yNode.set_size: offset");
_Static_assert(offsetof(A11yNode, role) == 56, "A11yNode.role: offset");
_Static_assert(offsetof(A11yNode, flags) == 57, "A11yNode.flags: offset");
_Static_assert(offsetof(A11yNode, reserved) == 58, "A11yNode.reserved: offset");
_Static_assert(offsetof(A11yNode, pad) == 60, "A11yNode.pad: offset");

typedef struct ImeCursor {
    float x;
    float y;
    float w;
    float h;
    uint32_t sel_start;
    uint32_t sel_end;
    uint32_t active;
    uint32_t pad;
} ImeCursor;
_Static_assert(sizeof(ImeCursor) == 32, "ImeCursor: size");
_Static_assert(_Alignof(ImeCursor) == 4, "ImeCursor: align");
_Static_assert(offsetof(ImeCursor, x) == 0, "ImeCursor.x: offset");
_Static_assert(offsetof(ImeCursor, y) == 4, "ImeCursor.y: offset");
_Static_assert(offsetof(ImeCursor, w) == 8, "ImeCursor.w: offset");
_Static_assert(offsetof(ImeCursor, h) == 12, "ImeCursor.h: offset");
_Static_assert(offsetof(ImeCursor, sel_start) == 16, "ImeCursor.sel_start: offset");
_Static_assert(offsetof(ImeCursor, sel_end) == 20, "ImeCursor.sel_end: offset");
_Static_assert(offsetof(ImeCursor, active) == 24, "ImeCursor.active: offset");
_Static_assert(offsetof(ImeCursor, pad) == 28, "ImeCursor.pad: offset");

typedef DisplayMetrics UiDisplayMetrics;
typedef A11yNode UiA11yNode;
typedef ImeCursor UiImeCursor;

// Synchronous modal/live-resize callback invoked on the UI thread while blood_ui_poll_live
// is inside an OS modal tracking loop, or when draining EV_RESIZE on a custom headless shell.
// Returning non-zero marks the event handled synchronously; returning 0 leaves it in target_host's
// inbox. Re-entrant invocations while a callback is already active on the thread are suppressed.
typedef uint64_t (*UiLiveEventFn)(uint64_t target_host, const HostEvent *ev, uint64_t ctx);

// blood_ui_open's kind (pkg/ui/host_abi.blood's SurfaceMode.open_bits()): a titled, resizable
// window, a borderless floating panel, or a transparent non-key overlay HUD; flag bits may be
// OR-ed in (flags == 0 keeps legacy Standard/FloatingPanel defaults).
#define UI_WINDOW_STANDARD        0u
#define UI_WINDOW_FLOATING_PANEL  1u
#define UI_WINDOW_OVERLAY_HUD     2u
#define UI_WINDOW_KIND_MASK       0x7Fu
#define UI_WINDOW_START_HIDDEN    0x80u
#define UI_WINDOW_HEADLESS_DAEMON 0x100u
#define UI_WINDOW_NO_KEY          0x200u
#define UI_WINDOW_IGNORES_MOUSE   0x400u
#define UI_WINDOW_ACTIVATING      0x800u
#define UI_WINDOW_UNIFIED_TOOLBAR 0x1000u
#define UI_WINDOW_SCALE_1X        0x2000u
#define UI_WINDOW_LIGHT           0x4000u
#define UI_WINDOW_TABBED          0x8000u
#define UI_WINDOW_FRAMELESS       0x10000u

// What blood_ui_window_act does, and the bits blood_ui_window_state returns. Edges are xdg-shell's:
// 1 top, 2 bottom, 4 left, 8 right. The state has the tiled ones from bit 4.
#define UI_WINDOW_ACT_MINIMIZE 1u
#define UI_WINDOW_ACT_MAXIMIZE 2u
#define UI_WINDOW_ACT_MOVE     3u
#define UI_WINDOW_ACT_RESIZE   4u
#define UI_WINDOW_MAXIMIZED    1u
#define UI_WINDOW_FULLSCREEN   2u
#define UI_WINDOW_BARE         4u

// Per-process window handle table capacity (matches pkg/ui/ui_host_table.h; handles pack
// ((gen << 32) | (slot + 1)) for ABA safety; 0 is invalid/full).
#ifndef UI_MAX_WINDOWS
#define UI_MAX_WINDOWS            16u
#endif

// Window stacking levels for blood_ui_set_window_level (pkg/ui/host_abi.blood's WindowLevel).
#define UI_WINDOW_LEVEL_NORMAL       0u
#define UI_WINDOW_LEVEL_FLOATING     1u
#define UI_WINDOW_LEVEL_STATUS       2u
#define UI_WINDOW_LEVEL_POPUP        3u
#define UI_WINDOW_LEVEL_SCREEN_SAVER 4u

// Pointer cursor shapes for blood_ui_set_cursor (pkg/ui/host_abi.blood's PointerCursor.raw()).
#define UI_CURSOR_DEFAULT   0u
#define UI_CURSOR_POINTER   1u
#define UI_CURSOR_TEXT      2u
#define UI_CURSOR_RESIZE_EW 3u
#define UI_CURSOR_RESIZE_NS 4u

// blood_ui_present_frame flag bits: synchronous subview transaction, or offscreen-only render.
#ifndef UI_PRESENT_SYNC_TX
#define UI_PRESENT_SYNC_TX        0x10u
#endif
#ifndef UI_PRESENT_OFFSCREEN
#define UI_PRESENT_OFFSCREEN      0x8u
#endif

// Maximum rect count for blood_ui_set_overlay_hits (pkg/ui/host_abi.blood's OVERLAY_HIT_CAP).
#define UI_OVERLAY_HIT_CAP        16384u

// HostEvent.kind values matching pkg/ui/shell_core.blood.
#define UI_EV_HOTKEY      11u
#define UI_EV_BLUR        12u
#define UI_EV_FOCUS       13u
#define UI_EV_MODS        14u
#define UI_EV_PREEDIT     15u
#define UI_EV_COMMIT      16u
#define UI_EV_A11Y_ACTION 17u
#define UI_EV_KEY_UP      18u
// macOS applicationShouldHandleReopen:hasVisibleWindows:; mods bit 0 and a are 1 when visible
// windows exist, 0 otherwise. Matches ui.EV_REOPEN in pkg/ui/host/abi.blood.
#define UI_EV_REOPEN      19u
// UI_EV_COMMIT mods bit: set when active marked/preedit text preceded the commit.
// UI_MOD_REPEAT (16u, disjoint from UI_COMMIT_COMPOSED) is set instead when an uncomposed
// commit came from OS key auto-repeat; the two flags are never combined.
#define UI_COMMIT_COMPOSED 1u
// EV_QUIT (kind == 10) mods bit set for app-level termination (Cmd+Q, Quit menu item, Dock Quit,
// AppleEvent, or OS logout/shutdown); 0u means single-window close; a == 0. Matches ui.QUIT_APP
// in pkg/ui/host/abi.blood.
#define UI_QUIT_APP       1u

// Wire key codes carried in HostEvent.a (matching pkg/ui/shell_core.blood's HOST_KEY_*).
// Arrow, function (F1..F12), and navigation/editing keys use AppKit function-key scalars
// 0xF700..0xF703, 0xF704..0xF70F, and 0xF728..0xF72D across macOS, Linux, and Windows
// without changing HostEvent layout.
#define UI_KEY_TAB        9
#define UI_KEY_ENTER      13
#define UI_KEY_ESCAPE     27
#define UI_KEY_SPACE      32
#define UI_KEY_BACKSPACE  127
#define UI_KEY_UP         0xF700
#define UI_KEY_DOWN       0xF701
#define UI_KEY_LEFT       0xF702
#define UI_KEY_RIGHT      0xF703
#define UI_KEY_F1         0xF704
#define UI_KEY_F2         0xF705
#define UI_KEY_F3         0xF706
#define UI_KEY_F4         0xF707
#define UI_KEY_F5         0xF708
#define UI_KEY_F6         0xF709
#define UI_KEY_F7         0xF70A
#define UI_KEY_F8         0xF70B
#define UI_KEY_F9         0xF70C
#define UI_KEY_F10        0xF70D
#define UI_KEY_F11        0xF70E
#define UI_KEY_F12        0xF70F
#define UI_KEY_DELETE     0xF728
#define UI_KEY_HOME       0xF729
#define UI_KEY_END        0xF72B
#define UI_KEY_PAGE_UP    0xF72C
#define UI_KEY_PAGE_DOWN  0xF72D

// UI_EV_A11Y_ACTION mods values (pkg/ui/shell_core.blood's A11Y_ACT_*).
#define UI_A11Y_ACT_PRESS 1u
#define UI_A11Y_ACT_FOCUS 2u
#define UI_A11Y_ACT_VOICE 3u
// UiA11yNode.role discriminants matching pkg/ui/a11y.blood's Role.raw().
#define UI_A11Y_ROLE_GROUP       0u
#define UI_A11Y_ROLE_GRID        1u
#define UI_A11Y_ROLE_SCROLL_VIEW 2u
#define UI_A11Y_ROLE_LIST        3u
#define UI_A11Y_ROLE_LIST_ITEM   4u
#define UI_A11Y_ROLE_HEADING     5u
#define UI_A11Y_ROLE_LABEL       6u
#define UI_A11Y_ROLE_BUTTON      7u
#define UI_A11Y_ROLE_TEXT_FIELD  8u
#define UI_A11Y_ROLE_SWITCH      9u
#define UI_A11Y_ROLE_DIALOG      10u
#define UI_A11Y_ROLE_EMBED       11u
// UiA11yNode.flags bits matching pkg/ui/a11y.blood's CHECKED/EXPANDED/SELECTED/DISABLED/SELECTABLE/READ_ONLY/SECRET.
#define UI_A11Y_FLAG_CHECKED  1u
#define UI_A11Y_FLAG_EXPANDED 2u
#define UI_A11Y_FLAG_SELECTED 4u
#define UI_A11Y_FLAG_DISABLED 8u
#define UI_A11Y_FLAG_SELECTABLE 16u
#define UI_A11Y_FLAG_READ_ONLY 32u
#define UI_A11Y_FLAG_SECRET 64u

// Per-window UTF-8 IME preedit/commit staging buffer capacity in bytes (matches pkg/ui/ui_ime.h).
#ifndef UI_IME_BUF_CAP
#define UI_IME_BUF_CAP        1024u
#endif

// Modifier bits blood_ui_register_hotkey and HostEvent.mods share (bits 0..3).
// EV_SCROLL (kind == 6) carries 1/16 pt content-motion deltas in a/b (+a content right / viewport
// left, +b content down / viewport up, matching AppKit scrollingDelta{X,Y}) and also packs
// UI_WHEEL_* in bits 16..22; bits 0..3 stay unchanged.
#define UI_MOD_CMD   1u
#define UI_MOD_SHIFT 2u
#define UI_MOD_OPT   4u
#define UI_MOD_CTRL  8u
// Auto-repeat flag set on EV_KEY (kind == 7), EV_TEXT (kind == 8), and uncomposed UI_EV_COMMIT
// (kind == 16) events generated by OS key auto-repeat (never on UI_EV_MODS, UI_EV_KEY_UP,
// EV_SCROLL (kind == 6), composed UI_EV_COMMIT, or blood_ui_register_hotkey).
#define UI_MOD_REPEAT 16u
// Non-zero return code from `blood_ui_close` (`0` = closed, deferred, or already closed/unknown).
// Enforced by macOS (windowed surfaces closed off the main thread) and Windows (windowed surfaces
// closed off their owning UI thread; Windows also sets ERROR_ACCESS_DENIED): both return
// UI_CLOSE_WRONG_THREAD without closing and leave the handle live. Linux still closes on the
// calling thread and returns 0. Headless shells may be closed from any thread once externally
// serialized.
#define UI_CLOSE_WRONG_THREAD 1uLL

// EV_SCROLL (kind == 6) high-bit packing inside HostEvent.mods (bits 16..22; 0 leaves legacy
// discrete/unphased wheel events identical across all platforms). Matches ui.engine.WHEEL_* in
// pkg/ui/shell_core.blood.
#define UI_WHEEL_PHASE_NONE       0u
#define UI_WHEEL_PHASE_MAY_BEGIN  1u
#define UI_WHEEL_PHASE_BEGAN      2u
#define UI_WHEEL_PHASE_CHANGED    3u
#define UI_WHEEL_PHASE_STATIONARY 4u
#define UI_WHEEL_PHASE_ENDED      5u
#define UI_WHEEL_PHASE_CANCELLED  6u
#define UI_WHEEL_PHASE_SHIFT      16u
#define UI_WHEEL_MOMENTUM_SHIFT   19u
#define UI_WHEEL_PHASE_MASK       (0x7u << UI_WHEEL_PHASE_SHIFT)
#define UI_WHEEL_MOMENTUM_MASK    (0x7u << UI_WHEEL_MOMENTUM_SHIFT)
#define UI_WHEEL_PRECISE          (1u << 22)
#define UI_WHEEL_TOUCH            (1u << 23)

// Generic haptic patterns (pkg/ui/host_abi.blood's HAPTIC_*).
#define UI_HAPTIC_ALIGNMENT    0u
#define UI_HAPTIC_LEVEL_CHANGE 1u
#define UI_HAPTIC_GENERIC      2u

// UiDisplayMetrics.flags bits (pkg/ui/display.blood's DISPLAY_*).
#define UI_DISPLAY_HAS_NOTCH       1u
#define UI_DISPLAY_IS_PRIMARY      2u
#define UI_DISPLAY_TOP_LEFT_ORIGIN 4u

// Capabilities.bits flags (pkg/ui/host_abi.blood's CAP_*), returned by blood_ui_capabilities().
#ifndef UI_CAP_DEFINES
#define UI_CAP_DEFINES
#define UI_CAP_TRIS              (1uLL << 0)
#define UI_CAP_ICONS             (1uLL << 1)
#define UI_CAP_GLASS             (1uLL << 2)
#define UI_CAP_HAPTICS           (1uLL << 3)
#define UI_CAP_HOTKEYS           (1uLL << 4)
#define UI_CAP_EXTERNAL_TEX      (1uLL << 5)
#define UI_CAP_SHADER_RELOAD     (1uLL << 6)
#define UI_CAP_UI_SCALE          (1uLL << 7)
#define UI_CAP_PANEL_ORIGIN      (1uLL << 8)
#define UI_CAP_LAYER_OVERLAY     (1uLL << 9)
#define UI_CAP_SCREEN_SHARE_PRIV (1uLL << 10)
#define UI_CAP_DOCK_ICON         (1uLL << 11)
#define UI_CAP_HIDE_TO_APP       (1uLL << 12)
#define UI_CAP_A11Y              (1uLL << 13)
#define UI_CAP_IME               (1uLL << 14)
#endif

extern uint64_t blood_ui_now_ns(void);
extern uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title_ptr, uint64_t title_len, uint64_t kind);
extern uint64_t blood_ui_close(uint64_t host);
extern uint64_t blood_ui_adopt(uint64_t host);
extern uint64_t blood_ui_set_visible(uint64_t host, uint64_t visible);
extern uint64_t blood_ui_set_title(uint64_t host, const uint8_t *title_ptr, uint64_t title_len);
extern uint64_t blood_ui_set_theme(uint64_t host, uint64_t light);
extern uint64_t blood_ui_set_window_level(uint64_t host, uint64_t level);
extern void blood_ui_set_logical_size(uint64_t host, uint32_t w_pt, uint32_t h_pt);
extern uint64_t blood_ui_set_min_size(uint64_t host, float min_w_pt, float min_h_pt);
extern uint64_t blood_ui_set_cursor(uint64_t host, uint32_t kind);
extern uint64_t blood_ui_set_overlay_hits(uint64_t host, const void *rects_ptr, uint64_t rects_len, uint64_t blocking_len);
extern uint64_t blood_ui_toggle_fullscreen(uint64_t host);
extern uint64_t blood_ui_window_act(uint64_t host, uint64_t act, uint64_t edges);
extern uint64_t blood_ui_window_state(uint64_t host);
extern uint64_t blood_ui_raise(uint64_t host, const uint8_t *token_ptr, uint64_t token_len);
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
extern uint64_t blood_ui_poll(uint64_t host, uint64_t wait_ms, HostEvent *ev_ptr, uint64_t ev_len);
extern uint64_t blood_ui_poll_live(uint64_t host, uint64_t wait_ms, HostEvent *ev_ptr, uint64_t ev_len, UiLiveEventFn on_live, uint64_t ctx);
extern void blood_ui_wait(uint64_t wait_ms);
extern uint64_t blood_ui_clipboard_read(uint64_t host, uint8_t *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_clipboard_write(uint64_t host, const uint8_t *text_ptr, uint64_t text_len);
extern uint64_t blood_ui_drop_point(uint64_t host, float *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_pinch(uint64_t host, float *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_drop_read(uint64_t host, uint8_t *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_display_at_pointer(uint64_t host, DisplayMetrics *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_window_display(uint64_t host, DisplayMetrics *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_set_ui_scale(uint64_t host, uint64_t scale_milli);
extern float blood_ui_ui_scale(uint64_t host);
extern uint64_t blood_ui_register_hotkey(uint64_t host, uint64_t id, uint64_t key_code, uint64_t mods);
extern uint64_t blood_ui_unregister_hotkey(uint64_t host, uint64_t id);
extern uint64_t blood_ui_haptic(uint64_t host, uint64_t kind);
extern uint64_t blood_ui_set_screen_share_private(uint64_t host, uint64_t hidden);
extern uint64_t blood_ui_set_dock_icon_visible(uint64_t host, uint64_t visible);
extern uint64_t blood_ui_panel_has_key_focus(uint64_t host);
extern uint64_t blood_ui_panel_origin(uint64_t host, float *xy_out_ptr, uint64_t xy_out_len);
extern uint64_t blood_ui_set_panel_origin(uint64_t host, float x, float y);
extern uint64_t blood_ui_hide_to_app(uint64_t host, int32_t target_pid);
extern int32_t blood_ui_launch_prev_pid(uint64_t host);
extern uint64_t blood_ui_a11y_update(uint64_t host, const A11yNode *nodes_ptr, uint64_t nodes_len, const uint64_t *removed_ptr, uint64_t removed_len, const uint8_t *text_bytes_ptr, uint64_t text_bytes_len, uint64_t focus_id, uint64_t focus_changed);
extern uint64_t blood_ui_a11y_announce(uint64_t host, const uint8_t *text_ptr, uint64_t text_len, uint64_t polite);
extern uint64_t blood_ui_set_ime_cursor(uint64_t host, const ImeCursor *cursor_ptr, uint64_t cursor_len);
extern uint64_t blood_ui_ime_preedit(uint64_t host, uint8_t *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_ime_commit(uint64_t host, uint8_t *out_ptr, uint64_t out_len);
extern uint64_t blood_ui_watch_fd(uint64_t host, int32_t fd, uint32_t event_kind);
extern uint64_t blood_ui_rearm_fd(uint64_t watch);
extern uint64_t blood_ui_unwatch_fd(uint64_t watch);
