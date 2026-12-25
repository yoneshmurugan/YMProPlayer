// SpatialDownmix.c
// ytsplayer
//
// Real-time-safe ITU-R BS.775 5.1 -> 2.0 downmix with 7.1 / 7.1.4 fallback weights,
// linear gain trim, and smooth tanh peak safety.

#include "SpatialDownmix.h"
#include <math.h>

static inline float spatial_soft_limit(float x) {
    if (!isfinite(x)) return 0.0f;
    const float t = SPATIAL_DOWNMIX_SAFETY_THRESHOLD;
    const float a = fabsf(x);
    if (a <= t) return x;
    const float knee = 1.0f - t;
    const float limited = t + knee * tanhf((a - t) / knee);
    return x < 0.0f ? -limited : limited;
}

static inline float spatial_sample(const float *const *ch, uint32_t count, uint32_t idx, size_t frame) {
    if (idx >= count || !ch[idx]) return 0.0f;
    return ch[idx][frame];
}

void SpatialDownmix_Process(
    const float *const *inChannels,
    uint32_t            inChannelCount,
    float              *outLeft,
    float              *outRight,
    size_t              frameCount,
    float               gainTrim,
    bool                enableSoftLimiter
) {
    if (frameCount == 0 || (!outLeft && !outRight)) return;

    if (!inChannels || inChannelCount == 0) {
        if (outLeft) {
            for (size_t i = 0; i < frameCount; i++) outLeft[i] = 0.0f;
        }
        if (outRight) {
            for (size_t i = 0; i < frameCount; i++) outRight[i] = 0.0f;
        }
        return;
    }

    const float g = isfinite(gainTrim) ? gainTrim : 1.0f;
    const float wC = SPATIAL_DOWNMIX_CENTER_WEIGHT;
    const float wS = SPATIAL_DOWNMIX_SURROUND_WEIGHT;
    const float wLFE = SPATIAL_DOWNMIX_LFE_WEIGHT;
    const float wRear = SPATIAL_DOWNMIX_REAR_WEIGHT;
    const float wTopF = SPATIAL_DOWNMIX_TOP_FRONT_WEIGHT;
    const float wTopR = SPATIAL_DOWNMIX_TOP_REAR_WEIGHT;

    for (size_t i = 0; i < frameCount; i++) {
        float l = 0.0f;
        float r = 0.0f;

        switch (inChannelCount) {
            case 1: {
                float m = spatial_sample(inChannels, inChannelCount, 0, i);
                l = m;
                r = m;
                break;
            }
            case 2: {
                l = spatial_sample(inChannels, inChannelCount, 0, i);
                r = spatial_sample(inChannels, inChannelCount, 1, i);
                break;
            }
            case 3: { // MPEG_3_0_A: L, R, C
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i) + wC * c;
                r = spatial_sample(inChannels, inChannelCount, 1, i) + wC * c;
                break;
            }
            case 4: { // Quad: L, R, Ls, Rs
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wS * spatial_sample(inChannels, inChannelCount, 2, i);
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wS * spatial_sample(inChannels, inChannelCount, 3, i);
                break;
            }
            case 5: { // MPEG_5_0_A: L, R, C, Ls, Rs
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 3, i);
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i);
                break;
            }
            case 6: { // MPEG_5_1_A: L, R, C, LFE, Ls, Rs
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                float lfe = spatial_sample(inChannels, inChannelCount, 3, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i)
                  + wLFE * lfe;
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 5, i)
                  + wLFE * lfe;
                break;
            }
            case 7: { // MPEG_6_1_A: L, R, C, LFE, Ls, Rs, Cs
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                float lfe = spatial_sample(inChannels, inChannelCount, 3, i);
                float cs = spatial_sample(inChannels, inChannelCount, 6, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i)
                  + wRear * cs
                  + wLFE * lfe;
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 5, i)
                  + wRear * cs
                  + wLFE * lfe;
                break;
            }
            case 8: { // MPEG_7_1_C: L, R, C, LFE, Ls, Rs, Rls, Rrs
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                float lfe = spatial_sample(inChannels, inChannelCount, 3, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i)
                  + wRear * spatial_sample(inChannels, inChannelCount, 6, i)
                  + wLFE * lfe;
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 5, i)
                  + wRear * spatial_sample(inChannels, inChannelCount, 7, i)
                  + wLFE * lfe;
                break;
            }
            case 10: { // Atmos_5_1_4: L, R, C, LFE, Ls, Rs, Vhl, Vhr, Ltr, Rtr
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                float lfe = spatial_sample(inChannels, inChannelCount, 3, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i)
                  + wTopF * spatial_sample(inChannels, inChannelCount, 6, i)
                  + wTopR * spatial_sample(inChannels, inChannelCount, 8, i)
                  + wLFE * lfe;
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 5, i)
                  + wTopF * spatial_sample(inChannels, inChannelCount, 7, i)
                  + wTopR * spatial_sample(inChannels, inChannelCount, 9, i)
                  + wLFE * lfe;
                break;
            }
            default: { // Atmos_7_1_4 (12ch) or generic >= 9ch layout
                float c = spatial_sample(inChannels, inChannelCount, 2, i);
                float lfe = spatial_sample(inChannels, inChannelCount, 3, i);
                l = spatial_sample(inChannels, inChannelCount, 0, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 4, i)
                  + wRear * spatial_sample(inChannels, inChannelCount, 6, i)
                  + wTopF * spatial_sample(inChannels, inChannelCount, 8, i)
                  + wTopR * spatial_sample(inChannels, inChannelCount, 10, i)
                  + wLFE * lfe;
                r = spatial_sample(inChannels, inChannelCount, 1, i)
                  + wC * c
                  + wS * spatial_sample(inChannels, inChannelCount, 5, i)
                  + wRear * spatial_sample(inChannels, inChannelCount, 7, i)
                  + wTopF * spatial_sample(inChannels, inChannelCount, 9, i)
                  + wTopR * spatial_sample(inChannels, inChannelCount, 11, i)
                  + wLFE * lfe;
                break;
            }
        }

        l *= g;
        r *= g;

        if (enableSoftLimiter) {
            l = spatial_soft_limit(l);
            r = spatial_soft_limit(r);
        }

        if (outLeft) outLeft[i] = l;
        if (outRight) outRight[i] = r;
    }
}

void SpatialDownmix_ApplyGainAndSafety(
    float  *left,
    float  *right,
    size_t  frameCount,
    float   gainTrim,
    bool    enableSoftLimiter
) {
    if (frameCount == 0) return;
    const float g = isfinite(gainTrim) ? gainTrim : 1.0f;

    if (left) {
        for (size_t i = 0; i < frameCount; i++) {
            float v = left[i] * g;
            left[i] = enableSoftLimiter ? spatial_soft_limit(v) : v;
        }
    }
    if (right) {
        for (size_t i = 0; i < frameCount; i++) {
            float v = right[i] * g;
            right[i] = enableSoftLimiter ? spatial_soft_limit(v) : v;
        }
    }
}
