// FLACStreamDecoderWorker.h
// ytsplayer
//
// C-linkage API for progressive callback-backed libFLAC decoding (HTTP Range streams).
// Keeps local FLACDecoderWorker.c completely untouched.

#pragma once

#include <stdint.h>
#include <stdbool.h>
#include "AudioEngineContext.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Byte-range read callback supplied by CloudProgressiveStream.
/// Returns:
///   > 0 : exact bytes copied into outBuffer
///   = 0 : clean EOF reached at offset
///   < 0 : fatal I/O error or stream cancelled
typedef int64_t (*CloudStreamReadCallback)(
    void     *context,
    uint64_t  offset,
    size_t    requestedLength,
    uint8_t  *outBuffer
);

typedef struct FLACStreamDecoderWorker FLACStreamDecoderWorker;

/// Create a progressive FLAC stream decoder backed by `readCallback`.
/// Parses STREAMINFO immediately without requiring the entire file on disk.
/// Returns NULL on failure.
FLACStreamDecoderWorker *FLACStreamDecoder_Create(
    uint64_t                 totalLength,
    CloudStreamReadCallback  readCallback,
    void                    *callbackContext,
    AudioEngineContext      *ctx
);

/// Start decoding asynchronously on a background GCD serial queue.
void FLACStreamDecoder_Start(FLACStreamDecoderWorker *worker);

/// Signal the decoder to stop and wait for its GCD queue to drain.
/// Callers should cancel the backing stream BEFORE calling Stop so any blocked read returns immediately.
void FLACStreamDecoder_Stop(FLACStreamDecoderWorker *worker);

/// Free the decoder. Call only after FLACStreamDecoder_Stop has returned.
void FLACStreamDecoder_Destroy(FLACStreamDecoderWorker *worker);

/// Seek to a specific sample frame position within the stream.
bool FLACStreamDecoder_Seek(FLACStreamDecoderWorker *worker, uint64_t targetFrame);

#ifdef __cplusplus
}
#endif
