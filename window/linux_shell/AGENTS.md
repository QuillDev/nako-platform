# Linux windows for the UI kit

Wayland (xdg-shell), X11 (XCB) or headless. `shell_linux.c` includes both backends and owns the connections and native handles. The Blood files handle input, sizing and accessibility changes. The shell never sees what is drawn: the app implements the `ui_gpu_*` calls in `../shell/drawing.h`.

## Check

Run `blood check` and `blood test`, then check `shell_linux.c`, `a11y_linux.c` and `protocols_linux.c` with clang `-std=c23 -Wall -Wextra -Wshadow -Werror`. Build Nako Native's `gallery.desktop.main` and use it under X11 and Wayland.

## Traps

- `third_party/` is `wayland-scanner` output; regenerate, never hand-edit. The optional text-input-v3 bindings are absent. AT-SPI stays off by default (`UI_LINUX_A11Y_ENABLED = 0`).
- Keep `../shell/window_abi.h` and `../shell/event.blood` in sync with the host ABI in Nako UI. Ctrl arrives as Cmd (bit 0), Super as the Mac's Ctrl (bit 3).
