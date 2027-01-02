# Android voice

`VoiceCall` is the microphone and speaker together for a conversation, as 48 kHz mono s16, with the phone's echo canceller. It is the Android half of `voice.blood`, for API 29 and up.

Compile `src` with the app. The manifest needs `RECORD_AUDIO` and `MODIFY_AUDIO_SETTINGS`, and the app asks for the microphone before `open`. Call everything from one thread and read without pause: each read also plays the next sound.

It uses a headset when one is connected and the loudspeaker otherwise, and follows changes during the call. Before Android 12 that means wired headsets only. A phone call holds the conversation in silence until it ends.
