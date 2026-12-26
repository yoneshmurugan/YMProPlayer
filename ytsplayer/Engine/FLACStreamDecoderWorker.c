// FLACStreamDecoderWorker.c
// ytsplayer
//
// Background callback-backed libFLAC decoder worker for progressive HTTP streaming.
// Feeds decoded PCM into the SPSC ring buffer consumed by the CoreAudio IOProc.

#include "FLACStreamDecoderWorker.h"
#include "LockFreeRingBuffer.h"
#include "AudioEngineContext.h"

#include <FLAC/stream_decoder.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdatomic.h>
#include <stdio.h>

// Fast-start time-based prebuffer: ~0.5s for instant start, ~1.5s on rebuffer after underrun.
#define STREAM_UNDERRUN_FRAMES 4096

static size_t stream_prebuffer_frames(const AudioEngineContext *ctx, bool isRebuffer) {
    uint32_t sr = ctx->sampleRate > 0 ? ctx->sampleRate : 44100;
    size_t target = isRebuffer ? (size_t)sr + (size_t)(sr / 2) : (size_t)(sr / 2);
    size_t minFrames = 8192;
    size_t maxFrames = isRebuffer ? 196608 : 65536;
    if (ctx->ringBuffer && maxFrames > ctx->ringBuffer->capacityFrames / 2) {
        maxFrames = ctx->ringBuffer->capacityFrames / 2;
    }
    if (target < minFrames) target = minFrames;
    if (target > maxFrames) target = maxFrames;
    return target;
}

struct FLACStreamDecoderWorker {
    FLAC__StreamDecoder     *decoder;
    AudioEngineContext      *ctx;
    uint64_t                 totalLength;
    uint64_t                 readOffset;
    CloudStreamReadCallback  readCallback;
    void                    *callbackContext;
    dispatch_queue_t         queue;
    _Atomic bool             shouldStop;
    _Atomic bool             isReady;
    _Atomic bool             hasEverStarted;
    _Atomic bool             seekPending;
    _Atomic uint64_t         seekTarget;
};

// ── libFLAC Stream Callbacks ────────────────────────────────────────────────

static FLAC__StreamDecoderReadStatus stream_read_callback(
    const FLAC__StreamDecoder *decoder,
    FLAC__byte                 buffer[],
    size_t                    *bytes,
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    if (!w || !bytes || *bytes == 0) {
        return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
    }
    if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
        *bytes = 0;
        return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
    }
    if (w->totalLength > 0 && w->readOffset >= w->totalLength) {
        *bytes = 0;
        return FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
    }

    size_t toRead = *bytes;
    if (w->totalLength > 0 && w->readOffset + toRead > w->totalLength) {
        toRead = (size_t)(w->totalLength - w->readOffset);
    }

    int64_t n = w->readCallback(w->callbackContext, w->readOffset, toRead, (uint8_t *)buffer);
    if (n < 0) {
        *bytes = 0;
        return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
    }
    if (n == 0) {
        *bytes = 0;
        return FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
    }

    w->readOffset += (uint64_t)n;
    *bytes = (size_t)n;
    return FLAC__STREAM_DECODER_READ_STATUS_CONTINUE;
}

static FLAC__StreamDecoderSeekStatus stream_seek_callback(
    const FLAC__StreamDecoder *decoder,
    FLAC__uint64               absolute_byte_offset,
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    if (!w) return FLAC__STREAM_DECODER_SEEK_STATUS_ERROR;
    if (w->totalLength > 0 && absolute_byte_offset > w->totalLength) {
        return FLAC__STREAM_DECODER_SEEK_STATUS_ERROR;
    }
    w->readOffset = absolute_byte_offset;
    return FLAC__STREAM_DECODER_SEEK_STATUS_OK;
}

static FLAC__StreamDecoderTellStatus stream_tell_callback(
    const FLAC__StreamDecoder *decoder,
    FLAC__uint64              *absolute_byte_offset,
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    if (!w || !absolute_byte_offset) return FLAC__STREAM_DECODER_TELL_STATUS_ERROR;
    *absolute_byte_offset = w->readOffset;
    return FLAC__STREAM_DECODER_TELL_STATUS_OK;
}

static FLAC__StreamDecoderLengthStatus stream_length_callback(
    const FLAC__StreamDecoder *decoder,
    FLAC__uint64              *stream_length,
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    if (!w || !stream_length) return FLAC__STREAM_DECODER_LENGTH_STATUS_ERROR;
    if (w->totalLength == 0) return FLAC__STREAM_DECODER_LENGTH_STATUS_UNSUPPORTED;
    *stream_length = w->totalLength;
    return FLAC__STREAM_DECODER_LENGTH_STATUS_OK;
}

static FLAC__bool stream_eof_callback(
    const FLAC__StreamDecoder *decoder,
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    if (!w) return true;
    return (w->totalLength > 0 && w->readOffset >= w->totalLength);
}

static FLAC__StreamDecoderWriteStatus stream_write_callback(
    const FLAC__StreamDecoder *decoder,
    const FLAC__Frame         *frame,
    const FLAC__int32 *const   buffer[],
    void                      *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    AudioEngineContext *ctx = w->ctx;

    if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
        return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
    }

    size_t blocksize = frame->header.blocksize;
    uint32_t bitsPerSample = frame->header.bits_per_sample;
    uint32_t channels = frame->header.channels;
    if (bitsPerSample == 0 || bitsPerSample > 32) {
        return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
    }

    float scale = 1.0f / (float)(1ULL << (bitsPerSample - 1));
    uint32_t ratio = ctx->downsampleRatio;
    if (ratio < 1) ratio = 1;

    size_t outFrames = blocksize / ratio;
    if (outFrames == 0) {
        return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
    }

    float *interleavedBuffer = (float *)malloc(outFrames * 2 * sizeof(float));
    if (!interleavedBuffer) return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;

    for (size_t i = 0; i < outFrames; i++) {
        size_t inIndex = i * ratio;
        if (channels >= 2) {
            interleavedBuffer[i * 2]     = (float)buffer[0][inIndex] * scale;
            interleavedBuffer[i * 2 + 1] = (float)buffer[1][inIndex] * scale;
        } else {
            float sample = (float)buffer[0][inIndex] * scale;
            interleavedBuffer[i * 2]     = sample;
            interleavedBuffer[i * 2 + 1] = sample;
        }
    }

    size_t written = 0;
    while (written < outFrames) {
        if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed) ||
            atomic_load_explicit(&w->seekPending, memory_order_relaxed)) {
            free(interleavedBuffer);
            return atomic_load_explicit(&w->shouldStop, memory_order_relaxed)
                ? FLAC__STREAM_DECODER_WRITE_STATUS_ABORT
                : FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
        }
        size_t n = RingBuffer_Write(
            ctx->ringBuffer,
            interleavedBuffer + written * 2,
            outFrames - written
        );
        written += n;
        if (written < outFrames) {
            usleep(1000);
        }
    }

    free(interleavedBuffer);

    size_t available = RingBuffer_AvailableToRead(ctx->ringBuffer);
    bool isRebuffer = atomic_load_explicit(&w->hasEverStarted, memory_order_relaxed);
    size_t prebufferTarget = stream_prebuffer_frames(ctx, isRebuffer);

    if (atomic_load_explicit(&w->isReady, memory_order_relaxed)) {
        if (available < STREAM_UNDERRUN_FRAMES) {
            atomic_store_explicit(&w->isReady, false, memory_order_release);
            atomic_store_explicit(&ctx->isPlaying, false, memory_order_release);
        }
    } else {
        if (available >= prebufferTarget) {
            atomic_store_explicit(&w->isReady, true, memory_order_release);
            atomic_store_explicit(&w->hasEverStarted, true, memory_order_relaxed);
            atomic_store_explicit(&ctx->isPlaying, true, memory_order_release);
        }
    }

    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

static void stream_metadata_callback(
    const FLAC__StreamDecoder  *decoder,
    const FLAC__StreamMetadata *metadata,
    void                       *client_data
) {
    (void)decoder;
    struct FLACStreamDecoderWorker *w = (struct FLACStreamDecoderWorker *)client_data;
    AudioEngineContext *ctx = w->ctx;

    if (metadata->type == FLAC__METADATA_TYPE_STREAMINFO) {
        ctx->sampleRate = metadata->data.stream_info.sample_rate;
        ctx->bitDepth   = metadata->data.stream_info.bits_per_sample;
        ctx->channels   = metadata->data.stream_info.channels;
        atomic_store_explicit(
            &ctx->totalFrames,
            (uint64_t)metadata->data.stream_info.total_samples,
            memory_order_release
        );
    }
}

static void stream_error_callback(
    const FLAC__StreamDecoder     *decoder,
    FLAC__StreamDecoderErrorStatus status,
    void                          *client_data
) {
    (void)decoder;
    (void)client_data;
    fprintf(stderr, "[ytsplayer] FLAC stream decode error: %s\n",
            FLAC__StreamDecoderErrorStatusString[status]);
}

// ── Public API ──────────────────────────────────────────────────────────────

FLACStreamDecoderWorker *FLACStreamDecoder_Create(
    uint64_t                 totalLength,
    CloudStreamReadCallback  readCallback,
    void                    *callbackContext,
    AudioEngineContext      *ctx
) {
    if (!readCallback || !ctx) return NULL;

    struct FLACStreamDecoderWorker *w = calloc(1, sizeof(struct FLACStreamDecoderWorker));
    if (!w) return NULL;

    w->totalLength = totalLength;
    w->readOffset = 0;
    w->readCallback = readCallback;
    w->callbackContext = callbackContext;
    w->ctx = ctx;

    w->decoder = FLAC__stream_decoder_new();
    if (!w->decoder) {
        free(w);
        return NULL;
    }

    FLAC__stream_decoder_set_md5_checking(w->decoder, false);

    FLAC__StreamDecoderInitStatus initStatus = FLAC__stream_decoder_init_stream(
        w->decoder,
        stream_read_callback,
        stream_seek_callback,
        stream_tell_callback,
        stream_length_callback,
        stream_eof_callback,
        stream_write_callback,
        stream_metadata_callback,
        stream_error_callback,
        w
    );

    if (initStatus != FLAC__STREAM_DECODER_INIT_STATUS_OK) {
        fprintf(stderr, "[ytsplayer] FLAC stream init failed: %s\n",
                FLAC__StreamDecoderInitStatusString[initStatus]);
        FLAC__stream_decoder_delete(w->decoder);
        free(w);
        return NULL;
    }

    w->queue = dispatch_queue_create("com.ytsplayer.flac-stream-decoder", DISPATCH_QUEUE_SERIAL);
    atomic_store_explicit(&w->shouldStop, false, memory_order_relaxed);
    atomic_store_explicit(&w->isReady, false, memory_order_relaxed);
    atomic_store_explicit(&w->seekPending, false, memory_order_relaxed);
    atomic_store_explicit(&w->seekTarget, 0, memory_order_relaxed);

    // Synchronously parse STREAMINFO metadata (already in chunk 0 from fast-start open()).
    if (!FLAC__stream_decoder_process_until_end_of_metadata(w->decoder) || ctx->sampleRate == 0) {
        FLAC__stream_decoder_finish(w->decoder);
        FLAC__stream_decoder_delete(w->decoder);
        dispatch_release(w->queue);
        free(w);
        return NULL;
    }

    return w;
}

void FLACStreamDecoder_Start(FLACStreamDecoderWorker *worker) {
    if (!worker) return;
    struct FLACStreamDecoderWorker *w = worker;

    RingBuffer_Reset(w->ctx->ringBuffer);
    atomic_store_explicit(&w->ctx->currentFramePosition, 0, memory_order_seq_cst);
    atomic_store_explicit(&w->ctx->isPlaying, false, memory_order_seq_cst);
    atomic_store_explicit(&w->isReady, false, memory_order_relaxed);
    atomic_store_explicit(&w->hasEverStarted, false, memory_order_relaxed);
    atomic_store_explicit(&w->shouldStop, false, memory_order_relaxed);
    atomic_store_explicit(&w->seekPending, false, memory_order_relaxed);

    dispatch_async(w->queue, ^{
        while (!atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
            if (atomic_exchange_explicit(&w->seekPending, false, memory_order_acquire)) {
                uint64_t target = atomic_load_explicit(&w->seekTarget, memory_order_acquire);
                FLAC__stream_decoder_seek_absolute(w->decoder, target);
                if (FLAC__stream_decoder_get_state(w->decoder) == FLAC__STREAM_DECODER_END_OF_STREAM) {
                    FLAC__stream_decoder_flush(w->decoder);
                    FLAC__stream_decoder_seek_absolute(w->decoder, target);
                }
            }

            if (!FLAC__stream_decoder_process_single(w->decoder)) {
                break;
            }

            FLAC__StreamDecoderState state = FLAC__stream_decoder_get_state(w->decoder);
            if (state == FLAC__STREAM_DECODER_END_OF_STREAM) {
                // Flush partial short-track buffer so tracks shorter than prebuffer still play.
                if (!atomic_load_explicit(&w->isReady, memory_order_relaxed) &&
                    RingBuffer_AvailableToRead(w->ctx->ringBuffer) > 0 &&
                    !atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
                    atomic_store_explicit(&w->isReady, true, memory_order_release);
                    atomic_store_explicit(&w->ctx->isPlaying, true, memory_order_release);
                }
                break;
            }
            if (state == FLAC__STREAM_DECODER_ABORTED) {
                break;
            }
        }
    });
}

void FLACStreamDecoder_Stop(FLACStreamDecoderWorker *worker) {
    if (!worker) return;
    struct FLACStreamDecoderWorker *w = worker;
    atomic_store_explicit(&w->shouldStop, true, memory_order_release);
    dispatch_sync(w->queue, ^{ /* drain */ });
    atomic_store_explicit(&w->ctx->isPlaying, false, memory_order_release);
}

void FLACStreamDecoder_Destroy(FLACStreamDecoderWorker *worker) {
    if (!worker) return;
    struct FLACStreamDecoderWorker *w = worker;
    FLAC__stream_decoder_finish(w->decoder);
    FLAC__stream_decoder_delete(w->decoder);
    dispatch_release(w->queue);
    free(w);
}

bool FLACStreamDecoder_Seek(FLACStreamDecoderWorker *worker, uint64_t targetFrame) {
    if (!worker) return false;
    struct FLACStreamDecoderWorker *w = worker;
    atomic_store_explicit(&w->ctx->isPlaying, false, memory_order_release);
    RingBuffer_Reset(w->ctx->ringBuffer);
    atomic_store_explicit(&w->ctx->currentFramePosition, targetFrame, memory_order_release);
    atomic_store_explicit(&w->isReady, false, memory_order_relaxed);
    atomic_store_explicit(&w->seekTarget, targetFrame, memory_order_release);
    atomic_store_explicit(&w->seekPending, true, memory_order_release);
    return true;
}
