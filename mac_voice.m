// The system's voice unit: the default microphone and speakers together, without the echo. 48 kHz mono s16 both ways.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>

enum { RATE = 48000, HEARD = RATE * 2, QUEUED = RATE / 2, SLICE = 4096 };

// One thread puts, one takes.
typedef struct { int16_t *data; size_t size; atomic_size_t put, taken; } Ring;

static int16_t heard_data[HEARD], queued_data[QUEUED], slice[SLICE];
static Ring heard = {heard_data, HEARD, 0, 0}, queued = {queued_data, QUEUED, 0, 0};
static AudioUnit unit;
static dispatch_semaphore_t more;
static CFAbsoluteTime last;

static size_t put(Ring *r, const int16_t *pcm, size_t n) {
    size_t at = atomic_load_explicit(&r->put, memory_order_relaxed);
    n = MIN(n, r->size - (at - atomic_load_explicit(&r->taken, memory_order_acquire)));
    for (size_t i = 0; i < n; i++) r->data[(at + i) % r->size] = pcm[i];
    atomic_store_explicit(&r->put, at + n, memory_order_release);
    return n;
}

static size_t take(Ring *r, int16_t *pcm, size_t n) {
    size_t at = atomic_load_explicit(&r->taken, memory_order_relaxed);
    n = MIN(n, atomic_load_explicit(&r->put, memory_order_acquire) - at);
    for (size_t i = 0; i < n; i++) pcm[i] = r->data[(at + i) % r->size];
    atomic_store_explicit(&r->taken, at + n, memory_order_release);
    return n;
}

static OSStatus hear(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *unused) {
    (void)ctx; (void)unused;
    if (n > SLICE) return kAudioUnitErr_TooManyFramesToProcess;
    AudioBufferList list = {1, {{1, n * 2, slice}}};
    OSStatus status = AudioUnitRender(unit, flags, time, bus, n, &list);
    if (status == noErr) { put(&heard, slice, n); dispatch_semaphore_signal(more); }
    return status;
}

static OSStatus speak(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *list) {
    (void)ctx; (void)time; (void)bus;
    int16_t *out = list->mBuffers[0].mData;
    size_t got = take(&queued, out, n);
    memset(out + got, 0, (n - got) * 2);
    if (!got) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

static BOOL allowed(void) {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status != AVAuthorizationStatusNotDetermined) return status == AVAuthorizationStatusAuthorized;
    __block BOOL yes = NO;
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) { yes = granted; dispatch_semaphore_signal(answered); }];
    dispatch_semaphore_wait(answered, DISPATCH_TIME_FOREVER);
    return yes;
}

void platform_voice_close(void) {
    if (!unit) return;
    AudioOutputUnitStop(unit);
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
    unit = NULL;
}

// 1 once both run, 0 when they can't, -1 when the owner doesn't allow the microphone.
int32_t platform_voice_open(void) {
    @autoreleasepool {
        if (!allowed()) return -1;
        platform_voice_close();
        AudioComponentDescription kind = {kAudioUnitType_Output, kAudioUnitSubType_VoiceProcessingIO, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent component = AudioComponentFindNext(NULL, &kind);
        if (!component || AudioComponentInstanceNew(component, &unit) != noErr) { unit = NULL; return 0; }
        atomic_store(&heard.put, 0); atomic_store(&heard.taken, 0);
        atomic_store(&queued.put, 0); atomic_store(&queued.taken, 0);
        more = dispatch_semaphore_create(0);
        AudioStreamBasicDescription format = {RATE, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 2, 1, 2, 1, 16, 0};
        AURenderCallbackStruct input = {hear, NULL}, output = {speak, NULL};
        UInt32 most = SLICE;
        // Bus 1 is the microphone and bus 0 the speakers.
        BOOL ok = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, sizeof format) == noErr &&
            AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, sizeof format) == noErr &&
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &input, sizeof input) == noErr &&
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &output, sizeof output) == noErr &&
            AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most) == noErr &&
            AudioUnitInitialize(unit) == noErr && AudioOutputUnitStart(unit) == noErr;
        if (!ok) { platform_voice_close(); return 0; }
        last = CFAbsoluteTimeGetCurrent();
        return 1;
    }
}

// Bytes heard, 0 when nothing came in time, -1 once the microphone sends nothing at all.
int64_t platform_voice_read(uint8_t *out, size_t size, uint32_t ms) {
    if (!unit) return -1;
    size_t n = take(&heard, (int16_t *)out, size / 2);
    if (!n) {
        dispatch_semaphore_wait(more, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC));
        n = take(&heard, (int16_t *)out, size / 2);
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (n) last = now;
    return n ? (int64_t)n * 2 : now - last > 3 ? -1 : 0;
}

uint64_t platform_voice_write(const uint8_t *pcm, size_t size) { return put(&queued, (const int16_t *)pcm, size / 2) * 2; }
