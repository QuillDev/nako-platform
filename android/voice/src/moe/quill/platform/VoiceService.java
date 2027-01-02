package moe.quill.platform;

import android.app.Notification;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.util.Log;

/** Lets a `VoiceCall` keep the microphone while the app is off the screen. */
public final class VoiceService extends Service {
    private static final int ID = 0x766f;
    private static volatile Notification note;

    /** Only while the app is on the screen, or Android refuses. */
    static void start(Context context, Notification shown) {
        note = shown;
        try {
            context.startService(new Intent(context, VoiceService.class));
        } catch (RuntimeException e) {
            Log.w("VoiceService", "Could not start", e);
        }
    }

    static void stop(Context context) {
        note = null;
        context.stopService(new Intent(context, VoiceService.class));
    }

    @Override public IBinder onBind(Intent intent) { return null; }

    @Override public int onStartCommand(Intent intent, int flags, int id) {
        Notification shown = note;
        if (shown == null) { stopSelf(); return START_NOT_STICKY; }
        try {
            if (Build.VERSION.SDK_INT >= 30) startForeground(ID, shown, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE); else startForeground(ID, shown);
        } catch (RuntimeException e) {
            // The conversation goes on, but only while the app is on the screen.
            Log.w("VoiceService", "Could not stay on", e);
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    /** Swiping the app away ends the conversation. */
    @Override public void onTaskRemoved(Intent intent) { VoiceCall.end(); }
}
