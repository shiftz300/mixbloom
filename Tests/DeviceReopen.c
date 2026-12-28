// Exercise the HAL lifecycle in one client process. No property writes, no input.
#include <CoreAudio/CoreAudio.h>
#include <unistd.h>
#include <stdio.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <stdlib.h>

static _Atomic unsigned callbacks;
static OSStatus silence(AudioDeviceID id, const AudioTimeStamp *now, const AudioBufferList *in,
                        const AudioTimeStamp *it, AudioBufferList *out, const AudioTimeStamp *ot, void *ctx) {
    if (!out) return noErr;
    for (UInt32 i=0; i<out->mNumberBuffers; ++i) {
        AudioBuffer *buffer = &out->mBuffers[i];
        if (buffer->mData) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
            atomic_fetch_add_explicit(&callbacks, 1, memory_order_relaxed);
        }
    }
    return noErr;
}

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    AudioDeviceID id = (AudioDeviceID)strtoul(argv[1], NULL, 10);
    AudioObjectPropertyAddress streams = { kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 0 };
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(id, &streams, 0, NULL, &bytes) != noErr || bytes) return 2;
    for (unsigned round=0; round<20; ++round) {
        AudioDeviceIOProcID proc = NULL;
        atomic_store(&callbacks, 0);
        uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        OSStatus err = AudioDeviceCreateIOProcID(id, silence, NULL, &proc);
        if (!err) err = AudioDeviceStart(id, proc);
        while (!err && !atomic_load(&callbacks) &&
                clock_gettime_nsec_np(CLOCK_MONOTONIC) - start < 1500000000) usleep(1000);
        double ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1000000.0;
        if (!err && !atomic_load(&callbacks)) err = -1;
        if (proc) {
            usleep(105000);
            OSStatus stopped = AudioDeviceStop(id, proc);
            OSStatus removed = AudioDeviceDestroyIOProcID(id, proc);
            if (!err) err = stopped ? stopped : removed;
        }
        printf("HAL %s %u %.2f ms status %d\n", argv[2], round+1, ms, (int)err);
        fflush(stdout);
        if (err) return 3;
        usleep(90000);
    }
}
