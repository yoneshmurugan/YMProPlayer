// MultichannelFLACDecoder.c
// ytsplayer
//
// Background libFLAC multichannel stream decoder worker (up to 8 channels per FLAC spec).
// Maps FLAC / WAVEFORMATEXTENSIBLE channel order into canonical CoreAudio order:
//   5.1 -> kAudioChannelLayoutTag_MPEG_5_1_A  (L, R, C, LFE, Ls, Rs)
//   6.1 -> kAudioChannelLayoutTag_MPEG_6_1_A  (L, R, C, LFE, Ls, Rs, Cs)
//   7.1 -> kAudioChannelLayoutTag_MPEG_7_1_C  (L, R, C, LFE, Ls, Rs, Rls, Rrs)

#include "MultichannelFLACDecoder.h"

#include <FLAC/stream_decoder.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#define MAX_FLAC_CHANNELS 8

// CoreAudio AudioChannelLayoutTag constants (avoids pulling AudioToolbox into pure C header)
enum {
    MC_LAYOUT_MONO         = (100U << 16) | 1,
    MC_LAYOUT_STEREO       = (101U << 16) | 2,
    MC_LAYOUT_QUAD         = (108U << 16) | 4,
    MC_LAYOUT_MPEG_3_0_A   = (113U << 16) | 3,
    MC_LAYOUT_MPEG_5_0_A   = (117U << 16) | 5,
    MC_LAYOUT_MPEG_5_1_A   = (121U << 16) | 6,
    MC_LAYOUT_MPEG_6_1_A   = (125U << 16) | 7,
    MC_LAYOUT_MPEG_7_1_C   = (128U << 16) | 8,
    MC_LAYOUT_ATMOS_5_1_4  = (195U << 16) | 10,
    MC_LAYOUT_ATMOS_7_1_4  = (192U << 16) | 12,
};

struct MultichannelFLACDecoder {
    FLAC__StreamDecoder    *decoder;
    MultichannelRingBuffer *ringBuffer;
    dispatch_queue_t        queue;

    uint32_t                sampleRate;
    uint32_t                bitDepth;
    uint32_t                channelCount;
    uint64_t                totalFrames;
    uint32_t                channelLayoutTag;
    uint32_t                waveChannelMask;
    bool                    hasWaveChannelMask;

    /// Maps FLAC frame channel index [srcCh] -> canonical output slot [dstCh].
    uint32_t                channelMap[MAX_MC_CHANNELS];

    /// Reusable planar scratch buffers (background thread only).
    float                  *scratch[MAX_MC_CHANNELS];
    size_t                  scratchCapacity;

    _Atomic bool            shouldStop;
    _Atomic bool            seekInterrupt;
    _Atomic bool            inSeek;
    _Atomic bool            isRunning;
    _Atomic bool            isEOF;
    _Atomic bool            hasError;
};

static uint32_t canonical_layout_tag_for_channels(uint32_t ch) {
    switch (ch) {
        case 1:  return MC_LAYOUT_MONO;
        case 2:  return MC_LAYOUT_STEREO;
        case 3:  return MC_LAYOUT_MPEG_3_0_A;
        case 4:  return MC_LAYOUT_QUAD;
        case 5:  return MC_LAYOUT_MPEG_5_0_A;
        case 6:  return MC_LAYOUT_MPEG_5_1_A;
        case 7:  return MC_LAYOUT_MPEG_6_1_A;
        case 8:  return MC_LAYOUT_MPEG_7_1_C;
        case 10: return MC_LAYOUT_ATMOS_5_1_4;
        case 12: return MC_LAYOUT_ATMOS_7_1_4;
        default: return 0;
    }
}

/// Assigns speaker bit priorities matching CoreAudio canonical channel orders
/// (e.g. for 7.1/7.1.4: SL/SR precede BL/BR). Lower rank appears earlier.
static int speaker_rank_for_bit(uint32_t bit) {
    switch (bit) {
        case 0x00001: return 0;   // FL  (L)
        case 0x00002: return 1;   // FR  (R)
        case 0x00004: return 2;   // FC  (C)
        case 0x00008: return 3;   // LFE
        case 0x00200: return 4;   // SL  (Ls)
        case 0x00400: return 5;   // SR  (Rs)
        case 0x00010: return 6;   // BL  (Rls)
        case 0x00020: return 7;   // BR  (Rrs)
        case 0x00100: return 8;   // BC  (Cs)
        case 0x01000: return 9;   // TFL (Vhl)
        case 0x04000: return 10;  // TFR (Vhr)
        case 0x08000: return 11;  // TBL (Ltr)
        case 0x20000: return 12;  // TBR (Rtr)
        case 0x02000: return 13;  // TFC
        case 0x10000: return 14;  // TBC
        case 0x00040: return 15;  // FLC
        case 0x00080: return 16;  // FRC
        case 0x00800: return 17;  // TC
        default:      return 100;
    }
}

static void build_channel_map(MultichannelFLACDecoder *w) {
    uint32_t ch = w->channelCount;
    for (uint32_t i = 0; i < MAX_MC_CHANNELS; i++) {
        w->channelMap[i] = i;
    }
    w->channelLayoutTag = canonical_layout_tag_for_channels(ch);

    if (w->hasWaveChannelMask && ch > 0 && ch <= MAX_MC_CHANNELS) {
        // WAVEFORMATEXTENSIBLE stores active channels sorted by ascending bit position.
        uint32_t bits[MAX_MC_CHANNELS];
        uint32_t count = 0;
        for (uint32_t b = 0; b < 32 && count < MAX_MC_CHANNELS; b++) {
            uint32_t bit = (1U << b);
            if (w->waveChannelMask & bit) {
                bits[count++] = bit;
            }
        }
        if (count == ch) {
            // Stable rank sort of indices 0..ch-1 by canonical CoreAudio rank.
            uint32_t order[MAX_MC_CHANNELS];
            for (uint32_t i = 0; i < ch; i++) order[i] = i;
            for (uint32_t i = 0; i < ch; i++) {
                for (uint32_t j = i + 1; j < ch; j++) {
                    if (speaker_rank_for_bit(bits[order[j]]) < speaker_rank_for_bit(bits[order[i]])) {
                        uint32_t tmp = order[i];
                        order[i] = order[j];
                        order[j] = tmp;
                    }
                }
            }
            for (uint32_t dst = 0; dst < ch; dst++) {
                uint32_t src = order[dst];
                w->channelMap[src] = dst;
            }
            return;
        }
    }

    // Default FLAC specification channel orders when no mask overrides them.
    if (ch == 7) {
        // FLAC 7ch: FL, FR, FC, LFE, BC, SL, SR -> MPEG_6_1_A: L, R, C, LFE, Ls, Rs, Cs
        w->channelMap[4] = 6; // BC -> Cs
        w->channelMap[5] = 4; // SL -> Ls
        w->channelMap[6] = 5; // SR -> Rs
    } else if (ch == 8) {
        // FLAC 8ch: FL, FR, FC, LFE, BL, BR, SL, SR -> MPEG_7_1_C: L, R, C, LFE, Ls, Rs, Rls, Rrs
        w->channelMap[4] = 6; // BL -> Rls
        w->channelMap[5] = 7; // BR -> Rrs
        w->channelMap[6] = 4; // SL -> Ls
        w->channelMap[7] = 5; // SR -> Rs
    }
    // Note: FLAC 6ch (FL,FR,FC,LFE,SL/BL,SR/BR) maps 1:1 to MPEG_5_1_A (L,R,C,LFE,Ls,Rs).
}

static bool ensure_scratch_capacity(MultichannelFLACDecoder *w, size_t frames) {
    if (frames <= w->scratchCapacity) return true;
    for (uint32_t c = 0; c < w->channelCount; c++) {
        float *grown = (float *)realloc(w->scratch[c], frames * sizeof(float));
        if (!grown) return false;
        w->scratch[c] = grown;
    }
    w->scratchCapacity = frames;
    return true;
}

// ── libFLAC Callbacks ──────────────────────────────────────────────────────

static FLAC__StreamDecoderWriteStatus mc_flac_write_callback(
    const FLAC__StreamDecoder *decoder,
    const FLAC__Frame         *frame,
    const FLAC__int32 *const   buffer[],
    void                      *client_data
) {
    (void)decoder;
    MultichannelFLACDecoder *w = (MultichannelFLACDecoder *)client_data;

    if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed) ||
        atomic_load_explicit(&w->seekInterrupt, memory_order_relaxed)) {
        return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
    }

    const size_t blocksize = frame->header.blocksize;
    const uint32_t bitsPerSample = frame->header.bits_per_sample;
    const uint32_t frameChannels = frame->header.channels;
    const uint32_t activeChannels = w->channelCount;

    if (blocksize == 0 || bitsPerSample == 0 || bitsPerSample > 32) {
        return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
    }
    if (!ensure_scratch_capacity(w, blocksize)) {
        atomic_store_explicit(&w->hasError, true, memory_order_release);
        return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
    }

    // UB-free normalization across 1..32 bit integer FLAC streams.
    const double scaleD = 1.0 / (double)(1ULL << (bitsPerSample - 1));
    const float scaleF = (float)scaleD;

    // Zero any channels absent in this frame (defensive).
    for (uint32_t dst = 0; dst < activeChannels; dst++) {
        if (dst >= frameChannels) {
            memset(w->scratch[dst], 0, blocksize * sizeof(float));
        }
    }

    const uint32_t copyChannels = frameChannels < activeChannels ? frameChannels : activeChannels;
    for (uint32_t src = 0; src < copyChannels; src++) {
        uint32_t dst = w->channelMap[src];
        if (dst >= activeChannels) continue;
        float *dstBuf = w->scratch[dst];
        const FLAC__int32 *srcBuf = buffer[src];
        if (bitsPerSample <= 24) {
            for (size_t i = 0; i < blocksize; i++) {
                dstBuf[i] = (float)srcBuf[i] * scaleF;
            }
        } else {
            for (size_t i = 0; i < blocksize; i++) {
                dstBuf[i] = (float)((double)srcBuf[i] * scaleD);
            }
        }
    }

    size_t written = 0;
    const float *offsetPtrs[MAX_MC_CHANNELS];
    while (written < blocksize) {
        if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed) ||
            atomic_load_explicit(&w->seekInterrupt, memory_order_relaxed)) {
            return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
        }
        for (uint32_t c = 0; c < activeChannels; c++) {
            offsetPtrs[c] = w->scratch[c] + written;
        }
        size_t n = MCRingBuffer_Write(w->ringBuffer, offsetPtrs, activeChannels, blocksize - written);
        written += n;
        if (written < blocksize) {
            // Never block inside FLAC__stream_decoder_seek_absolute() if the ring buffer
            // is smaller than the FLAC blocksize or the consumer is paused during seek.
            if (atomic_load_explicit(&w->inSeek, memory_order_relaxed) && n == 0) {
                break;
            }
            usleep(500);
        }
    }

    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

static void mc_flac_metadata_callback(
    const FLAC__StreamDecoder  *decoder,
    const FLAC__StreamMetadata *metadata,
    void                       *client_data
) {
    (void)decoder;
    MultichannelFLACDecoder *w = (MultichannelFLACDecoder *)client_data;

    if (metadata->type == FLAC__METADATA_TYPE_STREAMINFO) {
        w->sampleRate = metadata->data.stream_info.sample_rate;
        w->bitDepth = metadata->data.stream_info.bits_per_sample;
        w->channelCount = metadata->data.stream_info.channels;
        w->totalFrames = (uint64_t)metadata->data.stream_info.total_samples;
    } else if (metadata->type == FLAC__METADATA_TYPE_VORBIS_COMMENT) {
        const char *prefix = "WAVEFORMATEXTENSIBLE_CHANNEL_MASK=";
        const size_t prefixLen = strlen(prefix);
        for (FLAC__uint32 i = 0; i < metadata->data.vorbis_comment.num_comments; i++) {
            const char *entry = (const char *)metadata->data.vorbis_comment.comments[i].entry;
            if (!entry) continue;
            if (strncasecmp(entry, prefix, prefixLen) == 0) {
                char *end = NULL;
                unsigned long mask = strtoul(entry + prefixLen, &end, 0);
                if (end != entry + prefixLen && mask > 0) {
                    w->waveChannelMask = (uint32_t)mask;
                    w->hasWaveChannelMask = true;
                }
            }
        }
    }
}

static void mc_flac_error_callback(
    const FLAC__StreamDecoder     *decoder,
    FLAC__StreamDecoderErrorStatus status,
    void                          *client_data
) {
    (void)decoder;
    MultichannelFLACDecoder *w = (MultichannelFLACDecoder *)client_data;
    if (status != FLAC__STREAM_DECODER_ERROR_STATUS_LOST_SYNC) {
        atomic_store_explicit(&w->hasError, true, memory_order_release);
    }
    fprintf(stderr, "[ytsplayer] Multichannel FLAC decode error: %s\n",
            FLAC__StreamDecoderErrorStatusString[status]);
}

// ── Internal Worker Loop ───────────────────────────────────────────────────

static void mc_flac_schedule_loop(MultichannelFLACDecoder *w) {
    atomic_store_explicit(&w->isRunning, true, memory_order_release);
    dispatch_async(w->queue, ^{
        while (!atomic_load_explicit(&w->shouldStop, memory_order_relaxed) &&
               !atomic_load_explicit(&w->seekInterrupt, memory_order_relaxed)) {
            if (!FLAC__stream_decoder_process_single(w->decoder)) {
                if (!atomic_load_explicit(&w->shouldStop, memory_order_relaxed) &&
                    !atomic_load_explicit(&w->seekInterrupt, memory_order_relaxed)) {
                    atomic_store_explicit(&w->hasError, true, memory_order_release);
                }
                break;
            }
            FLAC__StreamDecoderState state = FLAC__stream_decoder_get_state(w->decoder);
            if (state == FLAC__STREAM_DECODER_END_OF_STREAM) {
                atomic_store_explicit(&w->isEOF, true, memory_order_release);
                break;
            }
            if (state == FLAC__STREAM_DECODER_ABORTED) {
                break;
            }
        }
        atomic_store_explicit(&w->isRunning, false, memory_order_release);
    });
}

// ── Public API ─────────────────────────────────────────────────────────────

MultichannelFLACDecoder *MultichannelFLACDecoder_Create(
    const char             *filePath,
    MultichannelRingBuffer *ringBuffer
) {
    if (!filePath || !ringBuffer) return NULL;

    MultichannelFLACDecoder *w = (MultichannelFLACDecoder *)calloc(1, sizeof(MultichannelFLACDecoder));
    if (!w) return NULL;

    w->ringBuffer = ringBuffer;
    w->decoder = FLAC__stream_decoder_new();
    if (!w->decoder) {
        free(w);
        return NULL;
    }

    FLAC__stream_decoder_set_md5_checking(w->decoder, false);
    FLAC__stream_decoder_set_metadata_respond(w->decoder, FLAC__METADATA_TYPE_VORBIS_COMMENT);

    FLAC__StreamDecoderInitStatus initStatus = FLAC__stream_decoder_init_file(
        w->decoder,
        filePath,
        mc_flac_write_callback,
        mc_flac_metadata_callback,
        mc_flac_error_callback,
        w
    );
    if (initStatus != FLAC__STREAM_DECODER_INIT_STATUS_OK) {
        fprintf(stderr, "[ytsplayer] Multichannel FLAC init failed: %s\n",
                FLAC__StreamDecoderInitStatusString[initStatus]);
        FLAC__stream_decoder_delete(w->decoder);
        free(w);
        return NULL;
    }

    atomic_init(&w->shouldStop, false);
    atomic_init(&w->seekInterrupt, false);
    atomic_init(&w->inSeek, false);
    atomic_init(&w->isRunning, false);
    atomic_init(&w->isEOF, false);
    atomic_init(&w->hasError, false);

    if (!FLAC__stream_decoder_process_until_end_of_metadata(w->decoder) ||
        w->channelCount == 0 || w->channelCount > MAX_FLAC_CHANNELS || w->sampleRate == 0) {
        FLAC__stream_decoder_finish(w->decoder);
        FLAC__stream_decoder_delete(w->decoder);
        free(w);
        return NULL;
    }

    build_channel_map(w);
    w->queue = dispatch_queue_create("com.ytsplayer.spatial.flacdecoder", DISPATCH_QUEUE_SERIAL);
    if (!w->queue) {
        FLAC__stream_decoder_finish(w->decoder);
        FLAC__stream_decoder_delete(w->decoder);
        free(w);
        return NULL;
    }

    return w;
}

void MultichannelFLACDecoder_Start(MultichannelFLACDecoder *decoder) {
    if (!decoder) return;
    if (atomic_load_explicit(&decoder->isRunning, memory_order_acquire)) return;

    atomic_store_explicit(&decoder->shouldStop, false, memory_order_release);
    atomic_store_explicit(&decoder->seekInterrupt, false, memory_order_release);
    atomic_store_explicit(&decoder->isEOF, false, memory_order_release);
    atomic_store_explicit(&decoder->hasError, false, memory_order_release);

    mc_flac_schedule_loop(decoder);
}

void MultichannelFLACDecoder_Stop(MultichannelFLACDecoder *decoder) {
    if (!decoder) return;
    atomic_store_explicit(&decoder->shouldStop, true, memory_order_release);
    dispatch_sync(decoder->queue, ^{ /* drain */ });
    atomic_store_explicit(&decoder->isRunning, false, memory_order_release);
}

void MultichannelFLACDecoder_Destroy(MultichannelFLACDecoder *decoder) {
    if (!decoder) return;
    MultichannelFLACDecoder_Stop(decoder);
    FLAC__stream_decoder_finish(decoder->decoder);
    FLAC__stream_decoder_delete(decoder->decoder);
    for (uint32_t c = 0; c < MAX_MC_CHANNELS; c++) {
        free(decoder->scratch[c]);
        decoder->scratch[c] = NULL;
    }
    dispatch_release(decoder->queue);
    free(decoder);
}

bool MultichannelFLACDecoder_Seek(MultichannelFLACDecoder *decoder, uint64_t targetFrame) {
    if (!decoder) return false;

    const bool wasRunning = atomic_load_explicit(&decoder->isRunning, memory_order_acquire) &&
                            !atomic_load_explicit(&decoder->shouldStop, memory_order_acquire);
    __block bool ok = false;

    atomic_store_explicit(&decoder->seekInterrupt, true, memory_order_release);
    dispatch_sync(decoder->queue, ^{
        // Now running exclusively on the serial queue; clear seekInterrupt so
        // libFLAC's internal write callback during seek_absolute is not aborted.
        atomic_store_explicit(&decoder->seekInterrupt, false, memory_order_release);

        FLAC__StreamDecoderState state = FLAC__stream_decoder_get_state(decoder->decoder);
        if (state == FLAC__STREAM_DECODER_END_OF_STREAM || state == FLAC__STREAM_DECODER_ABORTED) {
            FLAC__stream_decoder_flush(decoder->decoder);
        }

        MCRingBuffer_Reset(decoder->ringBuffer);

        atomic_store_explicit(&decoder->inSeek, true, memory_order_release);
        ok = FLAC__stream_decoder_seek_absolute(decoder->decoder, targetFrame);
        if (!ok) {
            FLAC__stream_decoder_flush(decoder->decoder);
            ok = FLAC__stream_decoder_seek_absolute(decoder->decoder, targetFrame);
        }
        atomic_store_explicit(&decoder->inSeek, false, memory_order_release);

        FLAC__StreamDecoderState postState = FLAC__stream_decoder_get_state(decoder->decoder);
        atomic_store_explicit(&decoder->isEOF, postState == FLAC__STREAM_DECODER_END_OF_STREAM, memory_order_release);
        atomic_store_explicit(&decoder->hasError, !ok, memory_order_release);
    });

    if (wasRunning && ok &&
        !atomic_load_explicit(&decoder->shouldStop, memory_order_acquire) &&
        !atomic_load_explicit(&decoder->isEOF, memory_order_acquire)) {
        mc_flac_schedule_loop(decoder);
    }

    return ok;
}

uint32_t MultichannelFLACDecoder_GetSampleRate(const MultichannelFLACDecoder *decoder) {
    return decoder ? decoder->sampleRate : 0;
}

uint32_t MultichannelFLACDecoder_GetBitDepth(const MultichannelFLACDecoder *decoder) {
    return decoder ? decoder->bitDepth : 0;
}

uint32_t MultichannelFLACDecoder_GetChannelCount(const MultichannelFLACDecoder *decoder) {
    return decoder ? decoder->channelCount : 0;
}

uint64_t MultichannelFLACDecoder_GetTotalFrames(const MultichannelFLACDecoder *decoder) {
    return decoder ? decoder->totalFrames : 0;
}

uint32_t MultichannelFLACDecoder_GetChannelLayoutTag(const MultichannelFLACDecoder *decoder) {
    return decoder ? decoder->channelLayoutTag : 0;
}

bool MultichannelFLACDecoder_IsEOF(const MultichannelFLACDecoder *decoder) {
    return decoder ? atomic_load_explicit(&decoder->isEOF, memory_order_acquire) : true;
}

bool MultichannelFLACDecoder_HasError(const MultichannelFLACDecoder *decoder) {
    return decoder ? atomic_load_explicit(&decoder->hasError, memory_order_acquire) : true;
}
