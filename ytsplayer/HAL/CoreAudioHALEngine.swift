// CoreAudioHALEngine.swift
// ytsplayer
//
// High-level Swift wrapper around the CoreAudio Hardware Abstraction Layer.

import CoreAudio
import AudioToolbox
import Foundation

// MARK: - Notifications

extension Notification.Name {
    static let audioDeviceDidChange = Notification.Name("ytsplayer.audioDeviceDidChange")
    static let hardwareVolumeDidChange = Notification.Name("ytsplayer.hardwareVolumeDidChange")
    static let hogModeDidChange = Notification.Name("ytsplayer.hogModeDidChange")
}

// MARK: - Engine

@MainActor
final class CoreAudioHALEngine {

    // ── Volume & Bit-Perfect Mode ──────────────────────────────────────────

    static let sampleRatePreRollDefaultsKey = "sampleRatePreRollMs"
    static let allowedSampleRatePreRollValues: [Int] = [0, 100, 250, 500, 1000]

    static func normalizeSampleRatePreRollMs(_ value: Int) -> Int {
        let clamped = max(0, min(2000, value))
        return allowedSampleRatePreRollValues.min(by: { lhs, rhs in
            let lhsDist = abs(lhs - clamped)
            let rhsDist = abs(rhs - clamped)
            return lhsDist == rhsDist ? lhs < rhs : lhsDist < rhsDist
        }) ?? 0
    }

    var sampleRatePreRollMs: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.sampleRatePreRollDefaultsKey)
            return Self.normalizeSampleRatePreRollMs(stored)
        }
        set {
            UserDefaults.standard.set(
                Self.normalizeSampleRatePreRollMs(newValue),
                forKey: Self.sampleRatePreRollDefaultsKey
            )
        }
    }

    var isBitPerfect: Bool {
        get { AEC_GetIsBitPerfect(context) }
        set { AEC_SetIsBitPerfect(context, newValue) }
    }

    var softwareVolume: Float {
        get { AEC_GetSoftwareVolume(context) }
        set { AEC_SetSoftwareVolume(context, max(0.0, min(1.0, newValue))) }
    }

    // ── Hardware Volume ────────────────────────────────────────────────────────

    func hasHardwareVolume() -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(currentDeviceID, &addr) { return true }
        addr.mElement = 1
        return AudioObjectHasProperty(currentDeviceID, &addr)
    }

    func getHardwareVolume() -> Float32? {
        guard currentDeviceID != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        addr.mElement = 1
        if AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        return nil
    }

    @discardableResult
    func setHardwareVolume(_ volume: Float32) -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else { return false }
        let clamped = max(0.0, min(1.0, volume))
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        var val = clamped
        let size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectSetPropertyData(currentDeviceID, &addr, 0, nil, size, &val) == noErr {
            return true
        }
        var success = false
        for ch: AudioObjectPropertyElement in [1, 2] {
            addr.mElement = ch
            if AudioObjectSetPropertyData(currentDeviceID, &addr, 0, nil, size, &val) == noErr {
                success = true
            }
        }
        return success
    }

    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?

    func registerVolumeChangeListener() {
        removeVolumeChangeListener()
        guard currentDeviceID != kAudioObjectUnknown else { return }
        
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(currentDeviceID, &addr) {
            addr.mElement = 1
            if !AudioObjectHasProperty(currentDeviceID, &addr) { return }
        }
        
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self, let vol = self.getHardwareVolume() else { return }
            NotificationCenter.default.post(
                name: .hardwareVolumeDidChange,
                object: nil,
                userInfo: ["volume": vol]
            )
        }
        self.volumeListenerBlock = block
        AudioObjectAddPropertyListenerBlock(currentDeviceID, &addr, DispatchQueue.main, block)
    }

    func removeVolumeChangeListener() {
        guard let block = volumeListenerBlock, currentDeviceID != kAudioObjectUnknown else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(currentDeviceID, &addr, DispatchQueue.main, block)
        addr.mElement = 1
        AudioObjectRemovePropertyListenerBlock(currentDeviceID, &addr, DispatchQueue.main, block)
        volumeListenerBlock = nil
    }
    
    // ── DSP Properties ─────────────────────────────────────────────────────────
    
    var crossfeedEnabled: Bool {
        get { AEC_GetCrossfeedEnabled(context) }
        set { AEC_SetCrossfeedEnabled(context, newValue) }
    }
    
    var eqEnabled: Bool {
        get { AEC_GetEQEnabled(context) }
        set { AEC_SetEQEnabled(context, newValue) }
    }
    
    func setEQBandGain(index: Int, gainDB: Float) {
        AEC_SetEQBandGain(context, Int32(index), gainDB)
    }
    
    func getEQBandGain(index: Int) -> Float {
        return AEC_GetEQBandGain(context, Int32(index))
    }

    var eqPreampDB: Float {
        get { AudioEngine_GetEQPreampDB(context) }
        set { setEQPreamp(db: newValue) }
    }

    func setEQPreamp(db: Float) {
        let clamped = max(-15.0, min(6.0, db))
        AudioEngine_SetEQPreampDB(context, clamped)
    }

    func getEQPreamp() -> Float {
        AudioEngine_GetEQPreampDB(context)
    }

    // ── Device Discovery ───────────────────────────────────────────────────────
    private(set) var currentDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private(set) var isHogMode: Bool = false
    private(set) var ioProcID: AudioDeviceIOProcID?
    private(set) var lastLoadError: String?
    private var isSwitchingSampleRate = false
    private var routeSuppressionCount = 0
    private var loadGeneration: UInt64 = 0
    private var isLoadingTrack = false
    private var lastDeviceTopologyChangeAt: Date?
    private var knownJackConnectedUIDs: Set<String> = []
    private var isSuppressingRouteNotifications: Bool {
        routeSuppressionCount > 0 || isSwitchingSampleRate
    }

    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesListListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceAliveListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceDataSourceListenerBlock: AudioObjectPropertyListenerBlock?
    private var listenedDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var lastKnownDataSource: UInt32 = 0
    private var knownOutputDeviceUIDs: Set<String> = []

    var currentDeviceUID: String {
        getUID(for: currentDeviceID)
    }

    /// Shared C engine context (ring buffer, atomics)
    let context: UnsafeMutablePointer<AudioEngineContext>

    private var decoderWorker: OpaquePointer?
    private var avDecoderWorker: OpaquePointer?
    private var flacStreamWorker: OpaquePointer?
    private var avStreamWorker: OpaquePointer?
    private var streamCancelHandler: (() -> Void)?

    // Ring buffer: 4_194_304 frames = power-of-two, ~95s at 44.1kHz
    private let ringBufferCapacity: Int = 4_194_304

    init() {
        context = AudioEngineContext_Create(ringBufferCapacity)
        
        let storedUID = UserDefaults.standard.string(forKey: "outputDeviceUID") ?? ""
        // Any built-in speaker/headphone UID or empty string belongs to System Default auto-switching
        if storedUID.isEmpty || storedUID == "BuiltInSpeakerDevice" || storedUID == "BuiltInHeadphoneOutputDevice" || storedUID == "system_default" {
            UserDefaults.standard.set("", forKey: "outputDeviceUID")
            currentDeviceID = discoverDefaultOutputDevice()
        } else if let devId = CoreAudioHALEngine.findDeviceIDStatic(forUID: storedUID),
                  CoreAudioHALEngine.isValidOutputDeviceStatic(devId) {
            currentDeviceID = devId
        } else {
            UserDefaults.standard.set("", forKey: "outputDeviceUID")
            currentDeviceID = discoverDefaultOutputDevice()
        }
        UserDefaults.standard.set(String(currentDeviceID), forKey: "outputDeviceID")
        let initialDevices = allValidOutputDevices()
        knownOutputDeviceUIDs = Set(initialDevices.map(\.uid))
        knownJackConnectedUIDs = Set(initialDevices.filter { isHeadphoneJackConnected($0.id) }.map(\.uid))

        registerDeviceChangeListener()
        registerVolumeChangeListener()
    }

    deinit {
        // Cannot call @MainActor methods from deinit — inline teardown directly
        AEC_SetIsPlaying(context, false)
        if let id = ioProcID {
            AudioDeviceStop(currentDeviceID, id)
            AudioEngine_DestroyIOProc(currentDeviceID, id)
        }
        // Release hog mode if held
        if isHogMode {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyHogMode,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            var pid = pid_t(-1)
            let size = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectSetPropertyData(currentDeviceID, &addr, 0, nil, size, &pid)
        }
        AudioEngineContext_Destroy(context)
    }

    // MARK: - Device Discovery

    private func discoverDefaultOutputDevice() -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        
        if status != noErr || deviceID == kAudioObjectUnknown {
            NSLog("[ytsplayer] Failed to get default output device (status: \(status)). Attempting fallback...")
            // Fallback: get all devices and pick the first one with output streams
            var allDevicesAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            var allSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &allDevicesAddr, 0, nil, &allSize) == noErr {
                let count = Int(allSize) / MemoryLayout<AudioObjectID>.size
                var allDevices = [AudioObjectID](repeating: 0, count: count)
                if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &allDevicesAddr, 0, nil, &allSize, &allDevices) == noErr {
                    for dev in allDevices {
                        var streamAddr = AudioObjectPropertyAddress(
                            mSelector: kAudioDevicePropertyStreams,
                            mScope:    kAudioDevicePropertyScopeOutput,
                            mElement:  kAudioObjectPropertyElementMain
                        )
                        var streamSize: UInt32 = 0
                        if AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &streamSize) == noErr && streamSize > 0 {
                            NSLog("[ytsplayer] Found fallback output device: \(dev)")
                            return dev
                        }
                    }
                }
            }
        }
        
        NSLog("[ytsplayer] Selected output device: \(deviceID)")
        return deviceID
    }
    
    func isValidOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        CoreAudioHALEngine.isValidOutputDeviceStatic(deviceID)
    }

    static func isValidOutputDeviceStatic(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        var streamSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize)
        return status == noErr && streamSize > 0
    }

    func getUID(for deviceID: AudioDeviceID) -> String {
        CoreAudioHALEngine.getUIDStatic(for: deviceID)
    }

    static func getUIDStatic(for deviceID: AudioDeviceID) -> String {
        guard deviceID != kAudioObjectUnknown else { return "" }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var uidCF: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uidCF)
        if status == noErr, let uid = uidCF?.takeRetainedValue() as String? {
            return uid
        }
        return ""
    }

    func findDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        CoreAudioHALEngine.findDeviceIDStatic(forUID: targetUID)
    }

    static func findDeviceIDStatic(forUID targetUID: String) -> AudioDeviceID? {
        guard !targetUID.isEmpty else { return nil }
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size, &devices) == noErr else { return nil }
        
        for dev in devices {
            if getUIDStatic(for: dev) == targetUID && isValidOutputDeviceStatic(dev) {
                return dev
            }
        }
        return nil
    }
    
    private func withSuppressedRouteNotifications<T>(_ body: () -> T) -> T {
        routeSuppressionCount += 1
        let result = body()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.routeSuppressionCount = max(0, self.routeSuppressionCount - 1)
        }
        return result
    }

    func setOutputDevice(to deviceID: AudioDeviceID, isManualOverride: Bool = true) {
        if currentDeviceID == deviceID && !isManualOverride { return }
        let oldDevice = currentDeviceID
        let wasPlaying = isPlayingValue || isLoadingTrack
        let previousFrame = currentFrameValue
        let previousSampleRate = context.pointee.sampleRate
        loadGeneration &+= 1
        isLoadingTrack = false
        stopPlayback()
        cleanupDecoders()
        RingBuffer_Reset(context.pointee.ringBuffer)
        if isHogMode || checkHogMode() {
            _ = releaseHogMode()
        }
        removeCurrentDeviceListeners()
        removeVolumeChangeListener()

        currentDeviceID = deviceID
        let uid = getUID(for: deviceID)
        if isManualOverride {
            UserDefaults.standard.set(uid, forKey: "outputDeviceUID")
        } else {
            UserDefaults.standard.set("", forKey: "outputDeviceUID")
        }
        UserDefaults.standard.set(String(deviceID), forKey: "outputDeviceID")
        registerCurrentDeviceListeners()
        registerVolumeChangeListener()

        if UserDefaults.standard.bool(forKey: "hogModeEnabled") {
            _ = acquireHogMode()
        } else {
            isHogMode = false
        }

        // Notify with details so playback can resume smoothly on the newly selected output
        NotificationCenter.default.post(
            name: .audioDeviceDidChange,
            object: nil,
            userInfo: [
                "previousDeviceID": oldDevice,
                "wasPlaying": wasPlaying,
                "previousFrame": previousFrame,
                "previousSampleRate": previousSampleRate,
                "manualSelection": isManualOverride,
                "newDeviceID": deviceID,
                "isHeadphonesConnected": isHeadphoneOrBluetoothDevice(deviceID, uid: uid)
            ]
        )
    }

    func resetToSystemDefault() {
        let defaultDev = discoverDefaultOutputDevice()
        setOutputDevice(to: defaultDev, isManualOverride: false)
    }

    // MARK: - Hog Mode

    func checkHogMode() -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var hogPID = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &hogPID)
        return status == noErr && hogPID == pid_t(ProcessInfo.processInfo.processIdentifier)
    }

    private func currentHogOwnerPID(for deviceID: AudioObjectID) -> (status: OSStatus, pid: pid_t) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var hogPID = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &hogPID)
        return (status, hogPID)
    }

    @discardableResult
    func acquireHogMode() -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else {
            isHogMode = false
            return false
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )

        if checkHogMode() {
            isHogMode = true
            return true
        }

        let devID = currentDeviceID
        let devUID = getUID(for: devID)

        return withSuppressedRouteNotifications {
            var pid = pid_t(ProcessInfo.processInfo.processIdentifier)
            let size = UInt32(MemoryLayout<pid_t>.size)
            var status = AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &pid)
            var acquired = (status == noErr) && checkHogMode()

            if !acquired {
                let firstOwner = currentHogOwnerPID(for: devID)
                NSLog("[ytsplayer] acquireHogMode initial attempt failed on device \(devID) (UID: \(devUID)): OSStatus=\(status), owningPID=\(firstOwner.pid) (queryOSStatus=\(firstOwner.status)); retrying in 75ms...")
                usleep(75_000)
                pid = pid_t(ProcessInfo.processInfo.processIdentifier)
                status = AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &pid)
                acquired = (status == noErr) && checkHogMode()

                if !acquired {
                    let finalOwner = currentHogOwnerPID(for: devID)
                    NSLog("[ytsplayer] acquireHogMode retry failed on device \(devID) (UID: \(devUID)): OSStatus=\(status), owningPID=\(finalOwner.pid) (queryOSStatus=\(finalOwner.status))")
                }
            }

            isHogMode = acquired
            return acquired
        }
    }

    @discardableResult
    func releaseHogMode() -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else {
            isHogMode = false
            return true
        }
        if !checkHogMode() {
            isHogMode = false
            return true
        }
        return withSuppressedRouteNotifications {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyHogMode,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            var pid = pid_t(-1)
            let size = UInt32(MemoryLayout<pid_t>.size)
            let status = AudioObjectSetPropertyData(currentDeviceID, &addr, 0, nil, size, &pid)
            if status == noErr { isHogMode = false }
            return status == noErr
        }
    }

    @discardableResult
    func setHogModeSafe(_ enable: Bool) -> Bool {
        if isPlayingValue { stopPlayback() }
        
        // We MUST destroy the IOProc before changing Hog Mode. 
        // Core Audio caches device exclusivity on the IOProc itself.
        if let id = ioProcID {
            AudioEngine_DestroyIOProc(currentDeviceID, id)
            ioProcID = nil
        }
        
        let result = enable ? acquireHogMode() : releaseHogMode()
        
        NotificationCenter.default.post(
            name: .hogModeDidChange,
            object: nil,
            userInfo: ["isHogMode": isHogMode]
        )
        
        return result
    }

    // MARK: - Sample Rate

    func availableSampleRateRanges(for deviceID: AudioObjectID? = nil) -> [ClosedRange<Double>] {
        let dev = deviceID ?? currentDeviceID
        guard dev != kAudioObjectUnknown else { return [] }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        guard count > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges.compactMap { range in
            let low = min(range.mMinimum, range.mMaximum)
            let high = max(range.mMinimum, range.mMaximum)
            guard high > 0 else { return nil }
            return low...high
        }
    }

    func availableSampleRates() -> [Double] {
        let ranges = availableSampleRateRanges()
        guard !ranges.isEmpty else { return [] }
        let standardRates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000]
        var rates = Set<Double>()
        for range in ranges {
            if abs(range.upperBound - range.lowerBound) < 1.0 {
                rates.insert(range.lowerBound)
            } else {
                for sr in standardRates where sr >= range.lowerBound - 1.0 && sr <= range.upperBound + 1.0 {
                    rates.insert(sr)
                }
                rates.insert(range.lowerBound)
                rates.insert(range.upperBound)
            }
        }
        return rates.sorted()
    }

    func isSampleRateSupported(_ rate: Double) -> Bool {
        isSampleRateSupported(rate, on: currentDeviceID)
    }

    func isSampleRateSupported(_ rate: Double, on deviceID: AudioObjectID) -> Bool {
        guard rate > 0, deviceID != kAudioObjectUnknown else { return false }
        let ranges = availableSampleRateRanges(for: deviceID)
        guard !ranges.isEmpty else { return false }
        return ranges.contains { rate >= ($0.lowerBound - 1.0) && rate <= ($0.upperBound + 1.0) }
    }

    private func currentNominalSampleRate() -> Double? {
        guard currentDeviceID != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return nil
        }
        return rate
    }

    private func currentActualSampleRate() -> Double? {
        guard currentDeviceID != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyActualSampleRate,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(currentDeviceID, &addr) else { return nil }
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return nil
        }
        return rate
    }

    private func verifyHardwareSampleRate(expected: Double) -> Bool {
        if let nominal = currentNominalSampleRate(), abs(nominal - expected) >= 1.0 {
            NSLog("[ytsplayer] Post-start NominalSampleRate mismatch: expected \(expected)Hz, got \(nominal)Hz")
            return false
        }
        if let actual = currentActualSampleRate(), actual > 0, abs(actual - expected) >= 100.0 {
            NSLog("[ytsplayer] Post-start ActualSampleRate mismatch: expected \(expected)Hz, got \(actual)Hz")
            return false
        }
        return true
    }

    private static func formatSampleRate(_ rate: Double) -> String {
        let khz = rate / 1000.0
        return khz.truncatingRemainder(dividingBy: 1.0) == 0 ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
    }

    @discardableResult
    func setHardwareSampleRate(_ rate: Double) async -> Bool {
        guard currentDeviceID != kAudioObjectUnknown else { return false }
        
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var current = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &current)
        if abs(current - rate) < 1.0 {
            context.pointee.sampleRate = UInt32(rate)
            return true
        }
        
        isSwitchingSampleRate = true
        routeSuppressionCount += 1
        defer {
            isSwitchingSampleRate = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.routeSuppressionCount = max(0, self.routeSuppressionCount - 1)
            }
        }

        let ranges = availableSampleRateRanges()
        if !ranges.isEmpty {
            let rangeStrings = ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ", ")
            NSLog("[ytsplayer] Reported ranges: \(rangeStrings)")
        } else {
            NSLog("[ytsplayer] Device did not report supported sample rates, attempting anyway...")
        }

        let shouldRamp = isPlayingValue
        if shouldRamp {
            await rampGain(to: 0.0, steps: 25, durationMs: 25)
        }

        var setAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var targetRate = Float64(rate)
        let dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectSetPropertyData(currentDeviceID, &setAddr, 0, nil, dataSize, &targetRate)

        // Core Audio nominal sample rate transitions can take up to ~1s on cold wakeup
        if status == noErr {
            await waitForSampleRate(expected: rate, timeoutMs: 1000)
        }
        if shouldRamp {
            await rampGain(to: 1.0, steps: 25, durationMs: 25)
        } else {
            AEC_SetOutputGain(context, 1.0)
        }

        var finalRate = Float64(0)
        AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &finalRate)
        let success = (abs(finalRate - rate) < 1.0)

        if success {
            context.pointee.sampleRate = UInt32(rate)
            NSLog("[ytsplayer] Successfully switched hardware sample rate to \(rate)Hz")
        } else {
            NSLog("[ytsplayer] Hardware sample rate failed to reach \(rate)Hz, currently at \(finalRate)Hz (status: \(status))")
        }
        
        return success
    }

    private func rampGain(to target: Float, steps: Int, durationMs: Int) async {
        let nsPerStep = UInt64(durationMs) * 1_000_000 / UInt64(steps)
        let current   = AEC_GetOutputGain(context)
        let delta     = (target - current) / Float(steps)
        for i in 1...steps {
            AEC_SetOutputGain(context, current + delta * Float(i))
            try? await Task.sleep(nanoseconds: nsPerStep)
        }
        AEC_SetOutputGain(context, target)
    }

    private func waitForSampleRate(expected: Double, timeoutMs: Int = 1000) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            var current = Float64(0)
            var size = UInt32(MemoryLayout<Float64>.size)
            AudioObjectGetPropertyData(currentDeviceID, &addr, 0, nil, &size, &current)
            if abs(current - expected) < 1.0 { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - IOProc

    private func setupAndStartIOProc() -> Bool {
        if ioProcID != nil {
            stopPlayback()
        }

        guard currentDeviceID != kAudioObjectUnknown,
              isValidOutputDevice(currentDeviceID),
              isDeviceAlive(currentDeviceID) else {
            NSLog("[ytsplayer] setupAndStartIOProc aborted: device \(currentDeviceID) is unknown, invalid, or not alive.")
            return false
        }

        var status: OSStatus = -1
        let maxRetries = 5

        for i in 1...maxRetries {
            guard isValidOutputDevice(currentDeviceID), isDeviceAlive(currentDeviceID) else {
                NSLog("[ytsplayer] setupAndStartIOProc aborted during retry \(i): device \(currentDeviceID) disappeared.")
                return false
            }

            var procID: AudioDeviceIOProcID? = nil
            status = AudioEngine_CreateIOProc(currentDeviceID, context, &procID)
            
            if status == noErr, let p = procID {
                ioProcID = p
                
                // Allow a brief settling time before starting
                usleep(50_000) // 50ms
                
                let startStatus = AudioDeviceStart(currentDeviceID, p)
                if startStatus == noErr {
                    NSLog("[ytsplayer] IOProc created and started successfully on attempt \(i).")
                    return true
                } else {
                    NSLog("[ytsplayer] AudioDeviceStart failed (status: \(startStatus)). Destroying IOProc and retrying \(i)/\(maxRetries)...")
                    AudioDeviceStop(currentDeviceID, p)
                    AudioEngine_DestroyIOProc(currentDeviceID, p)
                    ioProcID = nil
                }
            } else {
                NSLog("[ytsplayer] AudioEngine_CreateIOProc failed (status: \(status)). Retrying \(i)/\(maxRetries)...")
            }
            
            // Sleep longer on subsequent failures to let CoreAudio unwedge
            usleep(useconds_t(200_000 * i)) 
        }

        NSLog("[ytsplayer] setupAndStartIOProc completely failed after \(maxRetries) attempts.")
        return false
    }

    private func setupAndStartIOProcAsync(
        generation: UInt64,
        expectedSampleRate: Double,
        maintainHogMode: Bool
    ) async -> (succeeded: Bool, lastStatus: OSStatus) {
        if ioProcID != nil {
            stopPlayback()
        }

        guard currentDeviceID != kAudioObjectUnknown,
              isValidOutputDevice(currentDeviceID),
              isDeviceAlive(currentDeviceID) else {
            NSLog("[ytsplayer] setupAndStartIOProcAsync aborted: device \(currentDeviceID) is unknown, invalid, or not alive.")
            return (false, kAudioHardwareBadDeviceError)
        }

        var lastStatus: OSStatus = -1
        var didBounceReleaseHog = false
        let maxRetries = 6

        for i in 1...maxRetries {
            guard !Task.isCancelled, generation == loadGeneration else {
                return (false, lastStatus)
            }
            guard isValidOutputDevice(currentDeviceID), isDeviceAlive(currentDeviceID) else {
                NSLog("[ytsplayer] setupAndStartIOProcAsync aborted during retry \(i): device \(currentDeviceID) disappeared.")
                return (false, kAudioHardwareBadDeviceError)
            }

            // After a Hog Mode bounce on EAGAIN (35), re-acquire Hog Mode and re-assert sample rate
            // before attempting to start the IOProc again.
            if didBounceReleaseHog {
                didBounceReleaseHog = false
                if maintainHogMode && !checkHogMode() {
                    _ = acquireHogMode()
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled, generation == loadGeneration else {
                        return (false, lastStatus)
                    }
                }
                if expectedSampleRate > 0,
                   let nominal = currentNominalSampleRate(),
                   abs(nominal - expectedSampleRate) >= 1.0 {
                    _ = await setHardwareSampleRate(expectedSampleRate)
                    guard !Task.isCancelled, generation == loadGeneration else {
                        return (false, lastStatus)
                    }
                }
            }

            var procID: AudioDeviceIOProcID? = nil
            let createStatus = AudioEngine_CreateIOProc(currentDeviceID, context, &procID)

            if createStatus == noErr, let p = procID {
                ioProcID = p

                // Non-blocking settle time so DispatchQueue.main listeners & AVPlayer teardown keep draining.
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled,
                      generation == loadGeneration,
                      isValidOutputDevice(currentDeviceID),
                      isDeviceAlive(currentDeviceID) else {
                    AudioDeviceStop(currentDeviceID, p)
                    AudioEngine_DestroyIOProc(currentDeviceID, p)
                    ioProcID = nil
                    return (false, lastStatus)
                }

                let startStatus = AudioDeviceStart(currentDeviceID, p)
                if startStatus == noErr {
                    NSLog("[ytsplayer] IOProc created and started successfully on attempt \(i).")
                    return (true, noErr)
                } else {
                    lastStatus = startStatus
                    NSLog("[ytsplayer] AudioDeviceStart failed (status: \(startStatus)). Destroying IOProc and retrying \(i)/\(maxRetries)...")
                    AudioDeviceStop(currentDeviceID, p)
                    AudioEngine_DestroyIOProc(currentDeviceID, p)
                    ioProcID = nil

                    // Error 35 (EAGAIN) commonly happens when Hog Mode is grabbed while AVPlayer's
                    // AudioQueueObject / coreaudiod is still tearing down. Temporarily releasing Hog Mode
                    // during backoff lets coreaudiod finish the handoff before re-acquiring on the next attempt.
                    if startStatus == OSStatus(EAGAIN),
                       maintainHogMode,
                       i >= 2,
                       i < maxRetries,
                       (isHogMode || checkHogMode()) {
                        NSLog("[ytsplayer] Temporarily releasing Hog Mode on attempt \(i) to clear CoreAudio EAGAIN (35)...")
                        _ = releaseHogMode()
                        didBounceReleaseHog = true
                    }
                }
            } else {
                lastStatus = createStatus
                NSLog("[ytsplayer] AudioEngine_CreateIOProc failed (status: \(createStatus)). Retrying \(i)/\(maxRetries)...")
            }

            if i < maxRetries {
                let backoffNs = UInt64(150_000_000 * i)
                try? await Task.sleep(nanoseconds: backoffNs)
            }
        }

        NSLog("[ytsplayer] setupAndStartIOProcAsync completely failed after \(maxRetries) attempts (lastStatus: \(lastStatus)).")
        return (false, lastStatus)
    }

    @discardableResult
    func resumePlayback() -> Bool {
        if ioProcID == nil {
            guard setupAndStartIOProc() else { return false }
        }
        AEC_SetIsPlaying(context, true)
        return true
    }

    func stopPlayback() {
        AEC_SetIsPlaying(context, false)
        if let id = ioProcID {
            if currentDeviceID != kAudioObjectUnknown {
                AudioDeviceStop(currentDeviceID, id)
                AudioEngine_DestroyIOProc(currentDeviceID, id)
            }
            ioProcID = nil
        }
    }

    /// Stops the IOProc and releases Hog Mode without mutating the user's saved
    /// `hogModeEnabled` preference so an external engine (e.g. `SpatialOutputAU`)
    /// can open the device without hitting `kAudioHardwareIllegalOperationError`.
    func releaseForExternalEngine() async {
        let hadIOProc = (ioProcID != nil)
        let wasHogged = isHogMode
        stopPlayback()
        _ = releaseHogMode()
        if wasHogged != isHogMode {
            NotificationCenter.default.post(
                name: .hogModeDidChange,
                object: nil,
                userInfo: ["isHogMode": isHogMode]
            )
        }
        if hadIOProc || wasHogged {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    func stopAndResetForClearQueue() {
        loadGeneration &+= 1
        isLoadingTrack = false
        stopPlayback()
        cleanupDecoders()
        RingBuffer_Reset(context.pointee.ringBuffer)
        AEC_ResetPlayback(context)
        context.pointee.downsampleRatio = 1
        context.pointee.sampleRate = 0
        context.pointee.bitDepth = 0
    }

    // MARK: - Track Loading

    private func cleanupDecoders() {
        // Cancel backing HTTP stream FIRST so any blocked C decoder callback returns immediately.
        let cancel = streamCancelHandler
        streamCancelHandler = nil
        cancel?()

        if let w = decoderWorker {
            FLACDecoder_Stop(w)
            FLACDecoder_Destroy(w)
            decoderWorker = nil
        }
        if let w = avDecoderWorker {
            AVDecoder_Stop(w)
            AVDecoder_Destroy(w)
            avDecoderWorker = nil
        }
        if let w = flacStreamWorker {
            FLACStreamDecoder_Stop(w)
            FLACStreamDecoder_Destroy(w)
            flacStreamWorker = nil
        }
        if let w = avStreamWorker {
            AVStreamDecoder_Stop(w)
            AVStreamDecoder_Destroy(w)
            avStreamWorker = nil
        }
    }

    func loadTrack(filePath: String, expectedSampleRate: Double) async -> Bool {
        loadGeneration &+= 1
        let myGeneration = loadGeneration
        isLoadingTrack = true
        defer {
            if myGeneration == loadGeneration {
                isLoadingTrack = false
            }
        }
        lastLoadError = nil

        if currentDeviceID == kAudioObjectUnknown {
            currentDeviceID = discoverDefaultOutputDevice()
        }
        guard currentDeviceID != kAudioObjectUnknown,
              isValidOutputDevice(currentDeviceID),
              isDeviceAlive(currentDeviceID) else {
            lastLoadError = "No valid audio output device available."
            return false
        }

        stopPlayback()
        cleanupDecoders()

        RingBuffer_Reset(context.pointee.ringBuffer)
        AEC_ResetPlayback(context)
        context.pointee.downsampleRatio = 1
        context.pointee.sampleRate = 0
        context.pointee.bitDepth = 0

        let ext = (filePath as NSString).pathExtension.lowercased()
        let isFLAC = (ext == "flac")

        // Detach decoder creation to prevent main thread blocking on network drives
        let workerResult = await Task.detached { () -> OpaquePointer? in
            if isFLAC {
                return FLACDecoder_Create(filePath, self.context)
            } else {
                return AVDecoder_Create(filePath, self.context)
            }
        }.value
        
        guard let worker = workerResult else {
            NSLog("[ytsplayer] Decoder creation failed for: \(filePath)")
            lastLoadError = "Failed to open or decode audio file."
            return false
        }

        if Task.isCancelled || myGeneration != loadGeneration {
            if isFLAC {
                FLACDecoder_Destroy(worker)
            } else {
                AVDecoder_Destroy(worker)
            }
            return false
        }
        
        if isFLAC {
            decoderWorker = worker
        } else {
            avDecoderWorker = worker
        }

        return await configureHardwareAndStartWorker(
            myGeneration: myGeneration,
            expectedSampleRate: expectedSampleRate
        )
    }

    /// Loads a progressive HTTP Range stream into CoreAudio HAL without downloading the entire file first.
    /// Playback begins as soon as ~0.5s of audio is decoded while chunks continue downloading in the background.
    func loadStreamingTrack(
        fileExtension: String,
        totalLength: UInt64,
        expectedSampleRate: Double,
        readContext: UnsafeMutableRawPointer,
        readCallback: CloudStreamReadCallback,
        cancelCallback: (() -> Void)? = nil
    ) async -> Bool {
        loadGeneration &+= 1
        let myGeneration = loadGeneration
        isLoadingTrack = true
        defer {
            if myGeneration == loadGeneration {
                isLoadingTrack = false
            }
        }
        lastLoadError = nil

        if currentDeviceID == kAudioObjectUnknown {
            currentDeviceID = discoverDefaultOutputDevice()
        }
        guard currentDeviceID != kAudioObjectUnknown,
              isValidOutputDevice(currentDeviceID),
              isDeviceAlive(currentDeviceID) else {
            lastLoadError = "No valid audio output device available."
            return false
        }

        stopPlayback()
        cleanupDecoders()

        RingBuffer_Reset(context.pointee.ringBuffer)
        AEC_ResetPlayback(context)
        context.pointee.downsampleRatio = 1
        context.pointee.sampleRate = 0
        context.pointee.bitDepth = 0

        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isFLAC = (ext == "flac")
        let typeHint = Self.audioFileTypeHint(for: ext)

        self.streamCancelHandler = cancelCallback

        let workerResult = await Task.detached(priority: .userInitiated) { () -> OpaquePointer? in
            if isFLAC {
                return FLACStreamDecoder_Create(totalLength, readCallback, readContext, self.context)
            } else {
                return AVStreamDecoder_Create(totalLength, typeHint, readCallback, readContext, self.context)
            }
        }.value

        guard let worker = workerResult else {
            if myGeneration == loadGeneration {
                streamCancelHandler = nil
            }
            NSLog("[ytsplayer] Streaming decoder creation failed for extension: .\(ext)")
            lastLoadError = "Failed to initialize audio stream decoder."
            return false
        }

        if Task.isCancelled || myGeneration != loadGeneration {
            if myGeneration == loadGeneration {
                streamCancelHandler = nil
            }
            if isFLAC {
                FLACStreamDecoder_Destroy(worker)
            } else {
                AVStreamDecoder_Destroy(worker)
            }
            return false
        }

        if isFLAC {
            flacStreamWorker = worker
        } else {
            avStreamWorker = worker
        }

        return await configureHardwareAndStartWorker(
            myGeneration: myGeneration,
            expectedSampleRate: expectedSampleRate
        )
    }

    private static func audioFileTypeHint(for ext: String) -> UInt32 {
        switch ext.lowercased() {
        case "m4a", "mp4", "alac", "m4b": return kAudioFileM4AType
        case "mp3":                       return kAudioFileMP3Type
        case "wav", "wave":               return kAudioFileWAVEType
        case "aac":                       return kAudioFileAAC_ADTSType
        case "aif", "aiff":               return kAudioFileAIFFType
        case "caf":                       return kAudioFileCAFType
        default:                          return 0
        }
    }

    private func configureHardwareAndStartWorker(
        myGeneration: UInt64,
        expectedSampleRate: Double
    ) async -> Bool {

        let userHogEnabled = UserDefaults.standard.bool(forKey: "hogModeEnabled")
        let allowDownsampling = UserDefaults.standard.bool(forKey: "allowDownsampling")

        // Prefer decoder-parsed sample rate (> 0) so hardcoded 44100 (Finder) or 0 (Hierarchy fallback) never forces the wrong rate.
        let decodedRate = Double(context.pointee.sampleRate)
        let originalRate = decodedRate > 0 ? decodedRate : expectedSampleRate
        var hardwareRate = originalRate
        var ratio: UInt32 = 1

        if originalRate > 0 {
            let ranges = availableSampleRateRanges()
            if !ranges.isEmpty && !isSampleRateSupported(originalRate) {
                if allowDownsampling {
                    if originalRate >= 176400 && isSampleRateSupported(originalRate / 2.0) {
                        ratio = 2
                        hardwareRate = originalRate / 2.0
                        NSLog("[ytsplayer] Track rate \(originalRate)Hz unsupported by hardware; using 2x integer downsample to \(hardwareRate)Hz")
                    } else if originalRate >= 352800 && isSampleRateSupported(originalRate / 4.0) {
                        ratio = 4
                        hardwareRate = originalRate / 4.0
                        NSLog("[ytsplayer] Track rate \(originalRate)Hz unsupported by hardware; using 4x integer downsample to \(hardwareRate)Hz")
                    } else {
                        let maxHz = ranges.map(\.upperBound).max() ?? 0
                        lastLoadError = "Hardware max sample rate exceeded: track is \(Self.formatSampleRate(originalRate)), output supports up to \(Self.formatSampleRate(maxHz))."
                        cleanupDecoders()
                        return false
                    }
                } else {
                    let maxHz = ranges.map(\.upperBound).max() ?? 0
                    lastLoadError = "Hardware max sample rate exceeded: track is \(Self.formatSampleRate(originalRate)), output supports up to \(Self.formatSampleRate(maxHz)). Enable Auto-Downsample in Settings."
                    cleanupDecoders()
                    return false
                }
            }

            // Capture nominal rate before attempting a switch so DAC pre-roll only runs when rate actually changed
            let previousRate = currentNominalSampleRate() ?? 0.0
            var didReassertSampleRate = false

            // Try switching sample rate directly BEFORE grabbing transient Hog Mode
            var switched = await setHardwareSampleRate(hardwareRate)
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration { cleanupDecoders() }
                return false
            }
            var acquiredTransientHog = false

            // Only acquire transient Hog Mode if direct switch failed
            if !switched && !checkHogMode() {
                if acquireHogMode() {
                    acquiredTransientHog = !userHogEnabled
                    try? await Task.sleep(nanoseconds: 75_000_000)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                    switched = await setHardwareSampleRate(hardwareRate)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                }
            }

            // Fallback integer downsampling if device reported no ranges or unexpectedly rejected originalRate
            if !switched && ratio == 1 && allowDownsampling {
                if originalRate >= 176400 && (ranges.isEmpty || isSampleRateSupported(originalRate / 2.0)) {
                    if await setHardwareSampleRate(originalRate / 2.0) {
                        ratio = 2
                        hardwareRate = originalRate / 2.0
                        switched = true
                    }
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                }
                if !switched && originalRate >= 352800 && (ranges.isEmpty || isSampleRateSupported(originalRate / 4.0)) {
                    if await setHardwareSampleRate(originalRate / 4.0) {
                        ratio = 4
                        hardwareRate = originalRate / 4.0
                        switched = true
                    }
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                }
            }

            // Option A: Refuse silent wrong-speed playback at ratio = 1
            guard switched else {
                if acquiredTransientHog && checkHogMode() {
                    _ = releaseHogMode()
                }
                lastLoadError = "Sample rate switch failed: output device could not switch to \(Self.formatSampleRate(hardwareRate))."
                NSLog("[ytsplayer] \(lastLoadError ?? "")")
                cleanupDecoders()
                return false
            }

            if userHogEnabled && !checkHogMode() {
                _ = acquireHogMode()
                try? await Task.sleep(nanoseconds: 50_000_000)
                if Task.isCancelled || myGeneration != loadGeneration {
                    if myGeneration == loadGeneration { cleanupDecoders() }
                    return false
                }
                if let nominal = currentNominalSampleRate(), abs(nominal - hardwareRate) >= 1.0 {
                    _ = await setHardwareSampleRate(hardwareRate)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                }
            } else if !userHogEnabled && !acquiredTransientHog && checkHogMode() {
                _ = releaseHogMode()
            }

            context.pointee.downsampleRatio = ratio
            context.pointee.sampleRate = UInt32(hardwareRate)
            let total = AEC_GetTotalFrames(context)
            AEC_SetTotalFrames(context, total / UInt64(ratio))

            let ioResult = await setupAndStartIOProcAsync(
                generation: myGeneration,
                expectedSampleRate: hardwareRate,
                maintainHogMode: userHogEnabled || acquiredTransientHog
            )
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    if checkHogMode() { _ = releaseHogMode() }
                    cleanupDecoders()
                }
                return false
            }
            guard ioResult.succeeded else {
                if checkHogMode() {
                    _ = releaseHogMode()
                }
                if ioResult.lastStatus == OSStatus(EAGAIN) {
                    lastLoadError = "Audio output device is busy (error 35). Please try again or disable Hog Mode."
                } else {
                    lastLoadError = "Sample rate switch failed: could not start audio output stream."
                }
                NSLog("[ytsplayer] loadTrack failed: setupAndStartIOProcAsync returned false (status: \(ioResult.lastStatus))")
                cleanupDecoders()
                return false
            }

            // Verify NominalSampleRate & ActualSampleRate after AudioDeviceStart;
            // re-assert once if a cold driver wakeup reverted the hardware sample rate.
            try? await Task.sleep(nanoseconds: 40_000_000)
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    stopPlayback()
                    if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                    cleanupDecoders()
                }
                return false
            }
            if !verifyHardwareSampleRate(expected: hardwareRate) {
                NSLog("[ytsplayer] Cold driver wakeup reset sample rate after AudioDeviceStart; re-asserting \(hardwareRate)Hz...")
                stopPlayback()
                if !checkHogMode() && acquireHogMode() {
                    acquiredTransientHog = !userHogEnabled
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                        if myGeneration == loadGeneration { cleanupDecoders() }
                        return false
                    }
                }
                let reasserted = await setHardwareSampleRate(hardwareRate)
                if Task.isCancelled || myGeneration != loadGeneration {
                    if acquiredTransientHog && checkHogMode() { _ = releaseHogMode() }
                    if myGeneration == loadGeneration { cleanupDecoders() }
                    return false
                }
                let reassertIO = reasserted
                    ? await setupAndStartIOProcAsync(
                        generation: myGeneration,
                        expectedSampleRate: hardwareRate,
                        maintainHogMode: userHogEnabled || acquiredTransientHog
                    )
                    : (succeeded: false, lastStatus: OSStatus(-1))
                if Task.isCancelled || myGeneration != loadGeneration {
                    if myGeneration == loadGeneration {
                        if checkHogMode() { _ = releaseHogMode() }
                        cleanupDecoders()
                    }
                    return false
                }
                guard reasserted, reassertIO.succeeded else {
                    if checkHogMode() {
                        _ = releaseHogMode()
                    }
                    lastLoadError = "Sample rate switch failed after audio driver wakeup (expected \(Self.formatSampleRate(hardwareRate)))."
                    cleanupDecoders()
                    return false
                }
                didReassertSampleRate = true
            }

            // Keep transient Hog Mode until AFTER setupAndStartIOProc() and verification succeed
            if acquiredTransientHog && !userHogEnabled && checkHogMode() {
                _ = releaseHogMode()
            }

            // Optional DAC sample-rate pre-roll: keep IOProc outputting silence (isPlaying stays false)
            // so slow USB DAC analog relays settle before decoding/playback begins.
            let didSwitchSampleRate = didReassertSampleRate || (previousRate > 0.0 && abs(previousRate - hardwareRate) > 1.0)
            let preRollMs = sampleRatePreRollMs
            if didSwitchSampleRate && preRollMs > 0 {
                NSLog("[ytsplayer] DAC sample-rate pre-roll: waiting \(preRollMs)ms silence after \(previousRate)Hz -> \(hardwareRate)Hz (reasserted: \(didReassertSampleRate))")
                let sliceNs: UInt64 = 25_000_000
                let totalNs = UInt64(preRollMs) * 1_000_000
                var elapsedNs: UInt64 = 0
                while elapsedNs < totalNs {
                    let sleepNs = min(sliceNs, totalNs - elapsedNs)
                    try? await Task.sleep(nanoseconds: sleepNs)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if myGeneration == loadGeneration {
                            stopPlayback()
                            cleanupDecoders()
                        }
                        return false
                    }
                    elapsedNs += sleepNs
                }
            }
        } else {
            if userHogEnabled && !checkHogMode() {
                _ = acquireHogMode()
            } else if !userHogEnabled && checkHogMode() {
                _ = releaseHogMode()
            }
            let ioResult = await setupAndStartIOProcAsync(
                generation: myGeneration,
                expectedSampleRate: 0,
                maintainHogMode: userHogEnabled
            )
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    if checkHogMode() { _ = releaseHogMode() }
                    cleanupDecoders()
                }
                return false
            }
            guard ioResult.succeeded else {
                if checkHogMode() {
                    _ = releaseHogMode()
                }
                if ioResult.lastStatus == OSStatus(EAGAIN) {
                    lastLoadError = "Audio output device is busy (error 35). Please try again or disable Hog Mode."
                } else {
                    lastLoadError = "Failed to start audio output stream."
                }
                cleanupDecoders()
                return false
            }
        }

        // Start whichever worker was created
        if let w = decoderWorker {
            FLACDecoder_Start(w)
        } else if let w = avDecoderWorker {
            AVDecoder_Start(w)
        } else if let w = flacStreamWorker {
            FLACStreamDecoder_Start(w)
        } else if let w = avStreamWorker {
            AVStreamDecoder_Start(w)
        }
        return true
    }

    // MARK: - Gapless Playback

    func enqueueNextTrack(filePath: String) {
        let ext = (filePath as NSString).pathExtension.lowercased()
        if ext == "flac" {
            if let w = decoderWorker {
                FLACDecoder_EnqueueNext(w, filePath)
                NSLog("[ytsplayer] Enqueued next track for gapless playback: \(filePath)")
            }
        } else {
            NSLog("[ytsplayer] Gapless playback not supported for AVDecoder yet.")
        }
    }

    // MARK: - Seek

    func seek(to frame: UInt64) {
        let ratio = max(UInt64(1), UInt64(context.pointee.downsampleRatio))
        let sourceFrame = frame * ratio
        if let w = decoderWorker {
            _ = FLACDecoder_Seek(w, sourceFrame)
            AEC_SetCurrentFrame(context, frame)
        } else if let w = avDecoderWorker {
            _ = AVDecoder_Seek(w, sourceFrame)
            AEC_SetCurrentFrame(context, frame)
        } else if let w = flacStreamWorker {
            _ = FLACStreamDecoder_Seek(w, sourceFrame)
            AEC_SetCurrentFrame(context, frame)
        } else if let w = avStreamWorker {
            _ = AVStreamDecoder_Seek(w, sourceFrame)
            AEC_SetCurrentFrame(context, frame)
        }
    }

    // MARK: - Convenience Reads for UI (safe on main thread)

    var isPlayingValue: Bool       { AEC_GetIsPlaying(context) }
    var currentFrameValue: UInt64  { AEC_GetCurrentFrame(context) }
    var totalFramesValue: UInt64   { AEC_GetTotalFrames(context) }
    var currentDownsampleRatio: UInt32 { AEC_GetDownsampleRatio(context) }
    var activeReplayGainLinear: Float { AEC_GetTrackReplayGain(context) }

    var currentDeviceName: String {
        let name = deviceName(for: currentDeviceID)
        return name.isEmpty ? "System Output" : name
    }

    var currentHardwareSampleRate: Double {
        if let nominal = currentNominalSampleRate(), nominal > 0 {
            return nominal
        }
        return Double(context.pointee.sampleRate)
    }

    // MARK: - Device Change Listener & Auto-Switching

    private func lockedExternalDeviceUID() -> String? {
        let preferredUID = UserDefaults.standard.string(forKey: "outputDeviceUID") ?? ""
        guard !preferredUID.isEmpty,
              preferredUID != "system_default",
              preferredUID != "BuiltInSpeakerDevice",
              preferredUID != "BuiltInHeadphoneOutputDevice" else {
            return nil
        }
        return preferredUID
    }

    private func allValidOutputDevices() -> [(id: AudioDeviceID, uid: String)] {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size, &devices) == noErr else {
            return []
        }
        return devices.compactMap { dev in
            guard CoreAudioHALEngine.isValidOutputDeviceStatic(dev) else { return nil }
            let uid = CoreAudioHALEngine.getUIDStatic(for: dev)
            guard !uid.isEmpty else { return nil }
            return (id: dev, uid: uid)
        }
    }

    func isDeviceAlive(_ deviceID: AudioObjectID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return isValidOutputDevice(deviceID) }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &alive)
        return status == noErr && alive != 0
    }

    private func readDataSource(for deviceID: AudioObjectID) -> UInt32 {
        guard deviceID != kAudioObjectUnknown else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return 0 }
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &source) == noErr else {
            return 0
        }
        return source
    }

    private func deviceName(for deviceID: AudioObjectID) -> String {
        guard deviceID != kAudioObjectUnknown else { return "" }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var nameCF: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameCF)
        if status == noErr, let name = nameCF?.takeRetainedValue() as String? {
            return name
        }
        return ""
    }

    private func deviceTransportType(for deviceID: AudioObjectID) -> UInt32 {
        guard deviceID != kAudioObjectUnknown else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return 0 }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private func isHeadphoneJackConnected(_ deviceID: AudioObjectID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyJackIsConnected,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var connected: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &connected)
        return status == noErr && connected != 0
    }

    private func isHeadphoneOrBluetoothDevice(_ deviceID: AudioObjectID, uid: String) -> Bool {
        let transport = deviceTransportType(for: deviceID)
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return true
        }
        let name = deviceName(for: deviceID)
        let tokens = ["headphone", "airpod", "ear", "headset", "beats", "buds"]
        if tokens.contains(where: { uid.localizedCaseInsensitiveContains($0) || name.localizedCaseInsensitiveContains($0) }) {
            return true
        }
        // Check jack data source ('hdpn' = 0x6864706E)
        return readDataSource(for: deviceID) == 0x6864706E
    }

    private func performDeviceRouteSwitch(to newDeviceID: AudioDeviceID, allowSameDevice: Bool = false) {
        guard newDeviceID != kAudioObjectUnknown, isValidOutputDevice(newDeviceID) else { return }
        if !allowSameDevice && newDeviceID == currentDeviceID { return }

        let oldDevice = currentDeviceID
        let oldUID = getUID(for: oldDevice)
        let newUID = getUID(for: newDeviceID)
        let wasPlaying = isPlayingValue || isLoadingTrack
        let previousFrame = currentFrameValue
        let previousSampleRate = context.pointee.sampleRate
        let userHogEnabled = UserDefaults.standard.bool(forKey: "hogModeEnabled")

        NSLog("[ytsplayer] Audio device switching from \(oldDevice) (UID: \(oldUID)) to \(newDeviceID) (UID: \(newUID)) (wasPlaying: \(wasPlaying), frame: \(previousFrame))")

        loadGeneration &+= 1
        isLoadingTrack = false
        stopPlayback()
        cleanupDecoders()
        RingBuffer_Reset(context.pointee.ringBuffer)

        // Properly release Hog Mode on the old device before reassigning currentDeviceID
        if isHogMode || checkHogMode() {
            _ = releaseHogMode()
        }

        removeCurrentDeviceListeners()
        removeVolumeChangeListener()

        currentDeviceID = newDeviceID
        UserDefaults.standard.set(String(newDeviceID), forKey: "outputDeviceID")

        registerCurrentDeviceListeners()
        registerVolumeChangeListener()

        if userHogEnabled {
            _ = acquireHogMode()
        } else {
            isHogMode = false
        }

        let isHeadphones = isHeadphoneOrBluetoothDevice(newDeviceID, uid: newUID)

        NotificationCenter.default.post(
            name: .audioDeviceDidChange,
            object: nil,
            userInfo: [
                "previousDeviceID": oldDevice,
                "newDeviceID": newDeviceID,
                "wasPlaying": wasPlaying,
                "previousFrame": previousFrame,
                "previousSampleRate": previousSampleRate,
                "isHeadphonesConnected": isHeadphones
            ]
        )
    }

    private func removeCurrentDeviceListeners() {
        let dev = listenedDeviceID
        guard dev != kAudioObjectUnknown else { return }

        if let aliveBlock = deviceAliveListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, DispatchQueue.main, aliveBlock)
            deviceAliveListenerBlock = nil
        }

        if let dsBlock = deviceDataSourceListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope:    kAudioDevicePropertyScopeOutput,
                mElement:  kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, DispatchQueue.main, dsBlock)
            deviceDataSourceListenerBlock = nil
        }

        listenedDeviceID = AudioObjectID(kAudioObjectUnknown)
        lastKnownDataSource = 0
    }

    private func registerCurrentDeviceListeners() {
        removeCurrentDeviceListeners()
        let dev = currentDeviceID
        guard dev != kAudioObjectUnknown else { return }
        listenedDeviceID = dev
        lastKnownDataSource = readDataSource(for: dev)

        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &aliveAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                guard !self.isDeviceAlive(self.currentDeviceID) else { return }
                if let lockedUID = self.lockedExternalDeviceUID(),
                   let lockedID = self.findDeviceID(forUID: lockedUID),
                   self.isValidOutputDevice(lockedID),
                   self.isDeviceAlive(lockedID) {
                    self.performDeviceRouteSwitch(to: lockedID)
                    return
                }
                let fallback = self.discoverDefaultOutputDevice()
                if fallback != kAudioObjectUnknown && fallback != self.currentDeviceID {
                    self.performDeviceRouteSwitch(to: fallback)
                }
            }
            deviceAliveListenerBlock = block
            AudioObjectAddPropertyListenerBlock(dev, &aliveAddr, DispatchQueue.main, block)
        }

        var dataSourceAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope:    kAudioDevicePropertyScopeOutput,
            mElement:  kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &dataSourceAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                let newSource = self.readDataSource(for: self.currentDeviceID)
                guard newSource != 0, newSource != self.lastKnownDataSource else { return }
                self.lastKnownDataSource = newSource
                // Keep explicit external USB DAC lock untouched unless this IS the locked device
                self.performDeviceRouteSwitch(to: self.currentDeviceID, allowSameDevice: true)
            }
            deviceDataSourceListenerBlock = block
            AudioObjectAddPropertyListenerBlock(dev, &dataSourceAddr, DispatchQueue.main, block)
        }
    }

    private func registerDeviceChangeListener() {
        // 1. DefaultOutputDevice listener (system object)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }

            var queryAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope:    kAudioObjectPropertyScopeGlobal,
                mElement:  kAudioObjectPropertyElementMain
            )
            var queriedDefault = AudioObjectID(kAudioObjectUnknown)
            var querySize = UInt32(MemoryLayout<AudioObjectID>.size)
            let defaultQueryStatus = AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &queryAddr,
                0,
                nil,
                &querySize,
                &queriedDefault
            )
            if defaultQueryStatus != noErr {
                NSLog("[ytsplayer] DefaultOutputDevice listener: failed to query default device (OSStatus=\(defaultQueryStatus))")
            }

            let currentUID = self.getUID(for: self.currentDeviceID)
            let newDefault = (defaultQueryStatus == noErr && queriedDefault != kAudioObjectUnknown)
                ? queriedDefault
                : self.discoverDefaultOutputDevice()
            let newDefaultUID = self.getUID(for: newDefault)

            if self.isSuppressingRouteNotifications {
                NSLog("[ytsplayer] DefaultOutputDevice listener: suppressed notification (OSStatus=\(defaultQueryStatus), current=\(self.currentDeviceID) [\(currentUID)], default=\(newDefault) [\(newDefaultUID)])")
                return
            }

            if let lockedUID = self.lockedExternalDeviceUID(),
               let lockedID = self.findDeviceID(forUID: lockedUID),
               self.isValidOutputDevice(lockedID),
               self.isDeviceAlive(lockedID) {
                if self.currentDeviceID != lockedID {
                    NSLog("[ytsplayer] DefaultOutputDevice listener: restoring locked device \(lockedID) [\(lockedUID)] (OSStatus=\(defaultQueryStatus))")
                    self.performDeviceRouteSwitch(to: lockedID)
                }
                return
            }

            guard newDefault != kAudioObjectUnknown,
                  newDefault != self.currentDeviceID,
                  self.isValidOutputDevice(newDefault),
                  self.isDeviceAlive(newDefault) else {
                return
            }

            // System Default auto-follow mode: when actively playing/loading with Hog Mode held on a valid, alive device,
            // ignore late/spurious DefaultOutputDevice rebounds after the 0.5s suppression window unless an actual
            // device add/remove/reconnect or headphone jack insertion occurred.
            let currentValidAlive = self.isValidOutputDevice(self.currentDeviceID) && self.isDeviceAlive(self.currentDeviceID)
            let hogHeld = self.isHogMode || self.checkHogMode()
            let activePlayback = self.isPlayingValue || self.isLoadingTrack

            if activePlayback && hogHeld && currentValidAlive {
                let currentDevices = self.allValidOutputDevices()
                let currentUIDs = Set(currentDevices.map(\.uid))
                let topologyChanged = (currentUIDs != self.knownOutputDeviceUIDs)
                let recentTopologyChange = self.lastDeviceTopologyChangeAt.map { Date().timeIntervalSince($0) < 1.5 } ?? false
                let jackNewlyConnected = self.isHeadphoneJackConnected(newDefault) && !self.knownJackConnectedUIDs.contains(newDefaultUID)
                if jackNewlyConnected && !newDefaultUID.isEmpty {
                    self.knownJackConnectedUIDs.insert(newDefaultUID)
                }

                if !topologyChanged && !recentTopologyChange && !jackNewlyConnected {
                    NSLog("[ytsplayer] DefaultOutputDevice listener: ignoring spurious Hog Mode rebound (OSStatus=\(defaultQueryStatus)) to \(newDefault) [\(newDefaultUID)]; keeping active hogged device \(self.currentDeviceID) [\(currentUID)]")
                    return
                }

                NSLog("[ytsplayer] DefaultOutputDevice listener: allowing genuine hot-plug switch (OSStatus=\(defaultQueryStatus), topologyChanged=\(topologyChanged), recentTopology=\(recentTopologyChange), jackConnected=\(jackNewlyConnected)) from \(self.currentDeviceID) [\(currentUID)] to \(newDefault) [\(newDefaultUID)]")
            } else {
                NSLog("[ytsplayer] DefaultOutputDevice listener: switching (OSStatus=\(defaultQueryStatus)) from \(self.currentDeviceID) [\(currentUID)] to \(newDefault) [\(newDefaultUID)]")
            }

            self.performDeviceRouteSwitch(to: newDefault)
        }
        defaultOutputListenerBlock = defaultBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            DispatchQueue.main,
            defaultBlock
        )

        // 2. Hardware devices list listener (detects hot-plug headphones, AirPods, USB DACs even under Hog Mode)
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let currentDevices = self.allValidOutputDevices()
            let currentUIDs = Set(currentDevices.map(\.uid))
            let addedUIDs = currentUIDs.subtracting(self.knownOutputDeviceUIDs)
            let removedUIDs = self.knownOutputDeviceUIDs.subtracting(currentUIDs)
            self.knownOutputDeviceUIDs = currentUIDs
            self.knownJackConnectedUIDs = Set(currentDevices.filter { self.isHeadphoneJackConnected($0.id) }.map(\.uid))

            if !addedUIDs.isEmpty || !removedUIDs.isEmpty {
                self.lastDeviceTopologyChangeAt = Date()
                NSLog("[ytsplayer] Hardware devices changed: added=\(addedUIDs), removed=\(removedUIDs)")
            }

            if let lockedUID = self.lockedExternalDeviceUID() {
                if let lockedDev = currentDevices.first(where: { $0.uid == lockedUID }) {
                    if self.currentDeviceID != lockedDev.id {
                        self.performDeviceRouteSwitch(to: lockedDev.id)
                    }
                    return
                }
                // Locked DAC disconnected — fall back cleanly
                if !self.isValidOutputDevice(self.currentDeviceID) || !self.isDeviceAlive(self.currentDeviceID) {
                    let fallback = self.discoverDefaultOutputDevice()
                    if fallback != kAudioObjectUnknown {
                        self.performDeviceRouteSwitch(to: fallback)
                    }
                }
                return
            }

            // System Default auto-switch mode
            if !addedUIDs.isEmpty {
                let addedDevices = currentDevices.filter { addedUIDs.contains($0.uid) && self.isDeviceAlive($0.id) }
                let sysDefault = self.discoverDefaultOutputDevice()
                if let defaultAdded = addedDevices.first(where: { $0.id == sysDefault }) {
                    self.performDeviceRouteSwitch(to: defaultAdded.id)
                    return
                }
                if let preferredHeadphone = addedDevices.first(where: { self.isHeadphoneOrBluetoothDevice($0.id, uid: $0.uid) }) {
                    self.performDeviceRouteSwitch(to: preferredHeadphone.id)
                    return
                }
                if let anyNewOutput = addedDevices.first(where: { $0.id != self.currentDeviceID }) {
                    // Wait briefly to see if macOS selects it as DefaultOutputDevice (or switches away from hogged device)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        guard let self else { return }
                        if self.lockedExternalDeviceUID() != nil { return }
                        let currentDefault = self.discoverDefaultOutputDevice()
                        if currentDefault == anyNewOutput.id && self.currentDeviceID != anyNewOutput.id {
                            self.performDeviceRouteSwitch(to: anyNewOutput.id)
                        }
                    }
                }
            }

            if !self.isValidOutputDevice(self.currentDeviceID) || !self.isDeviceAlive(self.currentDeviceID) {
                let fallback = self.discoverDefaultOutputDevice()
                if fallback != kAudioObjectUnknown && fallback != self.currentDeviceID {
                    self.performDeviceRouteSwitch(to: fallback)
                }
            }
        }
        devicesListListenerBlock = devicesBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            DispatchQueue.main,
            devicesBlock
        )

        // 3. Per-device DeviceIsAlive & DataSource listeners on currentDeviceID
        registerCurrentDeviceListeners()
    }

    // MARK: - Live Signal Path Telemetry

    struct OutputTelemetry: Equatable, Sendable {
        let bufferFrameSize: UInt32
        let latencyFrames: UInt32
        let bufferMs: Double
        let latencyMs: Double
        let ringBufferBufferedSeconds: Double
        let ringBufferCapacitySeconds: Double
        let physicalBitDepth: Int
        let physicalIsFloat: Bool
        let transportLabel: String
    }

    /// Reads live HAL buffer size, latency, stream physical bit depth, transport type, and ring buffer depth.
    func currentOutputTelemetry(sampleRateHz: Double) -> OutputTelemetry {
        let rate = sampleRateHz > 0 ? sampleRateHz : 44_100.0
        let bufferedFrames = context.pointee.ringBuffer.map { Double(RingBuffer_AvailableToRead($0)) } ?? 0
        let capacityFrames = Double(context.pointee.ringBuffer?.pointee.capacityFrames ?? 0)
        let ringBufferedSec = bufferedFrames / rate
        let ringCapacitySec = capacityFrames / rate

        guard currentDeviceID != kAudioObjectUnknown else {
            return OutputTelemetry(
                bufferFrameSize: 0,
                latencyFrames: 0,
                bufferMs: 0,
                latencyMs: 0,
                ringBufferBufferedSeconds: ringBufferedSec,
                ringBufferCapacitySeconds: ringCapacitySec,
                physicalBitDepth: 0,
                physicalIsFloat: true,
                transportLabel: "System Output"
            )
        }

        let bufferFrames = readUInt32Property(
            objectID: currentDeviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? readUInt32Property(
            objectID: currentDeviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0

        let deviceLatency = readUInt32Property(
            objectID: currentDeviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0

        let safetyOffset = readUInt32Property(
            objectID: currentDeviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0

        var streamLatency: UInt32 = 0
        var physicalBitDepth = 0
        var physicalIsFloat = true
        if let firstStreamID = firstOutputStreamID(for: currentDeviceID) {
            streamLatency = readUInt32Property(
                objectID: firstStreamID,
                selector: kAudioStreamPropertyLatency,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? 0

            var physAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var asbd = AudioStreamBasicDescription()
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(firstStreamID, &physAddr, 0, nil, &asbdSize, &asbd) == noErr {
                physicalBitDepth = Int(asbd.mBitsPerChannel)
                physicalIsFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            }
        }

        let totalLatencyFrames = bufferFrames &+ deviceLatency &+ safetyOffset &+ streamLatency
        let bufferMs = rate > 0 && bufferFrames > 0 ? (Double(bufferFrames) / rate) * 1000.0 : 0.0
        let latencyMs = rate > 0 && totalLatencyFrames > 0 ? (Double(totalLatencyFrames) / rate) * 1000.0 : 0.0

        let transportRaw = readUInt32Property(
            objectID: currentDeviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        let transportLabel = Self.transportDisplayName(for: transportRaw)

        return OutputTelemetry(
            bufferFrameSize: bufferFrames,
            latencyFrames: totalLatencyFrames,
            bufferMs: bufferMs,
            latencyMs: latencyMs,
            ringBufferBufferedSeconds: ringBufferedSec,
            ringBufferCapacitySeconds: ringCapacitySec,
            physicalBitDepth: physicalBitDepth,
            physicalIsFloat: physicalIsFloat,
            transportLabel: transportLabel
        )
    }

    private func readUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private func firstOutputStreamID(for deviceID: AudioObjectID) -> AudioStreamID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &streamIDs) == noErr else {
            return nil
        }
        return streamIDs.first
    }

    private static func transportDisplayName(for rawType: UInt32) -> String {
        switch rawType {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-In"
        case kAudioDeviceTransportTypeUSB: return "USB Audio"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "HDMI / DP"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        default: return "CoreAudio HAL"
        }
    }
}
import Foundation
import CoreAudio
import AudioToolbox

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let manufacturer: String
    let uid: String
}

class CoreAudioController {
    static let shared = CoreAudioController()
    
    private init() {}
    
    /// Retrieves a list of all available audio output devices (excluding purely input devices).
    func getAvailableOutputDevices() -> [AudioDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize)
        guard status == noErr else { return [] }
        
        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        
        let status2 = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs)
        guard status2 == noErr else { return [] }
        
        var outputDevices: [AudioDevice] = []
        
        for id in deviceIDs {
            // Check if device has output channels
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamDataSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(id, &streamAddress, 0, nil, &streamDataSize)
            if streamDataSize == 0 { continue } // Input only device
            
            // Get name
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var nameCF: CFString? = nil
            var nameSize = UInt32(MemoryLayout<CFString?>.size)
            AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &nameCF)
            let name = (nameCF as String?) ?? "Unknown Device"
            
            // Get UID
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uidCF: CFString? = nil
            var uidSize = UInt32(MemoryLayout<CFString?>.size)
            AudioObjectGetPropertyData(id, &uidAddress, 0, nil, &uidSize, &uidCF)
            let uid = (uidCF as String?) ?? ""
            
            // Get manufacturer
            var mfgAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceManufacturerCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var mfgCF: CFString? = nil
            var mfgSize = UInt32(MemoryLayout<CFString?>.size)
            AudioObjectGetPropertyData(id, &mfgAddress, 0, nil, &mfgSize, &mfgCF)
            let mfg = (mfgCF as String?) ?? "Unknown"
            
            outputDevices.append(AudioDevice(id: id, name: name, manufacturer: mfg, uid: uid))
        }
        
        return outputDevices
    }
    
    /// Gets the default system output device ID
    func getDefaultOutputDevice() -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceID)
        if status == noErr && deviceID != kAudioObjectUnknown {
            return deviceID
        }
        return nil
    }
    
    /// Switches the hardware nominal sample rate for the given device
    func setSampleRate(for deviceID: AudioDeviceID, to rate: Double) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        // First check if it's already at this rate
        var currentRate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &currentRate)
        
        if abs(currentRate - rate) < 1.0 {
            return // Already at requested rate
        }
        
        // Attempt to set
        var newRate: Float64 = rate
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &newRate)
        
        if status != noErr {
            print("[CoreAudioController] Failed to set sample rate \(rate)Hz on device \(deviceID)")
        } else {
            print("[CoreAudioController] Successfully switched device \(deviceID) to \(rate)Hz")
        }
    }
}
