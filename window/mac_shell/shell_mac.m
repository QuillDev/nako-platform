// In-process native macOS Shell for ui (window/mac_shell/shell_mac.m):
// - Real NSWindow (fullSizeContentView, unified transparent titlebar, native traffic lights, native
//   full screen) titled with the caller's title, or a borderless non-activating floating NSPanel
// - Carbon system-wide hotkeys, delivered as UI_EV_HOTKEY events
// - Real NSVisualEffectView behind the leading `sidebar_w` points the host presents with (none at 0)
// - Native glass behind the whole window (blood_ui_set_glass): NSGlassEffectView on macOS 26 and
//   later, found at run time so any SDK builds it, a behind-window NSVisualEffectView before, and a
//   frosted NSVisualEffectView under it
// - Real NSMenu named for the app: App (Quit), Edit (Undo/Redo/Cut/Copy/Paste/Select All),
//   View (Enter Full Screen), and Window (Minimize/Zoom/Close)
// - inLiveResize synchronous presentsWithTransaction = YES (steady state async)
// - CADisplayLink paused automatically when any_active == false (0 wakeups idle!)
// - Headless offscreen Metal mode (--headless-render <png> [--frames N]); silent/inbox-only by
//   default, or driven by a fixed smoke script when BLOOD_UI_HEADLESS_SCRIPT=1 (never wakes displays!)
//
// G5 landed, but an @export takes scalars only and cannot reach the Blood host it steps (ui.md G9),
// so the Blood-owned poll loop drains this inbox; NSWindow/NSView callbacks will call
// blood_ui_step(host) once G9 lands. HostEvent, QuadInst, ImageInst and TextRun keep the layouts
// ui_types.h derives from pkg/ui/gpu_abi.blood.
#if !__has_feature(objc_arc)
#error "pkg/ui/mac requires -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CATransaction.h>
#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "ui_abi.h"
#include "../shell/drawing.h"
#include "../shell/ui_host_table.h"
#include "../shell/ui_shell_core.h"
#include "../shell/ui_ime.h"
#include "../shell/ui_inbox.h"

#define INBOX_CAP 256
#define BENCH_MAX 512
#define MAX_HOTKEYS 32
#define UI_OVERLAY_INLINE_CAP 32u
// Max lead accepted from CADisplayLink.targetTimestamp ahead of mach_absolute_time (covers 24-120 Hz
// displays with triple buffering while rejecting stale or bogus post-sleep/mock timestamps).
#define UI_DISPLAY_LINK_MAX_LEAD_NS 100000000uLL

typedef struct {
    float x;
    float y;
    float w;
    float h;
} UiOverlayRect;
// `ui`'s clip rect: x, y, w, h in points, then corner radii.
typedef struct { blood_f32x4 rect, radii; } UiHitRect;
// 'BlUI': base signature for the per-shell/per-generation Carbon hotkey tags below.
#define HOTKEY_SIGNATURE 0x426C5549u

// Process-wide sequence so every shell and every adopt generation owns a distinct non-zero OSType
// signature: stale deliveries from a prior generation never match, and never fall through into a
// sibling shell that registered the same hotkey id.
static _Atomic uint32_t g_hotkey_sig_seq = 0u;
static OSType mac_next_hotkey_signature(void) {
    uint32_t sig = 0u;
    do {
        uint32_t seq = atomic_fetch_add_explicit(&g_hotkey_sig_seq, 1u, memory_order_relaxed);
        sig = (uint32_t)HOTKEY_SIGNATURE + seq;
    } while (sig == 0u);
    return (OSType)sig;
}

@class UiAppDelegate;
@class UiWinDelegate;

// One registered hotkey; a headless host keeps the id with no Carbon ref.
typedef struct HotkeySlot {
    bool           used;
    uint32_t       id;
    EventHotKeyRef ref;
} HotkeySlot;

typedef struct MacShell {
    bool               headless;
    bool               custom_headless;
    const char        *png_path;
    int                script_step;
    // How many events the headless script runs before it quits.
    int                script_len;
    // Finite poll limit from --frames N in silent headless mode (0 = unlimited).
    int                max_frames;
    bool               headless_daemon;

    uint64_t           handle;
    bool               is_panel;
    bool               is_overlay;
    bool               no_key;
    bool               ignores_mouse;
    bool               activating;
    bool               tabbed;
    int32_t            launch_prev_pid;
    bool               changing_policy;
    bool               screen_share_private;
    bool               dock_icon_visible;
    bool               has_origin;
    float              win_x;
    float              win_y;
    // NSWindow.delegate does not own it: this field does, until blood_ui_close.
    UiWinDelegate     *delegate;
    NSWindow          *window;
    NSVisualEffectView *vibrancy;
    NSView            *content_bg;
    NSView            *metal_view;
    // Lazily created transparent CAMetalLayer above hosted sibling NSViews. Once
    // overlay_hits_explicit is set via blood_ui_set_overlay_hits, only overlay_hits_* capture
    // input while decorative blocks_input: false overlays keep painting on top.
    NSView            *overlay_metal_view;
    // Guarded by s->mu: logical-point overlay hit rects (inline up to UI_OVERLAY_INLINE_CAP).
    UiOverlayRect      overlay_hits_inline[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect     *overlay_hits_heap;
    uint32_t           overlay_hits_len;
    uint32_t           overlay_hits_blocking;
    bool               overlay_hits_explicit;
    // Main-thread-only: true while pointer hover last routed to a hosted sibling (latches one leave event).
    bool               pointer_on_sibling;
    // Left-button drag owner latched at LeftMouseDown (main thread only): 0 none, 1 Blood, 2 hosted sibling.
    uint8_t            left_drag_owner;
    NSView            *left_drag_sibling;
    // Native glass and frost behind the whole window, made the first time blood_ui_set_glass asks
    // for them; glass_native says glass_view is an NSGlassEffectView rather than its fallback.
    NSView            *glass_view;
    NSVisualEffectView *frost_view;
    bool               glass_native;
    bool               theme_light;
    bool               glass_was_active;
    GlassKnobs         glass;
    UiGpu             *metal;
    // CADisplayLink instance on macOS 14.0+ (typed as id for pre-14 deployment-target safety).
    id                 display_link;
    bool               link_running;
    bool               in_live_resize;
    bool               in_set_frame_size;
    atomic_bool        sync_next_present;
    bool               shadow_dirty;
    bool               resizing_programmatic;
    float              scale;
    float              ui_scale;
    float              min_w_pt;
    float              min_h_pt;
    uint32_t           w_pt;
    uint32_t           h_pt;
    // The leading width the vibrancy view covers, as the last present asked.
    float              side_w;

    pthread_mutex_t    mu;
    // Serializes a11y readers/update/announce against adopt; lock order is always a11y_mu -> s->mu.
    pthread_mutex_t    a11y_mu;
    pthread_cond_t     cv;
    UiShellCore        core;
    bool               wake_pending;
    bool               fd_overflow;
    bool               quit_pending;
    uint32_t           quit_pending_mods;
    uint64_t           quit_pending_ns;
    int32_t            ev_w_16;
    int32_t            ev_h_16;
    // Latched only by live shells (!s->headless): on_icon_ready returns early on headless shells.
    bool               repaint_pending;
    bool               queued_resize_synthetic;
    HostEvent      inbox[INBOX_CAP];
    uint32_t           inbox_head;
    uint32_t           inbox_tail;
    // Guarded by s->mu: highest timestamp emitted on EV_TICK/EV_RESIZE so frame clocks stay monotonic.
    uint64_t           last_tick_ns;

    EventHandlerRef    hotkey_handler;
    // Carbon EventHotKeyID.signature for this shell/generation; atomic for cross-thread headless adopt.
    _Atomic uint32_t   hotkey_sig;
    HotkeySlot         hotkeys[MAX_HOTKEYS];

    _Atomic uint32_t   cursor_kind;
    UiMacA11y         *a11y;
    UiImeCursor        ime_cursor;
    char               ime_preedit[UI_IME_BUF_CAP];
    uint32_t           ime_preedit_len;
    uint32_t           ime_preedit_sel_start;
    uint32_t           ime_preedit_sel_end;
    UiImeCommitQueue   ime_commits;
    bool               ime_handled_key;
    bool               ime_in_key;
    bool               ime_had_preedit;
    bool               ime_key_repeat;

    // Headless telemetry: frames by kind, and Metal submit samples (microseconds).
    uint32_t           paint_n;
    uint32_t           relayout_n;
    uint32_t           rebuild_n;
    uint64_t           metal_us[BENCH_MAX];
    uint32_t           metal_n;
} MacShell;

static UiHostTable     g_shells = UI_HOST_TABLE_INIT;
static UiAppDelegate  *g_app_delegate = nil;
static NSMenu         *g_edit_menu = nil;
static NSMenuItem     *g_close_menu_item = nil;
static bool            g_close_menu_tabbed = false;
static bool            g_close_menu_desired = false;
static bool            g_close_menu_syncing = false;
static void sync_close_menu_item(bool tabbed);
static void sync_close_menu_for_key_window(NSWindow *ignoring);
static bool            g_app_inited = false;
static int32_t         g_launch_prev_pid = 0;
static UiShellWake     g_wake_pending = UI_SHELL_WAKE_INIT;

_Static_assert((UI_COMMIT_COMPOSED & UI_MOD_REPEAT) == 0u, "UI_COMMIT_COMPOSED/UI_MOD_REPEAT overlap");

static void finish_close_shell(MacShell *s);

static void finish_close_shell_cb(void *ptr) {
    finish_close_shell((MacShell *)ptr);
}

static void wake_shell_for_close(void *ptr) {
    MacShell *s = (MacShell *)ptr;
    if (!s) return;
    // Wake any headless thread blocked inside blood_ui_poll on this shell before draining.
    pthread_mutex_lock(&s->mu);
    (void)ui_shell_core_begin_close(&s->core);
    pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->mu);
}

typedef struct LivePollScope {
    UiLiveEventFn fn;
    uint64_t      ctx;
    bool          active;
    bool          in_appkit_send;
    bool          in_callback;
} LivePollScope;

static _Thread_local LivePollScope tl_live_poll = { 0 };

static uint64_t alloc_shell_slot(MacShell *s) {
    uint64_t handle = ui_host_table_alloc(&g_shells, s);
    if (handle != 0uLL) s->handle = handle;
    return handle;
}

// Acquires a scoped borrow on slot `host`, preventing blood_ui_close from destroying `s`
// while cross-thread callers (post_event, reload_shaders, shader_reload_status, etc.) run.
static MacShell *borrow_shell(uint64_t host) {
    return (MacShell *)ui_host_table_borrow(&g_shells, host);
}

static void end_shell_borrow(MacShell *s) {
    if (!s) return;
    ui_host_table_end_borrow(&g_shells, s->handle);
}

static inline void shell_borrow_cleanup(MacShell **sp) {
    if (sp && *sp) {
        end_shell_borrow(*sp);
        *sp = NULL;
    }
}

#define BORROW_SHELL(var, host) \
    MacShell *var __attribute__((cleanup(shell_borrow_cleanup))) = borrow_shell(host)

static bool mac_live_enter(uint64_t host) {
    BORROW_SHELL(s, host);
    return s && ui_shell_core_live_enter(&s->core);
}

static void mac_live_leave(uint64_t host) {
    BORROW_SHELL(s, host);
    if (s) (void)ui_shell_core_live_leave(&s->core);
}

static bool match_live_inbox_pending(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    if (cand->headless) return false;
    pthread_mutex_lock(&cand->mu);
    bool pending = (cand->inbox_head != cand->inbox_tail) || cand->wake_pending || cand->fd_overflow || cand->quit_pending ||
                   (cand->repaint_pending && !ui_shell_core_is_closing(&cand->core) &&
                    ui_shell_core_is_visible(&cand->core) &&
                    cand->ev_w_16 > 0 && cand->ev_h_16 > 0);
    pthread_mutex_unlock(&cand->mu);
    return pending;
}

static bool any_live_inbox_pending(void) {
    return ui_host_table_for_each(&g_shells, match_live_inbox_pending, NULL);
}

static bool match_live_windowed_shell(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    return !cand->headless;
}

static bool any_live_windowed_shell(void) {
    return ui_host_table_for_each(&g_shells, match_live_windowed_shell, NULL);
}

static bool match_headless_inbox_pending(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    pthread_mutex_lock(&cand->mu);
    bool pending = cand->headless && cand->custom_headless &&
                   ((cand->inbox_head != cand->inbox_tail) || cand->wake_pending || cand->fd_overflow || cand->quit_pending);
    pthread_mutex_unlock(&cand->mu);
    return pending;
}

static bool any_headless_inbox_pending(void) {
    return ui_host_table_for_each(&g_shells, match_headless_inbox_pending, NULL);
}

static bool match_scripted_headless(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    if (!cand->headless) return false;
    pthread_mutex_lock(&cand->mu);
    bool scripted = !cand->custom_headless;
    pthread_mutex_unlock(&cand->mu);
    return scripted;
}

static bool any_scripted_headless(void) {
    return ui_host_table_for_each(&g_shells, match_scripted_headless, NULL);
}

static bool match_shell_nswindow(void *ptr, void *ctx) {
    MacShell *cand = (MacShell *)ptr;
    return !cand->headless && (__bridge void *)cand->window == ctx;
}

// Acquires an active borrow on the live shell owning win and outputs its generation handle.
// Callers must drop the borrow before re-entrant AppKit dispatch and re-borrow by handle afterward.
static MacShell *borrow_shell_for_nswindow(NSWindow *win, uint64_t *handle_out) {
    if (handle_out) *handle_out = 0uLL;
    if (!win) return NULL;
    return (MacShell *)ui_host_table_borrow_matching(
        &g_shells, match_shell_nswindow, (__bridge void *)win, handle_out
    );
}

static uint64_t mac_mono_ns(void) {
    static uint64_t s_numer = 1u;
    static uint64_t s_denom = 1u;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        mach_timebase_info_data_t tb = { 0, 0 };
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer != 0u && tb.denom != 0u) {
            s_numer = (uint64_t)tb.numer;
            s_denom = (uint64_t)tb.denom;
        }
    });
    uint64_t t = mach_absolute_time();
    return (uint64_t)(((__uint128_t)t * s_numer) / s_denom);
}

static inline uint64_t shell_now_ns(const MacShell *s) {
    (void)s;
    return mac_mono_ns();
}

// Converts a CADisplayLink targetTimestamp (seconds in the mach_absolute_time / CACurrentMediaTime
// domain) to monotonic nanoseconds, falling back to now_ns when non-finite, non-positive, behind
// now_ns, or more than UI_DISPLAY_LINK_MAX_LEAD_NS ahead, and clamping against last_ns.
static inline uint64_t shell_display_link_ns(double target_s, uint64_t now_ns, uint64_t last_ns) {
    uint64_t ts = now_ns;
    if (isfinite(target_s) && target_s > 0.0) {
        double target_ns_d = target_s * 1e9;
        // 0x1p63 is INT64_MAX + 1; every smaller double is <= 2^63 - 1024 and fits in llround.
        if (isfinite(target_ns_d) && target_ns_d > 0.0 && target_ns_d < 0x1p63) {
            uint64_t target_ns = (uint64_t)llround(target_ns_d);
            if (target_ns >= now_ns && (target_ns - now_ns) <= UI_DISPLAY_LINK_MAX_LEAD_NS) {
                ts = target_ns;
            }
        }
    }
    return ts < last_ns ? last_ns : ts;
}

static bool inbox_push_core_locked(MacShell *s, HostEvent ev) {
    // Keep EV_TICK and EV_RESIZE non-decreasing against a prior CADisplayLink targetTimestamp so
    // async wake frames (on_icon_ready same-size EV_RESIZE / on_shader_ready EV_TICK) neither
    // overwrite a newer tick nor get dropped by route_start_dispatch, and modal EV_RESIZE never
    // rewinds live_relayout_apply.
    // Pointer/key events stay on shell_now_ns so rapid input intervals remain distinct.
    bool is_frame_ev = (ev.kind == 1u || ev.kind == 2u);
    if (is_frame_ev && ev.t_ns < s->last_tick_ns) {
        ev.t_ns = s->last_tick_ns;
    }
    if (s->inbox_head != s->inbox_tail) {
        if (ev.kind == 2u) {
            for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
                if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == ev.mods) {
                    s->inbox[idx].a = ev.a;
                    s->inbox[idx].b = ev.b;
                    s->inbox[idx].t_ns = ev.t_ns;
                    if (ev.mods == 0u) s->queued_resize_synthetic = false;
                    // Keep queued frame events after the coalesced slot non-decreasing.
                    for (uint32_t j = (idx + 1u) % INBOX_CAP; j != s->inbox_tail; j = (j + 1u) % INBOX_CAP) {
                        if ((s->inbox[j].kind == 1u || s->inbox[j].kind == 2u) && s->inbox[j].t_ns < ev.t_ns) {
                            s->inbox[j].t_ns = ev.t_ns;
                        }
                    }
                    s->last_tick_ns = ev.t_ns;
                    pthread_cond_signal(&s->cv);
                    return true;
                }
            }
        } else if (ev.kind == 1u) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            HostEvent *prev = &s->inbox[last];
            if (prev->kind == 1u && prev->mods == ev.mods && prev->a == ev.a && prev->b == ev.b) {
                prev->t_ns = ev.t_ns;
                s->last_tick_ns = ev.t_ns;
                pthread_cond_signal(&s->cv);
                return true;
            }
        } else if (ev.kind == 3u) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            HostEvent *prev = &s->inbox[last];
            if (prev->kind == 3u && prev->mods == ev.mods) {
                prev->a = ev.a;
                prev->b = ev.b;
                prev->t_ns = ev.t_ns;
                pthread_cond_signal(&s->cv);
                return true;
            }
        }
    }
    uint32_t next = (s->inbox_tail + 1u) % INBOX_CAP;
    if (next == s->inbox_head) {
        if (ev.kind == UI_INBOX_EV_QUIT) return false;
        if (!ui_inbox_is_never_drop(ev.kind)) return false;
        if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) return false;
        next = (s->inbox_tail + 1u) % INBOX_CAP;
    }
    if (is_frame_ev) s->last_tick_ns = ev.t_ns;
    if (ev.kind == 2u && ev.mods == 0u) s->queued_resize_synthetic = false;
    s->inbox[s->inbox_tail] = ev;
    s->inbox_tail = next;
    pthread_cond_signal(&s->cv);
    return true;
}

static bool inbox_push_locked(MacShell *s, HostEvent ev) {
    if (ev.kind == UI_INBOX_EV_QUIT) {
        if (!s->quit_pending && inbox_push_core_locked(s, ev)) return true;
        ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, ev.mods, ev.t_ns);
        pthread_cond_signal(&s->cv);
        return true;
    }
    return inbox_push_core_locked(s, ev);
}

static void inbox_drop_resize_locked(MacShell *s) {
    uint32_t dst = s->inbox_head;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind != 2u) {
            if (dst != src) s->inbox[dst] = s->inbox[src];
            dst = (dst + 1u) % INBOX_CAP;
        } else if (s->inbox[src].mods == 0u) {
            s->queued_resize_synthetic = false;
        }
    }
    s->inbox_tail = dst;
}

static uint32_t inbox_free_locked(const MacShell *s) {
    uint32_t used = (s->inbox_tail + INBOX_CAP - s->inbox_head) % INBOX_CAP;
    return (INBOX_CAP - 1u) - used;
}

static bool inbox_tail_is_preedit_clear_locked(const MacShell *s) {
    if (s->inbox_head == s->inbox_tail) return false;
    uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
    return s->inbox[last].kind == UI_EV_PREEDIT && s->inbox[last].mods == 0u;
}

static void inbox_drop_stale_preedit_locked(MacShell *s) {
    // Only `mods > 0` events read the single `s->ime_preedit` snapshot buffer; `mods == 0`
    // events are self-contained clears marking cancellation boundaries and must stay intact.
    uint32_t dst = s->inbox_head;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind != UI_EV_PREEDIT || s->inbox[src].mods == 0u) {
            if (dst != src) s->inbox[dst] = s->inbox[src];
            dst = (dst + 1u) % INBOX_CAP;
        }
    }
    s->inbox_tail = dst;
}

static bool inbox_flush_quit_locked(MacShell *s);

// Drops every queued event while folding any EV_QUIT into the latch, then clears
// synthetic-resize/fd-overflow/repaint latches and requeues the latched quit so a new generation
// starts from a clean inbox with quit preserved ahead of the fresh size/focus events.
static void inbox_drop_non_quit_locked(MacShell *s) {
    bool had_pending = s->quit_pending;
    uint32_t saved_mods = s->quit_pending_mods;
    uint64_t saved_ns = s->quit_pending_ns;
    s->quit_pending = false;
    s->quit_pending_mods = 0u;
    s->quit_pending_ns = 0uLL;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind == UI_INBOX_EV_QUIT) {
            ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, s->inbox[src].mods, s->inbox[src].t_ns);
        }
    }
    if (had_pending) {
        ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, saved_mods, saved_ns);
    }
    s->inbox_tail = s->inbox_head;
    s->queued_resize_synthetic = false;
    s->fd_overflow = false;
    s->repaint_pending = false;
    (void)inbox_flush_quit_locked(s);
}

static uint32_t inbox_pop_paired_locked(MacShell *s, uint64_t written, uint64_t ev_cap, uint32_t slot_budget, bool allow_resize, HostEvent *out) {
    if (slot_budget == 0u || s->inbox_head == s->inbox_tail) return 0u;
    uint32_t head = s->inbox_head;
    if (written >= ev_cap && !(allow_resize && s->inbox[head].kind == 2u)) return 0u;
    uint32_t next = (head + 1u) % INBOX_CAP;
    uint32_t consumed = 1u;
    if (s->inbox[head].kind == UI_EV_PREEDIT &&
        s->inbox[head].mods == 0u &&
        next != s->inbox_tail &&
        s->inbox[next].kind == UI_EV_COMMIT &&
        (s->inbox[next].mods & UI_COMMIT_COMPOSED) != 0u) {
        if (slot_budget < 2u) {
            // Leave the paired clear + composed commit intact when only one slot remains in the poll budget.
            return 0u;
        } else if (ev_cap == 1u) {
            // A 1-event poll buffer cannot return both; COMMIT_COMPOSED clears preedit atomically.
            head = next;
            next = (head + 1u) % INBOX_CAP;
            consumed = 2u;
        } else if (written > 0u && written + 1u == ev_cap) {
            return 0u;
        }
    }
    if (s->inbox[head].kind == 2u && s->inbox[head].mods == 0u) s->queued_resize_synthetic = false;
    *out = s->inbox[head];
    s->inbox_head = next;
    return consumed;
}

static bool inbox_flush_quit_locked(MacShell *s) {
    if (!s->quit_pending) return false;
    if (inbox_push_core_locked(s, (HostEvent){ .kind = UI_INBOX_EV_QUIT, .mods = s->quit_pending_mods, .t_ns = s->quit_pending_ns })) {
        s->quit_pending = false;
        s->quit_pending_mods = 0u;
        s->quit_pending_ns = 0uLL;
        return true;
    }
    return false;
}

static void shell_record_ev_size_locked(MacShell *s, int32_t w16, int32_t h16) {
    if (w16 > 0 && h16 > 0) {
        s->ev_w_16 = w16;
        s->ev_h_16 = h16;
        if (s->queued_resize_synthetic) {
            for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
                if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == 0u) {
                    s->inbox[idx].a = w16;
                    s->inbox[idx].b = h16;
                    break;
                }
            }
        }
    }
}

static void shell_record_ev_size(MacShell *s, int32_t w16, int32_t h16) {
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    shell_record_ev_size_locked(s, w16, h16);
    pthread_mutex_unlock(&s->mu);
}

static bool inbox_has_resize_locked(const MacShell *s) {
    for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
        if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == 0u) return true;
    }
    return false;
}

static bool shell_queue_repaint_locked(MacShell *s) {
    if (inbox_has_resize_locked(s)) return true;
    if (s->ev_w_16 <= 0 || s->ev_h_16 <= 0) return false;
    if (!inbox_push_locked(s, (HostEvent){ .kind = 2u, .mods = 0u, .a = s->ev_w_16, .b = s->ev_h_16, .t_ns = shell_now_ns(s) })) {
        return false;
    }
    s->queued_resize_synthetic = true;
    return true;
}

static bool inbox_flush_repaint_locked(MacShell *s) {
    if (!s->repaint_pending || ui_shell_core_is_closing(&s->core) || !ui_shell_core_is_visible(&s->core)) return false;
    if (shell_queue_repaint_locked(s)) {
        s->repaint_pending = false;
        return true;
    }
    return false;
}

static uint64_t inbox_drain_locked(MacShell *s, HostEvent *ev_buf, uint64_t ev_cap) {
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    uint64_t written = 0u;
    HostEvent ev;
    while (inbox_pop_paired_locked(s, written, ev_cap, INBOX_CAP, false, &ev) > 0u) {
        ev_buf[written++] = ev;
    }
    written = ui_inbox_finish_drain_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, s->inbox_head, s->inbox_tail, ev_buf, written, ev_cap);
    if (s->quit_pending) (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    return written;
}

static bool inbox_push(MacShell *s, HostEvent ev) {
    if (!s) return false;
    pthread_mutex_lock(&s->mu);
    bool pushed = inbox_push_locked(s, ev);
    pthread_mutex_unlock(&s->mu);
    return pushed;
}

static void inbox_push_quit_mods(MacShell *s, uint32_t mods) {
    pthread_mutex_lock(&s->mu);
    uint64_t ts = shell_now_ns(s);
    // Inbox saturated (or an earlier quit is already latched): inbox_push_locked keeps a single
    // latched EV_QUIT so close/quit requests are never silently dropped while preserving mods.
    (void)inbox_push_locked(s, (HostEvent){ .kind = UI_INBOX_EV_QUIT, .mods = mods, .t_ns = ts });
    pthread_mutex_unlock(&s->mu);
}

static void inbox_push_quit(MacShell *s) {
    inbox_push_quit_mods(s, 0u);
}

static bool dispatch_live_modal_event(MacShell **sp, HostEvent ev) {
    MacShell *s = sp ? *sp : NULL;
    if (!s) return false;
    if (tl_live_poll.active && tl_live_poll.fn && !tl_live_poll.in_callback &&
        (s->in_live_resize || tl_live_poll.in_appkit_send)) {
        uint64_t target_handle = s->handle;
        UiLiveEventFn cb = tl_live_poll.fn;
        uint64_t cb_ctx = tl_live_poll.ctx;
        if (ev.kind == 1u || ev.kind == 2u) {
            pthread_mutex_lock(&s->mu);
            if (ev.t_ns < s->last_tick_ns) ev.t_ns = s->last_tick_ns;
            else s->last_tick_ns = ev.t_ns;
            if (ev.kind == 2u) inbox_drop_resize_locked(s);
            pthread_mutex_unlock(&s->mu);
        }
        bool entered_live = ui_shell_core_live_enter(&s->core);
        end_shell_borrow(s);
        *sp = NULL;
        tl_live_poll.in_callback = true;
        uint64_t handled = cb(target_handle, &ev, cb_ctx);
        tl_live_poll.in_callback = false;
        BORROW_SHELL(after_s, target_handle);
        if (!after_s) return false;
        if (entered_live) (void)ui_shell_core_live_leave(&after_s->core);
        if (handled != 0u) return false;
        return inbox_push(after_s, ev);
    }
    return inbox_push(s, ev);
}

static void post_wakeup_event(void) {
    if (!ui_shell_wake_claim(&g_wake_pending)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ui_shell_wake_clear(&g_wake_pending);
        if (!NSApp) return;
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        if (wake) [NSApp postEvent:wake atStart:NO];
    });
}

static void sync_metal_view_layer(const MacShell *s, NSView *view) {
    if (!s || s->headless || !view) return;
    CALayer *ml = view.layer;
    if ([ml isKindOfClass:[CAMetalLayer class]]) {
        NSSize bsz = view.bounds.size;
        CGFloat pw = round(bsz.width * (CGFloat)s->scale);
        CGFloat ph = round(bsz.height * (CGFloat)s->scale);
        if (pw >= 1.0 && ph >= 1.0) {
            ((CAMetalLayer *)ml).drawableSize = CGSizeMake(pw, ph);
        }
        ml.contentsScale = (CGFloat)s->scale;
    }
}

static void sync_metal_scale(MacShell *s) {
    if (!s || !s->metal) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    float eff_scale = s->scale * ui_sc;
    ui_gpu_resize(s->metal, s->w_pt, s->h_pt, eff_scale);
    sync_metal_view_layer(s, s->metal_view);
    sync_metal_view_layer(s, s->overlay_metal_view);
}

// The vibrancy view covers the leading side_w points and the opaque backing the rest.
static void layout_backdrop(MacShell *s, NSSize size) {
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat side = (CGFloat)(s->side_w * ui_sc);
    if (side > size.width) side = size.width;
    if (side < 0.0) side = 0.0;
    if (s->vibrancy) {
        s->vibrancy.frame = NSMakeRect(0, 0, side, size.height);
        s->vibrancy.hidden = side <= 0.0;
    }
    if (s->content_bg) s->content_bg.frame = NSMakeRect(side, 0, size.width - side, size.height);
}

static CGFloat clamp01(float v) { return !(v > 0.0f) ? 0.0 : (v >= 1.0f ? 1.0 : (CGFloat)v); }

// The glass view: NSGlassEffectView where the running macOS has it (looked up by name, so an
// older SDK still compiles this), else a behind-window NSVisualEffectView in its place.
static void set_glass_kvc_safe(NSView *gv, id value, NSString *key, NSString *setter_name) {
    if (!gv || !key || !setter_name) return;
    SEL setter = NSSelectorFromString(setter_name);
    if (!setter || ![gv respondsToSelector:setter]) return;
    @try {
        [gv setValue:value forKey:key];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static NSView *make_glass_view(NSRect frame, bool *native) {
    if (@available(macOS 26.0, *)) {
        Class cls = NSClassFromString(@"NSGlassEffectView");
        if (cls && [cls isSubclassOfClass:[NSView class]]) {
            @try {
                NSView *gv = (NSView *)[[cls alloc] initWithFrame:frame];
                if (gv) {
                    *native = true;
                    return gv;
                }
            } @catch (NSException *ex) {
                (void)ex;
            }
        }
    }
    *native = false;
    NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:frame];
    v.material = NSVisualEffectMaterialPopover;
    v.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    v.state = NSVisualEffectStateActive;
    return v;
}

static void set_content_bg_color(NSView *cbg, bool light) {
    if (!cbg) return;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) return;
    CGFloat dark_rgba[4]  = {  22.0 / 255.0,  22.0 / 255.0,  24.0 / 255.0, 1.0 };
    CGFloat light_rgba[4] = { 236.0 / 255.0, 236.0 / 255.0, 236.0 / 255.0, 1.0 };
    CGColorRef bg_col = CGColorCreate(srgb, light ? light_rgba : dark_rgba);
    cbg.layer.backgroundColor = bg_col;
    CGColorRelease(bg_col);
    CGColorSpaceRelease(srgb);
}

// Syncs NSWindow chrome (Aqua/DarkAqua), backdrop vibrancy views (VibrantLight/VibrantDark),
// and the opaque content backing to light. Returns true when the window appearance changed.
static bool apply_appearance(MacShell *s, bool light) {
    if (!s || s->headless || !s->window) return false;
    NSAppearanceName win_name = light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua;
    NSAppearanceName vib_name = light ? NSAppearanceNameVibrantLight : NSAppearanceNameVibrantDark;
    NSAppearance *win_ap = [NSAppearance appearanceNamed:win_name];
    NSAppearance *vib_ap = [NSAppearance appearanceNamed:vib_name];
    bool changed = ![s->window.appearance.name isEqualToString:win_name];
    if (changed) s->window.appearance = win_ap;
    if (s->vibrancy && ![s->vibrancy.appearance.name isEqualToString:vib_name]) s->vibrancy.appearance = vib_ap;
    if (s->frost_view && ![s->frost_view.appearance.name isEqualToString:vib_name]) s->frost_view.appearance = vib_ap;
    if (s->glass_view && ![s->glass_view.appearance.name isEqualToString:vib_name]) s->glass_view.appearance = vib_ap;
    if (s->content_bg && (changed || !s->content_bg.layer.backgroundColor)) {
        set_content_bg_color(s->content_bg, light);
    }
    return changed;
}

// Lays s->glass onto the window: glass and frost behind the Metal view at their opacities, tinted
// and rounded, and the opaque backing hidden while either shows.
static void apply_glass(MacShell *s) {
    if (!s || s->headless || !s->window || !s->metal_view) return;
    const GlassKnobs *k = &s->glass;
    CGFloat gop = clamp01(k->glass_opacity);
    CGFloat fop = clamp01(k->frost_opacity);
    bool want_frost = fop > 0.002;
    bool want_glass = gop > 0.002;
    bool want = want_glass || want_frost;
    NSView *root = s->window.contentView;
    if (!root || (!want && !s->glass_view && !s->frost_view)) return;
    NSRect full = root.bounds;
    if (!s->frost_view && want_frost) {
        NSVisualEffectView *fv = [[NSVisualEffectView alloc] initWithFrame:full];
        fv.material = NSVisualEffectMaterialHUDWindow;
        fv.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        fv.state = NSVisualEffectStateActive;
        fv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:fv positioned:NSWindowBelow relativeTo:(s->glass_view ? s->glass_view : s->metal_view)];
        s->frost_view = fv;
    }
    if (!s->glass_view && want_glass) {
        bool native = false;
        NSView *gv = make_glass_view(full, &native);
        gv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:gv positioned:NSWindowBelow relativeTo:s->metal_view];
        s->glass_view = gv;
        s->glass_native = native;
    }
    // Only sync appearance while glass/frost is active; turning glass/frost off restores the window's own theme.
    bool ap_changed = want && apply_appearance(s, k->appearance == GlassAppearance_Light);
    if (!want && s->glass_was_active) {
        ap_changed = apply_appearance(s, s->theme_light);
    }
    s->glass_was_active = want;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat radius = (isfinite(k->corner_radius) && k->corner_radius > 0.0f) ? (CGFloat)(k->corner_radius * ui_sc) : 0.0;
    root.wantsLayer = YES;
    root.layer.cornerRadius = radius;
    root.layer.cornerCurve = kCACornerCurveContinuous;
    root.layer.masksToBounds = radius > 0.0;

    if (s->frost_view) {
        s->frost_view.alphaValue = fop;
        s->frost_view.hidden = !want_frost;
    }
    NSView *gv = s->glass_view;
    if (gv) {
        gv.alphaValue = gop;
        gv.hidden = !want_glass;
        NSColor *tint = nil;
        if (k->tint_alpha > 0.002f) {
            uint32_t rgb = k->tint_rgb;
            tint = [NSColor colorWithSRGBRed:(CGFloat)((rgb >> 16) & 0xFFu) / 255.0
                                       green:(CGFloat)((rgb >> 8) & 0xFFu) / 255.0
                                        blue:(CGFloat)(rgb & 0xFFu) / 255.0
                                       alpha:clamp01(k->tint_alpha)];
        }
        if (s->glass_native) {
            // NSGlassEffectView's own properties, set via guarded KVC so no SDK has to declare them
            // and a renamed property never throws an uncaught NSUnknownKeyException.
            Class glass_cls = NSClassFromString(@"NSGlassEffectView");
            if (glass_cls && [gv isKindOfClass:glass_cls]) {
                set_glass_kvc_safe(gv, @(k->style == GlassStyle_Clear ? 1 : 0), @"style", @"setStyle:");
                set_glass_kvc_safe(gv, @(radius), @"cornerRadius", @"setCornerRadius:");
                set_glass_kvc_safe(gv, tint, @"tintColor", @"setTintColor:");
            }
        } else {
            gv.wantsLayer = YES;
            gv.layer.backgroundColor = tint ? tint.CGColor : NULL;
        }
    }
    if (s->vibrancy) s->vibrancy.hidden = want || s->side_w <= 0.0f;
    if (s->content_bg) s->content_bg.hidden = want;
    if (s->is_panel || ap_changed) [s->window invalidateShadow];
}

static void set_display_link_active(MacShell *s, bool active) {
    if (!s || s->headless || !s->display_link) return;
    if (@available(macOS 14.0, *)) {
        CADisplayLink *dl = (CADisplayLink *)s->display_link;
        if (active && !s->link_running) {
            s->link_running = true;
            dl.paused = NO;
        } else if (!active && s->link_running) {
            s->link_running = false;
            dl.paused = YES;
        }
    }
}

// A borderless panel takes key when allowsKey is YES (default), or stays non-key when NO
// (UI_WINDOW_NO_KEY / OverlayHud); it never becomes the app's main window.
@interface UiPanel : NSPanel
@property (nonatomic, assign) BOOL allowsKey;
@end

@implementation UiPanel
- (instancetype)initWithContentRect:(NSRect)contentRect
                          styleMask:(NSWindowStyleMask)style
                            backing:(NSBackingStoreType)backingStoreType
                              defer:(BOOL)flag {
    self = [super initWithContentRect:contentRect styleMask:style backing:backingStoreType defer:flag];
    if (self) _allowsKey = YES;
    return self;
}
- (BOOL)canBecomeKeyWindow { return self.allowsKey; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static int hotkey_slot(const MacShell *s, uint32_t id) {
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used && s->hotkeys[i].id == id) return i;
    return -1;
}

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef ev, void *user_data) {
    (void)next;
    MacShell *s = (MacShell *)user_data;
    EventHotKeyID hk;
    memset(&hk, 0, sizeof(hk));
    if (!s || GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hk), NULL, &hk) != noErr) return eventNotHandledErr;
    // Every shell installs a handler on the one application target: a hotkey another shell (or
    // anything else in the process) registered passes on to the next handler untouched. Each
    // shell/generation owns a distinct signature, so stale events from an earlier generation drop.
    OSType cur_sig = (OSType)atomic_load_explicit(&s->hotkey_sig, memory_order_acquire);
    if (hk.signature != cur_sig || hotkey_slot(s, hk.id) < 0) return eventNotHandledErr;
    inbox_push(s, (HostEvent){ .kind = UI_EV_HOTKEY, .a = (int32_t)hk.id, .t_ns = shell_now_ns(s) });
    post_wakeup_event();
    return noErr;
}

static uint32_t first_scalar(NSString *str);

static void on_a11y_action(void *ctx, uint32_t action, uint64_t node_id) {
    MacShell *s = (MacShell *)ctx;
    if (!s || node_id == 0uLL) return;
    HostEvent ev = {
        .kind = UI_EV_A11Y_ACTION,
        .mods = action,
        .a = (int32_t)(uint32_t)(node_id & 0xFFFFFFFFuLL),
        .b = (int32_t)(uint32_t)(node_id >> 32),
        .t_ns = shell_now_ns(s),
    };
    inbox_push(s, ev);
    if (!s->headless) post_wakeup_event();
}

// Encodes an NSString into valid RFC-3629 UTF-8 inside out[0..cap], preserving embedded NULs,
// replacing unpaired UTF-16 surrogates with U+FFFD (1 UTF-16 code unit -> 1 UTF-16 code unit),
// and stopping cleanly before exceeding cap without splitting a multi-byte scalar.
static size_t nsstring_to_utf8(NSString *str, uint8_t *out, size_t cap) {
    if (!str || !out || cap == 0u) return 0u;
    NSUInteger n = str.length;
    size_t pos = 0u;
    for (NSUInteger i = 0; i < n; i++) {
        unichar u = [str characterAtIndex:i];
        uint32_t cp = (uint32_t)u;
        if (u >= 0xD800u && u <= 0xDBFFu) {
            if (i + 1u < n) {
                unichar lo = [str characterAtIndex:i + 1u];
                if (lo >= 0xDC00u && lo <= 0xDFFFu) {
                    cp = 0x10000u + (((uint32_t)u - 0xD800u) << 10) + ((uint32_t)lo - 0xDC00u);
                    i++;
                } else {
                    cp = 0xFFFDu;
                }
            } else {
                cp = 0xFFFDu;
            }
        } else if (u >= 0xDC00u && u <= 0xDFFFu) {
            cp = 0xFFFDu;
        }
        if (cp < 0x80u) {
            if (pos + 1u > cap) break;
            out[pos++] = (uint8_t)cp;
        } else if (cp < 0x800u) {
            if (pos + 2u > cap) break;
            out[pos++] = (uint8_t)(0xC0u | (cp >> 6));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            if (pos + 3u > cap) break;
            out[pos++] = (uint8_t)(0xE0u | (cp >> 12));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else {
            if (pos + 4u > cap) break;
            out[pos++] = (uint8_t)(0xF0u | (cp >> 18));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        }
    }
    return ui_utf8_clamp(out, pos, cap);
}

// Decodes one RFC-3629 UTF-8 scalar at bytes[i..limit); returns byte length (0 if invalid/incomplete)
// and sets *u16_out to 1 (BMP) or 2 (supplementary surrogate pair).
static uint32_t utf8_scalar_step(const uint8_t *bytes, uint32_t limit, uint32_t i, NSUInteger *u16_out) {
    uint8_t b0 = bytes[i];
    if (b0 < 0x80u) { *u16_out = 1u; return 1u; }
    if (b0 >= 0xC2u && b0 <= 0xDFu) {
        if (i + 2u <= limit && (bytes[i + 1u] & 0xC0u) == 0x80u) { *u16_out = 1u; return 2u; }
        return 0u;
    }
    if (b0 >= 0xE0u && b0 <= 0xEFu) {
        if (i + 3u <= limit) {
            uint8_t b1 = bytes[i + 1u], b2 = bytes[i + 2u];
            if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u &&
                !((b0 == 0xE0u && b1 < 0xA0u) || (b0 == 0xEDu && b1 >= 0xA0u))) {
                *u16_out = 1u; return 3u;
            }
        }
        return 0u;
    }
    if (b0 >= 0xF0u && b0 <= 0xF4u && i + 4u <= limit) {
        uint8_t b1 = bytes[i + 1u], b2 = bytes[i + 2u], b3 = bytes[i + 3u];
        if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u && (b3 & 0xC0u) == 0x80u &&
            !((b0 == 0xF0u && b1 < 0x90u) || (b0 == 0xF4u && b1 >= 0x90u))) {
            *u16_out = 2u; return 4u;
        }
    }
    return 0u;
}

static NSUInteger utf8_byte_offset_to_utf16(const uint8_t *bytes, uint32_t len, uint32_t byte_off) {
    if (!bytes || len == 0u || byte_off == 0u) return 0u;
    uint32_t limit = byte_off < len ? byte_off : len;
    NSUInteger u16 = 0u, step_u16 = 0u;
    for (uint32_t i = 0u; i < limit; ) {
        uint32_t step_b = utf8_scalar_step(bytes, limit, i, &step_u16);
        if (step_b == 0u) break;
        i += step_b;
        u16 += step_u16;
    }
    return u16;
}

static uint32_t utf16_offset_to_utf8(const uint8_t *bytes, uint32_t len, NSUInteger u16_off) {
    if (!bytes || len == 0u || u16_off == 0u) return 0u;
    NSUInteger u16 = 0u, step_u16 = 0u;
    uint32_t i = 0u;
    while (i < len && u16 < u16_off) {
        uint32_t step_b = utf8_scalar_step(bytes, len, i, &step_u16);
        if (step_b == 0u || u16 + step_u16 > u16_off) break;
        i += step_b;
        u16 += step_u16;
    }
    return i;
}

typedef struct ImePreeditSnap {
    UiImeCursor cursor;
    uint8_t     bytes[UI_IME_BUF_CAP];
    uint32_t    len;
    uint32_t    sel_start;
    uint32_t    sel_end;
} ImePreeditSnap;

static void snapshot_ime_preedit(MacShell *s, ImePreeditSnap *out) {
    pthread_mutex_lock(&s->mu);
    out->cursor = s->ime_cursor;
    uint32_t len = s->ime_preedit_len;
    if (len >= UI_IME_BUF_CAP) len = UI_IME_BUF_CAP - 1u;
    out->len = len;
    if (len > 0u) memcpy(out->bytes, s->ime_preedit, len);
    out->sel_start = s->ime_preedit_sel_start <= len ? s->ime_preedit_sel_start : len;
    out->sel_end = s->ime_preedit_sel_end <= len ? s->ime_preedit_sel_end : len;
    if (out->sel_end < out->sel_start) out->sel_end = out->sel_start;
    pthread_mutex_unlock(&s->mu);
}

static NSString *plain_string_from_ime(id string) {
    if ([string isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)string string] ?: @"";
    }
    if ([string isKindOfClass:[NSString class]]) {
        return (NSString *)string;
    }
    return @"";
}

static NSCursor *ns_cursor_for(uint32_t kind) {
    switch (kind) {
        case UI_CURSOR_POINTER:   return [NSCursor pointingHandCursor];
        case UI_CURSOR_TEXT:      return [NSCursor IBeamCursor];
        case UI_CURSOR_RESIZE_EW: return [NSCursor resizeLeftRightCursor];
        case UI_CURSOR_RESIZE_NS: return [NSCursor resizeUpDownCursor];
        default:                  return [NSCursor arrowCursor];
    }
}

static void apply_view_cursor_rects(NSView *view, uint64_t handle, bool include_a11y) {
    BORROW_SHELL(s, handle);
    if (!s) return;
    uint32_t kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
    if (kind != UI_CURSOR_DEFAULT) {
        NSRect bounds = view.bounds;
        if (!NSIsEmptyRect(bounds)) [view addCursorRect:bounds cursor:ns_cursor_for(kind)];
        return;
    }
    if (include_a11y && s->a11y) ui_mac_a11y_reset_cursor_rects(s->a11y);
}

static bool apply_view_cursor_update(uint64_t handle) {
    uint32_t kind = UI_CURSOR_DEFAULT;
    {
        BORROW_SHELL(s, handle);
        if (s) kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
    }
    if (kind != UI_CURSOR_DEFAULT) {
        [ns_cursor_for(kind) set];
        return true;
    }
    return false;
}

@interface UiOverlayMetalView : NSView
@property (nonatomic, assign) uint64_t shellHandle;
@end

static inline const UiOverlayRect *shell_overlay_rects_locked(const MacShell *s) {
    return (s->overlay_hits_len <= UI_OVERLAY_INLINE_CAP) ? s->overlay_hits_inline : s->overlay_hits_heap;
}

static bool shell_overlay_has_hits(MacShell *s) {
    if (!s) return false;
    pthread_mutex_lock(&s->mu);
    bool has = s->overlay_hits_explicit && s->overlay_hits_len > 0u;
    pthread_mutex_unlock(&s->mu);
    return has;
}

// Logical-point tolerance covering integer-point round() sizing (0.5 / ui_scale), EV_RESIZE
// 1/16 pt quantization, and float-to-double rounding at non-unit UI scales.
static inline double shell_overlay_edge_eps(double ui_sc) {
    return 0.5 / ui_sc + 0.0625;
}

static inline void shell_clear_pointer_latch(MacShell *s) {
    s->left_drag_owner = 0u;
    s->left_drag_sibling = nil;
    s->pointer_on_sibling = false;
}

// True when a visible overlay blocks keyboard/drag delivery to `view` (legacy callers without
// blood_ui_set_overlay_hits block everything while visible; explicit callers block only when a
// `blocks_input: true` rect in `0..overlay_hits_blocking` covers `view`'s visible bounds in metal_view).
static bool shell_overlay_blocks_view(MacShell *s, bool overlay_active, NSView *view) {
    if (!s || !overlay_active) return false;
    NSView *mv = s->metal_view;
    if (!view || !mv || view.window != mv.window) return false;
    NSRect sr = NSIntersectionRect([mv convertRect:view.bounds fromView:view], mv.bounds);
    double ui_sc = (s->ui_scale > 0.0f) ? (double)s->ui_scale : 1.0;
    pthread_mutex_lock(&s->mu);
    if (!s->overlay_hits_explicit) {
        pthread_mutex_unlock(&s->mu);
        return true;
    }
    bool blocked = false;
    if (s->overlay_hits_blocking > 0u && !NSIsEmptyRect(sr)) {
        double sx0 = sr.origin.x / ui_sc;
        double sy0 = sr.origin.y / ui_sc;
        double sx1 = (sr.origin.x + sr.size.width) / ui_sc;
        double sy1 = (sr.origin.y + sr.size.height) / ui_sc;
        double eps = shell_overlay_edge_eps(ui_sc);
        const UiOverlayRect *rects = shell_overlay_rects_locked(s);
        for (uint32_t i = 0u; i < s->overlay_hits_blocking; i++) {
            UiOverlayRect r = rects[i];
            if ((double)r.x <= sx0 + eps && (double)r.y <= sy0 + eps
                && (double)r.x + (double)r.w >= sx1 - eps
                && (double)r.y + (double)r.h >= sy1 - eps) {
                blocked = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);
    return blocked;
}

static bool shell_overlay_hits_point(uint64_t handle, NSPoint local_pt, bool has_pt, bool inclusive_bottom, NSRect bounds) {
    BORROW_SHELL(s, handle);
    if (!s) return false;
    double ui_sc = (s->ui_scale > 0.0f) ? (double)s->ui_scale : 1.0;
    double lx = local_pt.x / ui_sc;
    double ly = local_pt.y / ui_sc;
    bool has_bounds = !NSIsEmptyRect(bounds);
    double max_pt_x = (double)NSMaxX(bounds);
    double max_pt_y = (double)NSMaxY(bounds);
    double max_x = max_pt_x / ui_sc;
    double max_y = max_pt_y / ui_sc;
    pthread_mutex_lock(&s->mu);
    if (!s->overlay_hits_explicit) {
        pthread_mutex_unlock(&s->mu);
        return true;
    }
    bool hit = false;
    if (has_pt && isfinite(lx) && isfinite(ly)) {
        double eps = shell_overlay_edge_eps(ui_sc);
        const UiOverlayRect *rects = shell_overlay_rects_locked(s);
        for (uint32_t i = 0u; i < s->overlay_hits_len; i++) {
            UiOverlayRect r = rects[i];
            double rx2 = (double)r.x + (double)r.w;
            double ry2 = (double)r.y + (double)r.h;
            // Extend only rect edges already flush with the view's right/bottom bounds so the
            // sub-pixel quantized/rounded-up strip never leaks past a modal (matching
            // shell_overlay_blocks_view's eps). Compare flush edges in unscaled bounds coords
            // so a 1-ULP division rounding near NSMaxX/NSMaxY cannot miss the edge.
            bool flush_r = has_bounds && rx2 >= max_x - eps;
            bool flush_b = has_bounds && ry2 >= max_y - eps;
            bool hit_x = lx >= (double)r.x && (lx < rx2 || (flush_r && (double)local_pt.x < max_pt_x));
            bool hit_y = ly >= (double)r.y && (ly < ry2 || (flush_b && ((double)local_pt.y < max_pt_y || (inclusive_bottom && (double)local_pt.y <= max_pt_y))));
            if (hit_x && hit_y) {
                hit = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);
    return hit;
}

static void apply_overlay_cursor_rects(NSView *view, uint64_t handle) {
    uint32_t kind = UI_CURSOR_DEFAULT;
    float ui_sc = 1.0f;
    bool is_explicit = false;
    uint32_t n = 0u;
    UiOverlayRect stack[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect *buf = NULL;
    {
        BORROW_SHELL(s, handle);
        if (!s) return;
        kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
        if (kind == UI_CURSOR_DEFAULT) return;
        ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
        pthread_mutex_lock(&s->mu);
        is_explicit = s->overlay_hits_explicit;
        n = is_explicit ? s->overlay_hits_len : 0u;
        if (n > 0u) {
            const UiOverlayRect *src = shell_overlay_rects_locked(s);
            if (n <= UI_OVERLAY_INLINE_CAP) {
                memcpy(stack, src, (size_t)n * sizeof(UiOverlayRect));
                buf = stack;
            } else {
                buf = (UiOverlayRect *)malloc((size_t)n * sizeof(UiOverlayRect));
                if (buf) memcpy(buf, src, (size_t)n * sizeof(UiOverlayRect));
                else n = 0u;
            }
        }
        pthread_mutex_unlock(&s->mu);
    }
    NSCursor *cur = ns_cursor_for(kind);
    NSRect bounds = view.bounds;
    if (!NSIsEmptyRect(bounds)) {
        if (!is_explicit) {
            [view addCursorRect:bounds cursor:cur];
        } else {
            double max_pt_x = (double)NSMaxX(bounds);
            double max_pt_y = (double)NSMaxY(bounds);
            double max_x = max_pt_x / ui_sc;
            double max_y = max_pt_y / ui_sc;
            double eps = shell_overlay_edge_eps(ui_sc);
            for (uint32_t i = 0u; i < n; i++) {
                UiOverlayRect r = buf[i];
                double x0 = (double)r.x * ui_sc;
                double y0 = (double)r.y * ui_sc;
                double rx2 = (double)r.x + (double)r.w;
                double ry2 = (double)r.y + (double)r.h;
                double x1 = (rx2 >= max_x - eps) ? max_pt_x : rx2 * ui_sc;
                double y1 = (ry2 >= max_y - eps) ? max_pt_y : ry2 * ui_sc;
                if (x1 > x0 && y1 > y0) {
                    NSRect cr = NSIntersectionRect(bounds, NSMakeRect((CGFloat)x0, (CGFloat)y0, (CGFloat)(x1 - x0), (CGFloat)(y1 - y0)));
                    if (!NSIsEmptyRect(cr)) [view addCursorRect:cr cursor:cur];
                }
            }
        }
    }
    if (buf && buf != stack) free(buf);
}

@implementation UiOverlayMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (NSView *)hitTest:(NSPoint)point {
    if (self.isHidden || !NSPointInRect(point, self.frame)) return nil;
    NSPoint local = self.superview ? [self convertPoint:point fromView:self.superview] : point;
    bool inclusive_bottom = (self.superview != nil && !self.superview.isFlipped
        && local.y == self.bounds.origin.y + self.bounds.size.height);
    return shell_overlay_hits_point(self.shellHandle, local, true, inclusive_bottom, self.bounds) ? self : nil;
}
- (void)resetCursorRects {
    [super resetCursorRects];
    if (!self.isHidden) apply_overlay_cursor_rects(self, self.shellHandle);
}
- (void)cursorUpdate:(NSEvent *)event {
    if (!self.isHidden) {
        bool has_pt = (event != nil);
        NSPoint local = has_pt ? [self convertPoint:event.locationInWindow fromView:nil] : NSZeroPoint;
        bool inclusive_bottom = (has_pt && local.y == NSMaxY(self.bounds));
        if (shell_overlay_hits_point(self.shellHandle, local, has_pt, inclusive_bottom, self.bounds)
            && apply_view_cursor_update(self.shellHandle)) return;
    }
    [super cursorUpdate:event];
}
@end

@interface UiMetalView : NSView <NSTextInputClient> {
    NSTrackingArea *_trackingArea;
}
@property (nonatomic, assign) uint64_t shellHandle;
@end

static uint32_t translate_mods(NSEventModifierFlags flags);

@implementation UiMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }

- (void)mouseDown:(NSEvent *)e {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && !s->is_panel) {
            s->pointer_on_sibling = false;
            double inv_ui = (s->ui_scale > 0.0f) ? (1.0 / (double)s->ui_scale) : 1.0;
            NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
            inbox_push(s, (HostEvent){
                .kind = 4u,
                .mods = translate_mods(e.modifierFlags),
                .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                .t_ns = shell_now_ns(s),
            });
        }
    }
    [super mouseDown:e];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
        _trackingArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited |
                                 NSTrackingMouseMoved |
                                 NSTrackingActiveAlways |
                                 NSTrackingInVisibleRect;
    _trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:opts owner:self userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)mouseExited:(NSEvent *)e {
    (void)e;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    if (s->left_drag_owner != 0u || ([NSEvent pressedMouseButtons] & 1u) != 0u) return;
    inbox_push(s, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = shell_now_ns(s) });
    post_wakeup_event();
}

- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    BORROW_SHELL(s, self.shellHandle);
    if (s) s->in_live_resize = true;
}

- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    NSWindow *shadow_win = nil;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (!s) return;
        s->in_live_resize = false;
        s->sync_next_present = false;
        if (s->shadow_dirty && s->window) {
            s->shadow_dirty = false;
            shadow_win = s->window;
        }
    }
    if (shadow_win) [shadow_win invalidateShadow];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->metal) return;
    // Dragging the window between a 1x and a 2x display keeps its point size but doubles its
    // pixel count: hand the renderer the new backing scale so its rasters and glyph atlas match
    // the screen the window is on now.
    float prev_scale = s->scale;
    float scale = s->window ? (float)s->window.backingScaleFactor : s->scale;
    if (scale < 1.0f) scale = 2.0f;
    s->scale = scale;
    sync_metal_scale(s);
    if (fabsf(scale - prev_scale) > 0.001f) {
        s->sync_next_present = true;
        float ui_sc = (s->ui_scale > 0.0f) ? s->ui_scale : 1.0f;
        NSSize sz = self.bounds.size;
        bool use_bounds = !s->is_panel && sz.width >= 10.0 && sz.height >= 10.0;
        float ev_w = use_bounds ? ((float)sz.width / ui_sc) : (float)s->w_pt;
        float ev_h = use_bounds ? ((float)sz.height / ui_sc) : (float)s->h_pt;
        HostEvent ev = {
            .kind = 2u, .mods = 0,
            .a = (int32_t)roundf(ev_w * 16.0f),
            .b = (int32_t)roundf(ev_h * 16.0f),
            .t_ns = shell_now_ns(s),
        };
        shell_record_ev_size(s, ev.a, ev.b);
        uint64_t target_handle = s->handle;
        bool queued = dispatch_live_modal_event(&s, ev);
        if (!s) s = borrow_shell(target_handle);
        if (s && queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->metal || newSize.width < 10 || newSize.height < 10) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    if (s->window) {
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
    }
    if (s->resizing_programmatic) {
        s->sync_next_present = true;
        s->shadow_dirty = true;
        layout_backdrop(s, newSize);
        sync_metal_scale(s);
        float ev_w = s->is_panel ? (float)s->w_pt : ((float)newSize.width / ui_sc);
        float ev_h = s->is_panel ? (float)s->h_pt : ((float)newSize.height / ui_sc);
        shell_record_ev_size(s, (int32_t)roundf(ev_w * 16.0f), (int32_t)roundf(ev_h * 16.0f));
        return;
    }
    uint32_t nw = (uint32_t)lround(newSize.width / (double)ui_sc);
    uint32_t nh = (uint32_t)lround(newSize.height / (double)ui_sc);
    if (s->is_panel && fabs(newSize.width - round((double)s->w_pt * (double)ui_sc)) <= 1.0) {
        nw = s->w_pt;
    }
    if (s->is_panel && fabs(newSize.height - round((double)s->h_pt * (double)ui_sc)) <= 1.0) {
        nh = s->h_pt;
    }
    if (nw != s->w_pt || nh != s->h_pt) {
        s->sync_next_present = true;
        s->shadow_dirty = true;
    }
    s->w_pt = nw;
    s->h_pt = nh;
    layout_backdrop(s, newSize);
    sync_metal_scale(s);
    float ev_w = s->is_panel ? (float)s->w_pt : ((float)newSize.width / ui_sc);
    float ev_h = s->is_panel ? (float)s->h_pt : ((float)newSize.height / ui_sc);
    HostEvent ev = {
        .kind = 2u, .mods = 0,
        .a = (int32_t)roundf(ev_w * 16.0f),
        .b = (int32_t)roundf(ev_h * 16.0f),
        .t_ns = shell_now_ns(s),
    };
    shell_record_ev_size(s, ev.a, ev.b);
    uint64_t target_handle = s->handle;
    bool prev_in_set = s->in_set_frame_size;
    s->in_set_frame_size = true;
    bool queued = dispatch_live_modal_event(&s, ev);
    if (!s) s = borrow_shell(target_handle);
    if (s) {
        s->in_set_frame_size = prev_in_set;
        if (queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    }
}

// --- Accessibility container forwarding (reads cached UiMacA11y, never touches mut App) ---
- (BOOL)isAccessibilityElement { return NO; }

- (void)resetCursorRects {
    [super resetCursorRects];
    apply_view_cursor_rects(self, self.shellHandle, true);
}

- (void)cursorUpdate:(NSEvent *)event {
    if (apply_view_cursor_update(self.shellHandle)) return;
    [super cursorUpdate:event];
}

- (NSArray *)accessibilityChildren {
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->a11y) return @[];
    NSArray *kids = (__bridge NSArray *)ui_mac_a11y_root_children(s->a11y);
    return kids ? [kids copy] : @[];
}

- (id)accessibilityFocusedUIElement {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && s->a11y) {
            id el = (__bridge id)ui_mac_a11y_focused_element(s->a11y);
            if (el) return el;
        }
    }
    return [super accessibilityFocusedUIElement];
}

- (id)accessibilityHitTest:(NSPoint)point {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && s->a11y) {
            id hit = (__bridge id)ui_mac_a11y_hit_test(s->a11y, (float)point.x, (float)point.y);
            if (hit) return hit;
        }
    }
    return [super accessibilityHitTest:point];
}

// --- NSTextInputClient (CJK / dead-key IME; queries read committed s->ime_cursor snapshot) ---
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    NSString *str = plain_string_from_ime(string);
    uint8_t utf8[UI_IME_BUF_CAP];
    size_t raw_len = nsstring_to_utf8(str, utf8, UI_IME_BUF_CAP - 1u);
    uint64_t ts = shell_now_ns(s);
    uint32_t scalar = first_scalar(str);
    pthread_mutex_lock(&s->mu);
    bool pushed = false;
    bool composed = s->ime_preedit_len > 0u || s->ime_had_preedit;
    bool repeat = s->ime_in_key && s->ime_key_repeat && !composed;
    s->ime_had_preedit = false;
    s->ime_key_repeat = false;
    bool had_preedit = s->ime_preedit_len > 0u;
    if (had_preedit) {
        s->ime_preedit_len = 0u;
        s->ime_preedit_sel_start = 0u;
        s->ime_preedit_sel_end = 0u;
        s->ime_preedit[0] = '\0';
    }
    inbox_drop_stale_preedit_locked(s);
    bool need_clear = had_preedit && !inbox_tail_is_preedit_clear_locked(s);
    if (raw_len > 0u) {
        uint32_t queued = ui_ime_commit_queue_push(&s->ime_commits, utf8, raw_len);
        if (queued > 0u) {
            uint32_t want = need_clear ? 2u : 1u;
            while (inbox_free_locked(s) < want) {
                if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) break;
            }
            uint32_t free_slots = inbox_free_locked(s);
            if (free_slots == 0u) {
                ui_ime_commit_queue_unpush(&s->ime_commits);
            } else {
                if (need_clear && free_slots >= 2u &&
                    inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts })) {
                    need_clear = false;
                    pushed = true;
                }
                if (inbox_push_locked(s, (HostEvent){
                    .kind = UI_EV_COMMIT,
                    .mods = (composed ? UI_COMMIT_COMPOSED : 0u) | (repeat ? UI_MOD_REPEAT : 0u),
                    .a = (int32_t)queued,
                    .b = (int32_t)scalar,
                    .t_ns = ts,
                })) {
                    // With only one inbox slot left, `UI_COMMIT_COMPOSED` clears preedit atomically.
                    need_clear = false;
                    pushed = true;
                } else {
                    ui_ime_commit_queue_unpush(&s->ime_commits);
                }
            }
        }
    }
    if (need_clear) {
        if (inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts })) {
            pushed = true;
        }
    }
    bool wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    if (wake) post_wakeup_event();
}

- (void)doCommandBySelector:(SEL)selector {
    (void)selector;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    s->ime_handled_key = false;
    s->ime_key_repeat = false;
    pthread_mutex_unlock(&s->mu);
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    NSString *str = plain_string_from_ime(string);
    uint8_t utf8[UI_IME_BUF_CAP];
    uint32_t copy_len = (uint32_t)nsstring_to_utf8(str, utf8, UI_IME_BUF_CAP - 1u);
    uint32_t sel_s = 0u;
    uint32_t sel_e = 0u;
    if (selectedRange.location != NSNotFound && copy_len > 0u) {
        NSUInteger end_u16 = selectedRange.length > (NSUIntegerMax - selectedRange.location)
            ? NSUIntegerMax
            : selectedRange.location + selectedRange.length;
        sel_s = utf16_offset_to_utf8(utf8, copy_len, selectedRange.location);
        sel_e = utf16_offset_to_utf8(utf8, copy_len, end_u16);
        if (sel_s > sel_e) { uint32_t tmp = sel_s; sel_s = sel_e; sel_e = tmp; }
    }
    uint64_t ts = shell_now_ns(s);
    pthread_mutex_lock(&s->mu);
    if (copy_len > 0u) memcpy(s->ime_preedit, utf8, copy_len);
    s->ime_preedit[copy_len] = '\0';
    s->ime_preedit_len = copy_len;
    if (s->ime_in_key && copy_len > 0u) s->ime_had_preedit = true;
    s->ime_key_repeat = false;
    s->ime_preedit_sel_start = sel_s;
    s->ime_preedit_sel_end = sel_e;
    inbox_drop_stale_preedit_locked(s);
    if (inbox_tail_is_preedit_clear_locked(s)) {
        s->inbox_tail = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
    }
    bool pushed = inbox_push_locked(s, (HostEvent){
        .kind = UI_EV_PREEDIT,
        .mods = copy_len,
        .a = (int32_t)sel_s,
        .b = (int32_t)sel_e,
        .t_ns = ts,
    });
    bool wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    if (wake) post_wakeup_event();
}

- (void)unmarkText {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    uint64_t ts = shell_now_ns(s);
    pthread_mutex_lock(&s->mu);
    bool pushed = false;
    bool had = s->ime_preedit_len > 0u;
    s->ime_preedit_len = 0u;
    s->ime_key_repeat = false;
    s->ime_preedit_sel_start = 0u;
    s->ime_preedit_sel_end = 0u;
    s->ime_preedit[0] = '\0';
    inbox_drop_stale_preedit_locked(s);
    if (had && !inbox_tail_is_preedit_clear_locked(s)) {
        pushed = inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts });
    }
    bool wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    if (wake) post_wakeup_event();
}

// Anchors both markedRange and selectedRange at cursor.sel_start and converts UTF-8 byte offsets
// inside ime_preedit to UTF-16 code units (UiImeCursor carries no surrounding document bytes).
- (NSRange)selectedRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSMakeRange(NSNotFound, 0);
    ImePreeditSnap snap;
    snapshot_ime_preedit(s, &snap);
    if (!snap.cursor.active && snap.len == 0u) return NSMakeRange(NSNotFound, 0);
    NSUInteger anchor = snap.cursor.active ? (NSUInteger)snap.cursor.sel_start : 0u;
    if (snap.len > 0u) {
        NSUInteger s16 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, snap.sel_start);
        NSUInteger e16 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, snap.sel_end);
        return NSMakeRange(anchor + s16, e16 >= s16 ? (e16 - s16) : 0u);
    }
    uint32_t end = snap.cursor.sel_end >= snap.cursor.sel_start ? snap.cursor.sel_end : snap.cursor.sel_start;
    return NSMakeRange(anchor, (NSUInteger)(end - snap.cursor.sel_start));
}

- (NSRange)markedRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSMakeRange(NSNotFound, 0);
    ImePreeditSnap snap;
    snapshot_ime_preedit(s, &snap);
    if (snap.len == 0u) return NSMakeRange(NSNotFound, 0);
    NSUInteger anchor = snap.cursor.active ? (NSUInteger)snap.cursor.sel_start : 0u;
    return NSMakeRange(anchor, utf8_byte_offset_to_utf16(snap.bytes, snap.len, snap.len));
}

- (BOOL)hasMarkedText {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NO;
    pthread_mutex_lock(&s->mu);
    bool has = s->ime_preedit_len > 0u;
    pthread_mutex_unlock(&s->mu);
    return has ? YES : NO;
}

- (nullable NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange {
    if (actualRange) *actualRange = NSMakeRange(NSNotFound, 0);
    BORROW_SHELL(s, self.shellHandle);
    if (!s || range.location == NSNotFound) return nil;
    ImePreeditSnap snap;
    snapshot_ime_preedit(s, &snap);
    if (snap.len == 0u) return nil;
    NSUInteger anchor = snap.cursor.active ? (NSUInteger)snap.cursor.sel_start : 0u;
    NSRange inter = NSIntersectionRange(range, NSMakeRange(anchor, utf8_byte_offset_to_utf16(snap.bytes, snap.len, snap.len)));
    if (inter.length == 0u) return nil;
    uint32_t b0 = utf16_offset_to_utf8(snap.bytes, snap.len, inter.location - anchor);
    uint32_t b1 = utf16_offset_to_utf8(snap.bytes, snap.len, (inter.location - anchor) + inter.length);
    if (b1 <= b0) return nil;
    NSString *sub = [[NSString alloc] initWithBytes:snap.bytes + b0 length:(NSUInteger)(b1 - b0) encoding:NSUTF8StringEncoding];
    if (!sub) return nil;
    if (actualRange) {
        NSUInteger a0 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, b0);
        NSUInteger a1 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, b1);
        *actualRange = NSMakeRange(anchor + a0, a1 >= a0 ? (a1 - a0) : 0u);
    }
    return [[NSAttributedString alloc] initWithString:sub];
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange {
    if (actualRange) *actualRange = range;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSZeroRect;
    pthread_mutex_lock(&s->mu);
    UiImeCursor c = s->ime_cursor;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    pthread_mutex_unlock(&s->mu);
    double x = isfinite(c.x) ? (double)c.x : 0.0;
    double y = isfinite(c.y) ? (double)c.y : 0.0;
    double w = (isfinite(c.w) && c.w > 0.0f) ? (double)c.w : 1.0;
    double h = (isfinite(c.h) && c.h > 0.0f) ? (double)c.h : 16.0;
    NSRect vr = NSMakeRect(x * (double)ui_sc, y * (double)ui_sc, w * (double)ui_sc, h * (double)ui_sc);
    if (!self.window) return vr;
    NSRect wr = [self convertRect:vr toView:nil];
    return [self.window convertRectToScreen:wr];
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void)point;
    return NSNotFound;
}
@end

typedef struct {
    uint32_t mods;
    uint32_t live_delivered;
} FanOutQuitCtx;

static bool visit_fan_out_quit(void *ptr, void *ctx_ptr) {
    MacShell *cand = (MacShell *)ptr;
    FanOutQuitCtx *ctx = (FanOutQuitCtx *)ctx_ptr;
    inbox_push_quit_mods(cand, ctx->mods);
    if (!cand->headless) ctx->live_delivered++;
    return false;
}

static uint32_t fan_out_quit_app(void) {
    FanOutQuitCtx ctx = { .mods = UI_QUIT_APP, .live_delivered = 0u };
    (void)ui_host_table_for_each(&g_shells, visit_fan_out_quit, &ctx);
    if (ctx.live_delivered > 0u) post_wakeup_event();
    return ctx.live_delivered;
}

typedef struct {
    uint64_t handle;
    uint8_t  prio;
} PickReopenCtx;

static bool visit_pick_reopen_shell(void *ptr, void *ctx_ptr) {
    MacShell *cand = (MacShell *)ptr;
    PickReopenCtx *ctx = (PickReopenCtx *)ctx_ptr;
    if (cand->headless || cand->handle == 0uLL) return false;
    pthread_mutex_lock(&cand->mu);
    bool closing = ui_shell_core_is_closing(&cand->core);
    bool visible = ui_shell_core_is_visible(&cand->core);
    pthread_mutex_unlock(&cand->mu);
    if (closing) return false;
    uint8_t prio;
    if (!cand->is_panel && !cand->is_overlay) {
        prio = visible ? 5u : 4u;
    } else if (!cand->is_overlay) {
        prio = visible ? 3u : 2u;
    } else {
        prio = 1u;
    }
    if (prio > ctx->prio) {
        ctx->handle = cand->handle;
        ctx->prio = prio;
    }
    return prio == 5u;
}

// Process-wide application delegate initialized once across all open shells.
@interface UiAppDelegate : NSObject <NSApplicationDelegate>
- (void)cmdQuit:(id)sender;
@end

@implementation UiAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    // shell_mac.m pumps AppKit with nextEventMatchingMask: rather than [NSApp run], so returning
    // NSTerminateLater would block inside AppKit's nested NSModalPanelRunLoopMode loop; returning
    // NSTerminateCancel returns immediately so Blood receives EV_QUIT(UI_QUIT_APP).
    uint32_t live = fan_out_quit_app();
    return live > 0u ? NSTerminateCancel : NSTerminateNow;
}
- (void)cmdQuit:(id)sender {
    (void)sender;
    (void)fan_out_quit_app();
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    PickReopenCtx ctx = { .handle = 0uLL, .prio = 0u };
    (void)ui_host_table_for_each(&g_shells, visit_pick_reopen_shell, &ctx);
    if (ctx.handle != 0uLL) {
        bool woke = false;
        {
            BORROW_SHELL(s, ctx.handle);
            if (s && !s->headless) {
                HostEvent ev = {
                    .kind = UI_EV_REOPEN,
                    .mods = flag ? 1u : 0u,
                    .a = flag ? 1 : 0,
                    .b = 0,
                    .t_ns = shell_now_ns(s),
                };
                woke = inbox_push(s, ev);
            }
        }
        if (woke) post_wakeup_event();
    }
    return YES;
}
@end

static void notify_fullscreen_transition_failed(uint64_t handle, NSWindow *window, NSNotificationName name) {
    NSWindow *target = window;
    if (!target || !name) return;
    bool should_wake = false;
    {
        BORROW_SHELL(s, handle);
        if (!s) return;
        if (s->window && s->window != target) return;
        shell_clear_pointer_latch(s);
        if (s->in_live_resize && !target.inLiveResize) {
            s->in_live_resize = false;
        }
        s->sync_next_present = true;
        if ((target.styleMask & NSWindowStyleMaskFullScreen) == 0) {
            s->shadow_dirty = true;
        }
        should_wake = !s->headless;
    }
    // Post after dropping BORROW_SHELL so observers may inspect or close the shell without
    // deferring teardown or re-entering while a borrow is held.
    [[NSNotificationCenter defaultCenter] postNotificationName:name object:target];
    if (should_wake) post_wakeup_event();
}

// Per-window delegate routing focus, close, failed full-screen transitions, and display-link
// ticks strictly to its own shell.
@interface UiWinDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) uint64_t shellHandle;
- (void)onDisplayLink:(id)link;
@end

@implementation UiWinDelegate
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    notify_fullscreen_transition_failed(
        self.shellHandle, window, @UI_MAC_WINDOW_DID_FAIL_TO_ENTER_FULLSCREEN_NOTIFICATION
    );
}
- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    notify_fullscreen_transition_failed(
        self.shellHandle, window, @UI_MAC_WINDOW_DID_FAIL_TO_EXIT_FULLSCREEN_NOTIFICATION
    );
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    NSWindow *win = nil;
    bool resync = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            s->left_drag_owner = 0u;
            s->left_drag_sibling = nil;
            s->pointer_on_sibling = false;
            win = s->window;
            resync = s->tabbed || g_close_menu_tabbed || g_close_menu_desired;
            inbox_push(s, (HostEvent){ .kind = UI_EV_BLUR, .t_ns = shell_now_ns(s) });
            post_wakeup_event();
        }
    }
    if (resync) sync_close_menu_for_key_window(win);
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    bool have = false;
    bool tabbed = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            have = true;
            tabbed = s->tabbed;
            inbox_push(s, (HostEvent){ .kind = UI_EV_FOCUS, .t_ns = shell_now_ns(s) });
            post_wakeup_event();
        }
    }
    if (have) sync_close_menu_item(tabbed);
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    bool live = false;
    bool wake = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            live = true;
            wake = !s->headless;
            inbox_push_quit(s);
        }
    }
    if (!live) return YES;
    if (wake) post_wakeup_event();
    return NO;
}
// Fallback if AppKit closes a window without consulting windowShouldClose: (e.g. direct close).
- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    NSWindow *win = nil;
    bool resync = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            win = s->window;
            resync = s->tabbed || g_close_menu_tabbed || g_close_menu_desired;
            inbox_push_quit(s);
            post_wakeup_event();
        }
    }
    if (resync) sync_close_menu_for_key_window(win);
}
- (void)onDisplayLink:(id)link {
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->link_running) return;
    double target_s = 0.0;
    if (@available(macOS 14.0, *)) {
        CADisplayLink *dl = (CADisplayLink *)link;
        if (dl) target_s = dl.targetTimestamp;
    }
    uint64_t now_ns = shell_now_ns(s);
    bool live_modal = tl_live_poll.active && tl_live_poll.fn && !tl_live_poll.in_callback &&
        (s->in_live_resize || tl_live_poll.in_appkit_send);
    pthread_mutex_lock(&s->mu);
    uint64_t ts = shell_display_link_ns(target_s, now_ns, s->last_tick_ns);
    HostEvent ev = { .kind = 1u, .mods = 0, .a = 0, .b = 0, .t_ns = ts };
    if (live_modal) {
        s->last_tick_ns = ts;
    } else {
        (void)inbox_push_locked(s, ev);
    }
    pthread_mutex_unlock(&s->mu);
    if (live_modal) {
        uint64_t target_handle = s->handle;
        bool queued = dispatch_live_modal_event(&s, ev);
        if (!s) s = borrow_shell(target_handle);
        if (s && queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
        return;
    }
    post_wakeup_event();
}
@end

// Unhooks every AppKit callback that names s and drops s's strong fields: ARC releases a field
// only when it is assigned, and free(s) assigns nothing, so each one goes to nil here first.
// Leaves the singleton NSApp delegate intact for any other open or future windows.
static void detach_appkit(MacShell *s) {
    if (s->display_link) {
        if (@available(macOS 14.0, *)) {
            CADisplayLink *dl = (CADisplayLink *)s->display_link;
            dl.paused = YES;
            [dl invalidate];
        }
    }
    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) ui_mac_a11y_detach(s->a11y);
    pthread_mutex_unlock(&s->a11y_mu);
    if (s->delegate) s->delegate.shellHandle = 0uLL;
    if ([s->metal_view isKindOfClass:[UiMetalView class]]) ((UiMetalView *)s->metal_view).shellHandle = 0uLL;
    if ([s->overlay_metal_view isKindOfClass:[UiOverlayMetalView class]]) ((UiOverlayMetalView *)s->overlay_metal_view).shellHandle = 0uLL;
    if (s->window) {
        if (s->tabbed || g_close_menu_tabbed || g_close_menu_desired) sync_close_menu_for_key_window(s->window);
        s->window.delegate = nil;
        [s->window orderOut:nil];
        [s->window close];
    }
    s->display_link = nil;
    s->delegate = nil;
    s->window = nil;
    s->overlay_metal_view = nil;
    s->left_drag_sibling = nil;
    s->pointer_on_sibling = false;
    s->metal_view = nil;
    s->vibrancy = nil;
    s->content_bg = nil;
    s->glass_view = nil;
    s->frost_view = nil;
}

// Installs standard macOS App, Edit, View, and Window menus. Edit items target the first responder
// (target = nil) so embedded native subviews (e.g. WKWebView, NSTextView) and auxiliary NSWindows
// receive standard Cmd+Z/X/C/V/A shortcuts through [NSApp sendEvent:].
static void build_native_menus(UiAppDelegate *del, NSString *title) {
    NSMenu *menubar = [[NSMenu alloc] init];
    [NSApp setMainMenu:menubar];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:title];
    [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:title] action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:title] action:@selector(cmdQuit:) keyEquivalent:@"q"].target = del;
    [appItem setSubmenu:appMenu];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [menubar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editItem setSubmenu:editMenu];
    g_edit_menu = editMenu;

    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    [menubar addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *full = [viewMenu addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    full.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [viewItem setSubmenu:viewMenu];

    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [menubar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    g_close_menu_item = [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    g_close_menu_tabbed = false;
    g_close_menu_desired = false;
    [winItem setSubmenu:winMenu];
    [NSApp setWindowsMenu:winMenu];
}

// Keeps Window -> Close in sync with the key window's `tabbed` flag: when true, moves it to
// Close Window (Cmd+Shift+W) so Cmd+W reaches the app as EV_KEY to close a tab. Only writes on
// transitions so apps without `tabbed` windows that customize the menu item keep their binding.
// Loops under `g_close_menu_syncing` so synchronous NSMenuDidChangeItemNotification observers
// that re-enter `sync_close_menu_item` converge on the latest requested state.
static void sync_close_menu_item(bool tabbed) {
    if (!g_close_menu_item) return;
    g_close_menu_desired = tabbed;
    if (g_close_menu_syncing || g_close_menu_tabbed == g_close_menu_desired) return;
    g_close_menu_syncing = true;
    while (g_close_menu_tabbed != g_close_menu_desired) {
        bool want = g_close_menu_desired;
        g_close_menu_tabbed = want;
        g_close_menu_item.title = want ? @"Close Window" : @"Close";
        // Uppercase @"W" with Command|Shift matches both CGEvent-backed and synthetic
        // [NSEvent keyEventWithType:] events; lowercase @"w" + Command|Shift inverts synthetic matching.
        g_close_menu_item.keyEquivalent = want ? @"W" : @"w";
        g_close_menu_item.keyEquivalentModifierMask = want
            ? (NSEventModifierFlagCommand | NSEventModifierFlagShift)
            : NSEventModifierFlagCommand;
    }
    g_close_menu_syncing = false;
}

static void sync_close_menu_for_key_window(NSWindow *ignoring) {
    NSWindow *kw = [NSApp keyWindow];
    if (!kw || kw == ignoring) {
        sync_close_menu_item(false);
        return;
    }
    bool tabbed = false;
    {
        uint64_t kh = 0uLL;
        MacShell *ks __attribute__((cleanup(shell_borrow_cleanup))) = borrow_shell_for_nswindow(kw, &kh);
        tabbed = (ks != NULL && ks->tabbed);
    }
    sync_close_menu_item(tabbed);
}

static bool event_is_close_key(NSEvent *e) {
    NSString *ign = e.charactersIgnoringModifiers;
    if (ign.length > 0) {
        unichar c = [ign characterAtIndex:0];
        if (c == 'w' || c == 'W') return true;
    }
    NSString *base = [e charactersByApplyingModifiers:0];
    if (base.length > 0) {
        unichar c = [base characterAtIndex:0];
        if (c == 'w' || c == 'W') return true;
    }
    return e.keyCode == 13; // kVK_ANSI_W: covers non-Latin layouts where AppKit falls back to ANSI keyCode.
}

// Dispatches a Cmd key equivalent through the main menu bar, skipping the Edit submenu when a
// Blood view (or an active Blood overlay) owns the key so Cmd+Z/X/C/V/A stay routed to Blood
// fields rather than being swallowed by AppKit or an obscured hosted sibling view. When
// `skip_close_key` is true (a Cmd chord addressed to a non-key tabbed window), skips the Window
// submenu on W/keyCode 13 without mutating `g_close_menu_item` or closing the key window.
static bool menu_bar_perform_key(NSEvent *e, bool skip_close_key) {
    NSMenu *bar = [NSApp mainMenu];
    if (!bar || !e || e.type != NSEventTypeKeyDown) return false;
    NSMenu *skip_menu = (skip_close_key && g_close_menu_item && event_is_close_key(e))
        ? g_close_menu_item.menu : nil;
    for (NSMenuItem *top in bar.itemArray) {
        NSMenu *sub = top.submenu;
        if (!sub || sub == g_edit_menu || sub == skip_menu) continue;
        if ([sub performKeyEquivalent:e]) return true;
    }
    return false;
}

static void ensure_app_initialized(NSString *title) {
    if (g_app_inited) return;
    [NSApplication sharedApplication];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    g_app_delegate = [[UiAppDelegate alloc] init];
    [NSApp setDelegate:g_app_delegate];
    build_native_menus(g_app_delegate, title);
    [NSApp finishLaunching];
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t self_pid = getpid();
    if (front && front.processIdentifier > 0 && front.processIdentifier != self_pid &&
        ![front.bundleIdentifier isEqualToString:@"com.apple.loginwindow"]) {
        g_launch_prev_pid = (int32_t)front.processIdentifier;
    }
    g_app_inited = true;
}

static NSWindowLevel ns_window_level(uint64_t level) {
    switch (level) {
        case UI_WINDOW_LEVEL_FLOATING:     return NSFloatingWindowLevel;
        case UI_WINDOW_LEVEL_STATUS:       return NSStatusWindowLevel;
        case UI_WINDOW_LEVEL_POPUP:        return NSPopUpMenuWindowLevel;
        case UI_WINDOW_LEVEL_SCREEN_SAVER: return NSScreenSaverWindowLevel;
        default:                           return NSNormalWindowLevel;
    }
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static void print_percentiles(const char *label, uint64_t *arr, uint32_t n) {
    if (n == 0) { printf("%s: 0 samples\n", label); return; }
    qsort(arr, n, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = arr[(n * 50) / 100];
    uint64_t p99 = arr[(n * 99) / 100];
    uint64_t mn  = arr[0];
    uint64_t mx  = arr[n - 1];
    printf("%s: n=%u min=%llu us p50=%llu us p99=%llu us max=%llu us\n", label, n, mn, p50, p99, mx);
}

uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t title_len, uint64_t kind) {
    MacShell *s = calloc(1, sizeof(MacShell));
    if (!s) return 0;
    if (pthread_mutex_init(&s->mu, NULL) != 0) { free(s); return 0; }
    if (pthread_mutex_init(&s->a11y_mu, NULL) != 0) { pthread_mutex_destroy(&s->mu); free(s); return 0; }
    if (pthread_cond_init(&s->cv, NULL) != 0) { pthread_mutex_destroy(&s->a11y_mu); pthread_mutex_destroy(&s->mu); free(s); return 0; }
    ui_shell_core_init(&s->core, false);
    bool start_hidden = (kind & UI_WINDOW_START_HIDDEN) != 0;
    bool headless_daemon = (kind & UI_WINDOW_HEADLESS_DAEMON) != 0;
    bool unified_toolbar = (kind & UI_WINDOW_UNIFIED_TOOLBAR) != 0;
    bool start_light = (kind & UI_WINDOW_LIGHT) != 0;
    s->theme_light = start_light;
    uint64_t base_kind = kind & UI_WINDOW_KIND_MASK;
    s->w_pt = w > 16384uLL ? 16384u : (uint32_t)w;
    s->h_pt = h > 16384uLL ? 16384u : (uint32_t)h;
    s->ev_w_16 = (int32_t)(s->w_pt * 16u);
    s->ev_h_16 = (int32_t)(s->h_pt * 16u);
    s->scale = (kind & UI_WINDOW_SCALE_1X) != 0 ? 1.0f : 2.0f;
    s->ui_scale = 1.0f;
    s->script_len = 240;
    atomic_init(&s->hotkey_sig, (uint32_t)mac_next_hotkey_signature());
    s->is_overlay = base_kind == UI_WINDOW_OVERLAY_HUD;
    s->is_panel = base_kind == UI_WINDOW_FLOATING_PANEL || s->is_overlay;
    s->no_key = (kind & UI_WINDOW_NO_KEY) != 0 || s->is_overlay;
    s->ignores_mouse = (kind & UI_WINDOW_IGNORES_MOUSE) != 0;
    s->activating = (kind & UI_WINDOW_ACTIVATING) != 0 && !s->no_key;
    s->dock_icon_visible = true;
    if (headless_daemon) {
        s->headless = true;
        s->custom_headless = true;
        s->headless_daemon = true;
    }

    // Inspect process CLI flags via _NSGetArgc/_NSGetArgv (supports --headless-render on headless macOS without waking displays).
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--headless-render") == 0 && i + 1 < argc) {
            s->headless = true;
            s->png_path = argv[++i];
        } else if (strcmp(argv[i], "--headless-daemon") == 0) {
            s->headless = true;
            s->custom_headless = true;
            s->headless_daemon = true;
        } else if (strcmp(argv[i], "--frames") == 0 && i + 1 < argc) {
            int n = atoi(argv[++i]);
            s->script_len = n < 16 ? 16 : (n > 100000 ? 100000 : n);
            s->max_frames = n < 1 ? 1 : (n > 100000 ? 100000 : n);
        }
    }
    s->tabbed = base_kind == UI_WINDOW_STANDARD && (kind & UI_WINDOW_TABBED) != 0 && !s->headless;
    if (s->headless_daemon) {
        s->max_frames = 0;
    } else if (s->headless && !s->custom_headless) {
        const char *script_env = getenv("BLOOD_UI_HEADLESS_SCRIPT");
        if (script_env && strcmp(script_env, "1") == 0) {
            s->max_frames = 0;
        } else {
            s->custom_headless = true;
        }
    }

    uint64_t handle = alloc_shell_slot(s);
    if (handle == 0) {
        pthread_cond_destroy(&s->cv);
        pthread_mutex_destroy(&s->a11y_mu);
        pthread_mutex_destroy(&s->mu);
        free(s);
        return 0;
    }

    if (s->headless) {
        @autoreleasepool {
            ui_shell_core_set_visible(&s->core, !start_hidden);
            s->metal = ui_gpu_create(&(UiSurface){ .kind = UI_SURFACE_HEADLESS }, s->w_pt, s->h_pt, s->scale);
            if (!s->metal) {
                (void)ui_host_table_release(&g_shells, handle, wake_shell_for_close);
                pthread_cond_destroy(&s->cv);
                pthread_mutex_destroy(&s->a11y_mu);
                pthread_mutex_destroy(&s->mu);
                free(s);
                return 0;
            }
            s->a11y = ui_mac_a11y_create(NULL, on_a11y_action, s);
            return handle;
        }
    }

    @autoreleasepool {
        NSString *tstr = title && title_len > 0
            ? [[NSString alloc] initWithBytes:title length:(NSUInteger)title_len encoding:NSUTF8StringEncoding]
            : nil;
        // A title that is not UTF-8 still names the window: the process's own name stands in.
        if (!tstr || tstr.length == 0) tstr = [[NSProcessInfo processInfo] processName];
        ensure_app_initialized(tstr);
        s->launch_prev_pid = g_launch_prev_pid;

        UiWinDelegate *del = [[UiWinDelegate alloc] init];
        del.shellHandle = handle;
        s->delegate = del;

        NSRect rect = NSMakeRect(0, 0, (CGFloat)s->w_pt, (CGFloat)s->h_pt);
        NSWindow *win;
        if (s->is_panel) {
            // Floats above other apps on every Space (full-screen ones too), stays put while
            // another app is active, and takes key without activating unless UI_WINDOW_ACTIVATING
            // or UI_WINDOW_NO_KEY / OverlayHud is set.
            NSWindowStyleMask mask = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel |
                                     NSWindowStyleMaskFullSizeContentView;
            if (s->activating) mask &= ~NSWindowStyleMaskNonactivatingPanel;
            UiPanel *panel = [[UiPanel alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
            panel.floatingPanel = YES;
            panel.allowsKey = !s->no_key;
            panel.level = NSFloatingWindowLevel;
            panel.hidesOnDeactivate = NO;
            panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                       NSWindowCollectionBehaviorFullScreenAuxiliary |
                                       NSWindowCollectionBehaviorStationary;
            if (s->is_overlay) {
                panel.level = NSStatusWindowLevel;
                panel.collectionBehavior |= NSWindowCollectionBehaviorIgnoresCycle;
                panel.canHide = NO;
                panel.hasShadow = NO;
                panel.animationBehavior = NSWindowAnimationBehaviorNone;
            }
            win = panel;
        } else {
            NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                     NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                     NSWindowStyleMaskFullSizeContentView;
            win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
            win.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
            win.titlebarAppearsTransparent = YES;
            win.titleVisibility = NSWindowTitleHidden;
            if (unified_toolbar) {
                NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"blood.unified"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                toolbar.showsBaselineSeparator = NO;
#pragma clang diagnostic pop
                toolbar.displayMode = NSToolbarDisplayModeIconOnly;
                if (@available(macOS 11.0, *)) {
                    win.toolbarStyle = NSWindowToolbarStyleUnified;
                }
                win.toolbar = toolbar;
                [win setContentSize:rect.size];
            }
        }
        // Enable mouse-moved hover events for both standard windows and floating panels.
        win.acceptsMouseMovedEvents = YES;
        // ARC owns the window through s->window; a close that also released it would free it twice.
        win.releasedWhenClosed = NO;
        win.title = tstr;
        if (s->is_panel) {
            // Borderless floating panels and overlay HUDs stay clear so rounded pills clip cleanly.
            win.opaque = NO;
            win.backgroundColor = [NSColor clearColor];
        } else {
            // Standard titled windows keep default opaque window backing so NSThemeFrame preserves
            // its native frame rim and shadow; behind-window vibrancy still punches through.
            win.opaque = YES;
            win.backgroundColor = [NSColor windowBackgroundColor];
        }
        win.appearance = [NSAppearance appearanceNamed:start_light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
        win.ignoresMouseEvents = s->ignores_mouse ? YES : NO;
        win.delegate = del;
        [win center];

        NSView *root = [[NSView alloc] initWithFrame:rect];
        root.wantsLayer = YES;
        win.contentView = root;

        // Real NSVisualEffectView behind the leading sidebar_w points the host presents with
        // (hidden until a present asks for one).
        NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 0.0, (CGFloat)s->h_pt)];
        vev.hidden = YES;
        vev.material = NSVisualEffectMaterialSidebar;
        vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        vev.state = NSVisualEffectStateFollowsWindowActiveState;
        vev.appearance = [NSAppearance appearanceNamed:start_light ? NSAppearanceNameVibrantLight : NSAppearanceNameVibrantDark];
        vev.autoresizingMask = NSViewHeightSizable;
        [root addSubview:vev];

        // Strictly opaque backing behind non-overlay content panes, so the desktop cannot bleed
        // through; OverlayHud windows stay transparent so rounded Metal pills clip cleanly.
        NSView *cbg = nil;
        if (!s->is_overlay) {
            cbg = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, (CGFloat)s->w_pt, (CGFloat)s->h_pt)];
            cbg.wantsLayer = YES;
            cbg.layer.opaque = YES;
            set_content_bg_color(cbg, start_light);
            cbg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [root addSubview:cbg];
        }

        // Transparent CAMetalLayer view above the sidebar vibrancy + opaque content backing.
        // Set layerContentsPlacement before wantsLayer so AppKit initializes CAMetalLayer's
        // contentsGravity to top-left instead of kCAGravityResize (preventing frame stretch).
        UiMetalView *mv = [[UiMetalView alloc] initWithFrame:rect];
        mv.shellHandle = handle;
        mv.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
        mv.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        mv.wantsLayer = YES;
        mv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:mv];

        s->window = win;
        s->vibrancy = vev;
        s->content_bg = cbg;
        s->metal_view = mv;
        s->scale = (float)win.backingScaleFactor;
        if (s->scale < 1.0f) s->scale = 2.0f;
        s->metal = ui_gpu_create(&(UiSurface){ .kind = UI_SURFACE_LAYER, .layer = (__bridge void *)mv.layer }, s->w_pt, s->h_pt, s->scale);
        if (!s->metal) {
            // No GPU pipeline means no frame can ever be drawn: put the window back and answer
            // failure, rather than hand the host a shell whose every present returns 0.
            detach_appkit(s);
            (void)ui_host_table_release(&g_shells, handle, wake_shell_for_close);
            pthread_cond_destroy(&s->cv);
            pthread_mutex_destroy(&s->a11y_mu);
            pthread_mutex_destroy(&s->mu);
            free(s);
            return 0;
        }

        s->a11y = ui_mac_a11y_create((__bridge void *)mv, on_a11y_action, s);

        if (@available(macOS 14.0, *)) {
            if ([win respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
                CADisplayLink *dl = [win displayLinkWithTarget:del selector:@selector(onDisplayLink:)];
                if (dl) {
                    dl.paused = YES;
                    // 120 Hz on a ProMotion display: 80 as the floor keeps a slow frame from settling the
                    // whole window into 60, and 120 as the ceiling and the preferred rate.
                    if ([dl respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
                        dl.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, 120.0f, 120.0f);
                    }
                    [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                    s->display_link = dl;
                }
            }
        }
    }
    if (!start_hidden) blood_ui_set_visible(handle, 1);
    return handle;
}

uint64_t blood_ui_set_visible(uint64_t host, uint64_t visible) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    bool wake = false;
    if (visible) {
        pthread_mutex_lock(&s->mu);
        ui_shell_core_set_visible(&s->core, true);
        wake = inbox_flush_repaint_locked(s);
        pthread_mutex_unlock(&s->mu);
    } else {
        ui_shell_core_set_visible(&s->core, false);
    }
    if (wake && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        if (!visible) {
            shell_clear_pointer_latch(s);
            set_display_link_active(s, false);
            [s->window orderOut:nil];
        } else if (s->no_key) {
            [s->window orderFrontRegardless];
        } else if (s->is_panel && !s->activating) {
            [s->window orderFrontRegardless];
            [s->window makeKeyWindow];
        } else {
            [s->window makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
        }
        if (visible && !s->no_key && s->metal_view) [s->window makeFirstResponder:s->metal_view];
    }
    return 1;
}

uint64_t blood_ui_set_title(uint64_t host, const uint8_t *title, uint64_t title_len) {
    BORROW_SHELL(s, host);
    if (!s || (title_len > 0uLL && !title)) return 0;
    char buf[256];
    size_t tl = 0u;
    if (title && title_len > 0uLL) {
        size_t max_t = title_len < 255uLL ? (size_t)title_len : 255u;
        const uint8_t *nul = memchr(title, 0, max_t);
        if (nul) max_t = (size_t)(nul - title);
        tl = ui_utf8_clamp(title, max_t, max_t);
        if (tl > 0u) memcpy(buf, title, tl);
    }
    buf[tl] = '\0';
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        NSString *ns = [[NSString alloc] initWithBytes:buf length:tl encoding:NSUTF8StringEncoding];
        s->window.title = ns ? ns : @"";
    }
    return 1;
}

uint64_t blood_ui_set_theme(uint64_t host, uint64_t light) {
    BORROW_SHELL(s, host);
    if (!s || light > 1uLL) return 0;
    s->theme_light = (light != 0uLL);
    s->glass.appearance = s->theme_light ? GlassAppearance_Light : GlassAppearance_Dark;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        if (apply_appearance(s, s->theme_light)) [s->window invalidateShadow];
    }
    return 1;
}

uint64_t blood_ui_set_window_level(uint64_t host, uint64_t level) {
    BORROW_SHELL(s, host);
    if (!s || level > UI_WINDOW_LEVEL_SCREEN_SAVER) return 0;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        s->window.level = ns_window_level(level);
    }
    return 1;
}

static uint32_t translate_mods(NSEventModifierFlags flags) {
    uint32_t m = 0;
    if (flags & NSEventModifierFlagCommand) m |= 1u;
    if (flags & NSEventModifierFlagShift)   m |= 2u;
    if (flags & NSEventModifierFlagOption)  m |= 4u;
    if (flags & NSEventModifierFlagControl) m |= 8u;
    return m;
}

static uint32_t encode_scroll_phase(NSEventPhase phase) {
    if (phase == NSEventPhaseNone)      return UI_WHEEL_PHASE_NONE;
    if (phase & NSEventPhaseCancelled)  return UI_WHEEL_PHASE_CANCELLED;
    if (phase & NSEventPhaseEnded)      return UI_WHEEL_PHASE_ENDED;
    if (phase & NSEventPhaseBegan)      return UI_WHEEL_PHASE_BEGAN;
    if (phase & NSEventPhaseChanged)    return UI_WHEEL_PHASE_CHANGED;
    if (phase & NSEventPhaseStationary) return UI_WHEEL_PHASE_STATIONARY;
    if (phase & NSEventPhaseMayBegin)   return UI_WHEEL_PHASE_MAY_BEGIN;
    return UI_WHEEL_PHASE_NONE;
}

static uint32_t pack_wheel_mods(
    NSEventModifierFlags flags,
    NSEventPhase phase,
    NSEventPhase momentum_phase,
    bool precise
) {
    uint32_t p = encode_scroll_phase(phase);
    uint32_t m = encode_scroll_phase(momentum_phase);
    return translate_mods(flags)
        | (p << UI_WHEEL_PHASE_SHIFT)
        | (m << UI_WHEEL_MOMENTUM_SHIFT)
        | (precise ? UI_WHEEL_PRECISE : 0u);
}

// The HostEvent key code of a named key (pkg/ui/shell_core.blood's mac_key reads the same table):
// Tab 9, Enter 13, Escape 27, Backspace 127, Space 32, arrows 0xF700..0xF703, function keys F1..F12
// 0xF704..0xF70F, and navigation/edit keys 0xF728..0xF72D; 0 for any other key (arrives as text).
static int32_t named_key_code(unsigned short kc) {
    switch (kc) {
        case 48: return 9;
        case 36: case 76: return 13;
        case 53: return 27;
        case 51: return 127;
        case 49: return 32;
        case 126: return 0xF700;
        case 125: return 0xF701;
        case 123: return 0xF702;
        case 124: return 0xF703;
        case kVK_F1:  return UI_KEY_F1;
        case kVK_F2:  return UI_KEY_F2;
        case kVK_F3:  return UI_KEY_F3;
        case kVK_F4:  return UI_KEY_F4;
        case kVK_F5:  return UI_KEY_F5;
        case kVK_F6:  return UI_KEY_F6;
        case kVK_F7:  return UI_KEY_F7;
        case kVK_F8:  return UI_KEY_F8;
        case kVK_F9:  return UI_KEY_F9;
        case kVK_F10: return UI_KEY_F10;
        case kVK_F11: return UI_KEY_F11;
        case kVK_F12: return UI_KEY_F12;
        case 117: return 0xF728;
        case 115: return 0xF729;
        case 119: return 0xF72B;
        case 116: return 0xF72C;
        case 121: return 0xF72D;
        default: return 0;
    }
}

// The first Unicode scalar of `str`, joining a UTF-16 surrogate pair; 0 for none.
static uint32_t first_scalar(NSString *str) {
    if (!str || str.length == 0) return 0;
    unichar hi = [str characterAtIndex:0];
    if (hi >= 0xD800 && hi <= 0xDBFF && str.length > 1) {
        unichar lo = [str characterAtIndex:1];
        if (lo >= 0xDC00 && lo <= 0xDFFF) return 0x10000u + (((uint32_t)hi - 0xD800u) << 10) + ((uint32_t)lo - 0xDC00u);
    }
    if (hi >= 0xD800 && hi <= 0xDFFF) return 0;
    return hi;
}

// Opt-in headless smoke script (enabled only when BLOOD_UI_HEADLESS_SCRIPT=1 without
// --headless-daemon / UI_WINDOW_HEADLESS_DAEMON): a move to the centre, Tab, Space, Right, Down,
// a typed 'a' and Ctrl+Cmd+F, then 120 Hz ticks until script_len events have run, and a quit.
static uint64_t headless_next_event(MacShell *s, HostEvent *ev_buf) {
    HostEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.t_ns = 1000000000uLL + (uint64_t)s->script_step * 8333333uLL;
    int step = s->script_step++;
    switch (step) {
        case 0: ev.kind = 3u; ev.a = (int32_t)(s->w_pt * 8u); ev.b = (int32_t)(s->h_pt * 8u); break;
        case 1: ev.kind = 7u; ev.a = 9; break;
        case 2: ev.kind = 7u; ev.a = 32; break;
        case 3: ev.kind = 7u; ev.a = 0xF703; break;
        case 4: ev.kind = 7u; ev.a = 0xF701; break;
        case 5: ev.kind = 8u; ev.b = 'a'; break;
        case 6: ev.kind = 7u; ev.mods = 1u | 8u; ev.a = 'f'; break;
        case 7: ev.kind = 1u;
            // The first registered hotkey fires once, as Carbon would deliver it.
            for (int i = 0; i < MAX_HOTKEYS; i++) {
                if (s->hotkeys[i].used) { ev.kind = UI_EV_HOTKEY; ev.a = (int32_t)s->hotkeys[i].id; break; }
            }
            break;
        default: ev.kind = step < s->script_len ? 1u : 10u; break;
    }
    ev_buf[0] = ev;
    return 1;
}

uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    HostEvent ev = { .kind = (uint32_t)kind, .mods = (uint32_t)mods, .a = (int32_t)a, .b = (int32_t)b, .t_ns = shell_now_ns(s) };
    pthread_mutex_lock(&s->mu);
    s->custom_headless = true;
    s->max_frames = 0;
    bool ok = inbox_push_locked(s, ev);
    pthread_mutex_unlock(&s->mu);
    if (ok && !s->headless) post_wakeup_event();
    return ok ? 1u : 0u;
}

static void flush_fd_overflow(uint64_t host, MacShell *s);

static uint64_t poll_headless_shell(
    uint64_t host, MacShell *s, uint64_t wait_ms,
    HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    pthread_mutex_lock(&s->mu);
    if (!s->custom_headless) {
        s->wake_pending = false;
        pthread_mutex_unlock(&s->mu);
        uint64_t n = headless_next_event(s, ev_buf);
        end_shell_borrow(s);
        return n;
    }
    if (s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        flush_fd_overflow(host, s);
        pthread_mutex_lock(&s->mu);
    }
    bool waited = false;
    if (!ui_shell_core_is_closing(&s->core) && s->inbox_head == s->inbox_tail && !s->fd_overflow && !s->quit_pending) {
        if (s->max_frames > 0) {
            bool done = s->script_step >= s->max_frames;
            if (!done) s->script_step++;
            uint64_t quit_ts = done ? shell_now_ns(s) : 0uLL;
            s->wake_pending = false;
            pthread_mutex_unlock(&s->mu);
            end_shell_borrow(s);
            if (!done) return 0u;
            ev_buf[0] = (HostEvent){ .kind = 10u, .t_ns = quit_ts };
            return 1u;
        }
        if (wait_ms > 0 && !s->wake_pending) {
            uint64_t cap_ms = wait_ms > 2000u ? 2000u : wait_ms;
            struct timespec rel = { .tv_sec = (time_t)(cap_ms / 1000u), .tv_nsec = (long)((cap_ms % 1000u) * 1000000u) };
            (void)pthread_cond_timedwait_relative_np(&s->cv, &s->mu, &rel);
            waited = true;
        }
    }
    if (waited && s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        flush_fd_overflow(host, s);
        pthread_mutex_lock(&s->mu);
    }
    s->wake_pending = false;
    if (!on_live) {
        uint64_t written = inbox_drain_locked(s, ev_buf, ev_cap);
        bool more_fd = s->fd_overflow && written > 0u;
        pthread_mutex_unlock(&s->mu);
        if (more_fd) flush_fd_overflow(host, s);
        end_shell_borrow(s);
        return written;
    }
    (void)inbox_flush_quit_locked(s);
    bool had_quit = s->quit_pending;
    uint32_t remaining = (s->inbox_tail + INBOX_CAP - s->inbox_head) % INBOX_CAP;
    pthread_mutex_unlock(&s->mu);
    end_shell_borrow(s);

    uint64_t written = 0;
    while (remaining > 0u) {
        HostEvent ev = { 0 };
        uint32_t consumed = 0u;
        bool flushed_quit = false;
        {
            BORROW_SHELL(cur, host);
            if (!cur) break;
            pthread_mutex_lock(&cur->mu);
            consumed = inbox_pop_paired_locked(cur, written, ev_cap, remaining, true, &ev);
            if (consumed > 0u) flushed_quit = inbox_flush_quit_locked(cur);
            pthread_mutex_unlock(&cur->mu);
            if (consumed > 0u && ev.kind == 2u) {
                float rw = (float)ev.a / 16.0f;
                float rh = (float)ev.b / 16.0f;
                if (rw < 10.0f) rw = 10.0f;
                if (rh < 10.0f) rh = 10.0f;
                if (cur->min_w_pt > rw) rw = cur->min_w_pt;
                if (cur->min_h_pt > rh) rh = cur->min_h_pt;
                if (rw > 16384.0f) rw = 16384.0f;
                if (rh > 16384.0f) rh = 16384.0f;
                cur->w_pt = (uint32_t)lroundf(rw);
                cur->h_pt = (uint32_t)lroundf(rh);
                float ui_sc = cur->ui_scale > 0.0f ? cur->ui_scale : 1.0f;
                if (cur->metal) ui_gpu_resize(cur->metal, cur->w_pt, cur->h_pt, cur->scale * ui_sc);
                ev.a = (int32_t)lroundf(rw * 16.0f);
                ev.b = (int32_t)lroundf(rh * 16.0f);
            }
        }
        if (consumed == 0u) break;
        remaining -= consumed;
        if (flushed_quit && had_quit) { remaining++; had_quit = false; }
        if (ev.kind == 2u) {
            LivePollScope prev = tl_live_poll;
            bool entered_live = mac_live_enter(host);
            tl_live_poll = (LivePollScope){ .fn = on_live, .ctx = ctx, .active = true, .in_appkit_send = false, .in_callback = true };
            uint64_t handled = on_live(host, &ev, ctx);
            tl_live_poll = prev;
            if (entered_live) mac_live_leave(host);
            if (handled != 0u) continue;
            if (written >= ev_cap) {
                BORROW_SHELL(cur, host);
                if (cur) inbox_push(cur, ev);
                break;
            }
        }
        ev_buf[written++] = ev;
    }
    {
        BORROW_SHELL(cur, host);
        if (cur) {
            pthread_mutex_lock(&cur->mu);
            written = ui_inbox_finish_drain_quit(&cur->quit_pending, &cur->quit_pending_mods, &cur->quit_pending_ns, cur->inbox_head, cur->inbox_tail, ev_buf, written, ev_cap);
            if (cur->quit_pending) (void)inbox_flush_quit_locked(cur);
            bool more_fd = cur->fd_overflow;
            pthread_mutex_unlock(&cur->mu);
            if (more_fd) flush_fd_overflow(host, cur);
        }
    }
    return written;
}

static bool shell_has_sibling_above_metal(const MacShell *s) {
    if (!s || s->headless || !s->window || !s->metal_view) return false;
    NSArray<NSView *> *subs = s->window.contentView.subviews;
    NSUInteger metal_ix = [subs indexOfObjectIdenticalTo:s->metal_view];
    if (metal_ix == NSNotFound) return false;
    for (NSUInteger i = metal_ix + 1; i < subs.count; i++) {
        NSView *sub = subs[i];
        if (sub == s->overlay_metal_view || sub.isHidden) continue;
        return true;
    }
    return false;
}

static NSView *hosted_sibling_root(const MacShell *s, NSView *v) {
    if (!s || !v || s->headless || !s->window || !s->metal_view) return nil;
    NSArray<NSView *> *subs = s->window.contentView.subviews;
    NSUInteger metal_ix = [subs indexOfObjectIdenticalTo:s->metal_view];
    if (metal_ix == NSNotFound) return nil;
    for (NSUInteger i = metal_ix + 1; i < subs.count; i++) {
        NSView *sub = subs[i];
        if (sub == s->overlay_metal_view || sub.isHidden) continue;
        if (v == sub || [v isDescendantOf:sub]) return sub;
    }
    return nil;
}

static bool hosted_sibling_for_view(const MacShell *s, NSView *v) {
    return hosted_sibling_root(s, v) != nil;
}

static bool shell_key_goes_to_sibling(MacShell *s, bool has_sibling, bool overlay_active) {
    if (!has_sibling || !s || !s->window || ![s->window.firstResponder isKindOfClass:[NSView class]]) return false;
    NSView *fr_sib = hosted_sibling_root(s, (NSView *)s->window.firstResponder);
    return fr_sib != nil && !shell_overlay_blocks_view(s, overlay_active, fr_sib);
}

// Hit-tests window-coordinate `win_pt` starting from the theme frame (so window chrome such as
// traffic lights stays outside overlay_metal_view) while passing coordinates in `root`'s superview.
static NSView *shell_hit_view(const MacShell *s, NSPoint win_pt) {
    if (!s || !s->window) return nil;
    NSView *cv = s->window.contentView;
    if (!cv) return nil;
    NSView *root = cv.superview ? cv.superview : cv;
    NSPoint local_pt = root.superview ? [root.superview convertPoint:win_pt fromView:nil] : win_pt;
    return [root hitTest:local_pt];
}

static uint64_t blood_ui_poll_impl(
    uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    if (!ev_buf || ev_cap == 0 || tl_live_poll.in_callback) return 0u;
    MacShell *s = borrow_shell(host);
    if (!s) return 0u;
    if (s->headless) {
        return poll_headless_shell(host, s, wait_ms, ev_buf, ev_cap, on_live, ctx);
    }

    flush_fd_overflow(host, s);
    pthread_mutex_lock(&s->mu);
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    bool wake_pending = s->wake_pending || s->fd_overflow || s->quit_pending;
    s->wake_pending = false;
    pthread_mutex_unlock(&s->mu);
    // Check all live shell inboxes before blocking on NSApp; wait_ms == 0 is strictly non-blocking.
    bool has_pending = any_live_inbox_pending();
    if (wake_pending) has_pending = true;
    // Release the slot borrow before pumping NSApp so modal callbacks can present or close
    // any shell cleanly without deferring teardown on UiHostTable's in-flight drain.
    end_shell_borrow(s);
    s = NULL;

    LivePollScope prev_scope = tl_live_poll;
    tl_live_poll = (LivePollScope){
        .fn = on_live,
        .ctx = ctx,
        .active = (on_live != NULL),
        .in_appkit_send = false,
        .in_callback = false,
    };

    @autoreleasepool {
        NSDate *until = (has_pending || wait_ms == 0uLL)
            ? [NSDate distantPast]
            : [NSDate dateWithTimeIntervalSinceNow:(double)wait_ms / 1000.0];

        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        while (e) {
            NSEventType t = e.type;
            if (t != NSEventTypeApplicationDefined) {
                uint64_t dst_handle = 0uLL;
                MacShell *dst __attribute__((cleanup(shell_borrow_cleanup))) =
                    borrow_shell_for_nswindow(e.window, &dst_handle);
                if (!dst && e.window == nil && t == NSEventTypeFlagsChanged) {
                    dst = borrow_shell_for_nswindow([NSApp keyWindow], &dst_handle);
                }
                if (!dst) {
                    tl_live_poll.in_appkit_send = true;
                    [NSApp sendEvent:e];
                    tl_live_poll.in_appkit_send = false;
                } else {
                    uint64_t ts = shell_now_ns(dst);
                    double inv_ui = (dst->ui_scale > 0.0f) ? (1.0 / (double)dst->ui_scale) : 1.0;
                    bool has_sibling = shell_has_sibling_above_metal(dst);
                    bool overlay_active = dst->overlay_metal_view && !dst->overlay_metal_view.isHidden;
                    if (t == NSEventTypeMouseMoved || t == NSEventTypeLeftMouseDragged) {
                        if (t == NSEventTypeMouseMoved) {
                            dst->left_drag_owner = 0u;
                            dst->left_drag_sibling = nil;
                        }
                        bool send_to_sibling = false;
                        bool hit_checked = false;
                        NSView *hit_v = nil;
                        if (t == NSEventTypeLeftMouseDragged && dst->left_drag_owner != 0u) {
                            // Route drags by the owner latched at LeftMouseDown so drags crossing the
                            // Blood / hosted-NSView boundary never stall or get hijacked mid-gesture.
                            NSView *drag_sib = (dst->left_drag_owner == 2u && has_sibling)
                                ? hosted_sibling_root(dst, dst->left_drag_sibling) : nil;
                            if (dst->left_drag_owner == 2u && drag_sib == nil) dst->left_drag_sibling = nil;
                            send_to_sibling = (drag_sib != nil)
                                && !shell_overlay_blocks_view(dst, overlay_active, drag_sib);
                        } else if (overlay_active || has_sibling) {
                            hit_v = shell_hit_view(dst, e.locationInWindow);
                            hit_checked = true;
                            send_to_sibling = has_sibling && hosted_sibling_for_view(dst, hit_v);
                        }
                        if (send_to_sibling) {
                            if (t == NSEventTypeMouseMoved && !dst->pointer_on_sibling) {
                                dst->pointer_on_sibling = true;
                                inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                            }
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            bool sibling_drag = (t == NSEventTypeLeftMouseDragged && dst->left_drag_owner == 2u);
                            if (!hit_checked && overlay_active) hit_v = shell_hit_view(dst, e.locationInWindow);
                            bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                            if (dst->metal_view && !sibling_drag) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 3u, .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            // Forward standard-window motion to AppKit (matching LeftMouseDown/Up and
                            // RightMouse*) so native resize-edge tracking, titlebar hover, and cursor
                            // rects stay live without leaking through an active overlay.
                            if (!dst->is_panel && !over_overlay && !sibling_drag) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            }
                        }
                    } else if (t == NSEventTypeLeftMouseDown) {
                        NSView *hit_v = (overlay_active || has_sibling) ? shell_hit_view(dst, e.locationInWindow) : nil;
                        bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                        if (over_overlay) {
                            dst->left_drag_owner = 1u;
                            dst->left_drag_sibling = nil;
                            dst->pointer_on_sibling = false;
                            // Route clicks on an active Blood overlay straight to Blood without
                            // forwarding to AppKit so they never leak through to occluded sibling NSViews.
                            if (dst->metal_view) {
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 4u, .mods = translate_mods(e.modifierFlags), .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            NSWindow *win = dst->window;
                            NSView *mv = dst->metal_view;
                            bool need_key = !dst->is_panel && win && !win.isKeyWindow;
                            bool need_resign = win && mv && win.firstResponder != mv
                                && [win.firstResponder isKindOfClass:[NSView class]]
                                && hosted_sibling_for_view(dst, (NSView *)win.firstResponder);
                            if (need_key || need_resign) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                if (need_key) [win makeKeyAndOrderFront:nil];
                                if (need_resign) [win makeFirstResponder:mv];
                                tl_live_poll.in_appkit_send = false;
                            }
                        } else {
                            NSView *sib_root = has_sibling ? hosted_sibling_root(dst, hit_v) : nil;
                            bool hit_sibling = sib_root != nil;
                            dst->left_drag_owner = hit_sibling ? 2u : 1u;
                            dst->left_drag_sibling = sib_root;
                            // Standard windows push EV_DOWN inside -[UiMetalView mouseDown:] so resize-edge
                            // drags and traffic-light clicks (which AppKit tracks modally without calling
                            // mouseDown:) never leave an unmatched phantom EV_DOWN in the inbox.
                            if (dst->is_panel && !hit_sibling && dst->metal_view) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 4u, .mods = translate_mods(e.modifierFlags), .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        }
                    } else if (t == NSEventTypeLeftMouseUp) {
                        uint8_t drag_owner = dst->left_drag_owner;
                        dst->left_drag_owner = 0u;
                        dst->left_drag_sibling = nil;
                        bool over_overlay = overlay_active && shell_hit_view(dst, e.locationInWindow) == dst->overlay_metal_view;
                        if (drag_owner == 2u) {
                            // Always finish a hosted-sibling drag in AppKit so the sibling never stays stuck pressed.
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            // A release carries the point it happened at, so the host can tell a click from a
                            // drag that ended somewhere else.
                            if (dst->metal_view) {
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 5u, .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                                if (!NSPointInRect(pt, dst->metal_view.bounds)) {
                                    inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                                } else {
                                    dst->pointer_on_sibling = false;
                                }
                            }
                            if (!over_overlay) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            }
                        }
                    } else if (t == NSEventTypeScrollWheel) {
                        if (has_sibling && hosted_sibling_for_view(dst, shell_hit_view(dst, e.locationInWindow))) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            // A wheel may be the first event over this window, or the first
                            // after a zoom. Route it at the event's actual logical position.
                            if (dst->metal_view) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 3u, .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            bool precise = e.hasPreciseScrollingDeltas;
                            // 640.0 (40 pt * 16) for discrete wheel steps (40 pt per notch at 1/16 pt fixed-point).
                            double unit = precise ? 16.0 : 640.0;
                            inbox_push(dst, (HostEvent){
                                .kind = 6u,
                                .mods = pack_wheel_mods(e.modifierFlags, e.phase, e.momentumPhase, precise),
                                .a = (int32_t)lround(e.scrollingDeltaX * unit),
                                .b = (int32_t)lround(e.scrollingDeltaY * unit),
                                .t_ns = ts,
                            });
                        }
                    } else if (t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp || t == NSEventTypeRightMouseDragged) {
                        bool over_overlay = overlay_active && shell_hit_view(dst, e.locationInWindow) == dst->overlay_metal_view;
                        if (!over_overlay) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        }
                    } else if (t == NSEventTypeKeyDown && shell_key_goes_to_sibling(dst, has_sibling, overlay_active)) {
                        bool pass_close = dst->tabbed;
                        bool is_key = (e.window == [NSApp keyWindow]);
                        bool suppress_nonkey_close = !is_key && pass_close
                            && (translate_mods(e.modifierFlags) & 1u) != 0 && event_is_close_key(e);
                        end_shell_borrow(dst);
                        dst = NULL;
                        if (is_key) sync_close_menu_item(pass_close);
                        if (!suppress_nonkey_close) {
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        }
                    } else if (t == NSEventTypeKeyDown) {
                        uint32_t mods = translate_mods(e.modifierFlags);
                        uint32_t key_mods = mods | (e.isARepeat ? UI_MOD_REPEAT : 0u);
                        int32_t named = named_key_code(e.keyCode);
                        int32_t hw_kc = (int32_t)e.keyCode;
                        // A Cmd chord the menu bar owns (Quit, Enter Full Screen, Minimize, Close) runs there
                        // and nowhere else; Edit chords stay with Blood fields when no hosted sibling owns focus.
                        // Release borrow before menu dispatch and re-borrow afterward in case the window closed.
                        bool by_menu = false;
                        if ((mods & 1u) != 0) {
                            bool pass_close = dst->tabbed;
                            bool is_key = (e.window == [NSApp keyWindow]);
                            end_shell_borrow(dst);
                            dst = NULL;
                            if (is_key) sync_close_menu_item(pass_close);
                            tl_live_poll.in_appkit_send = true;
                            by_menu = menu_bar_perform_key(e, !is_key && pass_close);
                            tl_live_poll.in_appkit_send = false;
                            if (!by_menu) dst = borrow_shell(dst_handle);
                        }
                        bool by_ime = false;
                        if (dst && !by_menu && (mods & (1u | 8u)) == 0 && dst->metal_view) {
                            pthread_mutex_lock(&dst->mu);
                            bool ime_on = dst->ime_cursor.active != 0u && (named == 0 || dst->ime_preedit_len > 0u);
                            // Default to true so candidate-panel navigation keys consumed silently by
                            // the IME without calling insertText:/setMarkedText:/doCommandBySelector:
                            // never leak through to the app; doCommandBySelector: clears it to false.
                            if (ime_on) {
                                dst->ime_handled_key = true;
                                dst->ime_in_key = true;
                                dst->ime_had_preedit = dst->ime_preedit_len > 0u;
                                dst->ime_key_repeat = (e.isARepeat == YES);
                            }
                            pthread_mutex_unlock(&dst->mu);
                            if (ime_on) {
                                NSView *mv = dst->metal_view;
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [mv interpretKeyEvents:@[e]];
                                tl_live_poll.in_appkit_send = false;
                                dst = borrow_shell(dst_handle);
                                if (dst) {
                                    pthread_mutex_lock(&dst->mu);
                                    by_ime = dst->ime_handled_key;
                                    dst->ime_in_key = false;
                                    dst->ime_had_preedit = false;
                                    dst->ime_key_repeat = false;
                                    pthread_mutex_unlock(&dst->mu);
                                }
                            }
                        }
                        if (!dst || by_menu || by_ime) {
                            // closed during dispatch, or handled by its menu item or NSTextInputClient IME
                        } else if (named != 0) {
                            inbox_push(dst, (HostEvent){ .kind = 7u, .mods = key_mods, .a = named, .b = hw_kc, .t_ns = ts });
                        } else if ((mods & (1u | 4u | 8u)) != 0) {
                            // Cmd, Option, or Ctrl chords name the unshifted base key, lowercase, so
                            // Cmd+Shift+] is ']' and Option+E is 'e' (active IME Option input ran above).
                            NSString *base = [e charactersByApplyingModifiers:0];
                            uint32_t ch = first_scalar(base.length ? base : e.charactersIgnoringModifiers);
                            if (ch >= 'A' && ch <= 'Z') ch += 32u;
                            if (ch >= 32u && ch < 0xF700u) inbox_push(dst, (HostEvent){ .kind = 7u, .mods = key_mods, .a = (int32_t)ch, .b = hw_kc, .t_ns = ts });
                        } else {
                            // Typed text: the character with Shift and Option applied; AppKit's private-use
                            // function keys (F1, Home, ...) are not text.
                            uint32_t ch = first_scalar(e.characters);
                            if (ch >= 32u && ch != 127u && (ch < 0xF700u || ch > 0xF8FFu)) {
                                inbox_push(dst, (HostEvent){ .kind = 8u, .mods = key_mods, .b = (int32_t)ch, .t_ns = ts });
                            }
                        }
                    } else if (t == NSEventTypeKeyUp) {
                        if (shell_key_goes_to_sibling(dst, has_sibling, overlay_active)) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            uint32_t mods = translate_mods(e.modifierFlags);
                            int32_t named = named_key_code(e.keyCode);
                            int32_t hw_kc = (int32_t)e.keyCode;
                            int32_t a = named;
                            if (a == 0) {
                                NSString *base = [e charactersByApplyingModifiers:0];
                                uint32_t ch = first_scalar(base.length ? base : e.charactersIgnoringModifiers);
                                if (ch >= 'A' && ch <= 'Z') ch += 32u;
                                if (ch >= 32u && ch != 127u && (ch < 0xF700u || ch > 0xF8FFu)) a = (int32_t)ch;
                            }
                            inbox_push(dst, (HostEvent){ .kind = UI_EV_KEY_UP, .mods = mods, .a = a, .b = hw_kc, .t_ns = ts });
                        }
                    } else if (t == NSEventTypeFlagsChanged) {
                        uint32_t mods = translate_mods(e.modifierFlags);
                        inbox_push(dst, (HostEvent){ .kind = UI_EV_MODS, .mods = mods, .a = 0, .b = 0, .t_ns = ts });
                    } else {
                        end_shell_borrow(dst);
                        dst = NULL;
                        tl_live_poll.in_appkit_send = true;
                        [NSApp sendEvent:e];
                        tl_live_poll.in_appkit_send = false;
                    }
                }
            }
            e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
        }
        [NSApp updateWindows];
    }

    tl_live_poll = prev_scope;

    BORROW_SHELL(s_out, host);
    if (!s_out) return 0u;
    flush_fd_overflow(host, s_out);
    pthread_mutex_lock(&s_out->mu);
    uint64_t written = inbox_drain_locked(s_out, ev_buf, ev_cap);
    bool more_fd = s_out->fd_overflow && written > 0u;
    pthread_mutex_unlock(&s_out->mu);
    if (more_fd) flush_fd_overflow(host, s_out);
    return written;
}

uint64_t blood_ui_poll(uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap) {
    return blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, NULL, 0u);
}

uint64_t blood_ui_poll_live(
    uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    if (!on_live) return blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, NULL, 0u);
    bool entered_live = mac_live_enter(host);
    uint64_t n = blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, on_live, ctx);
    if (entered_live) mac_live_leave(host);
    return n;
}

void blood_ui_wait(uint64_t wait_ms) {
    if (wait_ms == 0uLL || tl_live_poll.in_callback || any_scripted_headless() || any_live_inbox_pending() ||
        any_headless_inbox_pending()) {
        return;
    }
    uint64_t capped = wait_ms > 2000uLL ? 2000uLL : wait_ms;
    if ([NSThread isMainThread] && NSApp != nil && !tl_live_poll.in_appkit_send && !any_live_windowed_shell()) {
        @autoreleasepool {
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)capped / 1000.0];
            for (uint32_t i = 0u; i < 64u; i++) {
                NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                untilDate:(i == 0u ? until : [NSDate distantPast])
                                                   inMode:NSDefaultRunLoopMode
                                                  dequeue:YES];
                if (!e) break;
                if (e.type == NSEventTypeApplicationDefined) {
                    // Wakeup sentinel posted by post_wakeup_event(); do not forward as an app event.
                } else {
                    tl_live_poll.in_appkit_send = true;
                    [NSApp sendEvent:e];
                    tl_live_poll.in_appkit_send = false;
                }
                if (tl_live_poll.in_callback || any_live_windowed_shell() || any_live_inbox_pending() || any_scripted_headless() ||
                    any_headless_inbox_pending()) {
                    break;
                }
            }
        }
        return;
    }
    (void)poll(NULL, 0, (int)capped);
}

// Ensures overlay_metal_view is mounted above all sibling subviews iff want_ov is true.
// Tears down the view on dismiss so CoreAnimation releases the last presented front IOSurface
// without assigning CAMetalLayer.contents = nil (which detaches CAImageQueue) and reopen starts
// with a fresh layer even if the first frame drops or has no painted overlay primitives.
// Returns true when visibility transitioned so the caller commits synchronously without flicker.
static bool sync_overlay_metal_view_in(MacShell *s, NSView *root, bool want_ov) {
    if (!want_ov) {
        NSView *ov = s->overlay_metal_view;
        if (!ov) return false;
        bool was_vis = !ov.isHidden;
        if ([ov isKindOfClass:[UiOverlayMetalView class]]) ((UiOverlayMetalView *)ov).shellHandle = 0uLL;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [ov removeFromSuperview];
        [CATransaction commit];
        s->overlay_metal_view = nil;
        return was_vis;
    }
    if (!root) return false;
    bool toggled = false;
    NSView *ov = s->overlay_metal_view;
    if (!ov) {
        UiOverlayMetalView *fresh = [[UiOverlayMetalView alloc] initWithFrame:s->metal_view.frame];
        fresh.shellHandle = s->handle;
        fresh.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
        fresh.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        fresh.wantsLayer = YES;
        fresh.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:fresh positioned:NSWindowAbove relativeTo:root.subviews.lastObject];
        s->overlay_metal_view = fresh;
        ov = fresh;
        toggled = true;
    } else {
        if (!NSEqualRects(ov.frame, s->metal_view.frame)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            ov.frame = s->metal_view.frame;
            [CATransaction commit];
        }
        if (root.subviews.lastObject != ov) {
            [root addSubview:ov positioned:NSWindowAbove relativeTo:root.subviews.lastObject];
        }
    }
    if (ov.layer) {
        sync_metal_view_layer(s, ov);
    }
    return toggled;
}

static bool sync_overlay_metal_view(MacShell *s, bool want_ov) {
    if (!s || s->headless || !s->window || !s->metal_view) return false;
    return sync_overlay_metal_view_in(s, s->window.contentView, want_ov);
}

uint64_t ui_shell_with_drawing(uint64_t host, UiShellDraw call, void *ctx) {
    BORROW_SHELL(s, host);
    return s && s->metal ? call(s->metal, s->scale * s->ui_scale, s->theme_light, ctx) : 0;
}

uint64_t ui_shell_present(uint64_t host, uint64_t flags, float side_w, UiShellDraw call, void *ctx) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0;

    bool any_active = (flags & 1uLL) != 0;
    uint64_t kind_bits = (flags & 6uLL);
    bool offscreen_only = (flags & UI_PRESENT_OFFSCREEN) != 0;
    bool on_main = [NSThread isMainThread];
    bool caller_sync_tx = ((flags & UI_PRESENT_SYNC_TX) != 0) && on_main;

    if (!offscreen_only) set_display_link_active(s, any_active);

    if (side_w != s->side_w && on_main) {
        s->side_w = side_w;
        if (s->metal_view) layout_backdrop(s, s->metal_view.frame.size);
    }

    bool ov_toggled = false;
    if (!offscreen_only && !s->headless) {
        if (on_main) {
            @autoreleasepool {
                bool has_sib = shell_has_sibling_above_metal(s);
                bool want_ov = has_sib && (shell_overlay_has_hits(s)
                    || (flags & UI_SHELL_HAS_OVERLAY) != 0);
                ov_toggled = sync_overlay_metal_view(s, want_ov);
                if (ov_toggled && want_ov && s->window && s->overlay_metal_view
                    && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
                    [s->window invalidateCursorRectsForView:s->overlay_metal_view];
                }
            }
        } else {
            s->sync_next_present = true;
        }
    }

    bool programmatic_sync = false;
    if (!offscreen_only && on_main) {
        bool pre_show_sync = !s->headless && !ui_shell_core_is_visible(&s->core);
        bool appkit_resize_tx = s->in_live_resize || s->in_set_frame_size;
        bool next_sync = s->sync_next_present;
        bool want_sync = next_sync || pre_show_sync || caller_sync_tx || ov_toggled;
        programmatic_sync = !appkit_resize_tx && want_sync;
        s->sync_next_present = false;
    }

    // Never present an offscreen frame to a visible window.
    if (offscreen_only && !s->headless) return 0;
    uint64_t mus = call(s->metal, s->scale * s->ui_scale, s->theme_light, ctx);

    if (!offscreen_only && !s->headless && on_main) {
        @autoreleasepool {
            if (programmatic_sync) {
                // Flush the implicit CATransaction containing both the programmatic window/layer
                // resize (disableActions = YES) and the presentsWithTransaction Metal drawable so
                // WindowServer composites both atomically on the exact same vsync.
                [CATransaction flush];
            }
            if (s->shadow_dirty && !any_active && !s->in_live_resize && s->window) {
                s->shadow_dirty = false;
                [s->window invalidateShadow];
            }
        }
    }
    if (s->headless) {
        if (kind_bits == 2uLL) s->paint_n++;
        if (kind_bits == 4uLL) s->relayout_n++;
        if (kind_bits == 6uLL) s->rebuild_n++;
        if (s->metal_n < BENCH_MAX) s->metal_us[s->metal_n++] = mus;
    }
    return mus;
}

uint64_t blood_ui_toggle_fullscreen(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->window || s->is_panel) return 0;
    @autoreleasepool {
        [s->window toggleFullScreen:nil];
    }
    return 1;
}

static uint64_t unregister_hotkey_shell(MacShell *s, uint32_t id) {
    int i = hotkey_slot(s, id);
    if (i < 0) return 0;
    if (s->hotkeys[i].ref) UnregisterEventHotKey(s->hotkeys[i].ref);
    s->hotkeys[i] = (HotkeySlot){ 0 };
    return 1;
}

uint64_t blood_ui_unregister_hotkey(uint64_t host, uint64_t id) {
    BORROW_SHELL(s, host);
    if (!s || id > UINT32_MAX) return 0;
    return unregister_hotkey_shell(s, (uint32_t)id);
}

uint64_t blood_ui_register_hotkey(uint64_t host, uint64_t id, uint64_t key_code, uint64_t mods) {
    BORROW_SHELL(s, host);
    if (!s || id > UINT32_MAX || key_code > UINT32_MAX) return 0;
    (void)unregister_hotkey_shell(s, (uint32_t)id);
    int free_i = -1;
    for (int i = 0; i < MAX_HOTKEYS && free_i < 0; i++) if (!s->hotkeys[i].used) free_i = i;
    if (free_i < 0) return 0;
    EventHotKeyRef ref = NULL;
    if (!s->headless) {
        if (!s->hotkey_handler) {
            EventTypeSpec spec = { .eventClass = kEventClassKeyboard, .eventKind = kEventHotKeyPressed };
            if (InstallApplicationEventHandler(on_hotkey, 1, &spec, s, &s->hotkey_handler) != noErr) return 0;
        }
        UInt32 carbon = 0;
        if (mods & UI_MOD_CMD) carbon |= cmdKey;
        if (mods & UI_MOD_SHIFT) carbon |= shiftKey;
        if (mods & UI_MOD_OPT) carbon |= optionKey;
        if (mods & UI_MOD_CTRL) carbon |= controlKey;
        OSType sig = (OSType)atomic_load_explicit(&s->hotkey_sig, memory_order_acquire);
        EventHotKeyID hk = { .signature = sig, .id = (UInt32)id };
        if (RegisterEventHotKey((UInt32)key_code, carbon, hk, GetApplicationEventTarget(), 0, &ref) != noErr || !ref) return 0;
    }
    s->hotkeys[free_i] = (HotkeySlot){ .used = true, .id = (uint32_t)id, .ref = ref };
    return 1;
}

uint64_t blood_ui_set_glass(uint64_t host, const GlassKnobs *knobs, uint64_t count) {
    BORROW_SHELL(s, host);
    if (!s || !knobs || count < 1) return 0;
    s->glass = knobs[0];
    if (s->headless) return 1;
    @autoreleasepool {
        apply_glass(s);
    }
    return 1;
}

uint64_t blood_ui_clipboard_read(uint64_t host, uint8_t *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->window) return 0;
    @autoreleasepool {
        NSString *str = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        NSUInteger n = [str lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (!cap || !out) return n;
        if (!n || n > cap) return 0;
        return [str getBytes:out maxLength:cap usedLength:NULL encoding:NSUTF8StringEncoding
                     options:0 range:NSMakeRange(0, str.length) remainingRange:NULL] ? n : 0;
    }
}

uint64_t blood_ui_clipboard_write(uint64_t host, const uint8_t *text, uint64_t len) {
    BORROW_SHELL(s, host);
    if (!s || !s->window || (len > 0uLL && !text)) return 0;
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        if (len == 0uLL) {
            [pb clearContents];
            return 1;
        }
        NSString *str = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!str) return 0;
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString] ? 1 : 0;
    }
}

uint64_t blood_ui_haptic(uint64_t host, uint64_t kind) {
    BORROW_SHELL(s, host);
    if (!s || kind > UI_HAPTIC_GENERIC) return 0;
    if (s->headless) return 1;
    @autoreleasepool {
        NSHapticFeedbackPattern pat = NSHapticFeedbackPatternAlignment;
        if (kind == UI_HAPTIC_LEVEL_CHANGE) pat = NSHapticFeedbackPatternLevelChange;
        else if (kind == UI_HAPTIC_GENERIC) pat = NSHapticFeedbackPatternGeneric;
        [[NSHapticFeedbackManager defaultPerformer] performFeedbackPattern:pat performanceTime:NSHapticFeedbackPerformanceTimeNow];
    }
    return 1;
}

uint64_t blood_ui_set_screen_share_private(uint64_t host, uint64_t hidden) {
    BORROW_SHELL(s, host);
    if (!s || hidden > 1u) return 0;
    s->screen_share_private = hidden != 0;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        [s->window setSharingType:s->screen_share_private ? NSWindowSharingNone : NSWindowSharingReadOnly];
    }
    return 1;
}

uint64_t blood_ui_set_dock_icon_visible(uint64_t host, uint64_t visible) {
    BORROW_SHELL(s, host);
    if (!s || visible > 1u) return 0;
    s->dock_icon_visible = visible != 0;
    if (s->headless) return 1;
    bool ok = false;
    @autoreleasepool {
        NSApplicationActivationPolicy policy = s->dock_icon_visible
            ? NSApplicationActivationPolicyRegular
            : NSApplicationActivationPolicyAccessory;
        s->changing_policy = true;
        ok = [NSApp setActivationPolicy:policy];
        s->changing_policy = false;
    }
    return ok ? 1u : 0u;
}

static void fill_display_metrics(NSScreen *scr, UiDisplayMetrics *out) {
    memset(out, 0, sizeof(*out));
    if (!scr) return;
    NSRect fr = scr.frame;
    NSRect vf = scr.visibleFrame;
    out->frame = (blood_f32x4){ (float)fr.origin.x, (float)fr.origin.y, (float)fr.size.width, (float)fr.size.height };
    out->visible = (blood_f32x4){ (float)vf.origin.x, (float)vf.origin.y, (float)vf.size.width, (float)vf.size.height };
    float sc = (float)scr.backingScaleFactor;
    out->scale = sc > 0.0f ? sc : 1.0f;
    uint32_t flags = 0u;
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count > 0 && screens[0] == scr) flags |= UI_DISPLAY_IS_PRIMARY;
    if (@available(macOS 12.0, *)) {
        NSEdgeInsets si = scr.safeAreaInsets;
        out->safe_insets = (blood_f32x4){ (float)si.left, (float)si.top, (float)si.right, (float)si.bottom };
        out->aux_top_left_w = (float)scr.auxiliaryTopLeftArea.size.width;
        out->aux_top_right_w = (float)scr.auxiliaryTopRightArea.size.width;
        if (si.top > 0.0) flags |= UI_DISPLAY_HAS_NOTCH;
    }
    out->flags = flags;
}

uint64_t blood_ui_display_at_pointer(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1u || s->headless) return 0u;
    @autoreleasepool {
        NSPoint mouse = [NSEvent mouseLocation];
        NSScreen *target = nil;
        NSArray<NSScreen *> *screens = [NSScreen screens];
        for (NSScreen *scr in screens) {
            if (NSPointInRect(mouse, scr.frame)) {
                target = scr;
                break;
            }
        }
        if (!target) target = s->window ? s->window.screen : nil;
        if (!target) target = [NSScreen mainScreen] ?: screens.firstObject;
        if (!target) return 0u;
        fill_display_metrics(target, out);
    }
    return 1u;
}

uint64_t blood_ui_window_display(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1u || s->headless || !s->window) return 0u;
    @autoreleasepool {
        NSScreen *target = s->window.screen ?: [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
        if (!target) return 0u;
        fill_display_metrics(target, out);
    }
    return 1u;
}

uint64_t blood_ui_panel_has_key_focus(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->is_panel || !ui_shell_core_is_visible(&s->core) || s->changing_policy) return 1u;
    bool focused = true;
    @autoreleasepool {
        if (s->window && s->window.isVisible) {
            focused = s->activating
                ? (NSApp.isActive && (s->window.isKeyWindow || NSApp.keyWindow != nil))
                : (s->window.isKeyWindow || (NSApp.isActive && NSApp.keyWindow != nil));
        }
    }
    return focused ? 1u : 0u;
}

uint64_t blood_ui_panel_origin(uint64_t host, float *xy_out, uint64_t xy_cap) {
    BORROW_SHELL(s, host);
    if (!s || !xy_out || xy_cap < 2u) return 0u;
    if (!s->headless && s->window) {
        @autoreleasepool {
            NSRect f = s->window.frame;
            xy_out[0] = (float)f.origin.x;
            xy_out[1] = (float)f.origin.y;
        }
        return 1u;
    }
    if (s->has_origin) {
        xy_out[0] = s->win_x;
        xy_out[1] = s->win_y;
        return 1u;
    }
    return 0u;
}

static bool mac_frame_intersects_visible_screens(NSRect want, const NSRect *visible_frames, size_t count) {
    if (!visible_frames || count == 0u) return false;
    CGFloat min_w = want.size.width < 32.0 ? want.size.width : 32.0;
    CGFloat min_h = want.size.height < 24.0 ? want.size.height : 24.0;
    if (!(min_w > 0.0 && min_h > 0.0)) return false;
    for (size_t i = 0u; i < count; i++) {
        NSRect inter = NSIntersectionRect(want, visible_frames[i]);
        if (inter.size.width >= min_w && inter.size.height >= min_h) {
            return true;
        }
    }
    return false;
}

static bool mac_frame_on_any_screen(NSRect want) {
    for (NSScreen *scr in [NSScreen screens]) {
        NSRect vf = scr.visibleFrame;
        if (mac_frame_intersects_visible_screens(want, &vf, 1u)) {
            return true;
        }
    }
    return false;
}

uint64_t blood_ui_set_panel_origin(uint64_t host, float x, float y) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(x) || !isfinite(y)) return 0u;
    if (s->headless || !s->window) {
        s->has_origin = true;
        s->win_x = x;
        s->win_y = y;
        return 1u;
    }
    bool moved = false;
    @autoreleasepool {
        NSRect cur = s->window.frame;
        NSRect want = NSMakeRect((CGFloat)x, (CGFloat)y, cur.size.width, cur.size.height);
        if (mac_frame_on_any_screen(want)) {
            [s->window setFrameOrigin:NSMakePoint((CGFloat)x, (CGFloat)y)];
            NSPoint actual = s->window.frame.origin;
            s->has_origin = true;
            s->win_x = (float)actual.x;
            s->win_y = (float)actual.y;
            moved = true;
        }
    }
    return moved ? 1u : 0u;
}

static float clamp_min_dim_pt(float v) {
    if (!(v > 0.0f)) return 0.0f;
    return v > 16384.0f ? 16384.0f : v;
}

static void apply_min_size(MacShell *s) {
    if (!s || s->headless || !s->window) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat mw = s->min_w_pt > 0.0f ? round((CGFloat)s->min_w_pt * (CGFloat)ui_sc) : 0.0;
    CGFloat mh = s->min_h_pt > 0.0f ? round((CGFloat)s->min_h_pt * (CGFloat)ui_sc) : 0.0;
    [s->window setContentMinSize:NSMakeSize(mw, mh)];
    NSRect cur_content = [s->window contentRectForFrameRect:s->window.frame];
    CGFloat target_w = cur_content.size.width < mw ? mw : cur_content.size.width;
    CGFloat target_h = cur_content.size.height < mh ? mh : cur_content.size.height;
    if (target_w > cur_content.size.width + 0.5 || target_h > cur_content.size.height + 0.5) {
        NSRect cur_frame = s->window.frame;
        NSRect next_frame = [s->window frameRectForContentRect:NSMakeRect(cur_frame.origin.x, cur_frame.origin.y, target_w, target_h)];
        next_frame.origin.x = cur_frame.origin.x;
        next_frame.origin.y = (cur_frame.origin.y + cur_frame.size.height) - next_frame.size.height;
        if (s->has_origin) s->win_y = (float)next_frame.origin.y;
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:next_frame display:NO];
        s->resizing_programmatic = false;
        s->w_pt = (uint32_t)lround(target_w / (double)ui_sc);
        s->h_pt = (uint32_t)lround(target_h / (double)ui_sc);
        NSSize msz = s->metal_view ? s->metal_view.bounds.size : NSZeroSize;
        bool use_bounds = !s->is_panel && msz.width >= 10.0 && msz.height >= 10.0;
        float ev_w = use_bounds ? ((float)msz.width / ui_sc) : ((float)target_w / ui_sc);
        float ev_h = use_bounds ? ((float)msz.height / ui_sc) : ((float)target_h / ui_sc);
        if (s->is_panel) { ev_w = (float)s->w_pt; ev_h = (float)s->h_pt; }
        shell_record_ev_size(s, (int32_t)roundf(ev_w * 16.0f), (int32_t)roundf(ev_h * 16.0f));
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
        apply_glass(s);
    }
}

uint64_t blood_ui_set_min_size(uint64_t host, float min_w_pt, float min_h_pt) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(min_w_pt) || !isfinite(min_h_pt)) return 0u;
    s->min_w_pt = clamp_min_dim_pt(min_w_pt);
    s->min_h_pt = clamp_min_dim_pt(min_h_pt);
    if (s->headless) {
        uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
        uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
        if (min_w_u > s->w_pt || min_h_u > s->h_pt) {
            if (min_w_u > s->w_pt) s->w_pt = min_w_u;
            if (min_h_u > s->h_pt) s->h_pt = min_h_u;
            float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
            if (s->metal) ui_gpu_resize(s->metal, s->w_pt, s->h_pt, s->scale * ui_sc);
            shell_record_ev_size(s, (int32_t)(s->w_pt * 16u), (int32_t)(s->h_pt * 16u));
        }
        return 1u;
    }
    if (!s->window) return 1u;
    @autoreleasepool {
        apply_min_size(s);
    }
    return 1u;
}

static void apply_cursor_invalidation(uint64_t host) {
    NSWindow *win = nil;
    NSView *mv = nil;
    NSView *ov = nil;
    bool wake = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        uint32_t kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
        if (kind == UI_CURSOR_DEFAULT) {
            pthread_mutex_lock(&s->a11y_mu);
            if (s->a11y) ui_mac_a11y_sync_cursor_rects(s->a11y);
            pthread_mutex_unlock(&s->a11y_mu);
        }
        win = s->window;
        mv = s->metal_view;
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) ov = s->overlay_metal_view;
        wake = !s->headless && win != nil;
    }
    if (win) {
        if (mv) [win invalidateCursorRectsForView:mv];
        if (ov) [win invalidateCursorRectsForView:ov];
    }
    if (wake) post_wakeup_event();
}

uint64_t blood_ui_set_cursor(uint64_t host, uint32_t kind) {
    if (kind > UI_CURSOR_RESIZE_NS) return 0u;
    bool has_win = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0u;
        pthread_mutex_lock(&s->mu);
        uint32_t prev = atomic_load_explicit(&s->cursor_kind, memory_order_relaxed);
        bool changed = (prev != kind);
        if (changed) {
            atomic_store_explicit(&s->cursor_kind, kind, memory_order_release);
            if (s->a11y) ui_mac_a11y_set_cursor_override(s->a11y, kind != UI_CURSOR_DEFAULT);
        }
        pthread_mutex_unlock(&s->mu);
        if (!changed) return 1u;
        has_win = (s->window != nil && s->metal_view != nil);
    }
    if (!has_win) return 1u;
    @autoreleasepool {
        if ([NSThread isMainThread]) {
            apply_cursor_invalidation(host);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    apply_cursor_invalidation(host);
                }
            });
        }
    }
    return 1u;
}

static void apply_overlay_cursor_invalidation(uint64_t host) {
    NSWindow *win = nil;
    NSView *ov = nil;
    bool wake = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        if (atomic_load_explicit(&s->cursor_kind, memory_order_acquire) == UI_CURSOR_DEFAULT) return;
        win = s->window;
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) ov = s->overlay_metal_view;
        wake = !s->headless && win != nil && ov != nil;
    }
    if (win && ov) [win invalidateCursorRectsForView:ov];
    if (wake) post_wakeup_event();
}

uint64_t blood_ui_set_overlay_hits(uint64_t host, const void *rects_ptr, uint64_t rects_len, uint64_t blocking_len) {
    const UiHitRect *rects = rects_ptr;
    if (blocking_len > rects_len) return 0uLL;
    if (rects_len > (uint64_t)UI_OVERLAY_HIT_CAP || (rects_len > 0uLL && !rects)) return 0uLL;
    UiOverlayRect stack[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect *tmp = (rects_len <= (uint64_t)UI_OVERLAY_INLINE_CAP)
        ? stack
        : (UiOverlayRect *)malloc((size_t)rects_len * sizeof(UiOverlayRect));
    if (!tmp) return 0uLL;
    uint32_t valid_n = 0u;
    uint32_t valid_blocking_n = 0u;
    for (uint64_t i = 0uLL; i < rects_len; i++) {
        float x = rects[i].rect[0];
        float y = rects[i].rect[1];
        float w = rects[i].rect[2];
        float h = rects[i].rect[3];
        if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || !(w > 0.0f) || !(h > 0.0f)) continue;
        tmp[valid_n++] = (UiOverlayRect){ .x = x, .y = y, .w = w, .h = h };
        if (i < blocking_len) valid_blocking_n++;
    }
    UiOverlayRect *old_heap = NULL;
    bool need_inv = false;
    bool ok = false;
    {
        BORROW_SHELL(s, host);
        if (s) {
            ok = true;
            pthread_mutex_lock(&s->mu);
            bool was_explicit = s->overlay_hits_explicit;
            bool rects_same = (s->overlay_hits_len == valid_n);
            if (rects_same && valid_n > 0u) {
                const UiOverlayRect *cur = shell_overlay_rects_locked(s);
                for (uint32_t i = 0u; i < valid_n; i++) {
                    if (cur[i].x != tmp[i].x || cur[i].y != tmp[i].y
                        || cur[i].w != tmp[i].w || cur[i].h != tmp[i].h) {
                        rects_same = false;
                        break;
                    }
                }
            }
            bool blocking_same = (s->overlay_hits_blocking == valid_blocking_n);
            if (!was_explicit || !rects_same || !blocking_same) {
                if (!rects_same) {
                    if (valid_n <= UI_OVERLAY_INLINE_CAP) {
                        if (valid_n > 0u) memcpy(s->overlay_hits_inline, tmp, (size_t)valid_n * sizeof(UiOverlayRect));
                        old_heap = s->overlay_hits_heap;
                        s->overlay_hits_heap = NULL;
                    } else {
                        old_heap = s->overlay_hits_heap;
                        s->overlay_hits_heap = tmp;
                        tmp = NULL;
                    }
                    s->overlay_hits_len = valid_n;
                }
                s->overlay_hits_explicit = true;
                s->overlay_hits_blocking = valid_blocking_n;
                need_inv = (!was_explicit || !rects_same)
                    && s->window != nil
                    && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT;
            }
            pthread_mutex_unlock(&s->mu);
        }
    }
    free(old_heap);
    if (tmp && tmp != stack) free(tmp);
    if (!ok) return 0uLL;
    if (need_inv) {
        @autoreleasepool {
            if ([NSThread isMainThread]) {
                apply_overlay_cursor_invalidation(host);
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        apply_overlay_cursor_invalidation(host);
                    }
                });
            }
        }
    }
    return 1uLL;
}

uint64_t blood_ui_set_ui_scale(uint64_t host, uint64_t scale_milli) {
    BORROW_SHELL(s, host);
    if (!s || scale_milli == 0uLL) return 0u;
    if (scale_milli < 750uLL) scale_milli = 750uLL;
    // Panels resize to their logical content. Document windows zoom in place.
    if (s->is_panel) {
        if (scale_milli > 1600uLL) scale_milli = 1600uLL;
    } else if (scale_milli > 2000uLL) scale_milli = 2000uLL;
    float next_ui = (float)scale_milli / 1000.0f;
    if (fabsf(next_ui - s->ui_scale) < 0.0005f) return 1u;
    s->ui_scale = next_ui;
    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) ui_mac_a11y_set_ui_scale(s->a11y, next_ui);
    pthread_mutex_unlock(&s->a11y_mu);
    if (s->headless) {
        if (s->metal) ui_gpu_resize(s->metal, s->w_pt, s->h_pt, s->scale * s->ui_scale);
        return 1u;
    }
    if (!s->window) return 1u;
    @autoreleasepool {
        if (!s->is_panel && s->metal_view) {
            // Reuse the live resize path for logical bounds, hit testing and
            // Metal scale. The physical frame and minimum stay in screen points.
            [s->metal_view setFrameSize:s->metal_view.frame.size];
            if (s->overlay_metal_view && !s->overlay_metal_view.isHidden
                && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
                [s->window invalidateCursorRectsForView:s->overlay_metal_view];
            }
            apply_glass(s);
            return 1u;
        }
        if (s->min_w_pt > 0.0f || s->min_h_pt > 0.0f) {
            CGFloat mw = s->min_w_pt > 0.0f ? round((CGFloat)s->min_w_pt * (CGFloat)s->ui_scale) : 0.0;
            CGFloat mh = s->min_h_pt > 0.0f ? round((CGFloat)s->min_h_pt * (CGFloat)s->ui_scale) : 0.0;
            [s->window setContentMinSize:NSMakeSize(mw, mh)];
        }
        NSRect old_f = s->window.frame;
        CGFloat phys_w = round((CGFloat)s->w_pt * (CGFloat)s->ui_scale);
        CGFloat phys_h = round((CGFloat)s->h_pt * (CGFloat)s->ui_scale);
        if (phys_w < 16.0) phys_w = 16.0;
        if (phys_h < 16.0) phys_h = 16.0;
        CGFloat top_y = old_f.origin.y + old_f.size.height;
        CGFloat next_x = round(old_f.origin.x + (old_f.size.width - phys_w) * 0.5);
        if (s->is_panel && !s->has_origin) {
            NSPoint mouse = [NSEvent mouseLocation];
            NSScreen *target = s->window.screen ?: [NSScreen mainScreen];
            for (NSScreen *scr in [NSScreen screens]) {
                if (NSPointInRect(mouse, scr.frame)) {
                    target = scr;
                    break;
                }
            }
            if (target) {
                NSRect vf = target.visibleFrame;
                next_x = vf.origin.x + round((vf.size.width - phys_w) * 0.5);
                if (top_y > vf.origin.y + vf.size.height) {
                    top_y = vf.origin.y + vf.size.height;
                }
            }
        }
        CGFloat next_y = top_y - phys_h;
        if (s->has_origin) {
            s->win_x = (float)next_x;
            s->win_y = (float)next_y;
        }
        // Keep the resize inside the thread's open implicit CATransaction (no premature commit)
        // so the following sync_next_present Metal drawable commits atomically on one vsync.
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:NSMakeRect(next_x, next_y, phys_w, phys_h) display:NO];
        s->resizing_programmatic = false;
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden
            && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
            [s->window invalidateCursorRectsForView:s->overlay_metal_view];
        }
        apply_glass(s);
    }
    return 1u;
}

float blood_ui_ui_scale(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->ui_scale <= 0.0f) return 1.0f;
    return s->ui_scale;
}

void blood_ui_set_logical_size(uint64_t host, uint32_t w_pt, uint32_t h_pt) {
    BORROW_SHELL(s, host);
    if (!s || w_pt < 10u || h_pt < 10u) return;
    uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
    uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
    if (w_pt < min_w_u) w_pt = min_w_u;
    if (h_pt < min_h_u) h_pt = min_h_u;
    if (w_pt > 16384u) w_pt = 16384u;
    if (h_pt > 16384u) h_pt = 16384u;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    if (s->w_pt != w_pt || s->h_pt != h_pt) {
        s->w_pt = w_pt;
        s->h_pt = h_pt;
        shell_record_ev_size(s, (int32_t)lroundf((float)s->w_pt * 16.0f), (int32_t)lroundf((float)s->h_pt * 16.0f));
        s->sync_next_present = true;
        s->shadow_dirty = true;
    }
    if (s->headless) {
        if (s->metal) ui_gpu_resize(s->metal, s->w_pt, s->h_pt, s->scale * ui_sc);
        return;
    }
    if (!s->window) return;
    @autoreleasepool {
        NSRect old_f = s->window.frame;
        CGFloat phys_w = round((CGFloat)s->w_pt * (CGFloat)ui_sc);
        CGFloat phys_h = round((CGFloat)s->h_pt * (CGFloat)ui_sc);
        if (phys_w < 16.0) phys_w = 16.0;
        if (phys_h < 16.0) phys_h = 16.0;
        if (fabs(old_f.size.width - phys_w) < 0.5 && fabs(old_f.size.height - phys_h) < 0.5) {
            return;
        }
        CGFloat top_y = old_f.origin.y + old_f.size.height;
        CGFloat next_y = top_y - phys_h;
        if (s->has_origin) s->win_y = (float)next_y;
        // Keep the resize inside the thread's open implicit CATransaction (no premature commit)
        // so the following sync_next_present Metal drawable commits atomically on one vsync.
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:NSMakeRect(old_f.origin.x, next_y, phys_w, phys_h) display:NO];
        s->resizing_programmatic = false;
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
    }
}

int32_t blood_ui_launch_prev_pid(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless) return 0;
    return s->launch_prev_pid;
}

uint64_t blood_ui_hide_to_app(uint64_t host, int32_t target_pid) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    ui_shell_core_set_visible(&s->core, false);
    if (s->headless || !s->window) return 1u;
    @autoreleasepool {
        shell_clear_pointer_latch(s);
        set_display_link_active(s, false);
        [s->window orderOut:nil];
        NSRunningApplication *target = target_pid > 0
            ? [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)target_pid]
            : nil;
        if (target && !target.terminated && !target.isActive) {
            if (NSApp.isActive) {
                if (@available(macOS 14.0, *)) {
                    if ([NSApp respondsToSelector:@selector(yieldActivationToApplication:)]) {
                        [NSApp yieldActivationToApplication:target];
                    }
                }
            }
            (void)[target activateWithOptions:0];
        } else if (s->is_panel && NSApp.isActive) {
            [NSApp hide:nil];
        }
    }
    return 1u;
}

uint64_t blood_ui_a11y_update(
    uint64_t host,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, uint64_t focus_changed
) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *a = s->a11y;
    uint64_t ok = 0u;
    if (a) {
        ok = ui_mac_a11y_update(
            a, nodes, node_count, removed, removed_count, text_bytes, text_len,
            focus_id, focus_changed != 0uLL
        ) ? 1u : 0u;
    }
    pthread_mutex_unlock(&s->a11y_mu);
    return ok;
}

uint64_t blood_ui_a11y_announce(uint64_t host, const uint8_t *text, uint64_t text_len, uint64_t polite) {
    BORROW_SHELL(s, host);
    if (!s || !text || text_len == 0u) return 0u;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *a = s->a11y;
    uint64_t ok = (a && ui_mac_a11y_announce(a, text, text_len, polite != 0uLL)) ? 1u : 0u;
    pthread_mutex_unlock(&s->a11y_mu);
    return ok;
}

uint64_t blood_ui_set_ime_cursor(uint64_t host, const UiImeCursor *cursor, uint64_t count) {
    BORROW_SHELL(s, host);
    if (!s || !cursor || count == 0u) return 0u;
    UiImeCursor next = cursor[0];
    bool deactivated = false;
    pthread_mutex_lock(&s->mu);
    deactivated = (s->ime_cursor.active != 0u && next.active == 0u);
    s->ime_cursor = next;
    if (next.active == 0u) {
        s->ime_preedit_len = 0u;
        s->ime_preedit_sel_start = 0u;
        s->ime_preedit_sel_end = 0u;
        s->ime_preedit[0] = '\0';
        s->ime_had_preedit = false;
        s->ime_key_repeat = false;
    }
    pthread_mutex_unlock(&s->mu);
    if (deactivated && !s->headless && s->metal_view) {
        @autoreleasepool {
            [s->metal_view.inputContext discardMarkedText];
        }
    }
    return 1u;
}

uint64_t blood_ui_ime_preedit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0u) return 0u;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0u;
    pthread_mutex_lock(&s->mu);
    if (s->ime_preedit_len > 0u) {
        n = (uint64_t)ui_utf8_clamp((const uint8_t *)s->ime_preedit, s->ime_preedit_len, cap);
        if (n > 0u) memcpy(out, s->ime_preedit, (size_t)n);
        if (n < cap) out[n] = 0u;
    }
    pthread_mutex_unlock(&s->mu);
    return n;
}

uint64_t blood_ui_ime_commit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0u) return 0u;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0u;
    pthread_mutex_lock(&s->mu);
    n = (uint64_t)ui_ime_commit_queue_pop(&s->ime_commits, out, cap);
    pthread_mutex_unlock(&s->mu);
    return n;
}

#define UI_FD_WATCH_CAP 256u

@interface UiFdWatch : NSObject
@property (nonatomic, strong) dispatch_source_t src;
@property (nonatomic, strong) dispatch_semaphore_t done;
@property (nonatomic, assign) uint64_t host;
@property (nonatomic, assign) uint32_t event_kind;
@property (nonatomic, assign) int32_t orig_fd;
@property (nonatomic, assign) bool published;
@property (nonatomic, assign) bool armed;
@property (nonatomic, assign) bool canceled;
@property (nonatomic, assign) bool event_pending;
@property (nonatomic, assign) uint64_t epoch;
@end

@implementation UiFdWatch
@end

typedef struct {
    uint32_t idx;
    uint32_t gen;
    uint64_t epoch;
    uint32_t event_kind;
    int32_t orig_fd;
} PendingFdEvent;

static pthread_mutex_t g_fd_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_fd_flush_cv = PTHREAD_COND_INITIALIZER;
static __strong UiFdWatch *g_fd_slots[UI_FD_WATCH_CAP];
static uint32_t g_fd_gen[UI_FD_WATCH_CAP];
static uint32_t g_fd_slot_flushing[UI_FD_WATCH_CAP];

static dispatch_queue_t fd_watch_queue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t q = nil;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("ui.fd_wake", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static UiFdWatch *fd_watch_lookup_locked(uint64_t watch, uint32_t *idx_out) {
    uint64_t slot1 = watch & 0xFFFFuLL;
    uint64_t gen = watch >> 16u;
    if (slot1 == 0uLL || slot1 > (uint64_t)UI_FD_WATCH_CAP || gen == 0uLL || gen > 0xFFFFFFFFuLL) {
        return nil;
    }
    uint32_t idx = (uint32_t)(slot1 - 1uLL);
    UiFdWatch *w = g_fd_slots[idx];
    if (!w || !w.published || (uint64_t)g_fd_gen[idx] != gen) return nil;
    if (idx_out) *idx_out = idx;
    return w;
}

// Drains any one-shot event_kind != 0 FD watches that overflowed s->inbox into freed slots.
// Caller holds a borrow on s and MUST NOT hold s->mu, g_shells.mu, or g_fd_mu.
static void flush_fd_overflow(uint64_t host, MacShell *s) {
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    if (!s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        return;
    }
    s->fd_overflow = false;
    pthread_mutex_unlock(&s->mu);

    PendingFdEvent batch[UI_FD_WATCH_CAP];
    uint32_t count = 0u;
    pthread_mutex_lock(&g_fd_mu);
    for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
        UiFdWatch *w = g_fd_slots[i];
        if (w && !w.canceled && !w.armed && w.event_pending && w.host == host) {
            w.event_pending = false;
            g_fd_slot_flushing[i] += 1u;
            batch[count++] = (PendingFdEvent){
                .idx = i,
                .gen = g_fd_gen[i],
                .epoch = w.epoch,
                .event_kind = w.event_kind,
                .orig_fd = w.orig_fd,
            };
        }
    }
    pthread_mutex_unlock(&g_fd_mu);
    if (count == 0u) return;

    uint64_t ts = shell_now_ns(s);
    uint32_t first_failed = count;
    pthread_mutex_lock(&s->mu);
    for (uint32_t i = 0u; i < count; i++) {
        HostEvent ev = {
            .kind = batch[i].event_kind,
            .mods = 0u,
            .a = batch[i].orig_fd,
            .b = 0,
            .t_ns = ts,
        };
        if (!inbox_push_locked(s, ev)) {
            first_failed = i;
            break;
        }
    }
    pthread_mutex_unlock(&s->mu);

    bool any_requeued = false;
    pthread_mutex_lock(&g_fd_mu);
    for (uint32_t i = 0u; i < count; i++) {
        uint32_t idx = batch[i].idx;
        if (i >= first_failed) {
            UiFdWatch *w = g_fd_slots[idx];
            if (w && g_fd_gen[idx] == batch[i].gen && !w.canceled && !w.armed && w.epoch == batch[i].epoch) {
                w.event_pending = true;
                any_requeued = true;
            }
        }
        g_fd_slot_flushing[idx] -= 1u;
    }
    pthread_cond_broadcast(&g_fd_flush_cv);
    pthread_mutex_unlock(&g_fd_mu);
    if (any_requeued) {
        bool should_post = false;
        pthread_mutex_lock(&s->mu);
        s->fd_overflow = true;
        should_post = !s->headless;
        pthread_cond_signal(&s->cv);
        pthread_mutex_unlock(&s->mu);
        if (should_post) post_wakeup_event();
    }
}

static void wake_host_from_fd(UiFdWatch *w, uint64_t host, uint32_t event_kind, int32_t orig_fd, uint64_t epoch) {
    if (event_kind != 0u) {
        bool alive = false;
        bool pushed = false;
        bool should_post = false;
        {
            BORROW_SHELL(s, host);
            if (s) {
                alive = true;
                HostEvent ev = { .kind = event_kind, .mods = 0u, .a = orig_fd, .b = 0, .t_ns = shell_now_ns(s) };
                pthread_mutex_lock(&s->mu);
                pushed = inbox_push_locked(s, ev);
                should_post = !s->headless;
                pthread_mutex_unlock(&s->mu);
            }
        }
        if (!alive) return;
        if (pushed) {
            if (should_post) post_wakeup_event();
            return;
        }
        bool marked = false;
        pthread_mutex_lock(&g_fd_mu);
        if (!w.canceled && !w.armed && w.epoch == epoch) {
            w.event_pending = true;
            marked = true;
        }
        pthread_mutex_unlock(&g_fd_mu);
        if (!marked) return;
        should_post = false;
        {
            BORROW_SHELL(s, host);
            if (s) {
                pthread_mutex_lock(&s->mu);
                s->fd_overflow = true;
                should_post = !s->headless;
                pthread_cond_signal(&s->cv);
                pthread_mutex_unlock(&s->mu);
            }
        }
        if (should_post) post_wakeup_event();
        return;
    }
    bool should_post = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        pthread_mutex_lock(&s->mu);
        s->wake_pending = true;
        should_post = !s->headless;
        pthread_cond_signal(&s->cv);
        pthread_mutex_unlock(&s->mu);
    }
    if (should_post) post_wakeup_event();
}

// Caller holds g_fd_mu with g_fd_slots[idx] != nil. Detaches, cancels/resumes the
// dispatch source, optionally waits for an in-flight flush, unlocks g_fd_mu, drains
// the cancellation semaphore, and clears w.src = nil.
static void fd_watch_cancel_and_drain_locked(uint32_t idx, bool wait_flush) {
    UiFdWatch *w = g_fd_slots[idx];
    if (!w) {
        pthread_mutex_unlock(&g_fd_mu);
        return;
    }
    g_fd_slots[idx] = nil;
    uint32_t next_gen = g_fd_gen[idx] + 1u;
    g_fd_gen[idx] = next_gen == 0u ? 1u : next_gen;
    w.canceled = true;
    w.event_pending = false;
    dispatch_source_cancel(w.src);
    if (!w.armed) {
        w.armed = true;
        dispatch_resume(w.src);
    }
    if (wait_flush) {
        while (g_fd_slot_flushing[idx] > 0u) {
            pthread_cond_wait(&g_fd_flush_cv, &g_fd_mu);
        }
    }
    dispatch_semaphore_t done = w.done;
    pthread_mutex_unlock(&g_fd_mu);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    w.src = nil;
}

uint64_t blood_ui_watch_fd(uint64_t host, int32_t fd, uint32_t event_kind) {
    if (host == 0uLL || fd < 0) return 0uLL;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0uLL;
    }
    int dup_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) return 0uLL;

    dispatch_queue_t q = fd_watch_queue();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    UiFdWatch *w = [[UiFdWatch alloc] init];
    if (!q || !sem || !w) {
        close(dup_fd);
        return 0uLL;
    }
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)dup_fd, 0uLL, q);
    if (!src) {
        close(dup_fd);
        return 0uLL;
    }
    w.src = src;
    w.done = sem;
    w.host = host;
    w.event_kind = event_kind;
    w.orig_fd = fd;
    w.published = false;
    w.armed = false;
    w.canceled = false;
    w.event_pending = false;
    w.epoch = 0uLL;

    __weak UiFdWatch *ww = w;
    dispatch_source_set_event_handler(src, ^{
        UiFdWatch *sw = ww;
        if (!sw) return;
        pthread_mutex_lock(&g_fd_mu);
        if (sw.canceled || !sw.armed) {
            pthread_mutex_unlock(&g_fd_mu);
            return;
        }
        sw.armed = false;
        dispatch_suspend(sw.src);
        uint64_t whost = sw.host;
        uint32_t wkind = sw.event_kind;
        int32_t wfd = sw.orig_fd;
        uint64_t wepoch = sw.epoch;
        pthread_mutex_unlock(&g_fd_mu);
        wake_host_from_fd(sw, whost, wkind, wfd, wepoch);
    });

    int cfd = dup_fd;
    dispatch_semaphore_t done = sem;
    dispatch_source_set_cancel_handler(src, ^{
        if (cfd >= 0) close(cfd);
        dispatch_semaphore_signal(done);
    });

    pthread_mutex_lock(&g_fd_mu);
    uint32_t idx = UI_FD_WATCH_CAP;
    for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
        if (g_fd_slots[i] == nil && g_fd_slot_flushing[i] == 0u) {
            idx = i;
            break;
        }
    }
    if (idx == UI_FD_WATCH_CAP) {
        pthread_mutex_unlock(&g_fd_mu);
        dispatch_source_cancel(src);
        dispatch_resume(src);
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        w.src = nil;
        return 0uLL;
    }
    if (g_fd_gen[idx] == 0u) g_fd_gen[idx] = 1u;
    uint32_t gen = g_fd_gen[idx];
    uint64_t handle = ((uint64_t)gen << 16u) | (uint64_t)(idx + 1u);
    g_fd_slots[idx] = w;
    pthread_mutex_unlock(&g_fd_mu);

    bool alive = false;
    {
        BORROW_SHELL(s, host);
        alive = (s != NULL);
    }
    pthread_mutex_lock(&g_fd_mu);
    if (!alive || g_fd_slots[idx] != w || w.canceled) {
        if (g_fd_slots[idx] != w) {
            pthread_mutex_unlock(&g_fd_mu);
            return 0uLL;
        }
        fd_watch_cancel_and_drain_locked(idx, false);
        return 0uLL;
    }
    w.published = true;
    if (!w.armed) {
        w.armed = true;
        dispatch_resume(src);
    }
    pthread_mutex_unlock(&g_fd_mu);
    return handle;
}

uint64_t blood_ui_rearm_fd(uint64_t watch) {
    pthread_mutex_lock(&g_fd_mu);
    UiFdWatch *w = fd_watch_lookup_locked(watch, NULL);
    if (!w || w.canceled) {
        pthread_mutex_unlock(&g_fd_mu);
        return 0uLL;
    }
    if (!w.armed) {
        w.event_pending = false;
        w.epoch += 1uLL;
        w.armed = true;
        dispatch_resume(w.src);
    }
    pthread_mutex_unlock(&g_fd_mu);
    return 1uLL;
}

uint64_t blood_ui_unwatch_fd(uint64_t watch) {
    pthread_mutex_lock(&g_fd_mu);
    uint32_t idx = 0u;
    UiFdWatch *w = fd_watch_lookup_locked(watch, &idx);
    if (!w) {
        pthread_mutex_unlock(&g_fd_mu);
        return 0uLL;
    }
    fd_watch_cancel_and_drain_locked(idx, true);
    return 1uLL;
}

// Cancels every live one-shot FD watch bound to host through fd_watch_cancel_and_drain_locked.
// Caller holds a borrow on host and MUST NOT hold s->mu or g_shells.
static void unwatch_all_fds_for_host(uint64_t host) {
    if (host == 0uLL) return;
    for (;;) {
        pthread_mutex_lock(&g_fd_mu);
        uint32_t idx = UI_FD_WATCH_CAP;
        for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
            UiFdWatch *w = g_fd_slots[i];
            if (w && !w.canceled && w.host == host) {
                idx = i;
                break;
            }
        }
        if (idx == UI_FD_WATCH_CAP) {
            pthread_mutex_unlock(&g_fd_mu);
            return;
        }
        fd_watch_cancel_and_drain_locked(idx, true);
    }
}

void *blood_mac_nswindow(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->window) return NULL;
    // Retain-autorelease while borrowed so the returned pointer stays valid for the
    // caller's enclosing autorelease pool even if host closes concurrently.
    return (void *)CFAutorelease(CFBridgingRetain(s->window));
}

static void finish_close_shell(MacShell *s) {
    if (!s) return;
    if (s->headless && !s->headless_daemon) {
        if (s->png_path) {
            @autoreleasepool {
                bool ok = ui_gpu_save_png(s->metal, s->png_path);
                printf("saved PNG: %s (%s)\n", s->png_path, ok ? "ok" : "FAILED");
            }
        }
        printf("ui headless run (Blood arm64 + owned Metal + CoreText R8 + BGRA8 icon atlas):\n");
        ui_gpu_print_last(s->metal);
        printf("  viewport %ux%u@%.0fx\n", s->w_pt, s->h_pt, s->scale);
        printf("  frames: %u paint, %u relayout, %u rebuild\n", s->paint_n, s->relayout_n, s->rebuild_n);
        print_percentiles("  Metal submit", s->metal_us, s->metal_n);
    }
    // Stop every callback that still names s before the memory it points at goes away. AppKit
    // owns these: left attached, the next setFrameSize:/windowWillClose:/display link tick would
    // lock the destroyed mutex and write through freed memory.
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used) (void)unregister_hotkey_shell(s, s->hotkeys[i].id);
    if (s->hotkey_handler) {
        RemoveEventHandler(s->hotkey_handler);
        s->hotkey_handler = NULL;
    }
    if (!s->headless) {
        @autoreleasepool {
            detach_appkit(s);
        }
    }
    pthread_mutex_lock(&s->a11y_mu);
    ui_mac_a11y_destroy(s->a11y);
    s->a11y = NULL;
    pthread_mutex_unlock(&s->a11y_mu);
    ui_gpu_destroy(s->metal);
    s->metal = NULL;
    free(s->overlay_hits_heap);
    s->overlay_hits_heap = NULL;
    s->overlay_hits_len = 0u;
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->mu);
    pthread_mutex_destroy(&s->a11y_mu);
    free(s);
}

uint64_t blood_ui_close(uint64_t host) {
    bool wrong_thread = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0uLL;
        wrong_thread = (!s->headless && ![NSThread isMainThread]);
    }
    if (wrong_thread) {
        // detach_appkit and Carbon hotkey teardown are main-thread-only;
        // keep headless shells closeable from any thread without dispatch_sync.
        return UI_CLOSE_WRONG_THREAD;
    }
    (void)ui_host_table_close(&g_shells, host, wake_shell_for_close, finish_close_shell_cb);
    return 0uLL;
}

uint64_t blood_ui_adopt(uint64_t host) {
    if (host == 0uLL || tl_live_poll.active || tl_live_poll.in_callback) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    if (ui_shell_core_live_active(&s->core)) return 0uLL;
    if (!s->headless && ![NSThread isMainThread]) return 0uLL;
    if (!s->headless) {
        @autoreleasepool {
            if (s->metal_view) [s->metal_view.inputContext discardMarkedText];
        }
    }
    pthread_mutex_lock(&s->mu);
    bool closing = ui_shell_core_is_closing(&s->core) || ui_shell_core_live_active(&s->core);
    pthread_mutex_unlock(&s->mu);
    if (closing) return 0uLL;

    unwatch_all_fds_for_host(host);
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used) (void)unregister_hotkey_shell(s, s->hotkeys[i].id);
    if (s->hotkey_handler) {
        RemoveEventHandler(s->hotkey_handler);
        s->hotkey_handler = NULL;
    }
    bool focused = true;
    if (!s->headless && s->window) {
        @autoreleasepool {
            focused = s->window.isKeyWindow;
        }
    }

    UiMacA11y *old_a11y = NULL;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *fresh_a11y = ui_mac_a11y_create(s->headless ? NULL : (__bridge void *)s->metal_view, on_a11y_action, s);
    if (fresh_a11y) ui_mac_a11y_set_ui_scale(fresh_a11y, s->ui_scale);
    pthread_mutex_lock(&s->mu);
    if (ui_shell_core_is_closing(&s->core) || ui_shell_core_live_active(&s->core)) {
        pthread_mutex_unlock(&s->mu);
        if (fresh_a11y) ui_mac_a11y_destroy(fresh_a11y);
        pthread_mutex_unlock(&s->a11y_mu);
        return 0uLL;
    }
    old_a11y = s->a11y;
    s->a11y = fresh_a11y;
    // Rotate the Carbon hotkey signature so stale deliveries from the previous generation cannot
    // match a newly registered hotkey with the same id.
    atomic_store_explicit(&s->hotkey_sig, (uint32_t)mac_next_hotkey_signature(), memory_order_release);
    atomic_store_explicit(&s->cursor_kind, UI_CURSOR_DEFAULT, memory_order_release);
    if (s->a11y) ui_mac_a11y_set_cursor_override(s->a11y, false);
    free(s->overlay_hits_heap);
    s->overlay_hits_heap = NULL;
    s->overlay_hits_len = 0u;
    s->overlay_hits_blocking = 0u;
    s->overlay_hits_explicit = false;
    s->left_drag_owner = 0u;
    s->pointer_on_sibling = false;
    s->ime_cursor = (UiImeCursor){ 0 };
    s->ime_preedit_len = 0u;
    s->ime_preedit_sel_start = 0u;
    s->ime_preedit_sel_end = 0u;
    s->ime_preedit[0] = '\0';
    s->ime_commits = (UiImeCommitQueue){ 0 };
    s->ime_handled_key = false;
    s->ime_in_key = false;
    s->ime_had_preedit = false;
    s->ime_key_repeat = false;
    inbox_drop_non_quit_locked(s);
    if (s->headless) s->custom_headless = true;
    if (s->headless || s->is_panel || s->ev_w_16 <= 0 || s->ev_h_16 <= 0) {
        s->ev_w_16 = (int32_t)(s->w_pt * 16u);
        s->ev_h_16 = (int32_t)(s->h_pt * 16u);
    }
    uint64_t ts = shell_now_ns(s);
    if (inbox_push_locked(s, (HostEvent){
        .kind = UI_INBOX_EV_RESIZE, .mods = 0u, .a = s->ev_w_16, .b = s->ev_h_16, .t_ns = ts
    })) {
        s->queued_resize_synthetic = true;
    }
    (void)inbox_push_locked(s, (HostEvent){
        .kind = focused ? UI_EV_FOCUS : UI_EV_BLUR, .mods = 0u, .a = 0, .b = 0, .t_ns = ts
    });
    pthread_mutex_unlock(&s->mu);
    if (old_a11y) ui_mac_a11y_destroy(old_a11y);
    pthread_mutex_unlock(&s->a11y_mu);

    @autoreleasepool {
        if (!s->headless) {
            s->left_drag_sibling = nil;
            if (s->window) {
                pthread_mutex_lock(&s->a11y_mu);
                if (s->a11y) ui_mac_a11y_reset_cursor_rects(s->a11y);
                pthread_mutex_unlock(&s->a11y_mu);
                (void)sync_overlay_metal_view(s, false);
                if (s->metal_view) [s->window invalidateCursorRectsForView:s->metal_view];
                if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) [s->window invalidateCursorRectsForView:s->overlay_metal_view];
            }
        }
    }
    if (!s->headless) post_wakeup_event();
    return host;
}

uint64_t blood_ui_now_ns(void) { return any_scripted_headless() ? 0uLL : mac_mono_ns(); }
