# Optional Android capture adapter

Include `android/capture-view/src`, CameraX view 1.4.2 and the sources and dependencies
in `android/capture/README.md`. No changes to the window host are needed.

Pass a foreground session ID and the host's byte sender to
`nako.native.request_bluetooth` or `nako.native.request_qr`. Dispatch on the
main thread with `DeviceCapture.handle(context, message, currentId, reply, openCamera)`.
Change the ID on stop. Read a matching snapshot with `nako.native.bluetooth_status`.
A snapshot is advisory only, never a substitute for permission checks.

`openCamera` is the host's existing navigation and camera permission callback.
After permission, call `DeviceCapture.preview` with the lifecycle owner, preview
view, raw value predicate and error handler. Run the returned cleanup on teardown.
QR text stays in the local predicate and never enters the message queue.
