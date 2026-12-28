#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

typedef struct MBGain MBGain;
MBGain *MBGainCreate(float volume, double rate);
void MBGainSet(MBGain *state, float volume);
void MBGainFree(MBGain *state);
bool MBGainRender(MBGain *state, const AudioBufferList *input, AudioBufferList *output);
bool MBGainFaulted(MBGain *state);
unsigned MBGainCallbacks(MBGain *state);
OSStatus MBGainConnect(MBGain *state, AudioObjectID device, UInt32 inputs);
OSStatus MBGainDisconnect(MBGain *state);
#ifdef DEBUG
bool MBGainMarker(MBGain *state, bool muted);
#endif
