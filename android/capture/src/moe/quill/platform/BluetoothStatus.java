package moe.quill.platform;

import android.Manifest;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;

/** Passive snapshot only. Never prompts, discovers peripherals or changes the radio. */
public enum BluetoothStatus {
    UNSUPPORTED, RESTRICTED, OFF, ON;

    public static BluetoothStatus read(Context context) {
        try {
            BluetoothManager manager = context.getSystemService(BluetoothManager.class);
            BluetoothAdapter adapter = manager == null ? null : manager.getAdapter();
            if (adapter == null) return UNSUPPORTED;
            String permission = Build.VERSION.SDK_INT >= 31
                    ? Manifest.permission.BLUETOOTH_CONNECT : Manifest.permission.BLUETOOTH;
            if (context.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) return RESTRICTED;
            return adapter.isEnabled() ? ON : OFF;
        } catch (SecurityException denied) {
            return RESTRICTED;
        }
    }
}
