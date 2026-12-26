// ytsplayer-Bridging-Header.h
// ytsplayer
//
// Exposes C/C++ engine APIs to Swift.
// C++ headers must use extern "C" linkage (MetadataBridge.h already does this).

#ifndef ytsplayer_Bridging_Header_h
#define ytsplayer_Bridging_Header_h

// ── Lock-Free Ring Buffer (pure C) ────────────────────────────────────────
#include "LockFreeRingBuffer.h"

// ── Audio Engine Context (pure C) ─────────────────────────────────────────
#include "AudioEngineContext.h"

// ── Real-time IOProc (C linkage) ──────────────────────────────────────────
#include "AudioDeviceRenderCallback.h"

// ── FLAC Decoder Worker (C linkage) ───────────────────────────────────────
#include "FLACDecoderWorker.h"
#include "FLACStreamDecoderWorker.h"

// ── AV Decoder Worker (C linkage) ─────────────────────────────────────────
#include "AVDecoderWorker.h"
#include "AVStreamDecoderWorker.h"

// ── TagLib Metadata Bridge (C linkage from C++ impl) ──────────────────────
#include "MetadataBridge.h"

// ── Multichannel & Spatial Audio Engine (C linkage) ───────────────────────
#include "MultichannelRingBuffer.h"
#include "SpatialDownmix.h"
#include "MultichannelFLACDecoder.h"
#include "SpatialMixerRenderer.h"

#endif /* ytsplayer_Bridging_Header_h */
