#include "GainRT.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_BOOL_LOCK_FREE == 2, "Lock-free atomics required");
// Single producer (IOProc), single consumer (Bluetooth sender). Indices
// wrap modulo 2^32. The power-of-two capacity also divides that modulus.
enum { fifoFrames = 16384 };
typedef struct {
    _Atomic(unsigned) read, write, chunk;
    _Atomic(bool) overflow;
    unsigned primedFrames; // sender only, reset while detached or on discard
    float samples[fifoFrames][2];
} PCMQueue;

struct MBGain {
    PCMQueue *fifo;
    _Atomic(bool) redirect;
    _Atomic(float) target;
    _Atomic(bool) invalid;
    _Atomic(unsigned) callbacks;
    float previous, current, step;
    unsigned ramp, remaining, jitterFrames, primeFrames;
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
        s->jitterFrames = (unsigned)(rate * 0.040);
        s->primeFrames = (unsigned)(rate * 0.010);
    }
    return s;
}

void MBGainFree(MBGain *s) {
    if (s) free(s->fifo);
    free(s);
}

bool MBGainRedirect(MBGain *s, bool enabled) {
    if (enabled && !s->fifo) {
        s->fifo = calloc(1, sizeof(*s->fifo));
        if (!s->fifo) return false;
    }
    // Retain the allocation until IOProc destruction so a concurrent render
    // can finish. The consumer skips queued frames on the next activation.
    if (enabled) {
        s->fifo->primedFrames = 0;
        atomic_store(&s->fifo->read, atomic_load(&s->fifo->write));
        atomic_store(&s->fifo->overflow, false);
    }
    atomic_store_explicit(&s->redirect, enabled, memory_order_release);
    return true;
}

void MBGainDiscard(MBGain *s) {
    PCMQueue *q = s->fifo;
    if (q) {
        q->primedFrames = 0;
        atomic_store(&q->overflow, false);
        atomic_store(&q->read, atomic_load(&q->write));
    }
}

bool MBGainOverflowed(MBGain *s) { return s->fifo && atomic_load(&s->fifo->overflow); }

void MBPackPCM24(const float *mix, uint8_t *dst, unsigned frames, float gain) {
    gain = clamp(gain);
    for (unsigned i=0; i<frames*2; ++i) {
        float x = isfinite(mix[i]) ? mix[i]*gain : 0;
        uint32_t word = (uint32_t)(int32_t)lrintf(fminf(8388607, fmaxf(-8388608, x*8388608)));
        *dst++ = word; *dst++ = word >> 8; *dst++ = word >> 16;
    }
}

// Accumulate on the Bluetooth sender queue, after each application's gain ramp.
// Only the final sum is converted to the encoder's interleaved PCM format.
static unsigned consume(MBGain *s, uint8_t *dst, float *mix, unsigned maxFrames) {
    PCMQueue *q = s->fifo;
    if (!q || (!dst && !mix) || !atomic_load(&s->redirect)) return 0;
    // Only the consumer advances read. If the producer ran out of space,
    // the entire unread region predates the gap. Resume at the live edge.
    if (atomic_load_explicit(&q->overflow, memory_order_acquire)) {
        MBGainDiscard(s);
        return 0;
    }
    unsigned r = atomic_load_explicit(&q->read, memory_order_relaxed);
    unsigned available = atomic_load_explicit(&q->write, memory_order_acquire) - r;
    // A single large Core Audio callback is not a backlog.
    unsigned chunk = atomic_load_explicit(&q->chunk, memory_order_relaxed);
    // Direct Bluetooth mixes on a 5 ms timer independent of the HAL callback.
    // Leave two ticks in the existing FIFO at startup, not a new wait on
    // every short read. A large callback must still have room to arrive.
    if (mix && available && q->primedFrames < s->primeFrames) {
        if (available + chunk <= fifoFrames && available <= chunk + s->jitterFrames) {
            q->primedFrames += maxFrames;
            return 0;
        }
        q->primedFrames = s->primeFrames;
    }
    if (available > chunk + s->jitterFrames) {
        r += available - chunk;
        available = chunk;
    }
    unsigned n = available < maxFrames ? available : maxFrames;
    for (unsigned i=0; i<n; ++i) {
        const float *frame = q->samples[(r+i) % fifoFrames];
        if (mix) {
            mix[i*2] += frame[0];
            mix[i*2+1] += frame[1];
        } else {
            MBPackPCM24(frame, dst + i*6, 1, 1);
        }
    }
    atomic_store_explicit(&q->read, r+n, memory_order_release);
    return n;
}
unsigned MBGainReadPCM24(MBGain *s, uint8_t *dst, unsigned maxFrames) {
    return consume(s, dst, NULL, maxFrames);
}
unsigned MBGainMix(MBGain *s, float *mix, unsigned maxFrames) {
    return consume(s, NULL, mix, maxFrames);
}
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
    PCMQueue *q = atomic_load_explicit(&s->redirect, memory_order_acquire) ? s->fifo : NULL;
    unsigned w = 0;
    if (q) {
        w = atomic_load_explicit(&q->write, memory_order_relaxed);
        unsigned used = w - atomic_load_explicit(&q->read, memory_order_acquire);
        if (used > fifoFrames || n > fifoFrames - used) {
            // Keep routing muted locally until the coordinator explicitly
            // detaches the sender. Never spill a blocked stream to speakers.
            atomic_store_explicit(&q->overflow, true, memory_order_release);
            for (unsigned i=0; i<out->mNumberBuffers; ++i) {
                AudioBuffer *b = &out->mBuffers[i];
                memset(b->mData, 0, b->mDataByteSize);
            }
            atomic_fetch_add_explicit(&s->callbacks, 1, memory_order_relaxed);
            return true;
        }
    }
    for (unsigned i = 0; i < n; i++) {
        if (s->remaining) s->current = --s->remaining ? s->current + s->step : target;
        float left = s->current == 0 ? 0 : il[i*is] * s->current;
        float right = s->current == 0 ? 0 : ir[i*is] * s->current;
        if (q) {
            float *frame = q->samples[(w+i) % fifoFrames];
            frame[0] = left;
            frame[1] = right;
            ol[i*os] = or[i*os] = 0;
        } else {
            ol[i*os] = left;
            or[i*os] = right;
        }
    }
    if (q) {
        atomic_store_explicit(&q->chunk, n, memory_order_relaxed);
        atomic_store_explicit(&q->write, w+n, memory_order_release);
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
