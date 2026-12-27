# Android capture services

For an Android host (API 29+), include `android/capture/src`, CameraX core,
lifecycle and camera2 (1.4.2), and the bundled ML Kit barcode scanner (17.3.0).
There is no manifest or permission prompt here. `BluetoothStatus.read` only
queries the local adapter; a restricted result is not a request for access.

After camera permission, pass a CameraX surface provider and a lifecycle owner
to `QrCamera` on the main thread. The main-thread callback receives untrusted
QR text. Return false to ignore it or true to end the session. Close on teardown.
Only the session's own use cases are unbound. No view toolkit is required.
