package moe.quill.platform;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import java.io.FileNotFoundException;

/** Lets the installer read the verified APK, never the rest of the cache. */
public final class ApkProvider extends ContentProvider {
    private boolean ours(Uri uri) { return uri.equals(ApkInstaller.uri(getContext().getPackageName())); }

    @Override public boolean onCreate() { return true; }
    @Override public String getType(Uri uri) { return ours(uri) ? ApkInstaller.TYPE : null; }
    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!ours(uri) || !mode.equals("r")) throw new FileNotFoundException();
        return ParcelFileDescriptor.open(ApkInstaller.file(getContext()), ParcelFileDescriptor.MODE_READ_ONLY);
    }
    @Override public Cursor query(Uri uri, String[] columns, String where, String[] args, String order) { return null; }
    @Override public Uri insert(Uri uri, ContentValues values) { return null; }
    @Override public int delete(Uri uri, String where, String[] args) { return 0; }
    @Override public int update(Uri uri, ContentValues values, String where, String[] args) { return 0; }
}
