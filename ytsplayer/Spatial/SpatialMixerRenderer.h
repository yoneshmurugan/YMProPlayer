// SpatialMixerRenderer.h
// ytsplayer
//
// Pure C-linkage wrapper around Apple's AUSpatialMixer (kAudioUnitSubType_SpatialMixer).
// Safe to include directly from the Swift bridging header (no Objective-C or C++ leakage).

#pragma once

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Maximum planar input channels supported by SpatialMixerRenderer (Atmos 7.1.4).
#define SMR_MAX_INPUT_CHANNELS 12u

/// Mirrors AUSpatialMixerOutputType values from AudioToolbox/AudioUnitProperties.h.
typedef enum {
    SMR_OutputType_Headphones       = 1,
    SMR_OutputType_BuiltInSpeakers  = 2,
    SMR_OutputType_ExternalSpeakers = 3
} SMR_OutputType;

/// Factory preset IDs verified via `auval -v aumx 3dem appl` on macOS,
/// plus `SMR_Preset_DryStudio` sentinel (skips PresentPreset, disables internal reverb).
typedef enum {
    SMR_Preset_BuiltInSpeakerMediaPlayback = 0,
    SMR_Preset_HeadphoneDefault            = 1,
    SMR_Preset_HeadphoneMovie              = 2,
    SMR_Preset_DryStudio                   = 3
} SMR_Preset;

/// Opaque handle to an AUSpatialMixer renderer instance.
typedef struct SpatialMixerRenderer_s *SpatialMixerRendererRef;

/// Real-time-safe callback supplying planar (non-interleaved) Float32 input frames.
/// `channelBuffers` contains `channelCount` pointers, each pointing to `frameCount`
/// zero-initialized float samples. Implementations must be lock-free and allocation-free.
/// Returns the number of valid frames written (0..frameCount).
typedef uint32_t (*SpatialMixerPullCallback)(
    void * _Nullable userData,
    float * _Nonnull const * _Nonnull channelBuffers,
    uint32_t channelCount,
    uint32_t frameCount
);

/// Creates and initializes an AUSpatialMixer instance.
///
/// Input layout mapping (matching MultichannelDecoder canonical CoreAudio orders):
///   - 4 channels  -> kAudioChannelLayoutTag_Quadraphonic (L, R, Ls, Rs)
///   - 5 channels  -> kAudioChannelLayoutTag_MPEG_5_0_A (L, R, C, Ls, Rs)
///   - 6 channels  -> kAudioChannelLayoutTag_MPEG_5_1_A (L, R, C, LFE, Ls, Rs)
///   - 8 channels  -> kAudioChannelLayoutTag_MPEG_7_1_C (L, R, C, LFE, Ls, Rs, Rls, Rrs)
///   - 12 channels -> kAudioChannelLayoutTag_Atmos_7_1_4 (L, R, C, LFE, Ls, Rs, Rls, Rrs, Vhl, Vhr, Ltr, Rtr)
/// Output layout is always kAudioChannelLayoutTag_Stereo (non-interleaved Float32).
///
/// Applies `presetID` FIRST (if >= 0), then re-asserts OutputType,
/// SpatializationAlgorithm = UseOutputType, SourceMode = AmbienceBed,
/// EnableHeadTracking = 0, and PersonalizedHRTFMode = Off (Generic HRTF only).
///
/// Returns NULL on failure and writes an OSStatus code to `outStatus` if non-NULL.
SpatialMixerRendererRef _Nullable SpatialMixerRenderer_Create(
    uint32_t inputChannelCount,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t maxFramesPerSlice,
    uint32_t outputType,
    int32_t presetID,
    int32_t * _Nullable outStatus
);

/// Disposes the AudioUnit and frees the renderer. Must not run concurrently with Render.
void SpatialMixerRenderer_Destroy(SpatialMixerRendererRef _Nullable renderer);

/// Atomically installs (or clears with NULL) the real-time input pull callback.
void SpatialMixerRenderer_SetPullCallback(
    SpatialMixerRendererRef _Nullable renderer,
    SpatialMixerPullCallback _Nullable callback,
    void * _Nullable userData
);

/// Applies `presetID` FIRST (if >= 0), then re-asserts OutputType,
/// SpatializationAlgorithm = UseOutputType, SourceMode = AmbienceBed,
/// EnableHeadTracking = 0, and PersonalizedHRTFMode = Off.
/// Call only when Render is not executing concurrently (or quiesced).
/// Returns OSStatus (0 == noErr).
int32_t SpatialMixerRenderer_ApplyPresetAndOutputType(
    SpatialMixerRendererRef _Nullable renderer,
    int32_t presetID,
    uint32_t outputType
);

/// Resets AUSpatialMixer internal DSP delay lines (e.g., on seek or resume).
/// Returns OSStatus (0 == noErr).
int32_t SpatialMixerRenderer_Reset(SpatialMixerRendererRef _Nullable renderer);

/// Renders `frameCount` stereo non-interleaved Float32 frames into `outLeft` and `outRight`.
/// Zero heap allocations and zero locks. Handles `frameCount > maxFramesPerSlice` by chunking.
/// Returns OSStatus (0 == noErr).
int32_t SpatialMixerRenderer_Render(
    SpatialMixerRendererRef _Nullable renderer,
    uint32_t frameCount,
    float * _Nonnull outLeft,
    float * _Nonnull outRight,
    uint64_t sampleTime
);

/// Returns kAudioUnitProperty_Latency in seconds (0.0 if unavailable).
double SpatialMixerRenderer_GetLatencySeconds(SpatialMixerRendererRef _Nullable renderer);

/// Returns the configured input channel count (0 if NULL).
uint32_t SpatialMixerRenderer_GetInputChannelCount(SpatialMixerRendererRef _Nullable renderer);

/// Returns the currently applied output type (0 if NULL).
uint32_t SpatialMixerRenderer_GetOutputType(SpatialMixerRendererRef _Nullable renderer);

/// Returns the currently applied factory preset ID (-1 if none / NULL).
int32_t SpatialMixerRenderer_GetPresetID(SpatialMixerRendererRef _Nullable renderer);

/// Queries kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF.
/// Always expected to return false in v1 (Generic HRTF only).
bool SpatialMixerRenderer_IsUsingPersonalizedHRTF(SpatialMixerRendererRef _Nullable renderer);

/// Queries kAudioUnitProperty_UsesInternalReverb (returns 0 or 1, or -1 if unavailable/NULL).
int32_t SpatialMixerRenderer_GetUsesInternalReverb(SpatialMixerRendererRef _Nullable renderer);

/// Returns the configured maximum frames per render slice (0 if NULL).
uint32_t SpatialMixerRenderer_GetMaxFramesPerSlice(SpatialMixerRendererRef _Nullable renderer);

// MARK: - Lock-Free Real-Time Render Sync

/// Opaque C++ std::atomic state shared between SpatialAudioEngine (@MainActor)
/// and the real-time AUHAL render callback (zero locks, zero heap allocs on RT thread).
typedef struct SpatialRenderSync_s *SpatialRenderSyncRef;

SpatialRenderSyncRef _Nullable SpatialRenderSync_Create(void);
void SpatialRenderSync_Destroy(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetTargetMode(SpatialRenderSyncRef _Nullable sync, int32_t mode);
int32_t SpatialRenderSync_GetTargetMode(SpatialRenderSyncRef _Nullable sync);
void SpatialRenderSync_SetActiveMode(SpatialRenderSyncRef _Nullable sync, int32_t mode);
int32_t SpatialRenderSync_GetActiveMode(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetTargetGainTrim(SpatialRenderSyncRef _Nullable sync, float gain);
float SpatialRenderSync_GetTargetGainTrim(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetTargetMasterVolume(SpatialRenderSyncRef _Nullable sync, float volume);
float SpatialRenderSync_GetTargetMasterVolume(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetMasterMuted(SpatialRenderSyncRef _Nullable sync, bool muted);
bool SpatialRenderSync_IsMasterMuted(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetMuted(SpatialRenderSyncRef _Nullable sync, bool muted);
bool SpatialRenderSync_IsMuted(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetQuiesced(SpatialRenderSyncRef _Nullable sync, bool quiesced);
bool SpatialRenderSync_IsQuiesced(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetInRender(SpatialRenderSyncRef _Nullable sync, bool inRender);
bool SpatialRenderSync_IsInRender(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_AddConsumedFrames(SpatialRenderSyncRef _Nullable sync, uint64_t frames);
uint64_t SpatialRenderSync_GetConsumedFrames(SpatialRenderSyncRef _Nullable sync);
void SpatialRenderSync_ResetConsumedFrames(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetLastPullWasEmpty(SpatialRenderSyncRef _Nullable sync, bool empty);
bool SpatialRenderSync_GetLastPullWasEmpty(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_AddSampleTime(SpatialRenderSyncRef _Nullable sync, uint64_t frames);
uint64_t SpatialRenderSync_GetSampleTime(SpatialRenderSyncRef _Nullable sync);

void SpatialRenderSync_SetNeedsMixerReset(SpatialRenderSyncRef _Nullable sync, bool needsReset);
bool SpatialRenderSync_TakeNeedsMixerReset(SpatialRenderSyncRef _Nullable sync);

#ifdef __cplusplus
}
#endif
