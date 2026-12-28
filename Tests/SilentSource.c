// Lives only in the test bundle. Output goes to the explicitly supplied output device.
#include <AudioToolbox/AudioToolbox.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void supply(void *context, AudioQueueRef queue, AudioQueueBufferRef b) {
    // A sub-audible digital marker (-108 dBFS), only on the virtual test output.
    float *samples = b->mAudioData;
    for (size_t i=0; i<b->mAudioDataBytesCapacity / sizeof(float); ++i) {
        samples[i] = context ? 0.0f : ((i/32) & 1 ? -1.f : 1.f) * (i % 2 ? -0x1p-19f : 0x1p-18f);
    }
    b->mAudioDataByteSize = b->mAudioDataBytesCapacity;
    AudioQueueEnqueueBuffer(queue, b, 0, NULL);
}
int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) return 1;
    void *silent = argc == 3 ? argv : NULL;
    CFStringRef uid = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
    AudioStreamBasicDescription f = {silent ? atof(argv[2]) : 44100, kAudioFormatLinearPCM,
        kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
    AudioQueueRef q;
    if (AudioQueueNewOutput(&f, supply, silent, NULL, NULL, 0, &q)) return 2;
    if (AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid))) return 3;
    CFRelease(uid);
    for (int i = 0; i < 4; ++i) {
        AudioQueueBufferRef b;
        if (AudioQueueAllocateBuffer(q, 4096, &b)) return 4;
        supply(silent, q, b);
    }
    if (AudioQueueStart(q, NULL)) return 5;
    const char *duration = getenv("MIXBLOOM_SOAK_SECONDS");
    unsigned seconds = duration ? (unsigned)strtoul(duration, NULL, 10) : 0;
    if (seconds > 300) seconds = 300;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, silent ? 940 : 95 + seconds * 2, false);
    AudioQueueDispose(q, true);
}
