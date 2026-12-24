// AudioDeviceRenderCallback.c
// ytsplayer
//
// Real-time CoreAudio IOProc.
//
// HARD CONSTRAINTS — violations cause audio dropouts or crashes:
//   ✗  NO malloc / calloc / free / realloc
//   ✗  NO pthread_mutex_lock / os_unfair_lock / dispatch_sync
//   ✗  NO system calls (open, read, write, socket)
//   ✗  NO NSLog / printf / os_log
//   ✗  NO Objective-C message sends
//   ✗  NO Swift runtime calls
//   ✓  Atomic loads/stores (relaxed / acquire / release only)
//   ✓  memset / memcpy on stack-allocated or pre-allocated buffers

#include "AudioDeviceRenderCallback.h"
#include "AudioEngineContext.h"
#include "LockFreeRingBuffer.h"

#include <string.h>
#include <stdatomic.h>
#include <math.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

// ── DSP Helpers ────────────────────────────────────────────────────────────

static const float EQ_FREQS[10] = { 31.5f, 63.0f, 125.0f, 250.0f, 500.0f, 1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f };

static inline void CalculatePeakingEQ(float fs, float f0, float dBgain, float Q, float* b0, float* b1, float* b2, float* a1, float* a2) {
    if (fs <= 0.0f || f0 >= fs * 0.499f) {
        *b0 = 1.0f; *b1 = 0.0f; *b2 = 0.0f;
        *a1 = 0.0f; *a2 = 0.0f;
        return;
    }
    float A = powf(10.0f, dBgain / 40.0f);
    float w0 = 2.0f * (float)M_PI * f0 / fs;
    float alpha = sinf(w0) / (2.0f * Q);

    float a0_inv = 1.0f / (1.0f + alpha / A);
    *b0 = (1.0f + alpha * A) * a0_inv;
    *b1 = (-2.0f * cosf(w0)) * a0_inv;
    *b2 = (1.0f - alpha * A) * a0_inv;
    *a1 = (-2.0f * cosf(w0)) * a0_inv;
    *a2 = (1.0f - alpha / A) * a0_inv;
}

#define RENDER_CHUNK_FRAMES 512

OSStatus AudioDevice_RenderCallback(
    AudioObjectID           inDevice,
    const AudioTimeStamp   *inNow,
    const AudioBufferList  *inInputData,
    const AudioTimeStamp   *inInputTime,
    AudioBufferList        *outOutputData,
    const AudioTimeStamp   *inOutputTime,
    void                   *inClientData
) {
    AudioEngineContext *ctx = (AudioEngineContext *)inClientData;

    if (!ctx || !outOutputData || outOutputData->mNumberBuffers == 0) {
        return noErr;
    }

    // ── Guard: if not playing, fill all output buffers with silence and return ──
    if (!atomic_load_explicit(&ctx->isPlaying, memory_order_relaxed)) {
        for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
            AudioBuffer *buf = &outOutputData->mBuffers[b];
            if (buf->mData && buf->mDataByteSize > 0) {
                memset(buf->mData, 0, buf->mDataByteSize);
            }
        }
        return noErr;
    }

    // ── Determine output layout and frame count safely ──────────────────────
    UInt32 numBuffers = outOutputData->mNumberBuffers;
    UInt32 singleChannels = 0;
    UInt32 frameCount = 0;

    if (numBuffers == 1) {
        AudioBuffer *buf0 = &outOutputData->mBuffers[0];
        if (!buf0->mData || buf0->mDataByteSize == 0) {
            return noErr;
        }
        singleChannels = buf0->mNumberChannels > 0 ? buf0->mNumberChannels : 2;
        frameCount = buf0->mDataByteSize / (UInt32)(sizeof(float) * singleChannels);
        if (frameCount == 0) {
            memset(buf0->mData, 0, buf0->mDataByteSize);
            return noErr;
        }
    } else {
        bool foundValidBuffer = false;
        UInt32 minFrames = UINT32_MAX;
        for (UInt32 b = 0; b < numBuffers; b++) {
            AudioBuffer *buf = &outOutputData->mBuffers[b];
            if (!buf->mData || buf->mDataByteSize == 0) continue;
            UInt32 bCh = buf->mNumberChannels > 0 ? buf->mNumberChannels : 1;
            UInt32 bFrames = buf->mDataByteSize / (UInt32)(sizeof(float) * bCh);
            if (bFrames < minFrames) {
                minFrames = bFrames;
            }
            foundValidBuffer = true;
        }
        if (!foundValidBuffer || minFrames == 0 || minFrames == UINT32_MAX) {
            for (UInt32 b = 0; b < numBuffers; b++) {
                AudioBuffer *buf = &outOutputData->mBuffers[b];
                if (buf->mData && buf->mDataByteSize > 0) {
                    memset(buf->mData, 0, buf->mDataByteSize);
                }
            }
            return noErr;
        }
        frameCount = minFrames;
    }

    // ── Apply gain scalar (used for 50ms ramp suppression during SR switch) ─
    float gain = atomic_load_explicit(&ctx->outputGain, memory_order_relaxed);

    // ── Apply software volume and ReplayGain only when NOT in bit-perfect mode ──
    bool isBitPerfect = atomic_load_explicit(&ctx->isBitPerfect, memory_order_relaxed);
    float softwareVolume = isBitPerfect ? 1.0f : atomic_load_explicit(&ctx->softwareVolume, memory_order_relaxed);
    float replayGain = isBitPerfect ? 1.0f : atomic_load_explicit(&ctx->trackReplayGain, memory_order_relaxed);
    float finalGain = gain * softwareVolume * replayGain;

    // ── DSP Setup: EQ & Crossfeed (once per callback) ───────────────────────
    bool doEQ = atomic_load_explicit(&ctx->eqEnabled, memory_order_relaxed);
    bool doCrossfeed = atomic_load_explicit(&ctx->crossfeedEnabled, memory_order_relaxed);

    if (doEQ) {
        float preampDB = atomic_load_explicit(&ctx->eqPreampDB, memory_order_relaxed);
        if (preampDB != 0.0f) {
            finalGain *= powf(10.0f, preampDB / 20.0f);
        }
    }

    int delaySamples = 1;
    float cf_bleed = 0.45f;
    float alpha = 0.0f;

    if (doEQ || doCrossfeed) {
        float fs = (float)ctx->sampleRate;
        if (fs <= 0) fs = 44100.0f; // fallback

        // 1. Update EQ Coefficients if gains or sample rate changed
        if (doEQ) {
            bool sampleRateChanged = (fs != ctx->eq_lastSampleRate);
            for (int i = 0; i < 10; i++) {
                float targetGain = atomic_load_explicit(&ctx->eqGains[i], memory_order_relaxed);
                if (targetGain != ctx->eq_lastGains[i] || sampleRateChanged) {
                    CalculatePeakingEQ(fs, EQ_FREQS[i], targetGain, 1.41f,
                                       &ctx->eq_b0[i], &ctx->eq_b1[i], &ctx->eq_b2[i],
                                       &ctx->eq_a1[i], &ctx->eq_a2[i]);
                    ctx->eq_lastGains[i] = targetGain;
                    if (sampleRateChanged) {
                        ctx->eq_xl1[i] = 0.0f; ctx->eq_xl2[i] = 0.0f;
                        ctx->eq_yl1[i] = 0.0f; ctx->eq_yl2[i] = 0.0f;
                        ctx->eq_xr1[i] = 0.0f; ctx->eq_xr2[i] = 0.0f;
                        ctx->eq_yr1[i] = 0.0f; ctx->eq_yr2[i] = 0.0f;
                    }
                }
            }
            ctx->eq_lastSampleRate = fs;
        }

        // 2. Initialize Crossfeed if needed
        if (doCrossfeed && !ctx->cf_initialized) {
            memset(ctx->cf_delayL, 0, sizeof(ctx->cf_delayL));
            memset(ctx->cf_delayR, 0, sizeof(ctx->cf_delayR));
            ctx->cf_delayIdx = 0;
            ctx->cf_xl1 = ctx->cf_yl1 = 0;
            ctx->cf_xr1 = ctx->cf_yr1 = 0;
            ctx->cf_initialized = true;
        }

        // Crossfeed parameters: 400us delay, 1000Hz lowpass
        delaySamples = (int)(fs * 0.0004f);
        if (delaySamples > 127) delaySamples = 127;
        if (delaySamples < 1) delaySamples = 1;

        // Basic 1-pole lowpass for Crossfeed (1000Hz)
        float rc = 1.0f / (2.0f * (float)M_PI * 1000.0f);
        float dt = 1.0f / fs;
        alpha = dt / (rc + dt);
    }

    // ── Render in real-time-safe stack chunks ───────────────────────────────
    float stereoScratch[RENDER_CHUNK_FRAMES * 2];
    UInt32 totalFramesRead = 0;

    for (UInt32 offset = 0; offset < frameCount; ) {
        UInt32 chunk = frameCount - offset;
        if (chunk > RENDER_CHUNK_FRAMES) {
            chunk = RENDER_CHUNK_FRAMES;
        }

        // Pull stereo frames from the lock-free ring buffer
        UInt32 framesRead = (UInt32)RingBuffer_Read(ctx->ringBuffer, stereoScratch, (size_t)chunk);
        totalFramesRead += framesRead;

        // Underrun: fill remainder of chunk with silence (never drop out hard)
        if (framesRead < chunk) {
            UInt32 silenceFrames = chunk - framesRead;
            memset(stereoScratch + (framesRead * 2), 0, silenceFrames * 2 * sizeof(float));
        }

        // Apply gain in-place
        if (finalGain != 1.0f) {
            UInt32 samples = chunk * 2;
            for (UInt32 i = 0; i < samples; i++) {
                stereoScratch[i] *= finalGain;
            }
        }

        // Apply DSP: Crossfeed & EQ
        if (doEQ || doCrossfeed) {
            for (UInt32 i = 0; i < chunk; i++) {
                float L = stereoScratch[i * 2];
                float R = stereoScratch[i * 2 + 1];

                // --- CROSSFEED ---
                if (doCrossfeed) {
                    int readIdx = (ctx->cf_delayIdx - delaySamples + 128) % 128;
                    float dL = ctx->cf_delayL[readIdx];
                    float dR = ctx->cf_delayR[readIdx];

                    ctx->cf_delayL[ctx->cf_delayIdx] = L;
                    ctx->cf_delayR[ctx->cf_delayIdx] = R;
                    ctx->cf_delayIdx = (ctx->cf_delayIdx + 1) % 128;

                    float lpL = ctx->cf_yl1 + alpha * (dL - ctx->cf_yl1);
                    ctx->cf_yl1 = lpL;

                    float lpR = ctx->cf_yr1 + alpha * (dR - ctx->cf_yr1);
                    ctx->cf_yr1 = lpR;

                    float newL = L + lpR * cf_bleed;
                    float newR = R + lpL * cf_bleed;

                    L = newL * 0.7f;
                    R = newR * 0.7f;
                }

                // --- EQ ---
                if (doEQ) {
                    for (int b = 0; b < 10; b++) {
                        if (ctx->eq_lastGains[b] == 0.0f) continue;

                        float b0 = ctx->eq_b0[b], b1 = ctx->eq_b1[b], b2 = ctx->eq_b2[b];
                        float a1 = ctx->eq_a1[b], a2 = ctx->eq_a2[b];

                        float xL = L;
                        float yL = b0 * xL + b1 * ctx->eq_xl1[b] + b2 * ctx->eq_xl2[b]
                                           - a1 * ctx->eq_yl1[b] - a2 * ctx->eq_yl2[b];
                        ctx->eq_xl2[b] = ctx->eq_xl1[b]; ctx->eq_xl1[b] = xL;
                        ctx->eq_yl2[b] = ctx->eq_yl1[b]; ctx->eq_yl1[b] = yL;
                        L = yL;

                        float xR = R;
                        float yR = b0 * xR + b1 * ctx->eq_xr1[b] + b2 * ctx->eq_xr2[b]
                                           - a1 * ctx->eq_yr1[b] - a2 * ctx->eq_yr2[b];
                        ctx->eq_xr2[b] = ctx->eq_xr1[b]; ctx->eq_xr1[b] = xR;
                        ctx->eq_yr2[b] = ctx->eq_yr1[b]; ctx->eq_yr1[b] = yR;
                        R = yR;
                    }
                }

                stereoScratch[i * 2]     = L;
                stereoScratch[i * 2 + 1] = R;
            }
        }

        // Write rendered stereo frames out to single-buffer or multi-buffer layouts
        if (numBuffers == 1) {
            float *dst = (float *)outOutputData->mBuffers[0].mData;
            if (singleChannels == 2) {
                memcpy(dst + (offset * 2), stereoScratch, chunk * 2 * sizeof(float));
            } else if (singleChannels == 1) {
                for (UInt32 i = 0; i < chunk; i++) {
                    dst[offset + i] = 0.5f * (stereoScratch[i * 2] + stereoScratch[i * 2 + 1]);
                }
            } else {
                for (UInt32 i = 0; i < chunk; i++) {
                    float *frameDst = dst + ((offset + i) * singleChannels);
                    frameDst[0] = stereoScratch[i * 2];
                    frameDst[1] = stereoScratch[i * 2 + 1];
                    for (UInt32 ch = 2; ch < singleChannels; ch++) {
                        frameDst[ch] = 0.0f;
                    }
                }
            }
        } else {
            UInt32 chIdx = 0;
            for (UInt32 b = 0; b < numBuffers; b++) {
                AudioBuffer *buf = &outOutputData->mBuffers[b];
                UInt32 bCh = buf->mNumberChannels > 0 ? buf->mNumberChannels : 1;
                UInt32 requiredBytes = (offset + chunk) * bCh * (UInt32)sizeof(float);
                if (!buf->mData || buf->mDataByteSize < requiredBytes) {
                    chIdx += bCh;
                    continue;
                }
                float *dst = (float *)buf->mData;
                if (bCh == 1) {
                    if (chIdx == 0) {
                        for (UInt32 i = 0; i < chunk; i++) {
                            dst[offset + i] = stereoScratch[i * 2];
                        }
                    } else if (chIdx == 1) {
                        for (UInt32 i = 0; i < chunk; i++) {
                            dst[offset + i] = stereoScratch[i * 2 + 1];
                        }
                    } else {
                        memset(dst + offset, 0, chunk * sizeof(float));
                    }
                } else {
                    for (UInt32 i = 0; i < chunk; i++) {
                        float *frameDst = dst + ((offset + i) * bCh);
                        for (UInt32 c = 0; c < bCh; c++) {
                            UInt32 globalCh = chIdx + c;
                            if (globalCh == 0) {
                                frameDst[c] = stereoScratch[i * 2];
                            } else if (globalCh == 1) {
                                frameDst[c] = stereoScratch[i * 2 + 1];
                            } else {
                                frameDst[c] = 0.0f;
                            }
                        }
                    }
                }
                chIdx += bCh;
            }
        }

        offset += chunk;
    }

    // ── Update elapsed frame counter for UI (lock-free, relaxed store) ───────
    atomic_fetch_add_explicit(
        &ctx->currentFramePosition,
        (uint64_t)totalFramesRead,
        memory_order_relaxed
    );

    // (We no longer force isPlaying = false based on totalFrames to allow gapless transitions.
    // The swift layer or the decoder worker will manage EOF).

    return noErr;
}

// ── Registration Helpers ───────────────────────────────────────────────────

OSStatus AudioEngine_CreateIOProc(
    AudioObjectID          deviceID,
    AudioEngineContext    *ctx,
    AudioDeviceIOProcID   *outProcID
) {
    return AudioDeviceCreateIOProcID(deviceID, AudioDevice_RenderCallback, ctx, outProcID);
}

void AudioEngine_DestroyIOProc(
    AudioObjectID         deviceID,
    AudioDeviceIOProcID   procID
) {
    AudioDeviceDestroyIOProcID(deviceID, procID);
}
