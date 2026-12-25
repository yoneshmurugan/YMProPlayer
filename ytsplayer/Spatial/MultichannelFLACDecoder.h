// MultichannelFLACDecoder.h
// ytsplayer
//
// C-linkage API for the background libFLAC multichannel decoder (up to 8 channels per FLAC spec).
// Decodes directly into a planar float32 MultichannelRingBuffer (capacity up to 12 channels)
// in canonical CoreAudio channel order (MPEG_5_1_A: L,R,C,LFE,Ls,Rs; MPEG_7_1_C: L,R,C,LFE,Ls,Rs,Rls,Rrs).
// Safe to import from the Swift bridging header.

#pragma once

#include <stdbool.h>
#include <stdint.h>
#include "MultichannelRingBuffer.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque multichannel FLAC decoder handle.
typedef struct MultichannelFLACDecoder MultichannelFLACDecoder;

/// Create a multichannel FLAC decoder targeting `ringBuffer` (caller retains ownership).
/// Synchronously parses STREAMINFO and VORBIS_COMMENT metadata (including
/// WAVEFORMATEXTENSIBLE_CHANNEL_MASK if present).
/// Returns NULL on failure or if channelCount is outside [1, 8] (FLAC spec max).
MultichannelFLACDecoder *MultichannelFLACDecoder_Create(
    const char             *filePath,
    MultichannelRingBuffer *ringBuffer
);

/// Start asynchronous decoding on a background serial GCD queue.
/// Safe to call when stopped or after seek. Idempotent if already running.
void MultichannelFLACDecoder_Start(MultichannelFLACDecoder *decoder);

/// Signal the decoder to stop and wait synchronously for the background worker to exit.
/// Does NOT destroy the decoder or the ring buffer.
void MultichannelFLACDecoder_Stop(MultichannelFLACDecoder *decoder);

/// Stop (if running) and free the decoder. Does NOT free `ringBuffer`.
void MultichannelFLACDecoder_Destroy(MultichannelFLACDecoder *decoder);

/// Race-free seek to `targetFrame`.
/// Briefly pauses the worker loop, resets `ringBuffer`, flushes libFLAC if needed,
/// seeks to `targetFrame`, and resumes decoding if it was running before the call.
/// Returns true if libFLAC reported seek success.
bool MultichannelFLACDecoder_Seek(MultichannelFLACDecoder *decoder, uint64_t targetFrame);

/// Metadata accessors (valid immediately after MultichannelFLACDecoder_Create succeeds).
uint32_t MultichannelFLACDecoder_GetSampleRate(const MultichannelFLACDecoder *decoder);
uint32_t MultichannelFLACDecoder_GetBitDepth(const MultichannelFLACDecoder *decoder);
uint32_t MultichannelFLACDecoder_GetChannelCount(const MultichannelFLACDecoder *decoder);
uint64_t MultichannelFLACDecoder_GetTotalFrames(const MultichannelFLACDecoder *decoder);
/// Returns the CoreAudio AudioChannelLayoutTag value (e.g. kAudioChannelLayoutTag_MPEG_5_1_A).
uint32_t MultichannelFLACDecoder_GetChannelLayoutTag(const MultichannelFLACDecoder *decoder);
/// True once libFLAC has reached END_OF_STREAM (buffered frames may still remain in ringBuffer).
bool MultichannelFLACDecoder_IsEOF(const MultichannelFLACDecoder *decoder);
/// True if a fatal decode or seek error occurred.
bool MultichannelFLACDecoder_HasError(const MultichannelFLACDecoder *decoder);

#ifdef __cplusplus
}
#endif
