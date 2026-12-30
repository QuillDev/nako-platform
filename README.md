# Nako Platform

Standalone native OS services for [Blood](https://github.com/anomalyco/blood) apps: files, links, processes, microphone and speaker audio, media playback, H.264 decoding, and system tray icons. No windowing or UI toolkit required.

If you're building a full GUI app with windows, start with [Nako Native](https://github.com/QuillDev/nako-native) instead.

## What it provides

- **Files, links, and processes** for interacting cleanly with the host OS.
- **Background children** with timed waits, suspend, resume and cleanup. `Child.start` takes a program path and separate arguments. Always `defer Child.close(move child)`. On Windows 10 and later, closing the child or losing the parent ends the entire child process tree. Launch fails if Windows cannot assign the job.
- **Windows user protection** for byte sequences using `protect_user` and `unprotect_user`. Neither function writes files.
- **Audio capture and playback** with shared microphone and speaker queues.
- **Conversations** through the default microphone and speakers without echo, on Windows and macOS. A Mac app needs `NSMicrophoneUsageDescription` and the `com.apple.security.device.audio-input` entitlement.
- **In-memory and seekable media playback** with Windows Media Foundation or Linux GStreamer. The player reads movies on demand from an application-provided byte source. Raw H.264 packet decoding uses libavcodec on Linux.
- **Windows video encoding** from even-sized RGBA frames to a silent fixed-rate H.264 MP4 in memory. Open `WindowsEncoder` with `MediaApi`, defer close, add each frame and finish once.
- **System appearance** for light/dark preferences, and desktop notifications on Linux.
- **PDF pages** rendered as PNGs on Linux with Ghostscript in a bubblewrap sandbox.
- **System tray menus** for background apps and desktop utilities.

## Use it

Requires Blood 0.0.27. Add this repository as a submodule, register it as a workspace member, and depend on `nako.platform` with `allow_ffi: true`. Provide `std.Unsafe` and the host services you need at your application root.

Check the package on its own:

```sh
blood check
```
