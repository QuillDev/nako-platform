# Installing an update

Compile the Java files in `src` with the app, then add the permission and provider to its manifest:

```xml
<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
<provider android:name="moe.quill.platform.ApkProvider" android:authorities="YOUR.PACKAGE.update"
    android:exported="false" android:grantUriPermissions="true" />
```

`ApkInstaller.open` takes a downloaded APK and the version it should be. It opens Android's installer only if the APK is the same app, signed with the same key and not older. Check the download's own signature before calling it, for example with `nako.update` in Nako Native.
