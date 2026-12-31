# Android views

`src` holds `BloodView`, which runs a Blood app in an activity. Its native half is `window/android_jni`. [Nako Native](https://github.com/QuillDev/nako-native/tree/main/android-view) adds the drawing and has the setup steps.

## Keyboard

Compile `kotlin/KeyboardSurfaceView.kt` with the activity. Extend `nako.android.KeyboardSurfaceView` and pass the host event callback `(kind, mods, a, b)`. Set `secret` before `field` for password inputs, set `multiline` for a multiline editor and call `tapped()` after a tap moves the caret. Set `shiftForNewline = true` only if the editor uses Shift+Enter for line breaks.

## Text fields and touch

For Android's own Cut, Copy, Paste and Select all on held text fields, also compile `Fields.java` and `FieldMenu.java` from `src`. Pass what `ui_android_on_tree` receives to `Fields.apply` on the UI thread, then call `FieldMenu.moved()`. `Fingers.java` calls it and handles taps, scrolling, glides, swipes and pinches: pass it every touch event. Its `Host` picks whether a press lands at once or on lift. A field the app draws itself joins in with `View.describe_field`. `BloodView` already does this.
