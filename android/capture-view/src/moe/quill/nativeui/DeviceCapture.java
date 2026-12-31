package moe.quill.nativeui;

import android.content.Context;

import androidx.camera.view.PreviewView;
import androidx.lifecycle.LifecycleOwner;

import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.util.function.Consumer;
import java.util.function.Predicate;

import moe.quill.platform.BluetoothStatus;
import moe.quill.platform.QrCamera;

/** Optional main-thread adapter. The foreground host owns navigation and permission prompts. */
public final class DeviceCapture {
    private DeviceCapture() {}

    /** Reject requests from older foreground sessions before touching a service. */
    public static boolean handle(Context context, JSONObject request, long ticket,
                                 Consumer<byte[]> reply, Runnable openCamera) throws JSONException {
        if (!request.has("device")) return false;
        if (request.getLong("ticket") != ticket) return true;
        switch (request.getString("device")) {
            case "bluetooth.status":
                JSONObject status = new JSONObject().put("ticket", ticket)
                        .put("bluetooth", BluetoothStatus.read(context).name());
                reply.accept(status.toString().getBytes(StandardCharsets.UTF_8));
                break;
            case "camera.qr":
                openCamera.run();
                break;
        }
        return true;
    }

    /** Attach only after permission. Close when leaving the preview. */
    public static Runnable preview(LifecycleOwner owner, PreviewView view,
                                   Predicate<String> accept, Consumer<Exception> error) {
        QrCamera session = new QrCamera(view.getContext(), owner, view.getSurfaceProvider(), accept, error);
        return session::close;
    }
}
