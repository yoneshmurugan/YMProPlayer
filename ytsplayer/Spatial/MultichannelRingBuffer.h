// MultichannelRingBuffer.h
// ytsplayer
//
// Header-only Lock-Free Single-Producer Single-Consumer (SPSC) PLANAR float32
// ring buffer for multichannel / Spatial Audio playback (up to 12 channels).
//
// Constraints:
//   - capacityFrames MUST be a power of two
//   - channelCount MUST be in [1, MAX_MC_CHANNELS]
//   - Only ONE thread calls MCRingBuffer_Write (decoder background worker)
//   - Only ONE thread calls MCRingBuffer_Read  (CoreAudio / AUSpatialMixer render callback)
//   - No locks, no OS calls, no heap allocation in Write / Read / AvailableTo*
//   - Acquire/release memory ordering; compatible with C11, C++14/17, and Swift bridging header

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
#include <atomic>
#define MC_ATOMIC_SIZE_T std::atomic<size_t>
#define mc_atomic_init_size(ptr, val) std::atomic_init((ptr), (size_t)(val))
#define mc_atomic_load_size(ptr, order) std::atomic_load_explicit((ptr), (order))
#define mc_atomic_store_size(ptr, val, order) std::atomic_store_explicit((ptr), (size_t)(val), (order))
#define MC_ORDER_RELAXED std::memory_order_relaxed
#define MC_ORDER_ACQUIRE std::memory_order_acquire
#define MC_ORDER_RELEASE std::memory_order_release
#define MC_ORDER_SEQ_CST std::memory_order_seq_cst
#else
#include <stdatomic.h>
#define MC_ATOMIC_SIZE_T _Atomic size_t
#define mc_atomic_init_size(ptr, val) atomic_init((ptr), (size_t)(val))
#define mc_atomic_load_size(ptr, order) atomic_load_explicit((ptr), (order))
#define mc_atomic_store_size(ptr, val, order) atomic_store_explicit((ptr), (size_t)(val), (order))
#define MC_ORDER_RELAXED memory_order_relaxed
#define MC_ORDER_ACQUIRE memory_order_acquire
#define MC_ORDER_RELEASE memory_order_release
#define MC_ORDER_SEQ_CST memory_order_seq_cst
#endif

#define MAX_MC_CHANNELS 12

#ifdef __cplusplus
extern "C" {
#endif

/// Planar (non-interleaved) float32 SPSC ring buffer supporting up to MAX_MC_CHANNELS.
typedef struct MultichannelRingBuffer {
    float            *channels[MAX_MC_CHANNELS]; ///< Non-interleaved planes [ch][frame]
    uint32_t          channelCount;              ///< Allocated active channel count (1..MAX_MC_CHANNELS)
    size_t            capacityFrames;            ///< Frames per channel (power of two)
    MC_ATOMIC_SIZE_T  writeIndex;                ///< Monotonically increasing write frame cursor
    MC_ATOMIC_SIZE_T  readIndex;                 ///< Monotonically increasing read frame cursor
} MultichannelRingBuffer;

/// Create a new planar multichannel ring buffer.
/// Returns NULL if capacityFrames is not a non-zero power of two,
/// channelCount is outside [1, MAX_MC_CHANNELS], or allocation fails.
/// NOT real-time safe.
static inline MultichannelRingBuffer *MCRingBuffer_Create(size_t capacityFrames, uint32_t channelCount) {
    if (capacityFrames == 0 || (capacityFrames & (capacityFrames - 1)) != 0) {
        return NULL;
    }
    if (channelCount == 0 || channelCount > MAX_MC_CHANNELS) {
        return NULL;
    }

    MultichannelRingBuffer *rb = (MultichannelRingBuffer *)calloc(1, sizeof(MultichannelRingBuffer));
    if (!rb) return NULL;

    for (uint32_t c = 0; c < channelCount; c++) {
        rb->channels[c] = (float *)calloc(capacityFrames, sizeof(float));
        if (!rb->channels[c]) {
            for (uint32_t j = 0; j < c; j++) {
                free(rb->channels[j]);
            }
            free(rb);
            return NULL;
        }
    }

    rb->channelCount = channelCount;
    rb->capacityFrames = capacityFrames;
    mc_atomic_init_size(&rb->writeIndex, 0);
    mc_atomic_init_size(&rb->readIndex, 0);
    return rb;
}

/// Destroy a planar multichannel ring buffer.
/// NOT real-time safe.
static inline void MCRingBuffer_Destroy(MultichannelRingBuffer *rb) {
    if (!rb) return;
    for (uint32_t c = 0; c < MAX_MC_CHANNELS; c++) {
        if (rb->channels[c]) {
            free(rb->channels[c]);
            rb->channels[c] = NULL;
        }
    }
    free(rb);
}

/// Returns the number of frames currently available to read.
/// REAL-TIME SAFE.
static inline size_t MCRingBuffer_AvailableToRead(const MultichannelRingBuffer *rb) {
    if (!rb) return 0;
    size_t w = mc_atomic_load_size(&rb->writeIndex, MC_ORDER_ACQUIRE);
    size_t r = mc_atomic_load_size(&rb->readIndex,  MC_ORDER_RELAXED);
    return w - r;
}

/// Returns the number of frames currently available to write.
/// REAL-TIME SAFE.
static inline size_t MCRingBuffer_AvailableToWrite(const MultichannelRingBuffer *rb) {
    if (!rb) return 0;
    size_t w = mc_atomic_load_size(&rb->writeIndex, MC_ORDER_RELAXED);
    size_t r = mc_atomic_load_size(&rb->readIndex,  MC_ORDER_ACQUIRE);
    return rb->capacityFrames - (w - r);
}

/// Write up to `frames` planar float32 frames into the ring buffer.
/// Any channel in [0, rb->channelCount) that is missing (c >= srcChannelCount)
/// or has a NULL plane pointer is zero-filled. Extra source channels beyond
/// rb->channelCount are ignored.
/// Returns the number of frames actually written.
/// PRODUCER ONLY — REAL-TIME SAFE.
static inline size_t MCRingBuffer_Write(
    MultichannelRingBuffer *rb,
    const float *const     *srcChannels,
    uint32_t                srcChannelCount,
    size_t                  frames
) {
    if (!rb || frames == 0) return 0;

    size_t write     = mc_atomic_load_size(&rb->writeIndex, MC_ORDER_RELAXED);
    size_t read      = mc_atomic_load_size(&rb->readIndex,  MC_ORDER_ACQUIRE);
    size_t available = rb->capacityFrames - (write - read);
    size_t toWrite   = frames < available ? frames : available;
    if (toWrite == 0) return 0;

    size_t mask       = rb->capacityFrames - 1;
    size_t writePos   = write & mask;
    size_t firstChunk = rb->capacityFrames - writePos;
    if (firstChunk > toWrite) firstChunk = toWrite;
    size_t secondChunk = toWrite - firstChunk;

    for (uint32_t c = 0; c < rb->channelCount; c++) {
        float *dstPlane = rb->channels[c];
        const float *srcPlane = (srcChannels && c < srcChannelCount) ? srcChannels[c] : NULL;
        if (srcPlane) {
            memcpy(&dstPlane[writePos], &srcPlane[0], firstChunk * sizeof(float));
            if (secondChunk > 0) {
                memcpy(&dstPlane[0], &srcPlane[firstChunk], secondChunk * sizeof(float));
            }
        } else {
            memset(&dstPlane[writePos], 0, firstChunk * sizeof(float));
            if (secondChunk > 0) {
                memset(&dstPlane[0], 0, secondChunk * sizeof(float));
            }
        }
    }

    mc_atomic_store_size(&rb->writeIndex, write + toWrite, MC_ORDER_RELEASE);
    return toWrite;
}

/// Read up to `frames` planar float32 frames from the ring buffer.
/// Any destination channel in [rb->channelCount, dstChannelCount) is zero-filled.
/// NULL entries in dstChannels are safely skipped.
/// Returns the number of frames actually read (may be < frames on underrun).
/// CONSUMER ONLY — REAL-TIME SAFE: no heap alloc, no locks, no OS calls.
static inline size_t MCRingBuffer_Read(
    MultichannelRingBuffer *rb,
    float *const           *dstChannels,
    uint32_t                dstChannelCount,
    size_t                  frames
) {
    if (!rb || frames == 0) return 0;

    size_t read      = mc_atomic_load_size(&rb->readIndex,  MC_ORDER_RELAXED);
    size_t write     = mc_atomic_load_size(&rb->writeIndex, MC_ORDER_ACQUIRE);
    size_t available = write - read;
    size_t toRead    = frames < available ? frames : available;
    if (toRead == 0) return 0;

    size_t mask       = rb->capacityFrames - 1;
    size_t readPos    = read & mask;
    size_t firstChunk = rb->capacityFrames - readPos;
    if (firstChunk > toRead) firstChunk = toRead;
    size_t secondChunk = toRead - firstChunk;

    if (dstChannels) {
        for (uint32_t c = 0; c < dstChannelCount; c++) {
            float *dstPlane = dstChannels[c];
            if (!dstPlane) continue;

            if (c < rb->channelCount) {
                const float *srcPlane = rb->channels[c];
                memcpy(&dstPlane[0], &srcPlane[readPos], firstChunk * sizeof(float));
                if (secondChunk > 0) {
                    memcpy(&dstPlane[firstChunk], &srcPlane[0], secondChunk * sizeof(float));
                }
            } else {
                memset(&dstPlane[0], 0, toRead * sizeof(float));
            }
        }
    }

    mc_atomic_store_size(&rb->readIndex, read + toRead, MC_ORDER_RELEASE);
    return toRead;
}

/// Reset both cursors to zero.
/// Call ONLY when both producer and consumer are stopped/quiesced.
/// NOT real-time safe.
static inline void MCRingBuffer_Reset(MultichannelRingBuffer *rb) {
    if (!rb) return;
    mc_atomic_store_size(&rb->writeIndex, 0, MC_ORDER_SEQ_CST);
    mc_atomic_store_size(&rb->readIndex,  0, MC_ORDER_SEQ_CST);
}

#ifdef __cplusplus
}
#endif
