#include "GainRT.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_BOOL_LOCK_FREE == 2, "Lock-free atomics required");
struct MBGain {
    _Atomic(float) target;
    _Atomic(bool) invalid;
    _Atomic(unsigned) callbacks;
    float previous, current, step;
    unsigned ramp, remaining;
    UInt32 tapOffset;
#ifdef DEBUG
    _Atomic(bool) marker, mutedMarker;
#endif
    AudioObjectID device;
    AudioDeviceIOProcID proc;
};

static float clamp(float value) {
    return isfinite(value) ? fminf(1, fmaxf(0, value)) : 0;
}

MBGain *MBGainCreate(float volume, double rate) {
    if (!(rate > 0 && rate <= 1000000)) return NULL;
    MBGain *s = calloc(1, sizeof(*s));
    if (s) {
        s->target = s->previous = s->current = clamp(volume);
        s->ramp = (unsigned)fmax(1, rate * 0.005);
    }
    return s;
}

void MBGainFree(MBGain *s) { free(s); }
void MBGainSet(MBGain *s, float value) { atomic_store_explicit(&s->target, clamp(value), memory_order_relaxed); }
bool MBGainFaulted(MBGain *s) { return atomic_load(&s->invalid); }
unsigned MBGainCallbacks(MBGain *s) { return atomic_load_explicit(&s->callbacks, memory_order_relaxed); }

// Only the trailing stream is the process tap. Never read hardware inputs.
static bool stereo(const AudioBufferList *list, unsigned offset, float **left, float **right,
                   unsigned *stride, unsigned *frames) {
    if (!list || list->mNumberBuffers <= offset) return false;
    const AudioBuffer *first = &list->mBuffers[offset];
    unsigned count = list->mNumberBuffers - offset;
    if (!first->mData || !first->mDataByteSize || count > 2) return false;
    if (count == 1 && first->mNumberChannels == 2) {
        *stride = 2;
        *left = first->mData;
        *right = *left + 1;
    } else if (count == 2 && first->mNumberChannels == 1 && first[1].mNumberChannels == 1 &&
               first[1].mData && first[1].mDataByteSize == first->mDataByteSize) {
        *stride = 1;
        *left = first->mData;
        *right = first[1].mData;
    } else return false;
    *frames = first->mDataByteSize / (sizeof(float) * *stride);
    return first->mDataByteSize % (sizeof(float) * *stride) == 0;
}

bool MBGainRender(MBGain *s, const AudioBufferList *in, AudioBufferList *out) {
    float *il, *ir, *ol, *or;
    // HAL can leave a non-null zero-filled buffer for disabled streams.
    unsigned is, os, n, m, index = s->tapOffset;
    if (!stereo(in, index, &il, &ir, &is, &n) ||
        !stereo(out, 0, &ol, &or, &os, &m) || n != m) {
        if (out) for (unsigned i = 0; i < out->mNumberBuffers; i++) {
            const AudioBuffer *b = &out->mBuffers[i];
            if (b->mData) memset(b->mData, 0, b->mDataByteSize);
        }
        atomic_store(&s->invalid, true);
        return false;
    }
    float target = atomic_load_explicit(&s->target, memory_order_relaxed);
    if (target != s->previous) {
        s->previous = target;
        s->remaining = s->ramp;
        s->step = (target - s->current) / s->ramp;
    }
    for (unsigned i = 0; i < n; i++) {
        if (s->remaining) s->current = --s->remaining ? s->current + s->step : target;
        ol[i*os] = s->current == 0 ? 0 : il[i*is] * s->current;
        or[i*os] = s->current == 0 ? 0 : ir[i*is] * s->current;
    }
#ifdef DEBUG
    if (fabsf(il[0]) == 0x1p-18f && ir[0] == -il[0] * 0.5f) {
        if (target == 0.4f && ol[0] == il[0]*target && or[0] == ir[0]*target) atomic_store(&s->marker, true);
        if (target == 0 && ol[0] == 0 && or[0] == 0) atomic_store(&s->mutedMarker, true);
    }
#endif
    atomic_fetch_add_explicit(&s->callbacks, 1, memory_order_relaxed);
    return true;
}

static OSStatus render(AudioDeviceID device, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *it, AudioBufferList *out, const AudioTimeStamp *ot, void *ctx) {
    MBGainRender(ctx, in, out);
    return noErr;
}

OSStatus MBGainConnect(MBGain *s, AudioObjectID device, UInt32 inputs) {
    if (!inputs || inputs > 512) return kAudioHardwareBadStreamError;
    s->tapOffset = inputs - 1;
    s->device = device;
    OSStatus status = AudioDeviceCreateIOProcID(device, render, s, &s->proc);
    if (status != noErr) return status;
    if (inputs > 1) {
        AudioObjectPropertyAddress address = { kAudioDevicePropertyIOProcStreamUsage,
            kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain };
        UInt32 size = (UInt32)(offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + inputs * sizeof(UInt32));
        AudioHardwareIOProcStreamUsage *usage = calloc(1, size);
        if (!usage) return kAudioHardwareUnspecifiedError;
        usage->mIOProc = (void *)s->proc;
        usage->mNumberStreams = inputs;
        usage->mStreamIsOn[inputs-1] = 1;
        status = AudioObjectSetPropertyData(device, &address, 0, NULL, size, usage);
        free(usage);
        if (status != noErr) return status;
    }
    return AudioDeviceStart(device, s->proc);
}

OSStatus MBGainDisconnect(MBGain *s) {
    if (!s->proc) return noErr;
    AudioDeviceStop(s->device, s->proc);
    OSStatus status = AudioDeviceDestroyIOProcID(s->device, s->proc);
    if (!status) s->proc = NULL;
    return status;
}

#ifdef DEBUG
bool MBGainMarker(MBGain *s, bool muted) {
    return muted ? atomic_load(&s->mutedMarker) : atomic_load(&s->marker);
}
#endif
