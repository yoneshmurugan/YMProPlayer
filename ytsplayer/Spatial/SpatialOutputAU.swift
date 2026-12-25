// SpatialOutputAU.swift
// ytsplayer
//
// Wraps kAudioUnitSubType_HALOutput bound to an EXPLICIT AudioObjectID supplied by
// CoreAudioHALEngine.currentDeviceID (never the system default output device).
// Adapted from Apple's OutputAU.mm with safe fallback for kAudioDevicePropertyDataSource
// errors on USB DACs, dongles, and HDMI interfaces.

import AudioToolbox
import AudioUnit
import CoreAudio
import Foundation
import IOKit.audio

enum SpatialOutputAUError: LocalizedError, Equatable {
    case invalidDeviceID
    case componentNotFound
    case osStatus(operation: String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidDeviceID:
            return "Invalid CoreAudio output device ID."
        case .componentNotFound:
            return "HALOutput AudioUnit component could not be found."
        case let .osStatus(operation, status):
            return "SpatialOutputAU \(operation) failed (OSStatus \(status))."
        }
    }
}

final class SpatialOutputAU {

    private(set) var audioUnit: AudioUnit?
    private(set) var currentDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private(set) var outputSampleRate: Double = 48_000.0
    private(set) var configuredChannelCount: Int = 2
    private(set) var isDiscreteSurroundConfigured: Bool = false
    private(set) var isRunning: Bool = false
    let maxFramesPerSlice: UInt32

    private var isInitialized: Bool = false

    init(maxFramesPerSlice: UInt32 = 4096) {
        self.maxFramesPerSlice = maxFramesPerSlice > 0 ? maxFramesPerSlice : 4096
    }

    deinit {
        dispose()
    }

    // MARK: - Lifecycle

    /// Configures and initializes the HALOutput unit for an explicit `deviceID`.
    /// Call `setRenderCallback(_:refCon:)` before calling `start()`, or pass them here.
    func configure(
        deviceID: AudioObjectID,
        renderCallback: AURenderCallback? = nil,
        refCon: UnsafeMutableRawPointer? = nil
    ) throws {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw SpatialOutputAUError.invalidDeviceID
        }

        dispose()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw SpatialOutputAUError.componentNotFound
        }

        var unit: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &unit)
        guard createStatus == noErr, let au = unit else {
            throw SpatialOutputAUError.osStatus(operation: "AudioComponentInstanceNew", status: createStatus)
        }

        audioUnit = au
        currentDeviceID = deviceID

        do {
            // 1. Disable input bus (element 1), enable output bus (element 0).
            var enableInput: UInt32 = 0
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    1,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "DisableIO(input)"
            )

            var enableOutput: UInt32 = 1
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Output,
                    0,
                    &enableOutput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "EnableIO(output)"
            )

            // 2. Bind explicitly to the device ID managed by CoreAudioHALEngine.
            var devID = deviceID
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioObjectID>.size)
                ),
                operation: "SetCurrentDevice"
            )

            // 2b. On multi-output devices (> 2ch), honor the user's preferred stereo pair
            //     via kAudioOutputUnitProperty_ChannelMap instead of blindly using channels 1-2.
            Self.applyPreferredStereoChannelMapIfNeeded(on: au, deviceID: deviceID)

            // 3. Query device output sample rate (after binding).
            let rate = Self.queryOutputSampleRate(for: deviceID)
            outputSampleRate = rate > 0 ? rate : 48_000.0

            // 4. Configure stereo non-interleaved Float32 format on input scope of bus 0
            //    (the format supplied by our render callback to AUHAL).
            var asbd = AudioStreamBasicDescription(
                mSampleRate: outputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Input,
                    0,
                    &asbd,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                operation: "SetStreamFormat"
            )

            // 5. Configure max frames per slice.
            var maxFrames = maxFramesPerSlice
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioUnitProperty_MaximumFramesPerSlice,
                    kAudioUnitScope_Global,
                    0,
                    &maxFrames,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "SetMaximumFramesPerSlice"
            )

            // 6. Install optional real-time render callback before initializing.
            if let callback = renderCallback {
                try setRenderCallback(callback, refCon: refCon)
            }

            // 7. Initialize AUHAL.
            try check(AudioUnitInitialize(au), operation: "AudioUnitInitialize")
            configuredChannelCount = 2
            isDiscreteSurroundConfigured = false
            isInitialized = true
        } catch {
            dispose()
            throw error
        }
    }

    /// Configures and initializes the HALOutput unit for discrete multichannel LPCM output
    /// (e.g., 6ch MPEG_5_1_A or 8ch MPEG_7_1_C over HDMI/DisplayPort/Thunderbolt/USB interface),
    /// bound explicitly to `deviceID` with identity channel mapping `0..<channelCount`.
    func configureDiscreteSurround(
        deviceID: AudioObjectID,
        channelCount: Int,
        layoutTag: AudioChannelLayoutTag,
        renderCallback: AURenderCallback,
        refCon: UnsafeMutableRawPointer?
    ) throws {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw SpatialOutputAUError.invalidDeviceID
        }
        guard channelCount > 2 && channelCount <= Int(MAX_MC_CHANNELS) else {
            throw SpatialOutputAUError.osStatus(operation: "ValidateDiscreteChannelCount", status: kAudio_ParamError)
        }

        dispose()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw SpatialOutputAUError.componentNotFound
        }

        var unit: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &unit)
        guard createStatus == noErr, let au = unit else {
            throw SpatialOutputAUError.osStatus(operation: "AudioComponentInstanceNew", status: createStatus)
        }

        audioUnit = au
        currentDeviceID = deviceID

        do {
            var enableInput: UInt32 = 0
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    1,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "DisableIO(input)"
            )

            var enableOutput: UInt32 = 1
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Output,
                    0,
                    &enableOutput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "EnableIO(output)"
            )

            var devID = deviceID
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioObjectID>.size)
                ),
                operation: "SetCurrentDevice"
            )

            let rate = Self.queryOutputSampleRate(for: deviceID)
            outputSampleRate = rate > 0 ? rate : 48_000.0

            var asbd = AudioStreamBasicDescription(
                mSampleRate: outputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
                mChannelsPerFrame: UInt32(channelCount),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Input,
                    0,
                    &asbd,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                operation: "SetDiscreteStreamFormat"
            )

            if layoutTag != kAudioChannelLayoutTag_Unknown {
                var layout = AudioChannelLayout()
                layout.mChannelLayoutTag = layoutTag
                _ = AudioUnitSetProperty(
                    au,
                    kAudioUnitProperty_AudioChannelLayout,
                    kAudioUnitScope_Input,
                    0,
                    &layout,
                    UInt32(MemoryLayout<AudioChannelLayout>.size)
                )
            }

            let deviceOutputChannels = max(channelCount, Self.queryOutputChannelCount(for: deviceID))
            var channelMap = [Int32](repeating: -1, count: deviceOutputChannels)
            for ch in 0..<channelCount {
                channelMap[ch] = Int32(ch)
            }
            channelMap.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                _ = AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_ChannelMap,
                    kAudioUnitScope_Output,
                    0,
                    base,
                    UInt32(buf.count * MemoryLayout<Int32>.size)
                )
            }

            var maxFrames = maxFramesPerSlice
            try check(
                AudioUnitSetProperty(
                    au,
                    kAudioUnitProperty_MaximumFramesPerSlice,
                    kAudioUnitScope_Global,
                    0,
                    &maxFrames,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                operation: "SetMaximumFramesPerSlice"
            )

            try setRenderCallback(renderCallback, refCon: refCon)
            try check(AudioUnitInitialize(au), operation: "AudioUnitInitialize(Discrete)")

            configuredChannelCount = channelCount
            isDiscreteSurroundConfigured = true
            isInitialized = true
        } catch {
            dispose()
            throw error
        }
    }

    func setRenderCallback(_ callback: AURenderCallback, refCon: UnsafeMutableRawPointer?) throws {
        guard let au = audioUnit else {
            throw SpatialOutputAUError.invalidDeviceID
        }
        var structCB = AURenderCallbackStruct(inputProc: callback, inputProcRefCon: refCon)
        try check(
            AudioUnitSetProperty(
                au,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &structCB,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ),
            operation: "SetRenderCallback"
        )
    }

    func start() throws {
        guard let au = audioUnit, isInitialized else {
            throw SpatialOutputAUError.invalidDeviceID
        }
        guard !isRunning else { return }
        try check(AudioOutputUnitStart(au), operation: "AudioOutputUnitStart")
        isRunning = true
    }

    func stop() {
        guard let au = audioUnit else {
            isRunning = false
            return
        }
        if isRunning {
            AudioOutputUnitStop(au)
            isRunning = false
        }
    }

    func reset() {
        guard let au = audioUnit else { return }
        AudioUnitReset(au, kAudioUnitScope_Global, 0)
    }

    func dispose() {
        stop()
        if let au = audioUnit {
            if isInitialized {
                AudioUnitUninitialize(au)
                isInitialized = false
            }
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        currentDeviceID = AudioObjectID(kAudioObjectUnknown)
        configuredChannelCount = 2
        isDiscreteSurroundConfigured = false
    }

    // MARK: - Device & Spatial Routing Helpers

    /// Detects the appropriate `AUSpatialMixerOutputType` for an explicit `AudioObjectID`.
    /// Never throws on missing/unsupported `kAudioDevicePropertyDataSource` (USB DACs, dongles, HDMI);
    /// safely falls back to `.headphones`.
    static func detectSpatialOutputType(for deviceID: AudioObjectID) -> AUSpatialMixerOutputType {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return .spatialMixerOutputType_Headphones
        }

        let transport = queryTransportType(for: deviceID)

        // Bluetooth headphones/IEMs always render with headphone HRTF.
        if let transport = transport,
           transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return .spatialMixerOutputType_Headphones
        }

        // Safely query output data source (USB DACs/dongles/HDMI often omit or fail this property).
        if let dataSource = queryDataSource(for: deviceID) {
            switch dataSource {
            case UInt32(kIOAudioOutputPortSubTypeInternalSpeaker):
                return .spatialMixerOutputType_BuiltInSpeakers
            case UInt32(kIOAudioOutputPortSubTypeHeadphones):
                return .spatialMixerOutputType_Headphones
            case UInt32(kIOAudioOutputPortSubTypeExternalSpeaker):
                return .spatialMixerOutputType_ExternalSpeakers
            default:
                break
            }
        }

        // Explicitly treat HDMI, DisplayPort, and non-headphone Thunderbolt outputs as external speakers.
        if let transport = transport {
            if transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort {
                return .spatialMixerOutputType_ExternalSpeakers
            }
            if transport == kAudioDeviceTransportTypeThunderbolt {
                let uid = queryDeviceUID(for: deviceID) ?? ""
                let name = queryDeviceName(for: deviceID) ?? ""
                let headphoneTokens = ["headphone", "headset", "airpod", "ear", "beats", "buds"]
                if headphoneTokens.contains(where: { uid.localizedCaseInsensitiveContains($0) || name.localizedCaseInsensitiveContains($0) }) {
                    return .spatialMixerOutputType_Headphones
                }
                return .spatialMixerOutputType_ExternalSpeakers
            }
        }

        // Fallback when kAudioDevicePropertyDataSource is unavailable:
        // recognize MacBook built-in speakers explicitly by UID; treat USB DACs/dongles/IEMs as headphones.
        if queryDeviceUID(for: deviceID) == "BuiltInSpeakerDevice" {
            return .spatialMixerOutputType_BuiltInSpeakers
        }
        return .spatialMixerOutputType_Headphones
    }

    /// Maps `(SpatialAudioMode, AUSpatialMixerOutputType)` to the verified macOS factory preset ID
    /// (or `SMR_Preset_DryStudio` sentinel for `.dryStudio`).
    ///   - ID 0: Built-In Speaker Media Playback
    ///   - ID 1: Headphone Media Playback Default
    ///   - ID 2: Headphone Media Playback Movie
    ///   - ID 3: Dry Studio (no factory preset, internal reverb disabled)
    static func factoryPresetID(
        for mode: SpatialAudioMode,
        outputType: AUSpatialMixerOutputType
    ) -> Int32 {
        if mode == .dryStudio {
            return Int32(SMR_Preset_DryStudio.rawValue)
        }
        if outputType == .spatialMixerOutputType_BuiltInSpeakers {
            return Int32(SMR_Preset_BuiltInSpeakerMediaPlayback.rawValue)
        }
        switch mode {
        case .movie:
            return Int32(SMR_Preset_HeadphoneMovie.rawValue)
        case .default, .off:
            return Int32(SMR_Preset_HeadphoneDefault.rawValue)
        case .dryStudio:
            return Int32(SMR_Preset_DryStudio.rawValue)
        }
    }

    /// Human-readable label for UI / Signal Path display.
    static func outputTypeLabel(for outputType: AUSpatialMixerOutputType) -> String {
        switch outputType {
        case .spatialMixerOutputType_BuiltInSpeakers:
            return "Built-In Speakers"
        case .spatialMixerOutputType_ExternalSpeakers:
            return "External Speakers"
        case .spatialMixerOutputType_Headphones:
            return "Headphones · Generic HRTF"
        @unknown default:
            return "Headphones · Generic HRTF"
        }
    }

    /// Returns total output latency in seconds (AU latency + device latency + safety offset + buffer).
    func outputLatencySeconds() -> Double {
        var totalSeconds = 0.0

        if let au = audioUnit {
            var auLatency: Float64 = 0.0
            var size = UInt32(MemoryLayout<Float64>.size)
            if AudioUnitGetProperty(au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &auLatency, &size) == noErr,
               auLatency > 0 {
                totalSeconds += auLatency
            }
        }

        guard currentDeviceID != AudioObjectID(kAudioObjectUnknown), outputSampleRate > 0 else {
            return totalSeconds
        }

        var frames: UInt32 = 0
        for selector in [
            kAudioDevicePropertyLatency,
            kAudioDevicePropertySafetyOffset,
            kAudioDevicePropertyBufferFrameSize
        ] {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(currentDeviceID, &addr) {
                var value: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &value) == noErr {
                    frames += value
                }
            }
        }

        totalSeconds += Double(frames) / outputSampleRate
        return totalSeconds
    }

    /// Queries the nominal sample rate of `deviceID`, falling back to `kAudioDevicePropertyStreamFormat`.
    static func queryOutputSampleRate(for deviceID: AudioObjectID) -> Double {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return -1.0 }

        var nominalAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nominalRate: Float64 = 0.0
        var nominalSize = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectHasProperty(deviceID, &nominalAddr),
           AudioObjectGetPropertyData(deviceID, &nominalAddr, 0, nil, &nominalSize, &nominalRate) == noErr,
           nominalRate > 0 {
            return nominalRate
        }

        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectHasProperty(deviceID, &formatAddr),
           AudioObjectGetPropertyData(deviceID, &formatAddr, 0, nil, &formatSize, &asbd) == noErr,
           asbd.mSampleRate > 0 {
            return asbd.mSampleRate
        }

        return -1.0
    }

    // MARK: - Private CoreAudio Property Queries

    private static func queryTransportType(for deviceID: AudioObjectID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }

    private static func queryDataSource(for deviceID: AudioObjectID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &source) == noErr else {
            return nil
        }
        return source
    }

    private static func queryDeviceUID(for deviceID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var uidCF: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uidCF) == noErr,
              let uid = uidCF?.takeRetainedValue() as String? else {
            return nil
        }
        return uid
    }

    private static func queryDeviceName(for deviceID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var nameCF: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameCF) == noErr,
              let name = nameCF?.takeRetainedValue() as String? else {
            return nil
        }
        return name
    }

    /// Returns total output channel count by summing `kAudioDevicePropertyStreamConfiguration` buffers.
    static func queryOutputChannelCount(for deviceID: AudioObjectID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func applyPreferredStereoChannelMapIfNeeded(on au: AudioUnit, deviceID: AudioObjectID) {
        let totalChannels = queryOutputChannelCount(for: deviceID)
        guard totalChannels > 2 else { return }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelsForStereo,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return }

        var preferred: [UInt32] = [0, 0]
        var size = UInt32(preferred.count * MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &preferred) == noErr else {
            return
        }

        let leftIdx = Int(preferred[0]) - 1   // CoreAudio channel indices are 1-based.
        let rightIdx = Int(preferred[1]) - 1
        guard leftIdx >= 0, rightIdx >= 0, leftIdx < totalChannels, rightIdx < totalChannels, leftIdx != rightIdx else {
            return
        }

        var channelMap = [Int32](repeating: -1, count: totalChannels)
        channelMap[leftIdx] = 0
        channelMap[rightIdx] = 1
        channelMap.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = AudioUnitSetProperty(
                au,
                kAudioOutputUnitProperty_ChannelMap,
                kAudioUnitScope_Output,
                0,
                base,
                UInt32(buf.count * MemoryLayout<Int32>.size)
            )
        }
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw SpatialOutputAUError.osStatus(operation: operation, status: status)
        }
    }
}
