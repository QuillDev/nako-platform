package moe.quill.platform;

import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import java.io.File;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Arrays;

/** Hands a downloaded update of this app to Android's installer. */
public final class ApkInstaller {
    public enum Result { OPENED, UNVERIFIED, NO_INSTALLER }
    static final String TYPE = "application/vnd.android.package-archive";

    private ApkInstaller() { }

    static Uri uri(String pkg) { return Uri.parse("content://" + pkg + ".update/update.apk"); }
    static File file(android.content.Context context) { return new File(context.getCacheDir(), "install.apk"); }

    /** Opens the installer if the APK is this app, signed with the same key, at `version`. Call from a worker thread. */
    public static Result open(Activity activity, File download, String version) {
        if (!ready(activity, download, version)) return Result.UNVERIFIED;
        // Android handles the per-source permission, confirmation and cancellation.
        Intent install = new Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri(activity.getPackageName()), TYPE)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { activity.startActivity(install); } catch (RuntimeException e) { return Result.NO_INSTALLER; }
        return Result.OPENED;
    }

    @SuppressWarnings("deprecation")
    private static boolean ready(Activity activity, File download, String version) {
        try {
            File apk = file(activity);
            // A later automatic download can replace the first file during the permission prompt.
            Files.copy(download.toPath(), apk.toPath(), StandardCopyOption.REPLACE_EXISTING);
            PackageManager packages = activity.getPackageManager();
            PackageInfo update = packages.getPackageArchiveInfo(apk.getPath(), PackageManager.GET_SIGNATURES);
            PackageInfo installed = packages.getPackageInfo(activity.getPackageName(), PackageManager.GET_SIGNATURES);
            return update != null && update.packageName.equals(installed.packageName)
                && version.equals(update.versionName) && update.versionCode >= installed.versionCode
                && update.signatures != null && update.signatures.length > 0
                && Arrays.equals(update.signatures, installed.signatures);
        } catch (Exception e) {
            return false;
        }
    }
}
