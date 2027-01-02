package moe.quill.platform;

import android.app.Notification;
import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioFocusRequest;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import java.util.Arrays;

/** The microphone and speaker together, without the echo. 48 kHz mono s16 both ways. One thread only, one at a time. */
public final class VoiceCall {
    private static final int RATE = 48_000;
    /** 20 ms. */
    private static final int PIECE = RATE * 2 / 50;

    private static volatile VoiceCall running;

    private final Context context;
    private final AudioManager audio;
    private final AudioFocusRequest focus;
    /** Up to half a second of sound that waits to be played. */
    private final byte[] queued = new byte[RATE];
    private int waiting;
    private AudioRecord mic;
    private AudioTrack speaker;
    /** Where to play as media, which skips the processing and volume of phone calls. Null to play as a call, as Bluetooth headsets need. */
    private volatile AudioDeviceInfo media;
    private AudioDeviceInfo playing;
    private AcousticEchoCanceler echo;
    private volatile boolean held;
    private volatile boolean over;

    private final AudioDeviceCallback devices = new AudioDeviceCallback() {
        @Override public void onAudioDevicesAdded(AudioDeviceInfo[] added) { route(); }
        @Override public void onAudioDevicesRemoved(AudioDeviceInfo[] removed) { route(); }
    };

    private VoiceCall(Context context) {
        this.context = context;
        audio = context.getSystemService(AudioManager.class);
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attributes(AudioAttributes.USAGE_VOICE_COMMUNICATION))
            .setOnAudioFocusChangeListener(change -> held = change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT, new Handler(Looper.getMainLooper()))
            .build();
    }

    /** Null when the microphone or speaker can't start, or a phone call has them. Shows `note` while it runs, to keep going off the screen. */
    public static VoiceCall open(Context context, Notification note) {
        VoiceCall call = new VoiceCall(context.getApplicationContext());
        try {
            if (call.start()) {
                running = call;
                VoiceService.start(call.context, note);
                return call;
            }
        } catch (RuntimeException e) {
            android.util.Log.w("VoiceCall", "Could not start", e);
        }
        call.close();
        return null;
    }

    /** Ends the one that runs, from any thread. Its next read answers null. */
    static void end() {
        VoiceCall call = running;
        if (call != null) call.over = true;
    }

    /** Whether one runs and plays at the media volume. */
    public static boolean playsMedia() {
        VoiceCall call = running;
        return call != null && call.media != null;
    }

    private static AudioAttributes attributes(int usage) {
        return new AudioAttributes.Builder().setUsage(usage).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build();
    }

    private boolean start() {
        if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false;
        audio.setMode(AudioManager.MODE_IN_COMMUNICATION);
        audio.registerAudioDeviceCallback(devices, new Handler(Looper.getMainLooper()));
        route();
        int in = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        mic = new AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, Math.max(in * 2, PIECE * 10));
        if (mic.getState() != AudioRecord.STATE_INITIALIZED) return false;
        if (AcousticEchoCanceler.isAvailable()) {
            echo = AcousticEchoCanceler.create(mic.getAudioSessionId());
            if (echo != null) echo.setEnabled(true);
        }
        if (!openSpeaker()) return false;
        mic.startRecording();
        return mic.getRecordingState() == AudioRecord.RECORDSTATE_RECORDING;
    }

    private boolean openSpeaker() {
        if (speaker != null) speaker.release();
        playing = media;
        int out = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        AudioTrack.Builder track = new AudioTrack.Builder()
            .setAudioAttributes(attributes(playing != null ? AudioAttributes.USAGE_MEDIA : AudioAttributes.USAGE_VOICE_COMMUNICATION))
            .setAudioFormat(new AudioFormat.Builder().setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(Math.max(out, PIECE * 4));
        if (playing == null) track.setSessionId(mic.getAudioSessionId());
        speaker = track.build();
        if (speaker.getState() != AudioTrack.STATE_INITIALIZED) return false;
        if (playing != null) speaker.setPreferredDevice(playing);
        speaker.play();
        return true;
    }

    /** The next 20 ms from the microphone, or null once it is gone. */
    public byte[] read() {
        if (over) return null;
        byte[] heard = new byte[PIECE];
        for (int at = 0; at < PIECE;) {
            int n = mic.read(heard, at, PIECE - at);
            if (n <= 0) return null;
            at += n;
        }
        if (playing != media && !openSpeaker()) return null;
        // Silence keeps the speaker running between sounds.
        byte[] next = new byte[PIECE];
        int n = Math.min(waiting, PIECE);
        if (!held) System.arraycopy(queued, 0, next, 0, n);
        System.arraycopy(queued, n, queued, 0, waiting - n);
        waiting -= n;
        if (speaker.write(next, 0, PIECE) < 0) return null;
        if (held) Arrays.fill(heard, (byte) 0);
        return heard;
    }

    /** Queues sound and returns how many bytes it took. */
    public int write(byte[] pcm) {
        int n = Math.min(pcm.length, queued.length - waiting) & ~1;
        System.arraycopy(pcm, 0, queued, waiting, n);
        waiting += n;
        return n;
    }

    public void close() {
        running = null;
        VoiceService.stop(context);
        audio.unregisterAudioDeviceCallback(devices);
        if (echo != null) echo.release();
        if (mic != null) mic.release();
        if (speaker != null) speaker.release();
        if (Build.VERSION.SDK_INT >= 31) audio.clearCommunicationDevice(); else audio.setSpeakerphoneOn(false);
        audio.setMode(AudioManager.MODE_NORMAL);
        audio.abandonAudioFocusRequest(focus);
    }

    /** Android picks the earpiece for a conversation unless told otherwise. */
    private void route() {
        if (Build.VERSION.SDK_INT < 31) {
            boolean headset = false;
            for (AudioDeviceInfo device : audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) headset |= wired(device.getType());
            audio.setSpeakerphoneOn(!headset);
            return;
        }
        AudioDeviceInfo best = null;
        for (AudioDeviceInfo device : audio.getAvailableCommunicationDevices()) {
            if (rank(device.getType()) > (best == null ? 0 : rank(best.getType()))) best = device;
        }
        if (best != null) audio.setCommunicationDevice(best);
        boolean plain = best != null && (wired(best.getType()) || best.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER);
        // The same device keeps its object, so the speaker isn't opened again for nothing.
        if (!plain) media = null; else if (media == null || media.getId() != best.getId()) media = best;
    }

    private static boolean wired(int type) {
        return type == AudioDeviceInfo.TYPE_WIRED_HEADSET || type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES || type == AudioDeviceInfo.TYPE_USB_HEADSET;
    }

    private static int rank(int type) {
        if (wired(type)) return 3;
        if (type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || type == AudioDeviceInfo.TYPE_BLE_HEADSET || type == AudioDeviceInfo.TYPE_HEARING_AID) return 2;
        return type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER ? 1 : 0;
    }
}
