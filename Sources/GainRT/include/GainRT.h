#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

typedef struct MBGain MBGain;
MBGain *MBGainCreate(float volume, double rate);
void MBGainSet(MBGain *state, float volume);
// Change redirection on the control queue, with the reader detached.
bool MBGainRedirect(MBGain *state, bool enabled);
// Single consumer on the sender queue.
void MBGainDiscard(MBGain *state);
unsigned MBGainReadPCM24(MBGain *state, uint8_t *destination, unsigned maxFrames);
bool MBGainOverflowed(MBGain *state);
unsigned MBGainMix(MBGain *s, float *mix, unsigned maxFrames);
void MBPackPCM24(const float *mix, uint8_t *dst, unsigned frames, float gain);
void MBGainFree(MBGain *state);
bool MBGainRender(MBGain *state, const AudioBufferList *input, AudioBufferList *output);
bool MBGainFaulted(MBGain *state);
unsigned MBGainCallbacks(MBGain *state);
OSStatus MBGainConnect(MBGain *state, AudioObjectID device, UInt32 inputs);
OSStatus MBGainDisconnect(MBGain *state);
#ifdef DEBUG
bool MBGainMarker(MBGain *state, bool muted);
#endif
