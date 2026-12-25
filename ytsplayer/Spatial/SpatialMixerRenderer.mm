// SpatialMixerRenderer.mm
// ytsplayer
//
// Objective-C++ / C++ implementation wrapping Apple's kAudioUnitSubType_SpatialMixer.
// Adapted from Apple's GeneratingSpatialAudioFromAMultichannelAudioStream (AUSMRenderer.mm),
// with dynamic 5.1/7.1/7.1.4 input layout, Generic HRTF (no restricted entitlements),
// strict PresentPreset-first ordering, and zero-alloc/lock-free real-time rendering.

#import "SpatialMixerRenderer.h"

#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <CoreAudioTypes/CoreAudioTypes.h>

#include <atomic>
#include <cstdlib>
#include <cstring>

struct SpatialMixerRenderer_s {
    AudioUnit au = nullptr;
    uint32_t inputChannelCount = 0;
    uint32_t maxFramesPerSlice = 4096;
    uint32_t outputType = SMR_OutputType_Headphones;
    int32_t presetID = -1;
    double inputSampleRate = 48000.0;
    double outputSampleRate = 48000.0;
    bool initialized = false;
    bool hasRendered = false;
    uint64_t nextSampleTime = 0;

    std::atomic<SpatialMixerPullCallback> pullCallback{nullptr};
    std::atomic<void *> pullUserData{nullptr};
};

static AudioChannelLayoutTag layoutTagForChannelCount(uint32_t channelCount) {
    switch (channelCount) {
        case 4:
            return kAudioChannelLayoutTag_Quadraphonic; // L R Ls Rs
        case 5:
            return kAudioChannelLayoutTag_MPEG_5_0_A;   // L R C Ls Rs
        case 6:
            return kAudioChannelLayoutTag_MPEG_5_1_A;   // L R C LFE Ls Rs
        case 8:
            return kAudioChannelLayoutTag_MPEG_7_1_C;   // L R C LFE Ls Rs Rls Rrs (matches MultichannelDecoder)
        case 12:
            return kAudioChannelLayoutTag_Atmos_7_1_4;  // L R C LFE Ls Rs Rls Rrs Vhl Vhr Ltr Rtr
        default:
            return kAudioChannelLayoutTag_Unknown;
    }
}

static int32_t resolveFactoryPresetID(AudioUnit au, int32_t requestedPresetID) {
    if (!au || requestedPresetID < 0) {
        return requestedPresetID;
    }

    CFStringRef targetName = nullptr;
    switch (requestedPresetID) {
        case SMR_Preset_BuiltInSpeakerMediaPlayback:
            targetName = CFSTR("Built-In Speaker Media Playback");
            break;
        case SMR_Preset_HeadphoneDefault:
            targetName = CFSTR("Headphone Media Playback Default");
            break;
        case SMR_Preset_HeadphoneMovie:
            targetName = CFSTR("Headphone Media Playback Movie");
            break;
        default:
            return requestedPresetID;
    }

    CFArrayRef presets = nullptr;
    UInt32 size = sizeof(presets);
    OSStatus err = AudioUnitGetProperty(
        au,
        kAudioUnitProperty_FactoryPresets,
        kAudioUnitScope_Global,
        0,
        &presets,
        &size
    );
    if (err != noErr || !presets) {
        return requestedPresetID;
    }

    int32_t resolvedID = requestedPresetID;
    const CFIndex count = CFArrayGetCount(presets);
    for (CFIndex i = 0; i < count; ++i) {
        const AUPreset *preset = static_cast<const AUPreset *>(CFArrayGetValueAtIndex(presets, i));
        if (preset && preset->presetName &&
            CFStringCompare(preset->presetName, targetName, 0) == kCFCompareEqualTo) {
            resolvedID = static_cast<int32_t>(preset->presetNumber);
            break;
        }
    }

    CFRelease(presets);
    return resolvedID;
}

static OSStatus setStreamFormatAndLayout(
    AudioUnit au,
    double sampleRate,
    uint32_t channelCount,
    AudioChannelLayoutTag layoutTag,
    AudioUnitScope scope,
    AudioUnitElement element
) {
    AudioStreamBasicDescription asbd = {};
    asbd.mSampleRate = sampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    asbd.mBytesPerPacket = sizeof(float);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mChannelsPerFrame = channelCount;
    asbd.mBitsPerChannel = 32;

    OSStatus err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_StreamFormat,
        scope,
        element,
        &asbd,
        sizeof(asbd)
    );
    if (err != noErr) {
        return err;
    }

    AudioChannelLayout layout = {};
    layout.mChannelLayoutTag = layoutTag;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_AudioChannelLayout,
        scope,
        element,
        &layout,
        sizeof(layout)
    );
    return err;
}

static OSStatus assertSpatialMixerProperties(AudioUnit au, uint32_t outputType) {
    OSStatus err = noErr;

    // Re-assert output type first so subsequent algorithm/mode settings bind to it.
    AUSpatialMixerOutputType outType = static_cast<AUSpatialMixerOutputType>(outputType);
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_SpatialMixerOutputType,
        kAudioUnitScope_Global,
        0,
        &outType,
        sizeof(outType)
    );
    if (err != noErr) {
        return err;
    }

    UInt32 renderingAlgorithm = kSpatializationAlgorithm_UseOutputType;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_SpatializationAlgorithm,
        kAudioUnitScope_Input,
        0,
        &renderingAlgorithm,
        sizeof(renderingAlgorithm)
    );
    if (err != noErr) {
        return err;
    }

    UInt32 sourceMode = kSpatialMixerSourceMode_AmbienceBed;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_SpatialMixerSourceMode,
        kAudioUnitScope_Input,
        0,
        &sourceMode,
        sizeof(sourceMode)
    );
    if (err != noErr) {
        return err;
    }

    if (@available(macOS 12.3, *)) {
        UInt32 headTracking = 0;
        err = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SpatialMixerEnableHeadTracking,
            kAudioUnitScope_Global,
            0,
            &headTracking,
            sizeof(headTracking)
        );
        if (err != noErr) {
            return err;
        }
    }

    if (@available(macOS 13.0, *)) {
        // Generic HRTF only: avoids restricted spatial-audio.profile-access entitlement.
        UInt32 personalizedHRTF = kSpatialMixerPersonalizedHRTFMode_Off;
        err = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode,
            kAudioUnitScope_Global,
            0,
            &personalizedHRTF,
            sizeof(personalizedHRTF)
        );
        if (err != noErr) {
            return err;
        }
    }

    return noErr;
}

static OSStatus spatialMixerInputRenderCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp * /*inTimeStamp*/,
    UInt32 /*inBusNumber*/,
    UInt32 inNumberFrames,
    AudioBufferList *ioData
) {
    auto *renderer = static_cast<SpatialMixerRenderer_s *>(inRefCon);
    if (!renderer || !ioData) {
        return noErr;
    }

    const uint32_t bufferCount = ioData->mNumberBuffers;
    float *channelPtrs[SMR_MAX_INPUT_CHANNELS] = {};
    const uint32_t usableChannels = bufferCount < SMR_MAX_INPUT_CHANNELS
        ? bufferCount
        : SMR_MAX_INPUT_CHANNELS;

    for (uint32_t i = 0; i < bufferCount; ++i) {
        float *data = static_cast<float *>(ioData->mBuffers[i].mData);
        if (data && inNumberFrames > 0) {
            std::memset(data, 0, static_cast<size_t>(inNumberFrames) * sizeof(float));
        }
        ioData->mBuffers[i].mDataByteSize = inNumberFrames * sizeof(float);
        if (i < usableChannels) {
            channelPtrs[i] = data;
        }
    }

    if (inNumberFrames == 0 || usableChannels == 0) {
        if (ioActionFlags) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return noErr;
    }

    SpatialMixerPullCallback cb = renderer->pullCallback.load(std::memory_order_acquire);
    if (!cb) {
        if (ioActionFlags) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return noErr;
    }

    // Ensure every slot in channelPtrs[0..usableChannels-1] is non-null before calling out.
    for (uint32_t i = 0; i < usableChannels; ++i) {
        if (!channelPtrs[i]) {
            if (ioActionFlags) {
                *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
            }
            return noErr;
        }
    }

    void *userData = renderer->pullUserData.load(std::memory_order_acquire);
    uint32_t pulled = cb(userData, channelPtrs, usableChannels, inNumberFrames);
    if (pulled == 0 && ioActionFlags) {
        *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    }

    return noErr;
}

static OSStatus createConfiguredSpatialMixerAU(
    SpatialMixerRenderer_s *renderer,
    uint32_t inputChannelCount,
    AudioChannelLayoutTag inputTag,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t maxFramesPerSlice,
    uint32_t outputType,
    int32_t presetID,
    AudioUnit *outAU
) {
    if (!renderer || !outAU) {
        return kAudio_ParamError;
    }
    *outAU = nullptr;

    AudioComponentDescription desc = {};
    desc.componentType = kAudioUnitType_Mixer;
    desc.componentSubType = kAudioUnitSubType_SpatialMixer;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    desc.componentFlags = 0;
    desc.componentFlagsMask = 0;

    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (!comp) {
        return kAudio_FileNotFoundError;
    }

    AudioUnit au = nullptr;
    OSStatus err = AudioComponentInstanceNew(comp, &au);
    if (err != noErr || !au) {
        return err != noErr ? err : kAudio_MemFullError;
    }

    auto cleanup = [&](OSStatus status) -> OSStatus {
        AudioComponentInstanceDispose(au);
        return status;
    };

    // Single active input bus.
    UInt32 numInputs = 1;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_ElementCount,
        kAudioUnitScope_Input,
        0,
        &numInputs,
        sizeof(numInputs)
    );
    if (err != noErr) {
        return cleanup(err);
    }

    // Output format: stereo non-interleaved Float32 at device sample rate.
    err = setStreamFormatAndLayout(
        au,
        outputSampleRate,
        2,
        kAudioChannelLayoutTag_Stereo,
        kAudioUnitScope_Output,
        0
    );
    if (err != noErr) {
        return cleanup(err);
    }

    // Input format: dynamic 5.1 / 7.1 / 7.1.4 non-interleaved Float32 at stream sample rate.
    err = setStreamFormatAndLayout(
        au,
        inputSampleRate,
        inputChannelCount,
        inputTag,
        kAudioUnitScope_Input,
        0
    );
    if (err != noErr) {
        return cleanup(err);
    }

    UInt32 maxFrames = maxFramesPerSlice;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_MaximumFramesPerSlice,
        kAudioUnitScope_Global,
        0,
        &maxFrames,
        sizeof(maxFrames)
    );
    if (err != noErr) {
        return cleanup(err);
    }

    // Dry Studio sentinel skips PresentPreset and explicitly disables internal reverb.
    // Factory presets (0/1/2) are resolved dynamically by name (with ID fallback) and
    // applied FIRST because PresentPreset can overwrite earlier spatial properties.
    if (presetID == SMR_Preset_DryStudio) {
        UInt32 enableReverb = 0;
        err = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_UsesInternalReverb,
            kAudioUnitScope_Global,
            0,
            &enableReverb,
            sizeof(enableReverb)
        );
        if (err != noErr) {
            return cleanup(err);
        }
    } else if (presetID >= 0) {
        int32_t resolvedPresetID = resolveFactoryPresetID(au, presetID);
        AUPreset preset = { resolvedPresetID, nullptr };
        err = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_PresentPreset,
            kAudioUnitScope_Global,
            0,
            &preset,
            sizeof(preset)
        );
        if (err != noErr) {
            return cleanup(err);
        }
    }

    err = assertSpatialMixerProperties(au, outputType);
    if (err != noErr) {
        return cleanup(err);
    }

    AURenderCallbackStruct cbStruct = {};
    cbStruct.inputProc = spatialMixerInputRenderCallback;
    cbStruct.inputProcRefCon = renderer;
    err = AudioUnitSetProperty(
        au,
        kAudioUnitProperty_SetRenderCallback,
        kAudioUnitScope_Input,
        0,
        &cbStruct,
        sizeof(cbStruct)
    );
    if (err != noErr) {
        return cleanup(err);
    }

    err = AudioUnitInitialize(au);
    if (err != noErr) {
        return cleanup(err);
    }

    *outAU = au;
    return noErr;
}

extern "C" {

SpatialMixerRendererRef SpatialMixerRenderer_Create(
    uint32_t inputChannelCount,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t maxFramesPerSlice,
    uint32_t outputType,
    int32_t presetID,
    int32_t *outStatus
) {
    auto setStatus = [&](OSStatus status) {
        if (outStatus) {
            *outStatus = static_cast<int32_t>(status);
        }
    };

    AudioChannelLayoutTag inputTag = layoutTagForChannelCount(inputChannelCount);
    if (inputTag == kAudioChannelLayoutTag_Unknown || inputSampleRate <= 0.0 || outputSampleRate <= 0.0) {
        setStatus(kAudio_ParamError);
        return nullptr;
    }

    if (maxFramesPerSlice == 0) {
        maxFramesPerSlice = 4096;
    }

    auto *renderer = new SpatialMixerRenderer_s();
    renderer->inputChannelCount = inputChannelCount;
    renderer->maxFramesPerSlice = maxFramesPerSlice;
    renderer->outputType = outputType;
    renderer->presetID = presetID;
    renderer->inputSampleRate = inputSampleRate;
    renderer->outputSampleRate = outputSampleRate;

    AudioUnit au = nullptr;
    OSStatus err = createConfiguredSpatialMixerAU(
        renderer,
        inputChannelCount,
        inputTag,
        inputSampleRate,
        outputSampleRate,
        maxFramesPerSlice,
        outputType,
        presetID,
        &au
    );
    if (err != noErr || !au) {
        delete renderer;
        setStatus(err != noErr ? err : kAudio_MemFullError);
        return nullptr;
    }

    renderer->au = au;
    renderer->initialized = true;
    setStatus(noErr);
    return renderer;
}

void SpatialMixerRenderer_Destroy(SpatialMixerRendererRef renderer) {
    if (!renderer) {
        return;
    }
    renderer->pullCallback.store(nullptr, std::memory_order_release);
    renderer->pullUserData.store(nullptr, std::memory_order_release);
    if (renderer->au) {
        if (renderer->initialized) {
            AudioUnitUninitialize(renderer->au);
            renderer->initialized = false;
        }
        AudioComponentInstanceDispose(renderer->au);
        renderer->au = nullptr;
    }
    delete renderer;
}

void SpatialMixerRenderer_SetPullCallback(
    SpatialMixerRendererRef renderer,
    SpatialMixerPullCallback callback,
    void *userData
) {
    if (!renderer) {
        return;
    }
    renderer->pullUserData.store(userData, std::memory_order_release);
    renderer->pullCallback.store(callback, std::memory_order_release);
}

int32_t SpatialMixerRenderer_ApplyPresetAndOutputType(
    SpatialMixerRendererRef renderer,
    int32_t presetID,
    uint32_t outputType
) {
    if (!renderer) {
        return kAudio_ParamError;
    }

    AudioChannelLayoutTag inputTag = layoutTagForChannelCount(renderer->inputChannelCount);
    if (inputTag == kAudioChannelLayoutTag_Unknown) {
        return kAudio_ParamError;
    }

    // CRITICAL (empirically verified on macOS 27.2.1):
    // Mutating PresentPreset in place leaves stale latency/DSP state, and concurrently alive
    // AUSpatialMixer instances bleed preset state across each other (e.g., Preset 2 alive while
    // Preset 1 initializes). Dispose oldAU FIRST before creating and initializing newAU.
    const int32_t previousPresetID = renderer->presetID;
    const uint32_t previousOutputType = renderer->outputType;
    if (renderer->au) {
        if (renderer->initialized) {
            AudioUnitUninitialize(renderer->au);
            renderer->initialized = false;
        }
        AudioComponentInstanceDispose(renderer->au);
        renderer->au = nullptr;
    }

    AudioUnit newAU = nullptr;
    OSStatus err = createConfiguredSpatialMixerAU(
        renderer,
        renderer->inputChannelCount,
        inputTag,
        renderer->inputSampleRate,
        renderer->outputSampleRate,
        renderer->maxFramesPerSlice,
        outputType,
        presetID,
        &newAU
    );
    if (err != noErr || !newAU) {
        // Attempt clean recovery with previous preset/outputType so renderer stays usable.
        AudioUnit fallbackAU = nullptr;
        if (createConfiguredSpatialMixerAU(
                renderer,
                renderer->inputChannelCount,
                inputTag,
                renderer->inputSampleRate,
                renderer->outputSampleRate,
                renderer->maxFramesPerSlice,
                previousOutputType,
                previousPresetID,
                &fallbackAU
            ) == noErr && fallbackAU) {
            renderer->au = fallbackAU;
            renderer->initialized = true;
            renderer->hasRendered = false;
            renderer->nextSampleTime = 0;
        }
        return static_cast<int32_t>(err != noErr ? err : kAudio_MemFullError);
    }

    renderer->au = newAU;
    renderer->initialized = true;
    renderer->hasRendered = false;
    renderer->nextSampleTime = 0;
    renderer->presetID = presetID;
    renderer->outputType = outputType;
    return noErr;
}

int32_t SpatialMixerRenderer_Reset(SpatialMixerRendererRef renderer) {
    if (!renderer || !renderer->au) {
        return kAudio_ParamError;
    }
    return static_cast<int32_t>(AudioUnitReset(renderer->au, kAudioUnitScope_Global, 0));
}

int32_t SpatialMixerRenderer_Render(
    SpatialMixerRendererRef renderer,
    uint32_t frameCount,
    float *outLeft,
    float *outRight,
    uint64_t sampleTime
) {
    if (!renderer || !renderer->au || !renderer->initialized || !outLeft || !outRight) {
        return kAudio_ParamError;
    }
    if (frameCount == 0) {
        return noErr;
    }

    // Stack-allocated 2-buffer AudioBufferList (zero heap allocation).
    struct StereoAudioBufferList {
        UInt32 mNumberBuffers;
        AudioBuffer mBuffers[2];
    };

    const uint32_t maxSlice = renderer->maxFramesPerSlice > 0 ? renderer->maxFramesPerSlice : frameCount;
    // AUSpatialMixer caches internal DSP state keyed by mSampleTime; enforce strictly
    // monotonic timestamps so callers that restart sampleTime at 0 after Reset never hit stale audio/silence.
    uint64_t baseTime = (renderer->hasRendered && sampleTime < renderer->nextSampleTime)
        ? renderer->nextSampleTime
        : sampleTime;
    uint32_t offset = 0;

    while (offset < frameCount) {
        uint32_t remaining = frameCount - offset;
        uint32_t chunk = remaining < maxSlice ? remaining : maxSlice;

        StereoAudioBufferList abl = {};
        abl.mNumberBuffers = 2;
        abl.mBuffers[0].mNumberChannels = 1;
        abl.mBuffers[0].mDataByteSize = chunk * sizeof(float);
        abl.mBuffers[0].mData = outLeft + offset;
        abl.mBuffers[1].mNumberChannels = 1;
        abl.mBuffers[1].mDataByteSize = chunk * sizeof(float);
        abl.mBuffers[1].mData = outRight + offset;

        AudioTimeStamp ts = {};
        ts.mSampleTime = static_cast<Float64>(baseTime + offset);
        ts.mFlags = kAudioTimeStampSampleTimeValid;

        AudioUnitRenderActionFlags flags = 0;
        OSStatus err = AudioUnitRender(
            renderer->au,
            &flags,
            &ts,
            0,
            chunk,
            reinterpret_cast<AudioBufferList *>(&abl)
        );
        if (err != noErr) {
            // Zero remaining output on error so callers never play stale samples.
            std::memset(outLeft + offset, 0, static_cast<size_t>(remaining) * sizeof(float));
            std::memset(outRight + offset, 0, static_cast<size_t>(remaining) * sizeof(float));
            return static_cast<int32_t>(err);
        }

        offset += chunk;
    }

    renderer->hasRendered = true;
    renderer->nextSampleTime = baseTime + frameCount;
    return noErr;
}

double SpatialMixerRenderer_GetLatencySeconds(SpatialMixerRendererRef renderer) {
    if (!renderer || !renderer->au) {
        return 0.0;
    }
    Float64 latency = 0.0;
    UInt32 size = sizeof(latency);
    OSStatus err = AudioUnitGetProperty(
        renderer->au,
        kAudioUnitProperty_Latency,
        kAudioUnitScope_Global,
        0,
        &latency,
        &size
    );
    return (err == noErr && latency >= 0.0) ? latency : 0.0;
}

uint32_t SpatialMixerRenderer_GetInputChannelCount(SpatialMixerRendererRef renderer) {
    return renderer ? renderer->inputChannelCount : 0;
}

uint32_t SpatialMixerRenderer_GetOutputType(SpatialMixerRendererRef renderer) {
    return renderer ? renderer->outputType : 0;
}

int32_t SpatialMixerRenderer_GetPresetID(SpatialMixerRendererRef renderer) {
    return renderer ? renderer->presetID : -1;
}

bool SpatialMixerRenderer_IsUsingPersonalizedHRTF(SpatialMixerRendererRef renderer) {
    if (!renderer || !renderer->au) {
        return false;
    }
    if (@available(macOS 13.0, *)) {
        UInt32 usingPersonalized = 0;
        UInt32 size = sizeof(usingPersonalized);
        OSStatus err = AudioUnitGetProperty(
            renderer->au,
            kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF,
            kAudioUnitScope_Global,
            0,
            &usingPersonalized,
            &size
        );
        return (err == noErr) && (usingPersonalized != 0);
    }
    return false;
}

int32_t SpatialMixerRenderer_GetUsesInternalReverb(SpatialMixerRendererRef renderer) {
    if (!renderer || !renderer->au) {
        return -1;
    }
    UInt32 usesReverb = 0;
    UInt32 size = sizeof(usesReverb);
    OSStatus err = AudioUnitGetProperty(
        renderer->au,
        kAudioUnitProperty_UsesInternalReverb,
        kAudioUnitScope_Global,
        0,
        &usesReverb,
        &size
    );
    return (err == noErr) ? static_cast<int32_t>(usesReverb != 0 ? 1 : 0) : -1;
}

uint32_t SpatialMixerRenderer_GetMaxFramesPerSlice(SpatialMixerRendererRef renderer) {
    return renderer ? renderer->maxFramesPerSlice : 0;
}

// MARK: - Lock-Free Real-Time Render Sync

struct SpatialRenderSync_s {
    std::atomic<int32_t> targetMode{0};
    std::atomic<int32_t> activeMode{0};
    std::atomic<float> targetGainTrim{1.0f};
    std::atomic<float> targetMasterVolume{1.0f};
    std::atomic<bool> masterMuted{false};
    std::atomic<bool> muted{false};
    std::atomic<bool> quiesced{true};
    std::atomic<bool> inRender{false};
    std::atomic<uint64_t> consumedFrames{0};
    std::atomic<bool> lastPullWasEmpty{false};
    std::atomic<uint64_t> sampleTime{0};
    std::atomic<bool> needsMixerReset{false};
};

SpatialRenderSyncRef SpatialRenderSync_Create(void) {
    return new SpatialRenderSync_s();
}

void SpatialRenderSync_Destroy(SpatialRenderSyncRef sync) {
    delete sync;
}

void SpatialRenderSync_SetTargetMode(SpatialRenderSyncRef sync, int32_t mode) {
    if (sync) sync->targetMode.store(mode, std::memory_order_release);
}

int32_t SpatialRenderSync_GetTargetMode(SpatialRenderSyncRef sync) {
    return sync ? sync->targetMode.load(std::memory_order_acquire) : 0;
}

void SpatialRenderSync_SetActiveMode(SpatialRenderSyncRef sync, int32_t mode) {
    if (sync) sync->activeMode.store(mode, std::memory_order_release);
}

int32_t SpatialRenderSync_GetActiveMode(SpatialRenderSyncRef sync) {
    return sync ? sync->activeMode.load(std::memory_order_acquire) : 0;
}

void SpatialRenderSync_SetTargetGainTrim(SpatialRenderSyncRef sync, float gain) {
    if (sync) sync->targetGainTrim.store(gain, std::memory_order_release);
}

float SpatialRenderSync_GetTargetGainTrim(SpatialRenderSyncRef sync) {
    return sync ? sync->targetGainTrim.load(std::memory_order_acquire) : 1.0f;
}

void SpatialRenderSync_SetTargetMasterVolume(SpatialRenderSyncRef sync, float volume) {
    if (!sync) return;
    float clamped = (volume == volume) ? volume : 0.0f; // NaN -> 0
    if (clamped < 0.0f) clamped = 0.0f;
    if (clamped > 1.0f) clamped = 1.0f;
    sync->targetMasterVolume.store(clamped, std::memory_order_release);
}

float SpatialRenderSync_GetTargetMasterVolume(SpatialRenderSyncRef sync) {
    return sync ? sync->targetMasterVolume.load(std::memory_order_acquire) : 1.0f;
}

void SpatialRenderSync_SetMasterMuted(SpatialRenderSyncRef sync, bool muted) {
    if (sync) sync->masterMuted.store(muted, std::memory_order_release);
}

bool SpatialRenderSync_IsMasterMuted(SpatialRenderSyncRef sync) {
    return sync ? sync->masterMuted.load(std::memory_order_acquire) : false;
}

void SpatialRenderSync_SetMuted(SpatialRenderSyncRef sync, bool muted) {
    if (sync) sync->muted.store(muted, std::memory_order_release);
}

bool SpatialRenderSync_IsMuted(SpatialRenderSyncRef sync) {
    return sync ? sync->muted.load(std::memory_order_acquire) : false;
}

void SpatialRenderSync_SetQuiesced(SpatialRenderSyncRef sync, bool quiesced) {
    if (sync) sync->quiesced.store(quiesced, std::memory_order_release);
}

bool SpatialRenderSync_IsQuiesced(SpatialRenderSyncRef sync) {
    return sync ? sync->quiesced.load(std::memory_order_acquire) : true;
}

void SpatialRenderSync_SetInRender(SpatialRenderSyncRef sync, bool inRender) {
    if (sync) sync->inRender.store(inRender, std::memory_order_seq_cst);
}

bool SpatialRenderSync_IsInRender(SpatialRenderSyncRef sync) {
    return sync ? sync->inRender.load(std::memory_order_seq_cst) : false;
}

void SpatialRenderSync_AddConsumedFrames(SpatialRenderSyncRef sync, uint64_t frames) {
    if (sync) sync->consumedFrames.fetch_add(frames, std::memory_order_acq_rel);
}

uint64_t SpatialRenderSync_GetConsumedFrames(SpatialRenderSyncRef sync) {
    return sync ? sync->consumedFrames.load(std::memory_order_acquire) : 0;
}

void SpatialRenderSync_ResetConsumedFrames(SpatialRenderSyncRef sync) {
    if (sync) sync->consumedFrames.store(0, std::memory_order_release);
}

void SpatialRenderSync_SetLastPullWasEmpty(SpatialRenderSyncRef sync, bool empty) {
    if (sync) sync->lastPullWasEmpty.store(empty, std::memory_order_release);
}

bool SpatialRenderSync_GetLastPullWasEmpty(SpatialRenderSyncRef sync) {
    return sync ? sync->lastPullWasEmpty.load(std::memory_order_acquire) : false;
}

void SpatialRenderSync_AddSampleTime(SpatialRenderSyncRef sync, uint64_t frames) {
    if (sync) sync->sampleTime.fetch_add(frames, std::memory_order_relaxed);
}

uint64_t SpatialRenderSync_GetSampleTime(SpatialRenderSyncRef sync) {
    return sync ? sync->sampleTime.load(std::memory_order_relaxed) : 0;
}

void SpatialRenderSync_SetNeedsMixerReset(SpatialRenderSyncRef sync, bool needsReset) {
    if (sync) sync->needsMixerReset.store(needsReset, std::memory_order_release);
}

bool SpatialRenderSync_TakeNeedsMixerReset(SpatialRenderSyncRef sync) {
    return sync ? sync->needsMixerReset.exchange(false, std::memory_order_acq_rel) : false;
}

} // extern "C"
