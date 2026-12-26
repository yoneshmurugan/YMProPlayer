// AVStreamDecoderWorker.h
// ytsplayer
//
// C-linkage API for progressive callback-backed CoreAudio ExtAudioFile decoding
// (M4A / ALAC / AAC / MP3 / WAV / AIFF / CAF over HTTP Range streams).

#pragma once

#include <stdint.h>
#include <stdbool.h>
#include "AudioEngineContext.h"
#include "FLACStreamDecoderWorker.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AVStreamDecoderWorker AVStreamDecoderWorker;

/// Create a progressive AudioToolbox stream decoder backed by `readCallback`.
/// `fileTypeHint` is an optional FourCC AudioFileTypeID (e.g. 'm4af', 'MP3 ', 'WAVE'); pass 0 for auto.
AVStreamDecoderWorker *AVStreamDecoder_Create(
    uint64_t                 totalLength,
    uint32_t                 fileTypeHint,
    CloudStreamReadCallback  readCallback,
    void                    *callbackContext,
    AudioEngineContext      *ctx
);

void AVStreamDecoder_Start(AVStreamDecoderWorker *worker);
void AVStreamDecoder_Stop(AVStreamDecoderWorker *worker);
void AVStreamDecoder_Destroy(AVStreamDecoderWorker *worker);
bool AVStreamDecoder_Seek(AVStreamDecoderWorker *worker, uint64_t targetFrame);

#ifdef __cplusplus
}
#endif
