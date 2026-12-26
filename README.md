# Nako Platform

Standalone Blood services for files, links, process operations, audio, media and the system tray. No window, UI kit or renderer required. Use [Nako Native](https://github.com/QuillDev/nako-native) for an application with windows.

## Use it

With Blood 0.0.24, add this repository as a submodule, list its directory as a workspace member and depend on `nako.platform` with `allow_ffi: true`. Provide `std.Unsafe` around the host services at the application root. Run `blood check` in this checkout to check the package on its own.

For Windows services, provide `nako.platform.Win` at the root. For audio, add `nako.platform.Sound.Live` to the same `provide` so workers share one microphone and playback queue.

For a Linux tray icon, from a local FFI-enabled entry point, use `provide { std.Unsafe } { provide { nako.platform.Bus } { ... } }`. Pass `Tray.open` a `TrayMenu`, square ARGB bytes and the side length. Call `wait` for icon and row presses, then `close` on the same worker. The system's `libdbus-1.so.3` is loaded at runtime. No tray library or session bus means `MissingBus`.

For in-memory playback, `provide { std.Unsafe } { provide { nako.platform.MediaApi, nako.platform.Media.Live } { ... } }`. `Media.open` takes a player id, bytes and a video flag. `Media.look` returns playback state and the latest RGBA frame. The independent H.264 decoder takes packets, not containers. Both load optional Linux libraries on demand: GStreamer with its app plugin for playback and libavcodec for H.264. On unsupported systems both opens return false.
