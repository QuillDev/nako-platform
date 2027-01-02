# Android voice

`VoiceCall` is the microphone and speaker together for a conversation, as 48 kHz mono s16, with the phone's echo canceller. It is the Android half of `voice.blood`, for API 29 and up.

Compile `src` with the app and add this to its manifest:

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE" />
<service android:name="moe.quill.platform.VoiceService" android:exported="false" android:foregroundServiceType="microphone" />
```

Ask for the microphone before `open`, and open while the app is on the screen. The conversation then goes on in other apps and with the screen locked, under the notification `open` was given. Swiping the app away ends it.

 Call everything from one thread and read without pause: each read also plays the next sound.

It uses a headset when one is connected and the loudspeaker otherwise, and follows changes during the call. Before Android 12 that means wired headsets only. From Android 12 on, the loudspeaker and wired headsets play as media, without the processing of phone calls. While `VoiceCall.playsMedia()`, send the volume keys to `STREAM_MUSIC`. A phone call holds the conversation in silence until it ends.
