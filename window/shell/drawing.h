// The seam between a window shell and whoever draws in it. The shell never sees what is drawn.
#pragma once
#include <stdbool.h>
#include <stdint.h>

// None (headless), a Wayland wl_surface, an X11 window or a CAMetalLayer.
typedef enum { UI_SURFACE_HEADLESS = 0, UI_SURFACE_WAYLAND = 1, UI_SURFACE_XCB = 2, UI_SURFACE_LAYER = 3 } UiSurfaceKind;
typedef struct {
    UiSurfaceKind kind;
    void         *display;    // struct wl_display * or xcb_connection_t *
    void         *wl_surface; // struct wl_surface *
    uint32_t      xcb_window;
    uint8_t       xcb_depth;
    void         *shm; // Wayland CPU presentation
    void         *layer;
} UiSurface;

typedef struct UiGpu UiGpu;

// The drawer provides these. The shell calls them on the window's thread, and destroys the drawing
// before the surface.
UiGpu *ui_gpu_create(const UiSurface *surf, uint32_t width_pt, uint32_t height_pt, float scale);
void   ui_gpu_resize(UiGpu *g, uint32_t width_pt, uint32_t height_pt, float scale);
void   ui_gpu_destroy(UiGpu *g);
// Has the next frame reach the window even when its picture is the same, as after an expose.
void   ui_gpu_show_again(UiGpu *g);
// Whether the last frame was the same picture and so was not presented.
bool   ui_gpu_skipped(const UiGpu *g);
// Whether the processor does the drawing.
bool   ui_gpu_on_cpu(const UiGpu *g);
// Headless only: the last frame as an 8-bit straight-alpha sRGB PNG.
bool   ui_gpu_save_png(UiGpu *g, const char *path);
// Prints what the last frame held, for a headless run.
void   ui_gpu_print_last(const UiGpu *g);

// The shell provides these. `scale` is pixels per point with the app's own zoom. The window can't
// close during the call.
typedef uint64_t (*UiShellDraw)(UiGpu *g, float scale, bool light, void *ctx);
uint64_t ui_shell_with_drawing(uint64_t host, UiShellDraw call, void *ctx);
// Draws one frame if the window can take it. `call` returns its time in microseconds, or 0 without a frame.
// `side` is the leading width in points that shows the system backdrop on macOS.
uint64_t ui_shell_present(uint64_t host, uint64_t flags, float side, UiShellDraw call, void *ctx);
uint64_t ui_shell_capabilities(void);
// Set in `flags` when the frame has anything on its overlay layer.
#define UI_SHELL_HAS_OVERLAY (1uLL << 32)
