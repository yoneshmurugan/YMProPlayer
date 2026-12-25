// SpatialDownmix.h
// ytsplayer
//
// Pure C, real-time-safe ITU-R BS.775 multichannel -> stereo downmix
// with 7.1 / 7.1.4 fallback weights, linear gain trim, and soft peak safety.
//
// Canonical CoreAudio planar input channel orders expected:
//   1ch: Mono           (M)
//   2ch: Stereo         (L, R)
//   3ch: MPEG_3_0_A     (L, R, C)
//   4ch: Quadraphonic   (L, R, Ls, Rs)
//   5ch: MPEG_5_0_A     (L, R, C, Ls, Rs)
//   6ch: MPEG_5_1_A     (L, R, C, LFE, Ls, Rs)
//   7ch: MPEG_6_1_A     (L, R, C, LFE, Ls, Rs, Cs)
//   8ch: MPEG_7_1_C     (L, R, C, LFE, Ls, Rs, Rls, Rrs)
//  10ch: Atmos_5_1_4    (L, R, C, LFE, Ls, Rs, Vhl, Vhr, Ltr, Rtr)
//  12ch: Atmos_7_1_4    (L, R, C, LFE, Ls, Rs, Rls, Rrs, Vhl, Vhr, Ltr, Rtr)

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SPATIAL_GAIN_TRIM_UNITY          1.0f
#define SPATIAL_GAIN_TRIM_PLUS_6DB       1.99526231f  /* 10^(6/20) */

#define SPATIAL_DOWNMIX_CENTER_WEIGHT    0.70710678f  /* -3.01 dB (1/sqrt(2)) */
#define SPATIAL_DOWNMIX_SURROUND_WEIGHT  0.70710678f  /* -3.01 dB (1/sqrt(2)) */
#define SPATIAL_DOWNMIX_LFE_WEIGHT       0.0f         /* Strict ITU-R BS.775 (LFE excluded from stereo downmix) */
#define SPATIAL_DOWNMIX_REAR_WEIGHT      0.5f         /* -6.02 dB */
#define SPATIAL_DOWNMIX_TOP_FRONT_WEIGHT 0.5f         /* -6.02 dB */
#define SPATIAL_DOWNMIX_TOP_REAR_WEIGHT  0.35355339f  /* -9.03 dB */
#define SPATIAL_DOWNMIX_SAFETY_THRESHOLD 0.95f        /* Linear below -0.45 dBFS, tanh knee to +-1.0 */

/// Downmix planar multichannel float32 audio into planar stereo float32 (outLeft, outRight).
/// Applies `gainTrim` linear scalar and optional C1-continuous soft peak safety limiter
/// bounded strictly within [-1.0, 1.0].
/// REAL-TIME SAFE: zero heap allocation, zero locks, zero OS calls.
void SpatialDownmix_Process(
    const float *const *inChannels,
    uint32_t            inChannelCount,
    float              *outLeft,
    float              *outRight,
    size_t              frameCount,
    float               gainTrim,
    bool                enableSoftLimiter
);

/// In-place gain trim + optional soft peak safety on planar stereo buffers.
/// Useful after AUSpatialMixer rendering so 0 / +6 dB trim behaves identically.
/// REAL-TIME SAFE: zero heap allocation, zero locks, zero OS calls.
void SpatialDownmix_ApplyGainAndSafety(
    float  *left,
    float  *right,
    size_t  frameCount,
    float   gainTrim,
    bool    enableSoftLimiter
);

#ifdef __cplusplus
}
#endif
