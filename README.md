# Nako Platform

Everything specific to an operating system or browser, for [Blood](https://github.com/anomalyco/blood) apps: windows, input, files, links, processes, microphone and speaker audio, media playback, H.264 decoding, and system tray icons. No UI toolkit or renderer required.

Drawing belongs in [Nako Renderer](https://github.com/QuillDev/nako-renderer). If you're building a full GUI app, start with [Nako Native](https://github.com/QuillDev/nako-native) instead.

## What it provides

- **Windows and input** in `window/`, each its own package, so an app only links what it uses: `win32`, `appkit`, `x11` with `x11_input` and `x11_text`, and `android` for a NativeActivity. `input` holds the events they share. `linux_shell` opens the Wayland and X11 windows Nako UI draws in, `win_shell` the Windows ones and `mac_shell` the macOS ones, with `shell` holding what they share. `android_surface` and `android_jni` run an app inside an Android view, described in [android/view](android/view/README.md).
- **Browser pages** in `browser/`: input, the clipboard, accessibility and the app's messages for a WebAssembly window. `createHost` returns the imports, and its `present` calls the drawing function you pass.
- **Android secrets and updates**: keys in Android Keystore, with or without a fingerprint, in [android/secrets](android/secrets/README.md), and opening the installer for a downloaded update in [android/install](android/install/README.md).
- **Files, links, and processes** for interacting cleanly with the host OS.
- **Background children** with timed waits, suspend, resume, low priority on Windows and cleanup. `Child.start` takes a program path and separate arguments, and optionally a folder to run in and a file to add its output to. On Windows, suspend and priority cover everything the child started. Always `defer Child.close(move child)`. On Windows 10 and later, closing the child or losing the parent ends the entire child process tree. Launch fails if Windows cannot assign the job.
- **Graphics card load** and free memory through `graphics_load`, on Windows with an NVIDIA card.
- **System load** through `system_load`: processor time, free memory, graphics use and whether it runs on battery, on Windows and macOS.
- **Windows user protection** for byte sequences using `protect_user` and `unprotect_user`. Neither function writes files.
- **Audio capture and playback** with shared microphone and speaker queues.
- **Conversations** through the default microphone and speakers without echo, on Windows and macOS. A Mac app needs `NSMicrophoneUsageDescription` and the `com.apple.security.device.audio-input` entitlement.
- **In-memory and seekable media playback** with Windows Media Foundation or Linux GStreamer. The player reads movies on demand from an application-provided byte source. Raw H.264 packet decoding uses libavcodec on Linux.
- **Windows video encoding** from even-sized RGBA frames to a silent fixed-rate H.264 MP4 in memory. Open `WindowsEncoder` with `MediaApi`, defer close, add each frame and finish once.
- **System appearance** for light/dark preferences, and desktop notifications on Linux, Windows and macOS that report clicks. A Mac app has to be a signed bundle.
- **PDF pages** rendered as PNGs on Linux with Ghostscript in a bubblewrap sandbox.
- **System tray menus** for background apps and desktop utilities.

On Windows, `win32.Floating` presents premultiplied RGBA frames in a transparent always-on-top window. Use `desktop_scale` before opening, `track` for clicks and drags, `present` for each frame and `Floating.close` on the opening thread.

## Use it

Requires Blood 0.0.30. Add this repository as a submodule, register it and the `window/` packages you need as workspace members, and depend on `nako.platform` with `allow_ffi: true`. Provide `std.Unsafe` and the host services you need at your application root.

Check the package on its own:

```sh
blood check
```
