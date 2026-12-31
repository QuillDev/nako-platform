// Adds drops, pinches, right and middle buttons and frameless windows to the AppKit shell.
#import <objc/runtime.h>
#define blood_ui_open shell_open
#include "shell_mac.m"
#undef blood_ui_open

uint64_t ui_shell_capabilities(void) {
    return UI_CAP_GLASS | UI_CAP_HAPTICS | UI_CAP_HOTKEYS | UI_CAP_UI_SCALE | UI_CAP_PANEL_ORIGIN
        | UI_CAP_SCREEN_SHARE_PRIV | UI_CAP_DOCK_ICON | UI_CAP_HIDE_TO_APP | UI_CAP_A11Y | UI_CAP_IME;
}

// Drag state belongs to the receiving view, not the whole application.
@interface WindowInput : NSObject
@property BOOL bare, over;
@property NSPoint point, pinchPoint;
@property CGFloat pinch;
@property (copy) NSData *files;
@end
@implementation WindowInput
@end

static char inputKey;
static WindowInput *input(NSView *view) {
    return objc_getAssociatedObject(view, &inputKey);
}

uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t len, uint64_t kind) {
    uint64_t host = shell_open(w, h, title, len, kind);
    BORROW_SHELL(s, host);
    if (!s || !s->metal_view) return host;
    @autoreleasepool {
        WindowInput *state = [WindowInput new];
        objc_setAssociatedObject(s->metal_view, &inputKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [s->metal_view registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        state.bare = !s->is_panel && (kind & UI_WINDOW_FRAMELESS) != 0;
        // Retain the native resize rim, key-window behaviour and full-screen support.
        if (state.bare) {
            for (NSUInteger i = NSWindowCloseButton; i <= NSWindowZoomButton; ++i)
                [s->window standardWindowButton:i].hidden = YES;
            s->window.movableByWindowBackground = NO;
        }
    }
    return host;
}

@implementation UiMetalView (KitInput)
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !(sender.draggingSourceOperationMask & NSDragOperationCopy)) return NSDragOperationNone;
    WindowInput *state = input(self);
    NSPoint p = [self convertPoint:sender.draggingLocation fromView:nil];
    state.point = NSMakePoint(p.x / s->ui_scale, p.y / s->ui_scale);
    state.over = YES;
    inbox_push(s, (HostEvent){ .kind = 1, .t_ns = shell_now_ns(s) });
    post_wakeup_event();
    return NSDragOperationCopy;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender { return [self draggingUpdated:sender]; }
- (void)draggingExited:(id<NSDraggingInfo>)sender {
    input(self).over = NO;
    blood_ui_post_event(self.shellHandle, 1, 0, 0, 0);
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSMutableString *list = [NSMutableString string];
    NSDictionary *options = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    for (NSURL *url in [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:options]) {
        if (url.isFileURL) [list appendFormat:@"%@\r\n", url.absoluteString];
    }
    input(self).files = [list dataUsingEncoding:NSUTF8StringEncoding];
    [self draggingExited:sender];
    return list.length > 0;
}
- (void)magnifyWithEvent:(NSEvent *)e {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    WindowInput *state = input(self);
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    state.pinchPoint = NSMakePoint(p.x / s->ui_scale, p.y / s->ui_scale);
    state.pinch = (state.pinch ?: 1) * MAX(0.01, 1 + e.magnification);
    inbox_push(s, (HostEvent){ .kind = 1, .t_ns = shell_now_ns(s) });
}
- (void)button:(NSEvent *)e kind:(uint32_t)kind {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    uint32_t button = e.buttonNumber == 1 ? 1 : 2;
    inbox_push(s, (HostEvent){ .kind = kind, .mods = (button << 16) | translate_mods(e.modifierFlags),
        .a = lround(p.x * 16 / s->ui_scale), .b = lround(p.y * 16 / s->ui_scale), .t_ns = shell_now_ns(s) });
}
- (void)rightMouseDown:(NSEvent *)e { [self button:e kind:4]; }
- (void)rightMouseUp:(NSEvent *)e { [self button:e kind:5]; }
- (void)otherMouseDown:(NSEvent *)e { [self button:e kind:4]; }
- (void)otherMouseUp:(NSEvent *)e { [self button:e kind:5]; }
@end

uint64_t blood_ui_drop_point(uint64_t host, float *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || cap < 2) return 0;
    WindowInput *state = input(s->metal_view);
    out[0] = state.point.x;
    out[1] = state.point.y;
    return state.over;
}
uint64_t blood_ui_drop_read(uint64_t host, uint8_t *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    WindowInput *state = input(s->metal_view);
    NSUInteger n = state.files.length;
    if (n && out && cap >= n) {
        [state.files getBytes:out length:n];
        state.files = nil;
    }
    return n;
}
uint64_t blood_ui_pinch(uint64_t host, float *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || cap < 3) return 0;
    WindowInput *state = input(s->metal_view);
    if (!state.pinch) return 0;
    out[0] = state.pinch;
    out[1] = state.pinchPoint.x;
    out[2] = state.pinchPoint.y;
    state.pinch = 0;
    return 1;
}
uint64_t blood_ui_window_state(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || !s->window) return 0;
    if (s->window.styleMask & NSWindowStyleMaskFullScreen) return UI_WINDOW_FULLSCREEN;
    if (s->window.isZoomed) return UI_WINDOW_MAXIMIZED;
    return input(s->metal_view).bare ? UI_WINDOW_BARE : 0;
}
uint64_t blood_ui_raise(uint64_t host, const uint8_t *token, uint64_t len) {
    BORROW_SHELL(s, host);
    if (!s || !s->window) return 0;
    if (s->window.isMiniaturized) [s->window deminiaturize:nil];
    return blood_ui_set_visible(host, 1);
}
uint64_t blood_ui_window_act(uint64_t host, uint64_t act, uint64_t edges) {
    BORROW_SHELL(s, host);
    if (!s || !s->window) return 0;
    NSWindow *win = s->window;
    switch (act) {
        case UI_WINDOW_ACT_MINIMIZE: [win miniaturize:nil]; return 1;
        case UI_WINDOW_ACT_MAXIMIZE: [win zoom:nil]; return 1;
        case UI_WINDOW_ACT_MOVE: {
            NSEvent *e = NSApp.currentEvent;
            if (e.window != win || (e.type != NSEventTypeLeftMouseDown && e.type != NSEventTypeLeftMouseDragged)) return 0;
            [win performWindowDragWithEvent:e];
            blood_ui_post_event(host, 5, 0, -16, -16);
            return 1;
        }
        default: return 0; // AppKit handles rim resizing before mouseDown:.
    }
}
