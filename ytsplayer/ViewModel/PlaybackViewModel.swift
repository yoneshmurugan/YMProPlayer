// PlaybackViewModel.swift
// ytsplayer

import SwiftUI
import Combine
import AVFoundation
import MediaPlayer
import WidgetKit
import GRDB
import IOKit.pwr_mgt

enum PlaybackContext: Equatable {
    case none
    case album(albumId: Int64)
    case hierarchy(folderUrl: URL)
    case quickPicks
    case allTracks
}

enum RepeatMode: String, CaseIterable {
    case off
    case all
    case one

    var systemImage: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    var helpText: String {
        switch self {
        case .off: return "Repeat: Off"
        case .all: return "Repeat: All"
        case .one: return "Repeat: One"
        }
    }
}

enum InspectorPanelTab: String, Equatable {
    case queue
    case lyrics
}

struct ListenNowQuickPicksCache {
    var tracks: [TrackViewModel] = []
    var totalTrackCount: Int = 0
}

struct QueueItem: Identifiable, Equatable {
    let id: UUID
    let track: TrackViewModel

    init(id: UUID = UUID(), track: TrackViewModel) {
        self.id = id
        self.track = track
    }
    
    static func == (lhs: QueueItem, rhs: QueueItem) -> Bool {
        return lhs.id == rhs.id
    }
}

@MainActor
final class PlaybackProgressState: ObservableObject {
    @Published var playbackProgress: Double = 0.0
    @Published var bufferProgress: Double   = 1.0
    @Published var currentTimeString: String = "0:00"
    @Published var totalTimeString: String   = "0:00"
}

@MainActor
final class PlaybackViewModel: ObservableObject {

    @Published var isPlaying: Bool          = false
    let progressState = PlaybackProgressState()

    var playbackProgress: Double {
        get { progressState.playbackProgress }
        set { progressState.playbackProgress = newValue }
    }
    var currentTimeString: String {
        get { progressState.currentTimeString }
        set { progressState.currentTimeString = newValue }
    }
    var totalTimeString: String {
        get { progressState.totalTimeString }
        set { progressState.totalTimeString = newValue }
    }
    var bufferProgress: Double {
        get { progressState.bufferProgress }
        set { progressState.bufferProgress = newValue }
    }
    @Published var currentSampleRate: Int   = 0
    @Published var currentBitDepth: Int     = 0
    @Published var currentTrack: TrackViewModel? {
        didSet {
            if currentTrack?.filePath != oldValue?.filePath {
                waveformTask?.cancel()
                waveformTask = nil
                pendingWaveformPath = nil
                if cachedWaveformPath != currentTrack?.filePath {
                    cachedWaveformPath = nil
                    cachedWaveformNormalizedPeaks = []
                }
            }
        }
    }
    @Published var inspectorTab: InspectorPanelTab = .queue
    var listenNowQuickPicksCache: ListenNowQuickPicksCache?
    @Published var queue: [QueueItem]       = []
    @Published var queueIndex: Int          = 0
    @Published var isShuffled: Bool         = false
    @Published var repeatMode: RepeatMode   = UserDefaults.standard.string(forKey: "repeatMode").flatMap(RepeatMode.init(rawValue:)) ?? .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode")
            refreshGaplessScheduling()
        }
    }
    @Published var isBuffering: Bool        = false
    @Published var isScrubbing: Bool        = false
    @Published var errorMessage: String?

    private(set) var unshuffledQueue: [QueueItem] = []
    private var retainedExternalScopedURLs: [URL] = []
    
    @Published var currentContext: PlaybackContext = .none
    @Published var requestedAlbumNavigation: AlbumViewModel? = nil
    @Published var requestedArtistNavigation: ArtistViewModel? = nil
    @Published var requestedGetInfoTrack: TrackViewModel? = nil
    var onQueueEnded: (() -> Void)?
    var onTrackPlayed: ((Int64) -> Void)?

    private var isUpdatingBitPerfectOrHog: Bool = false

    var isVolumeControlLocked: Bool {
        if isSpatialActive || isAppleAtmosActive { return false }
        return (isBitPerfect && isHogMode) || (isBitPerfect && !hasHardwareVolume)
    }

    private var usesHardwareVolumeControl: Bool {
        (isBitPerfect || isHogMode) && hasHardwareVolume
    }

    @Published var isBitPerfect: Bool = UserDefaults.standard.object(forKey: "isBitPerfect") as? Bool ?? false {
        didSet {
            guard !isUpdatingBitPerfectOrHog else {
                halEngine.isBitPerfect = isBitPerfect
                UserDefaults.standard.set(isBitPerfect, forKey: "isBitPerfect")
                syncVolumeModeState()
                return
            }
            isUpdatingBitPerfectOrHog = true
            defer { isUpdatingBitPerfectOrHog = false }
            if isBitPerfect && !isApplyingOutputEQProfile {
                if eqEnabled { eqEnabled = false }
                if crossfeedEnabled { crossfeedEnabled = false }
            }
            halEngine.isBitPerfect = isBitPerfect
            UserDefaults.standard.set(isBitPerfect, forKey: "isBitPerfect")
            syncVolumeModeState()
            objectWillChange.send()
        }
    }

    @Published var isHogMode: Bool = false
    @Published private(set) var hasHardwareVolume: Bool = false

    private var isSyncingHardwareVolume = false
    private var lastNonMuteVolume: Float32 = 0.5
    
    @Published var volume: Double = 1.0 {
        didSet {
            guard !isSyncingHardwareVolume else { return }
            guard !isVolumeControlLocked else {
                if abs(volume - oldValue) > 0.0001 {
                    isSyncingHardwareVolume = true
                    volume = oldValue
                    isSyncingHardwareVolume = false
                }
                return
            }
            if isAppleAtmosActive {
                atmosEngine.setVolume(Float(volume))
                atmosEngine.setMuted(volume <= 0.0001)
            } else if isSpatialActive {
                spatialEngine.setVolume(Float(volume))
                spatialEngine.setMuted(volume <= 0.0001)
            } else if usesHardwareVolumeControl {
                halEngine.softwareVolume = 1.0
                halEngine.setHardwareVolume(Float32(volume))
            } else {
                halEngine.softwareVolume = Float(volume)
            }
        }
    }

    private func syncVolumeModeState() {
        hasHardwareVolume = halEngine.hasHardwareVolume()
        if usesHardwareVolumeControl {
            halEngine.softwareVolume = 1.0
            if let hwVol = halEngine.getHardwareVolume() {
                isSyncingHardwareVolume = true
                volume = Double(hwVol)
                isSyncingHardwareVolume = false
            }
        } else {
            isSyncingHardwareVolume = true
            volume = Double(halEngine.softwareVolume)
            isSyncingHardwareVolume = false
        }
    }

    func setHogMode(_ enable: Bool) {
        let ownsGuard = !isUpdatingBitPerfectOrHog
        if ownsGuard { isUpdatingBitPerfectOrHog = true }
        defer { if ownsGuard { isUpdatingBitPerfectOrHog = false } }
        if enable && !isApplyingOutputEQProfile {
            if eqEnabled { eqEnabled = false }
            if crossfeedEnabled { crossfeedEnabled = false }
        }
        UserDefaults.standard.set(enable, forKey: "hogModeEnabled")
        _ = halEngine.setHogModeSafe(enable)
        self.isHogMode = halEngine.isHogMode
        syncVolumeModeState()
        self.isPlaying = false
        updateNowPlayingInfo()
        objectWillChange.send()
    }
    
    func adjustHardwareVolume(by delta: Float32) {
        guard !isVolumeControlLocked else { return }
        if isSpatialActive || isAppleAtmosActive {
            self.volume = max(0.0, min(1.0, volume + Double(delta)))
        } else if usesHardwareVolumeControl {
            let current = halEngine.getHardwareVolume() ?? Float32(volume)
            let newVol = max(0.0, min(1.0, current + delta))
            halEngine.softwareVolume = 1.0
            halEngine.setHardwareVolume(newVol)
            isSyncingHardwareVolume = true
            self.volume = Double(newVol)
            isSyncingHardwareVolume = false
        } else {
            let newVol = max(0.0, min(1.0, Float(volume) + delta))
            self.volume = Double(newVol)
        }
    }

    func toggleHardwareMute() {
        guard !isVolumeControlLocked else { return }
        if isAppleAtmosActive {
            let current = Float32(volume)
            if current > 0.01 {
                lastNonMuteVolume = current
                self.volume = 0.0
                atmosEngine.setMuted(true)
            } else {
                let restore = lastNonMuteVolume > 0.01 ? lastNonMuteVolume : 0.5
                self.volume = Double(restore)
                atmosEngine.setMuted(false)
            }
        } else if isSpatialActive {
            let current = Float32(volume)
            if current > 0.01 {
                lastNonMuteVolume = current
                self.volume = 0.0
                spatialEngine.setMuted(true)
            } else {
                let restore = lastNonMuteVolume > 0.01 ? lastNonMuteVolume : 0.5
                self.volume = Double(restore)
                spatialEngine.setMuted(false)
            }
        } else if usesHardwareVolumeControl {
            let current = halEngine.getHardwareVolume() ?? Float32(volume)
            if current > 0.01 {
                lastNonMuteVolume = current
                halEngine.softwareVolume = 1.0
                halEngine.setHardwareVolume(0.0)
                isSyncingHardwareVolume = true
                self.volume = 0.0
                isSyncingHardwareVolume = false
            } else {
                let restore = lastNonMuteVolume > 0.01 ? lastNonMuteVolume : 0.5
                halEngine.softwareVolume = 1.0
                halEngine.setHardwareVolume(restore)
                isSyncingHardwareVolume = true
                self.volume = Double(restore)
                isSyncingHardwareVolume = false
            }
        } else {
            let current = Float32(volume)
            if current > 0.01 {
                lastNonMuteVolume = current
                self.volume = 0.0
            } else {
                let restore = lastNonMuteVolume > 0.01 ? lastNonMuteVolume : 0.5
                self.volume = Double(restore)
            }
        }
    }

    func adjustVolume(by delta: Double) {
        guard !isVolumeControlLocked else { return }
        let current = (!isSpatialActive && !isAppleAtmosActive && usesHardwareVolumeControl) ? Double(halEngine.getHardwareVolume() ?? Float32(volume)) : volume
        let newVol = max(0.0, min(1.0, current + delta))
        self.volume = newVol
    }
    
    // ── DSP Settings ────────────────────────────────────────────────────────
    
    @Published var eqEnabled: Bool = UserDefaults.standard.bool(forKey: "dspEqEnabled") {
        didSet {
            halEngine.eqEnabled = eqEnabled
            UserDefaults.standard.set(eqEnabled, forKey: "dspEqEnabled")
            if eqEnabled && !isApplyingOutputEQProfile && !isUpdatingBitPerfectOrHog {
                self.isBitPerfect = false
                if self.isHogMode || UserDefaults.standard.bool(forKey: "hogModeEnabled") {
                    self.setHogMode(false)
                }
            }
            saveCurrentOutputEQProfileIfNeeded()
        }
    }
    
    @Published var crossfeedEnabled: Bool = UserDefaults.standard.bool(forKey: "dspCrossfeedEnabled") {
        didSet {
            halEngine.crossfeedEnabled = crossfeedEnabled
            UserDefaults.standard.set(crossfeedEnabled, forKey: "dspCrossfeedEnabled")
            if crossfeedEnabled && !isApplyingOutputEQProfile && !isUpdatingBitPerfectOrHog {
                self.isBitPerfect = false
                if self.isHogMode || UserDefaults.standard.bool(forKey: "hogModeEnabled") {
                    self.setHogMode(false)
                }
            }
            saveCurrentOutputEQProfileIfNeeded()
        }
    }
    
    @Published var eqGains: [Float] = (UserDefaults.standard.array(forKey: "dspEqGains") as? [Float]) ?? Array(repeating: 0.0, count: 10) {
        didSet {
            for (index, gain) in eqGains.enumerated() {
                halEngine.setEQBandGain(index: index, gainDB: gain)
            }
            UserDefaults.standard.set(eqGains, forKey: "dspEqGains")
            saveCurrentOutputEQProfileIfNeeded()
        }
    }

    @Published var eqPreampDB: Float = {
        let raw = (UserDefaults.standard.object(forKey: "dspEqPreampDB") as? NSNumber)?.floatValue ?? 0.0
        return EQPresetStore.clampPreamp(raw)
    }() {
        didSet {
            let clamped = EQPresetStore.clampPreamp(eqPreampDB)
            if eqPreampDB != clamped {
                eqPreampDB = clamped
                return
            }
            halEngine.setEQPreamp(db: clamped)
            UserDefaults.standard.set(clamped, forKey: "dspEqPreampDB")
            saveCurrentOutputEQProfileIfNeeded()
        }
    }

    @Published var activeEQPresetName: String = UserDefaults.standard.string(forKey: "dspEqPresetName") ?? "Flat" {
        didSet {
            UserDefaults.standard.set(activeEQPresetName, forKey: "dspEqPresetName")
            saveCurrentOutputEQProfileIfNeeded()
        }
    }

    @Published var perOutputEQLockEnabled: Bool = false {
        didSet {
            guard !isApplyingOutputEQProfile else { return }
            outputEQStore.isEnabled = perOutputEQLockEnabled
            if perOutputEQLockEnabled {
                saveCurrentOutputEQProfileIfNeeded()
            }
        }
    }

    @Published private(set) var activeReplayGainDB: Double? = nil

    // ── Spatial / Multichannel State ────────────────────────────────────────

    @Published private(set) var isSpatialActive: Bool = false
    @Published private(set) var isAppleAtmosActive: Bool = false
    @Published private(set) var activeAudioPlaybackMode: AudioPlaybackMode = .stereoBitPerfect

    @Published var hdmiDiscreteSurroundEnabled: Bool = SpatialAudioMode.loadHDMIDiscreteSurround() {
        didSet {
            UserDefaults.standard.set(hdmiDiscreteSurroundEnabled, forKey: SpatialAudioMode.hdmiDiscreteSurroundKey)
            spatialEngine.hdmiDiscreteSurroundEnabled = hdmiDiscreteSurroundEnabled
            if isSpatialActive {
                activeAudioPlaybackMode = spatialEngine.activePlaybackMode
            }
        }
    }

    @Published var useAppleAtmosDecoder: Bool = SpatialAudioMode.loadUseAppleAtmosDecoder() {
        didSet {
            UserDefaults.standard.set(useAppleAtmosDecoder, forKey: SpatialAudioMode.useAppleAtmosDecoderKey)
            guard oldValue != useAppleAtmosDecoder,
                  let track = currentTrack,
                  track.isAtmosJOC,
                  (isSpatialActive || isAppleAtmosActive) else {
                return
            }
            let resumeFrame = activeCurrentFrameValue
            let sourceSR = UInt32(max(0, activeSampleRateValue))
            let wasPlaying = isPlaying
            loadGeneration &+= 1
            loadTask?.cancel()
            loadTask = Task {
                await self.loadAndPlay(
                    track: track,
                    resumeAtFrame: resumeFrame,
                    sourceSampleRate: sourceSR,
                    autoPlay: wasPlaying
                )
            }
        }
    }

    var isDiscreteSurroundActive: Bool {
        isSpatialActive && spatialEngine.isDiscreteSurroundActive
    }

    private static let spatialLastEnabledModeKey = "spatialLastEnabledMode"

    @Published var spatialMode: SpatialAudioMode {
        didSet {
            if spatialMode != .off {
                UserDefaults.standard.set(spatialMode.rawValue, forKey: Self.spatialLastEnabledModeKey)
            }
            spatialEngine.setSpatialMode(spatialMode)
            if isSpatialActive {
                activeAudioPlaybackMode = spatialEngine.activePlaybackMode
            }
        }
    }

    var isSpatialAudioEnabled: Bool {
        spatialMode != .off || useAppleAtmosDecoder
    }

    func setSpatialAudioEnabled(_ enabled: Bool) {
        let wasEnabled = isSpatialAudioEnabled
        if enabled {
            let storedRaw = UserDefaults.standard.string(forKey: Self.spatialLastEnabledModeKey)
            let restored = storedRaw
                .flatMap(SpatialAudioMode.init(rawValue:))
                .flatMap { $0 == .off ? nil : $0 } ?? .dryStudio
            if spatialMode != restored {
                spatialMode = restored
            }
            objectWillChange.send()
            if !wasEnabled && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                playSpatialTestAudio()
            }
        } else {
            if spatialMode != .off {
                UserDefaults.standard.set(spatialMode.rawValue, forKey: Self.spatialLastEnabledModeKey)
                spatialMode = .off
            }
            if useAppleAtmosDecoder {
                useAppleAtmosDecoder = false
            }
            objectWillChange.send()
        }
    }

    /// Plays the bundled 5.1 Precision Ring test FLAC through the active spatial renderer.
    func playSpatialTestAudio() {
        let url = Bundle.main.url(forResource: "04_Precision_Ring_5_1", withExtension: "flac")
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("TestAudio/04_Precision_Ring_5_1.flac")
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSLog("[ytsplayer] Spatial test audio file not found: 04_Precision_Ring_5_1.flac")
            return
        }
        let testTrack = TrackViewModel(
            id: -9001,
            filePath: url.path,
            title: "Precision Ring (5.1 Test)",
            trackNumber: 1,
            discNumber: 1,
            duration: 2.8,
            sampleRate: 48_000,
            bitDepth: 24,
            artistName: "YM Pro",
            albumTitle: "Spatial Test",
            albumArtworkPath: nil,
            lyrics: nil,
            fileSize: nil,
            bitrate: nil,
            channels: 6,
            playCount: 0,
            isFavorite: false,
            codecName: "FLAC",
            channelLayout: "5.1",
            isAtmosJOC: false
        )
        play(track: testTrack, queue: [testTrack], startIndex: 0, context: .none)
    }

    /// Plays the bundled 5.1 channel-check E-AC-3 M4A from the Test 5.1 button.
    func playSpatialChannelCheckAudio() {
        let url = Bundle.main.url(forResource: "YM_Pro_5_1_Channel_Check_EAC3", withExtension: "m4a")
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("TestAudio/YM_Pro_5_1_Channel_Check_EAC3.m4a")
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSLog("[ytsplayer] 5.1 channel check audio not found: YM_Pro_5_1_Channel_Check_EAC3.m4a")
            return
        }
        let checkTrack = TrackViewModel(
            id: -9002,
            filePath: url.path,
            title: "5.1 Channel Check",
            trackNumber: 1,
            discNumber: 1,
            duration: 18.0,
            sampleRate: 48_000,
            bitDepth: 24,
            artistName: "YM Pro",
            albumTitle: "Spatial Test",
            albumArtworkPath: nil,
            lyrics: nil,
            fileSize: nil,
            bitrate: 448_000,
            channels: 6,
            playCount: 0,
            isFavorite: false,
            codecName: "EAC3",
            channelLayout: "5.1",
            isAtmosJOC: false
        )
        play(track: checkTrack, queue: [checkTrack], startIndex: 0, context: .none)
    }

    @Published var spatialGainTrim: SpatialGainTrim {
        didSet {
            spatialEngine.setGainTrim(spatialGainTrim)
        }
    }

    var isMultichannelTrack: Bool {
        (currentTrack?.channels ?? 0) > 2 || isSpatialActive || isAppleAtmosActive
    }

    var isEQDisabledForSpatial: Bool {
        isSpatialActive || isAppleAtmosActive || (currentTrack?.channels ?? 0) > 2
    }

    var sidebarPipelineModeLabel: String {
        if isAppleAtmosActive {
            return "System Spatial"
        }
        if isDiscreteSurroundActive {
            return "Spatial · HDMI"
        }
        if isSpatialActive {
            if spatialMode == .off || activeAudioPlaybackMode == .multichannelDownmix {
                return "Downmix"
            }
            return "Spatial"
        }
        if isBitPerfect && isHogMode {
            return "Bit-Perfect · Hog"
        }
        if isBitPerfect {
            return "Bit-Perfect"
        }
        if isHogMode {
            return "Hog Mode"
        }
        if eqEnabled && crossfeedEnabled {
            return "EQ · Crossfeed"
        }
        if eqEnabled {
            return "EQ · DSP"
        }
        if crossfeedEnabled {
            return "Crossfeed · DSP"
        }
        return "Direct"
    }

    var sidebarPipelineDotColorKey: String {
        if isAppleAtmosActive {
            return "purple"
        }
        if isDiscreteSurroundActive {
            return "green"
        }
        if isSpatialActive {
            return "cyan"
        }
        if isBitPerfect && isHogMode {
            return "orange"
        }
        if isBitPerfect {
            return "purple"
        }
        if isHogMode {
            return "orange"
        }
        if eqEnabled || crossfeedEnabled {
            return "blue"
        }
        return "gray"
    }

    var spatialOutputTypeLabel: String {
        spatialEngine.detectedOutputTypeLabel
    }

    var spatialLatencySeconds: Double {
        spatialEngine.latencySeconds
    }

    var spatialOutputSampleRate: Double {
        spatialEngine.outputSampleRate
    }

    var spatialActivePresetID: Int32 {
        spatialEngine.activePresetID
    }

    var spatialIsUsingPersonalizedHRTF: Bool {
        spatialEngine.isUsingPersonalizedHRTF
    }

    var spatialChannelLayoutLabel: String? {
        if let layout = currentTrack?.channelLayout?.trimmingCharacters(in: .whitespacesAndNewlines),
           !layout.isEmpty {
            return layout
        }
        let channels = currentTrack?.channels ?? (isSpatialActive ? spatialEngine.currentChannelCount : 0)
        guard channels > 2 else { return nil }
        return MultichannelMediaProber.channelLayoutLabel(
            layoutTag: isSpatialActive ? spatialEngine.currentChannelLayoutTag : nil,
            channelCount: channels
        )
    }

    var activeCurrentFrameValue: UInt64 {
        if isAppleAtmosActive {
            return UInt64(max(0.0, atmosEngine.currentTimeSeconds * Double(max(1, activeSampleRateValue))))
        }
        return isSpatialActive ? UInt64(max(0, spatialEngine.currentFrameValue)) : halEngine.currentFrameValue
    }

    var activeTotalFramesValue: UInt64 {
        if isAppleAtmosActive {
            let dur = atmosEngine.durationSeconds > 0 ? atmosEngine.durationSeconds : (currentTrack?.duration ?? 0.0)
            return UInt64(max(0.0, dur * Double(max(1, activeSampleRateValue))))
        }
        return isSpatialActive ? UInt64(max(0, spatialEngine.totalFramesValue)) : halEngine.totalFramesValue
    }

    var activeSampleRateValue: Int {
        if isSpatialActive && spatialEngine.currentSampleRate > 0 {
            return spatialEngine.currentSampleRate
        }
        let engineSR = Int(halEngine.context.pointee.sampleRate)
        return engineSR > 0 ? engineSR : currentSampleRate
    }

    var usesSoftwareVolume: Bool {
        !isBitPerfect && !usesHardwareVolumeControl
    }

    var currentDownsampleRatio: Int {
        Int(halEngine.currentDownsampleRatio)
    }

    var currentDeviceName: String {
        halEngine.currentDeviceName
    }

    var currentHardwareSampleRate: Double {
        halEngine.currentHardwareSampleRate
    }

    func applyEQPreset(_ preset: EQPreset) {
        eqGains = EQPresetStore.normalizeGains(preset.gains)
        eqPreampDB = EQPresetStore.clampPreamp(preset.preampDB)
        activeEQPresetName = preset.displayTitle
        if !eqEnabled {
            eqEnabled = true
        }
    }

    func resetEQToFlat() {
        eqGains = Array(repeating: 0.0, count: 10)
        eqPreampDB = 0.0
        activeEQPresetName = "Flat"
    }

    func applyAutoPreamp() {
        eqPreampDB = EQPresetStore.autoPreampDB(for: eqGains)
    }
    
    let halEngine: CoreAudioHALEngine
    private let spatialEngine: SpatialAudioEngine
    private let atmosEngine: AppleAtmosPlayerEngine
    private let outputEQStore: OutputEQProfileStore
    private var isApplyingOutputEQProfile: Bool = false
    private var lastEQDeviceUID: String = ""
    private var lastEQDeviceName: String = ""
    private let db: DatabasePool?
    private var gaplessTrackEnqueued: Bool = false
    private var enqueuedGaplessItemId: UUID?
    private var nativeGaplessEnqueuedPath: String?

    var isGaplessEnqueued: Bool { gaplessTrackEnqueued }
    private var pollerCancellable: AnyCancellable?
    private var deviceCancellable: AnyCancellable?
    private var hogCancellable: AnyCancellable?
    private var volumeCancellable: AnyCancellable?
    private var libraryCancellable: AnyCancellable?
    private var pendingResumeFrame: UInt64?
    private var pendingResumeSampleRate: UInt32 = 0
    private var needsDeviceReloadOnResume: Bool = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var isLoadingTrack: Bool = false
    private var pendingAutoPlayAfterLoad: Bool = true
    private var loadedEngineTrackPath: String?
    private var activeCloudStream: CloudProgressiveStream?
    private var cachedWaveformPath: String?
    private var pendingWaveformPath: String?
    private var cachedWaveformNormalizedPeaks: [Float] = []
    private var waveformPeakCache: [String: [Float]] = [:]
    private var waveformCacheOrder: [String] = []
    private var waveformTask: Task<Void, Never>?
    private var remoteSleepAssertionID: IOPMAssertionID?

    deinit {
        activeCloudStream?.cancel()
        waveformTask?.cancel()
        if let assertionID = remoteSleepAssertionID {
            IOPMAssertionRelease(assertionID)
            remoteSleepAssertionID = nil
        }
        for url in retainedExternalScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
    }

    init(
        halEngine: CoreAudioHALEngine,
        db: DatabasePool? = nil,
        spatialEngine: SpatialAudioEngine? = nil,
        atmosEngine: AppleAtmosPlayerEngine? = nil,
        outputEQStore: OutputEQProfileStore? = nil
    ) {
        self.halEngine = halEngine
        let resolvedSpatialEngine = spatialEngine ?? SpatialAudioEngine()
        let resolvedAtmosEngine = atmosEngine ?? AppleAtmosPlayerEngine()
        let resolvedOutputEQStore = outputEQStore ?? OutputEQProfileStore()
        self.spatialEngine = resolvedSpatialEngine
        self.atmosEngine = resolvedAtmosEngine
        self.outputEQStore = resolvedOutputEQStore
        self.spatialMode = resolvedSpatialEngine.spatialMode
        self.spatialGainTrim = resolvedSpatialEngine.gainTrim
        self.db = db
        resolvedSpatialEngine.onPlaybackEnded = { [weak self] in
            guard let self, self.isSpatialActive else { return }
            self.handleTrackCompletion()
        }
        resolvedAtmosEngine.onPlaybackEnded = { [weak self] in
            guard let self, self.isAppleAtmosActive else { return }
            self.handleTrackCompletion()
        }
        self.isApplyingOutputEQProfile = true
        self.perOutputEQLockEnabled = resolvedOutputEQStore.isEnabled
        self.isApplyingOutputEQProfile = false
        startPoller()
        observeDeviceChanges()
        observeHogModeChanges()
        observeHardwareVolume()
        observeLibraryUpdates()
        
        // Sync initial states
        self.halEngine.isBitPerfect = self.isBitPerfect
        let defaultHog = UserDefaults.standard.object(forKey: "hogModeEnabled") as? Bool ?? false
        _ = self.halEngine.setHogModeSafe(defaultHog)
        self.isHogMode = self.halEngine.isHogMode
        self.syncVolumeModeState()
        
        self.halEngine.eqEnabled = self.eqEnabled
        self.halEngine.crossfeedEnabled = self.crossfeedEnabled
        self.halEngine.setEQPreamp(db: self.eqPreampDB)
        for (index, gain) in self.eqGains.enumerated() {
            self.halEngine.setEQBandGain(index: index, gainDB: gain)
        }
        if self.perOutputEQLockEnabled {
            self.applyOutputEQProfileIfAvailable(for: self.halEngine.currentDeviceUID)
        }
        self.lastEQDeviceUID = self.halEngine.currentDeviceUID
        self.lastEQDeviceName = self.currentDeviceName
        
        setupRemoteCommandCenter()
    }

    private func observeHardwareVolume() {
        volumeCancellable = NotificationCenter.default
            .publisher(for: .hardwareVolumeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notif in
                guard let self = self, self.usesHardwareVolumeControl else { return }
                if let vol = notif.userInfo?["volume"] as? Float32 {
                    self.isSyncingHardwareVolume = true
                    self.volume = Double(vol)
                    self.isSyncingHardwareVolume = false
                }
            }
    }

    // MARK: - Navigation, Info & Copy Helpers

    func navigateToAlbum(_ album: AlbumViewModel) {
        requestedAlbumNavigation = album
    }

    func navigateToArtist(_ artist: ArtistViewModel) {
        requestedArtistNavigation = artist
    }

    func navigateToAlbum(for track: TrackViewModel) {
        guard let db = self.db else { return }
        let resolvedAlbumId: Int64? = (try? db.read { conn -> Int64? in
            var albumId: Int64?
            if track.id > 0 {
                albumId = try Int64.fetchOne(
                    conn,
                    sql: "SELECT albumId FROM tracks WHERE id = ? LIMIT 1",
                    arguments: [track.id]
                )
            } else if !track.filePath.isEmpty {
                albumId = try Int64.fetchOne(
                    conn,
                    sql: "SELECT albumId FROM tracks WHERE filePath = ? LIMIT 1",
                    arguments: [track.filePath]
                )
            }
            if let albumId, albumId > 0 {
                return albumId
            }
            let title = track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { return nil }
            let artist = track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !artist.isEmpty,
               let byTitleAndArtist = try Int64.fetchOne(
                   conn,
                   sql: """
                       SELECT albums.id
                       FROM albums
                       LEFT JOIN artists ON artists.id = albums.artistId
                       WHERE albums.title COLLATE NOCASE = ?
                         AND artists.name COLLATE NOCASE = ?
                       LIMIT 1
                       """,
                   arguments: [title, artist]
               ) {
                return byTitleAndArtist
            }
            return try Int64.fetchOne(
                conn,
                sql: "SELECT id FROM albums WHERE title COLLATE NOCASE = ? LIMIT 1",
                arguments: [title]
            )
        }) ?? nil
        guard let albumId = resolvedAlbumId,
              albumId > 0,
              let album = try? db.fetchAlbum(byId: albumId) else {
            return
        }
        requestedAlbumNavigation = album
    }

    func navigateToArtist(for track: TrackViewModel) {
        guard let db = self.db else { return }
        let resolvedArtistId: Int64? = (try? db.read { conn -> Int64? in
            var artistId: Int64?
            if track.id > 0 {
                artistId = try Int64.fetchOne(
                    conn,
                    sql: "SELECT artistId FROM tracks WHERE id = ? LIMIT 1",
                    arguments: [track.id]
                )
            } else if !track.filePath.isEmpty {
                artistId = try Int64.fetchOne(
                    conn,
                    sql: "SELECT artistId FROM tracks WHERE filePath = ? LIMIT 1",
                    arguments: [track.filePath]
                )
            }
            if let artistId, artistId > 0 {
                return artistId
            }
            let artist = track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !artist.isEmpty else { return nil }
            return try Int64.fetchOne(
                conn,
                sql: "SELECT id FROM artists WHERE name COLLATE NOCASE = ? LIMIT 1",
                arguments: [artist]
            )
        }) ?? nil
        guard let artistId = resolvedArtistId,
              artistId > 0,
              let artist = try? db.fetchArtist(byId: artistId) else {
            return
        }
        requestedArtistNavigation = artist
    }

    func openGetInfo(for track: TrackViewModel) {
        requestedGetInfoTrack = track
    }

    func copyTrackInfo(_ track: TrackViewModel) {
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var text = artist.isEmpty ? title : "\(title) — \(artist)"
        if !album.isEmpty {
            text += " (\(album))"
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - Finder & Cloud Helpers

    enum CloudTagSyncError: LocalizedError, Sendable {
        case notCloudTrack
        case missingCloudMetadata
        case sourceNotFound
        case readOnlyShareLink
        case tagUpdateFailed
        case databaseUnavailable

        var errorDescription: String? {
            switch self {
            case .notCloudTrack:
                return "This track is not a cloud track."
            case .missingCloudMetadata:
                return "Missing cloud source or file identifier for this track."
            case .sourceNotFound:
                return "Cloud source configuration could not be found."
            case .readOnlyShareLink:
                return "Public Share Link tracks are read-only on pCloud."
            case .tagUpdateFailed:
                return "Failed to write updated tags to the temporary audio file."
            case .databaseUnavailable:
                return "Library database is unavailable."
            }
        }
    }

    static func showInFinder(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !CloudMediaURI.isCloudURI(trimmed) else { return }
        let fm = FileManager.default
        let fileURL = URL(fileURLWithPath: trimmed)
        if fm.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            let parentURL = fileURL.deletingLastPathComponent()
            if fm.fileExists(atPath: parentURL.path) {
                NSWorkspace.shared.activateFileViewerSelecting([parentURL])
            }
        }
    }

    static func showInFinder(paths: [String]) {
        let fm = FileManager.default
        var seen = Set<String>()
        var existingURLs: [URL] = []
        var firstNonEmpty: String?
        for rawPath in paths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !CloudMediaURI.isCloudURI(trimmed) else { continue }
            if firstNonEmpty == nil { firstNonEmpty = trimmed }
            guard seen.insert(trimmed).inserted else { continue }
            if fm.fileExists(atPath: trimmed) {
                existingURLs.append(URL(fileURLWithPath: trimmed))
            }
        }
        if !existingURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(existingURLs)
        } else if let fallback = firstNonEmpty {
            showInFinder(path: fallback)
        }
    }

    func openInPCloudWeb(for track: TrackViewModel) {
        guard let sourceId = Self.resolvedCloudSourceId(for: track),
              let source = try? db?.fetchCloudSource(id: sourceId) else {
            return
        }
        let targetURL: URL?
        switch source.providerKind {
        case .pcloudPubLink:
            targetURL = PCloudAPIClient.webPubLinkURL(
                targetOrCode: source.rootIdentifier,
                apiHost: source.apiHost
            )
        case .pcloudOAuth:
            targetURL = PCloudAPIClient.webFolderURL(
                apiHost: source.apiHost,
                folderId: source.rootIdentifier
            )
        case nil:
            targetURL = nil
        }
        if let targetURL {
            NSWorkspace.shared.open(targetURL)
        }
    }

    func cachedCloudAudioURL(for track: TrackViewModel) -> URL? {
        guard track.isCloudTrack,
              let resolved = Self.resolveCloudIdentifiers(for: track, db: db) else {
            return nil
        }
        let cacheKey = Self.cloudCacheKey(sourceId: resolved.sourceId, fileId: resolved.fileId)
        let ext = (track.filePath as NSString).pathExtension
        return CloudAudioCacheManager.shared.cachedFileURLIfPresent(
            cacheKey: cacheKey,
            expectedSize: resolved.expectedSize,
            fileExtension: ext
        )
    }

    func revealCloudCacheOrWeb(for track: TrackViewModel) {
        if let cachedURL = cachedCloudAudioURL(for: track) {
            NSWorkspace.shared.activateFileViewerSelecting([cachedURL])
        } else {
            openInPCloudWeb(for: track)
        }
    }

    func copyCloudURI(for track: TrackViewModel) {
        let uri = track.filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(uri, forType: .string)
    }

    func canSyncTagsToPCloud(for track: TrackViewModel) -> Bool {
        guard let sourceId = track.cloudSourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sourceId.isEmpty,
              let source = try? db?.fetchCloudSource(id: sourceId) else {
            return false
        }
        return source.providerKind == .pcloudOAuth
    }

    func syncTrackTagsToPCloud(
        track: TrackViewModel,
        localTagUpdater: @escaping @Sendable (String) -> Bool
    ) async throws {
        guard track.isCloudTrack else {
            throw CloudTagSyncError.notCloudTrack
        }
        guard let dbPool = self.db else {
            throw CloudTagSyncError.databaseUnavailable
        }

        let resolvedInfo: (source: CloudSourceRecord, fileId: String, expectedSize: Int64?) = try await Task.detached(priority: .userInitiated) {
            guard let identifiers = Self.resolveCloudIdentifiers(for: track, db: dbPool) else {
                throw CloudTagSyncError.missingCloudMetadata
            }
            guard let source = try dbPool.fetchCloudSource(id: identifiers.sourceId) else {
                throw CloudTagSyncError.sourceNotFound
            }
            guard source.providerKind == .pcloudOAuth else {
                throw CloudTagSyncError.readOnlyShareLink
            }
            return (source: source, fileId: identifiers.fileId, expectedSize: identifiers.expectedSize)
        }.value

        let source = resolvedInfo.source
        let fileId = resolvedInfo.fileId

        let creds: PCloudAccountCredentials?
        if let accountId = source.accountId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            creds = try PCloudTokenStore.shared.loadCredentials(userId: accountId)
        } else {
            creds = try PCloudTokenStore.shared.loadActiveCredentials()
        }
        guard let creds else {
            throw PCloudAPIError.invalidToken
        }

        let trimmedSourceHost = source.apiHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiHost = trimmedSourceHost.isEmpty ? creds.apiHost : trimmedSourceHost
        let cacheKey = Self.cloudCacheKey(sourceId: source.id, fileId: fileId)
        let fileExtension = (track.filePath as NSString).pathExtension

        let cachedSourceURL = try await CloudAudioCacheManager.shared.resolveOrDownload(
            cacheKey: cacheKey,
            expectedSize: resolvedInfo.expectedSize,
            fileExtension: fileExtension,
            urlResolver: Self.makeCloudDownloadURLResolver(source: source, fileId: fileId)
        )

        let rawFilename = (track.filePath as NSString).lastPathComponent
        let defaultFilename = fileExtension.isEmpty ? "audio" : "audio.\(fileExtension)"
        let initialFilename = rawFilename.isEmpty ? defaultFilename : rawFilename

        let tempDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcloud_tag_sync_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempDirectoryURL)
        }

        let tempFileURL = tempDirectoryURL.appendingPathComponent(initialFilename, isDirectory: false)
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
            try fm.copyItem(at: cachedSourceURL, to: tempFileURL)
            guard localTagUpdater(tempFileURL.path) else {
                throw CloudTagSyncError.tagUpdateFailed
            }
        }.value

        let parsedRelPath = CloudMediaURI.parse(track.filePath)?.relativePath ?? ""
        let hasSubfolder = parsedRelPath.contains("/")
        var targetFolderId = source.rootIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        var remoteFilename = initialFilename

        if hasSubfolder || targetFolderId.hasPrefix("/") || targetFolderId.isEmpty {
            let listed = try await PCloudAPIClient.shared.listFolder(
                apiHost: apiHost,
                accessToken: creds.accessToken,
                folderId: targetFolderId.isEmpty ? "0" : targetFolderId,
                recursive: true
            )
            if let match = listed.entries.first(where: { !$0.isFolder && $0.fileId == fileId }) {
                if let parentFolder = match.folderId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !parentFolder.isEmpty {
                    targetFolderId = parentFolder
                }
                if !match.name.isEmpty {
                    remoteFilename = match.name
                }
            } else if hasSubfolder {
                throw PCloudAPIError.linkNotFound
            }
        }
        if targetFolderId.isEmpty {
            targetFolderId = "0"
        }

        let uploadedEntry = try await PCloudAPIClient.shared.uploadFileOverwrite(
            apiHost: apiHost,
            accessToken: creds.accessToken,
            folderId: targetFolderId,
            filename: remoteFilename,
            localFileURL: tempFileURL
        )

        let localUpdatedSize = (try? FileManager.default.attributesOfItem(atPath: tempFileURL.path)[.size] as? NSNumber)?.int64Value
        let finalFileSize = uploadedEntry.size > 0 ? uploadedEntry.size : localUpdatedSize

        let updatedTrack: TrackViewModel? = try await Task.detached(priority: .userInitiated) {
            Self.replaceCachedAudioFile(
                from: tempFileURL,
                cacheKey: cacheKey,
                fileExtension: fileExtension
            )

            if track.id > 0 {
                try dbPool.updateTrackCloudMetadata(
                    trackId: track.id,
                    fileSize: finalFileSize,
                    cloudHash: uploadedEntry.hash,
                    modifiedAt: uploadedEntry.modifiedAt
                )
                return try dbPool.fetchTrack(byId: track.id)
            } else if !track.filePath.isEmpty {
                return try dbPool.fetchTrack(byPath: track.filePath)
            }
            return nil
        }.value

        if let updatedTrack {
            refreshTrackReferencesInMemory(updatedTrack)
        }
        NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
    }

    // MARK: - Transport

    func play(track: TrackViewModel, queue: [TrackViewModel], startIndex: Int, context: PlaybackContext = .none) {
        let isSameQueue = queue.count == self.queue.count
            && zip(queue, self.queue).allSatisfy { $0.id == $1.track.id && $0.filePath == $1.track.filePath }
            && self.queue.indices.contains(startIndex)
        if isSameQueue {
            startLoadingTrack(self.queue[startIndex].track, at: startIndex, context: context)
            return
        }

        if isShuffled {
            let matchesUnshuffled = !unshuffledQueue.isEmpty
                && queue.count == unshuffledQueue.count
                && zip(queue, unshuffledQueue).allSatisfy { $0.id == $1.track.id && $0.filePath == $1.track.filePath }
            if matchesUnshuffled, unshuffledQueue.indices.contains(startIndex) {
                let targetItemId = unshuffledQueue[startIndex].id
                if let shuffledIdx = self.queue.firstIndex(where: { $0.id == targetItemId }) {
                    startLoadingTrack(self.queue[shuffledIdx].track, at: shuffledIdx, context: context)
                    return
                }
            }

            let originalItems = queue.map { QueueItem(track: $0) }
            unshuffledQueue = originalItems
            let targetItem: QueueItem
            var remaining = originalItems
            if remaining.indices.contains(startIndex) {
                targetItem = remaining.remove(at: startIndex)
            } else {
                targetItem = QueueItem(track: track)
            }
            let shuffledItems = [targetItem] + Self.fisherYatesShuffled(remaining)
            playQueueItems(shuffledItems, startIndex: 0, context: context, trackOverride: track)
            return
        }

        unshuffledQueue = []
        let items = queue.map { QueueItem(track: $0) }
        playQueueItems(items, startIndex: startIndex, context: context, trackOverride: track)
    }

    private func playQueueItems(
        _ items: [QueueItem],
        startIndex: Int,
        context: PlaybackContext = .none,
        trackOverride: TrackViewModel? = nil
    ) {
        self.queue = items
        guard items.indices.contains(startIndex) || trackOverride != nil else { return }
        let targetTrack = trackOverride ?? items[startIndex].track
        if items.allSatisfy({ $0.track.id > 0 }) && !retainedExternalScopedURLs.isEmpty {
            stopSpatialEngineIfNeeded()
            halEngine.stopAndResetForClearQueue()
            releaseExternalScopedURLs()
        }
        startLoadingTrack(targetTrack, at: startIndex, context: context)
    }

    private func resetProgressUI(for track: TrackViewModel?) {
        playbackProgress = 0.0
        currentTimeString = "0:00"
        if let dur = track?.duration, dur.isFinite, dur > 0 {
            totalTimeString = formatTime(dur)
        } else {
            totalTimeString = "0:00"
        }
    }

    private func pauseActiveEngineSilently() {
        if isAppleAtmosActive {
            atmosEngine.pause()
        } else if isSpatialActive {
            spatialEngine.pause()
        } else {
            AEC_SetIsPlaying(halEngine.context, false)
        }
    }

    private func startLoadingTrack(_ track: TrackViewModel, at index: Int, context: PlaybackContext) {
        self.queueIndex = index
        self.currentContext = context
        pendingResumeFrame = nil
        pendingResumeSampleRate = 0
        needsDeviceReloadOnResume = false
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        pauseActiveEngineSilently()
        activeCloudStream?.cancel()
        currentTrack = track
        loadedEngineTrackPath = nil
        pendingAutoPlayAfterLoad = true
        isPlaying = false
        isBuffering = true
        bufferProgress = track.isCloudTrack ? 0.0 : 1.0
        isLoadingTrack = true
        resetProgressUI(for: track)
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = Task { await loadAndPlay(track: track) }
    }
    
    // MARK: - Queue Management

    private static func fisherYatesShuffled<T: Identifiable>(_ items: [T]) -> [T] where T.ID: Equatable {
        var copy = items
        guard copy.count > 1 else { return copy }
        let originalIDs = copy.map(\.id)
        var attempts = 0
        repeat {
            for i in stride(from: copy.count - 1, through: 1, by: -1) {
                let j = Int.random(in: 0...i)
                if i != j {
                    copy.swapAt(i, j)
                }
            }
            attempts += 1
        } while attempts < 4 && copy.map(\.id) == originalIDs
        if copy.map(\.id) == originalIDs {
            copy.swapAt(0, copy.count - 1)
        }
        return copy
    }

    private static func isFLACFile(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "flac"
    }

    private func isGaplessEligible(currentPath: String, nextTrack: TrackViewModel) -> Bool {
        guard Self.isFLACFile(currentPath),
              Self.isFLACFile(nextTrack.filePath),
              nextTrack.channels <= 2,
              currentSampleRate > 0,
              nextTrack.sampleRate == currentSampleRate else {
            return false
        }
        if currentTrack?.isCloudTrack == true || nextTrack.isCloudTrack {
            guard cachedCloudAudioURL(for: nextTrack) != nil else {
                return false
            }
        }
        return true
    }

    private static func isSpatialTestTrack(_ track: TrackViewModel?) -> Bool {
        guard let id = track?.id else { return false }
        return id == -9001 || id == -9002
    }

    private func nextGaplessTargetIndex() -> Int? {
        guard !queue.isEmpty,
              repeatMode != .one,
              !Self.isSpatialTestTrack(currentTrack) else {
            return nil
        }
        let nextIndex = queueIndex + 1
        if nextIndex < queue.count {
            return nextIndex
        } else if repeatMode == .all {
            return 0
        }
        return nil
    }

    @discardableResult
    private func tryEnqueueNextGaplessTrack() -> Bool {
        guard !isSpatialActive && !isAppleAtmosActive,
              let currentPath = currentTrack?.filePath,
              let targetIndex = nextGaplessTargetIndex() else {
            return false
        }
        let nextItem = queue[targetIndex]
        // Multichannel tracks must transition through SpatialAudioEngine, not stereo gapless.
        // CoreAudioHALEngine only supports seamless gapless transitions for matching-SR FLAC -> FLAC.
        guard isGaplessEligible(currentPath: currentPath, nextTrack: nextItem.track) else {
            return false
        }

        let playableNextPath: String
        if currentTrack?.isCloudTrack == true || nextItem.track.isCloudTrack {
            guard let nextCachedURL = cachedCloudAudioURL(for: nextItem.track) else {
                return false
            }
            playableNextPath = nextCachedURL.path
        } else {
            playableNextPath = nextItem.track.filePath
        }
        guard !CloudMediaURI.isCloudURI(playableNextPath) else {
            return false
        }

        halEngine.enqueueNextTrack(filePath: playableNextPath)
        gaplessTrackEnqueued = true
        enqueuedGaplessItemId = nextItem.id
        if halEngine.isPlayingValue && halEngine.totalFramesValue > 0 {
            nativeGaplessEnqueuedPath = playableNextPath
        }
        return true
    }

    private func invalidateNativeGaplessEnqueue(resumeFrameOverride: UInt64? = nil) {
        let hadNative = nativeGaplessEnqueuedPath != nil
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        guard hadNative,
              !isSpatialActive,
              !isAppleAtmosActive,
              !isScrubbing,
              let track = currentTrack else {
            return
        }
        let targetFrame = resumeFrameOverride ?? halEngine.currentFrameValue
        let sourceSR = UInt32(max(0, currentSampleRate))
        let shouldAutoPlay = isPlaying
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = Task {
            await self.loadAndPlay(
                track: track,
                resumeAtFrame: targetFrame,
                sourceSampleRate: sourceSR,
                autoPlay: shouldAutoPlay
            )
        }
    }

    private func refreshGaplessScheduling() {
        if let active = currentTrack, active.isCloudTrack {
            updatePinnedCloudCacheKeys(activeTrack: active)
        }

        let hadNative = nativeGaplessEnqueuedPath != nil
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil

        let canScheduleNew = isPlaying
            && !isSpatialActive
            && !isAppleAtmosActive
            && !isScrubbing
            && UserDefaults.standard.bool(forKey: "isGaplessEnabled")
            && playbackProgress > 0.95

        if canScheduleNew && tryEnqueueNextGaplessTrack() {
            return
        }

        if hadNative {
            if repeatMode == .one,
               isPlaying,
               !isSpatialActive,
               !isAppleAtmosActive,
               let current = currentTrack,
               Self.isFLACFile(current.filePath),
               queue.indices.contains(queueIndex) {
                let repeatPlayablePath: String? = {
                    if current.isCloudTrack {
                        return cachedCloudAudioURL(for: current)?.path
                    }
                    return CloudMediaURI.isCloudURI(current.filePath) ? nil : current.filePath
                }()
                if let repeatPlayablePath {
                    halEngine.enqueueNextTrack(filePath: repeatPlayablePath)
                    gaplessTrackEnqueued = true
                    enqueuedGaplessItemId = queue[queueIndex].id
                    nativeGaplessEnqueuedPath = repeatPlayablePath
                    return
                }
            }
            invalidateNativeGaplessEnqueue()
        }
    }

    private func stopSpatialEngineIfNeeded() {
        if isSpatialActive || spatialEngine.isLoaded || spatialEngine.isPlaying {
            spatialEngine.stop()
        }
        if isAppleAtmosActive || atmosEngine.isLoaded || atmosEngine.isPlaying {
            atmosEngine.stop()
        }
        if isSpatialActive {
            isSpatialActive = false
        }
        if isAppleAtmosActive {
            isAppleAtmosActive = false
        }
        if activeAudioPlaybackMode != .stereoBitPerfect {
            activeAudioPlaybackMode = .stereoBitPerfect
        }
    }

    private func saveCurrentOutputEQProfileIfNeeded(deviceUIDOverride: String? = nil, deviceNameOverride: String? = nil) {
        guard !isApplyingOutputEQProfile, perOutputEQLockEnabled else { return }
        let uid = deviceUIDOverride ?? halEngine.currentDeviceUID
        guard !uid.isEmpty else { return }
        let name = deviceNameOverride ?? currentDeviceName
        outputEQStore.save(OutputEQProfile(
            deviceUID: uid,
            deviceName: name,
            eqEnabled: eqEnabled,
            presetName: activeEQPresetName,
            gains: eqGains,
            preampDB: eqPreampDB,
            crossfeedEnabled: crossfeedEnabled
        ))
    }

    private func applyOutputEQProfileIfAvailable(for deviceUID: String) {
        guard perOutputEQLockEnabled, !deviceUID.isEmpty else { return }
        isApplyingOutputEQProfile = true
        defer { isApplyingOutputEQProfile = false }

        if let profile = outputEQStore.profile(for: deviceUID) {
            eqGains = EQPresetStore.normalizeGains(profile.gains)
            eqPreampDB = EQPresetStore.clampPreamp(profile.preampDB)
            activeEQPresetName = profile.presetName
            eqEnabled = profile.eqEnabled
            crossfeedEnabled = profile.crossfeedEnabled
            if profile.eqEnabled || profile.crossfeedEnabled {
                isBitPerfect = false
                if isHogMode || UserDefaults.standard.bool(forKey: "hogModeEnabled") {
                    setHogMode(false)
                }
            }
        } else {
            // New output device with no saved profile yet: start clean (Flat / EQ Off)
            // instead of leaking the previous device's EQ onto this output.
            eqGains = Array(repeating: 0.0, count: 10)
            eqPreampDB = 0.0
            activeEQPresetName = "Flat"
            eqEnabled = false
            crossfeedEnabled = false
        }
    }

    private func releaseExternalScopedURLs() {
        for url in retainedExternalScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        retainedExternalScopedURLs = []
    }

    private func isCoveredByRetainedExternalScope(_ path: String) -> Bool {
        retainedExternalScopedURLs.contains { scopedURL in
            let base = scopedURL.path
            let prefix = base.hasSuffix("/") ? base : base + "/"
            return path == base || path.hasPrefix(prefix)
        }
    }

    @MainActor
    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    private func updateTrackFavoriteState(trackId: Int64, filePath: String, isFavorite: Bool) {
        if let active = currentTrack,
           ((trackId > 0 && active.id == trackId) || (!filePath.isEmpty && active.filePath == filePath)) {
            var updated = active
            updated.isFavorite = isFavorite
            currentTrack = updated
        }

        for index in queue.indices {
            let itemTrack = queue[index].track
            if (trackId > 0 && itemTrack.id == trackId) || (!filePath.isEmpty && itemTrack.filePath == filePath) {
                var updated = itemTrack
                updated.isFavorite = isFavorite
                queue[index] = QueueItem(id: queue[index].id, track: updated)
            }
        }
        for index in unshuffledQueue.indices {
            let itemTrack = unshuffledQueue[index].track
            if (trackId > 0 && itemTrack.id == trackId) || (!filePath.isEmpty && itemTrack.filePath == filePath) {
                var updated = itemTrack
                updated.isFavorite = isFavorite
                unshuffledQueue[index] = QueueItem(id: unshuffledQueue[index].id, track: updated)
            }
        }
    }

    @MainActor
    func setCurrentTrackFavorite(_ isFavorite: Bool) {
        guard let track = currentTrack else { return }
        updateTrackFavoriteState(trackId: track.id, filePath: track.filePath, isFavorite: isFavorite)
    }

    @MainActor
    func toggleFavorite(for track: TrackViewModel) {
        if track.id > 0 {
            guard let db = self.db,
                  let newState = try? db.toggleFavorite(forTrackId: track.id) else {
                return
            }
            updateTrackFavoriteState(trackId: track.id, filePath: track.filePath, isFavorite: newState)
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        } else {
            let currentState: Bool = {
                if let active = currentTrack, !track.filePath.isEmpty, active.filePath == track.filePath {
                    return active.isFavorite
                }
                return track.isFavorite
            }()
            updateTrackFavoriteState(trackId: track.id, filePath: track.filePath, isFavorite: !currentState)
        }
    }

    @MainActor
    func toggleCurrentTrackFavorite(using playlistManager: PlaylistManager) {
        guard let track = currentTrack else { return }
        if track.id > 0 {
            if let newState = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                updateTrackFavoriteState(trackId: track.id, filePath: track.filePath, isFavorite: newState)
                NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
            }
        } else {
            updateTrackFavoriteState(trackId: track.id, filePath: track.filePath, isFavorite: !track.isFavorite)
        }
    }

    @MainActor
    func toggleShuffle() {
        isShuffled.toggle()
        if isShuffled {
            unshuffledQueue = queue
            if !queue.isEmpty {
                if queue.indices.contains(queueIndex) {
                    let activeItem = queue[queueIndex]
                    var remaining = queue
                    remaining.remove(at: queueIndex)
                    queue = [activeItem] + Self.fisherYatesShuffled(remaining)
                    queueIndex = 0
                } else {
                    queue = Self.fisherYatesShuffled(queue)
                    queueIndex = 0
                }
            } else {
                queueIndex = 0
            }
        } else {
            if !unshuffledQueue.isEmpty {
                let activeItemId = queue.indices.contains(queueIndex) ? queue[queueIndex].id : nil
                let activeTrack = currentTrack
                queue = unshuffledQueue
                unshuffledQueue = []
                if let activeItemId, let alignedIndex = queue.firstIndex(where: { $0.id == activeItemId }) {
                    queueIndex = alignedIndex
                } else if let activeTrack,
                          let alignedIndex = queue.firstIndex(where: {
                              $0.track.id == activeTrack.id && $0.track.filePath == activeTrack.filePath
                          }) {
                    queueIndex = alignedIndex
                } else {
                    queueIndex = min(queueIndex, max(0, queue.count - 1))
                }
            }
        }
        refreshGaplessScheduling()
    }

    @MainActor
    func playShuffled(tracks: [TrackViewModel]) {
        guard !tracks.isEmpty else { return }
        let originalItems = tracks.map { QueueItem(track: $0) }
        let shuffledItems = Self.fisherYatesShuffled(originalItems)
        unshuffledQueue = originalItems
        isShuffled = true
        playQueueItems(shuffledItems, startIndex: 0, context: .none)
    }

    @MainActor
    func handleExternalDrop(urls: [URL], replaceAndPlay: Bool) {
        guard !urls.isEmpty else { return }
        Task { @MainActor [weak self] in
            await self?.handleExternalDropAsync(urls: urls, replaceAndPlay: replaceAndPlay)
        }
    }

    @MainActor
    private func handleExternalDropAsync(urls: [URL], replaceAndPlay: Bool) async {
        guard !urls.isEmpty else { return }
        let result = await LibraryScanner.shared.extractTracks(from: urls)
        guard !result.tracks.isEmpty else {
            for url in result.scopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
            return
        }

        let shouldReplace = replaceAndPlay || currentTrack == nil || queue.isEmpty
        if shouldReplace {
            loadGeneration &+= 1
            loadTask?.cancel()
            loadTask = nil
            stopSpatialEngineIfNeeded()
            halEngine.stopAndResetForClearQueue()
            releaseExternalScopedURLs()
            retainedExternalScopedURLs = result.scopedURLs
            isShuffled = false
            unshuffledQueue = []
            let items = result.tracks.map { QueueItem(track: $0) }
            playQueueItems(items, startIndex: 0, context: .none)
        } else {
            retainedExternalScopedURLs.append(contentsOf: result.scopedURLs)
            let newItems = result.tracks.map { QueueItem(track: $0) }
            queue.append(contentsOf: newItems)
            if isShuffled {
                unshuffledQueue.append(contentsOf: newItems)
            }
            refreshGaplessScheduling()
        }
    }

    @MainActor
    func removeFromQueue(itemId: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == itemId }) else { return }
        removeFromQueue(at: index)
    }

    @MainActor
    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let wasPlayingOrBuffering = isPlaying || isBuffering
        let removedItem = queue.remove(at: index)
        if isShuffled {
            unshuffledQueue.removeAll { $0.id == removedItem.id }
        }

        if queue.isEmpty {
            clearQueue()
            return
        }

        if index < queueIndex {
            queueIndex -= 1
            refreshGaplessScheduling()
        } else if index > queueIndex {
            refreshGaplessScheduling()
        } else {
            // Removing the active item
            if index < queue.count {
                if wasPlayingOrBuffering {
                    startLoadingTrack(queue[index].track, at: index, context: currentContext)
                } else {
                    loadGeneration &+= 1
                    loadTask?.cancel()
                    loadTask = nil
                    isLoadingTrack = false
                    stopSpatialEngineIfNeeded()
                    halEngine.stopAndResetForClearQueue()
                    isPlaying = false
                    isBuffering = false
                    gaplessTrackEnqueued = false
                    enqueuedGaplessItemId = nil
                    nativeGaplessEnqueuedPath = nil
                    pendingResumeFrame = nil
                    pendingResumeSampleRate = 0
                    needsDeviceReloadOnResume = true
                    queueIndex = index
                    let nextTrack = queue[index].track
                    currentTrack = nextTrack
                    currentSampleRate = nextTrack.sampleRate
                    currentBitDepth = nextTrack.bitDepth
                    playbackProgress = 0.0
                    currentTimeString = "0:00"
                    totalTimeString = formatTime(nextTrack.duration)
                    updateNowPlayingInfo()
                }
            } else {
                loadGeneration &+= 1
                loadTask?.cancel()
                loadTask = nil
                isLoadingTrack = false
                stopSpatialEngineIfNeeded()
                halEngine.stopAndResetForClearQueue()
                isPlaying = false
                isBuffering = false
                gaplessTrackEnqueued = false
                enqueuedGaplessItemId = nil
                nativeGaplessEnqueuedPath = nil
                pendingResumeFrame = nil
                pendingResumeSampleRate = 0
                needsDeviceReloadOnResume = false
                currentTrack = nil
                activeReplayGainDB = nil
                playbackProgress = 0.0
                currentTimeString = "0:00"
                totalTimeString = "0:00"
                currentSampleRate = 0
                currentBitDepth = 0
                queueIndex = max(0, queue.count - 1)
                updateNowPlayingInfo()
            }
        }
    }

    @MainActor
    func clearQueue() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoadingTrack = false
        pendingAutoPlayAfterLoad = false
        loadedEngineTrackPath = nil
        activeCloudStream?.cancel()
        pendingResumeFrame = nil
        pendingResumeSampleRate = 0
        needsDeviceReloadOnResume = false
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        stopSpatialEngineIfNeeded()
        halEngine.stopAndResetForClearQueue()
        activeCloudStream = nil
        isPlaying = false
        isBuffering = false
        bufferProgress = 1.0
        playbackProgress = 0.0
        currentTimeString = "0:00"
        totalTimeString = "0:00"
        currentSampleRate = 0
        currentBitDepth = 0
        currentTrack = nil
        activeReplayGainDB = nil
        queue = []
        unshuffledQueue = []
        isShuffled = false
        queueIndex = 0
        CloudAudioCacheManager.shared.cancelAllPrefetches()
        CloudAudioCacheManager.shared.setPinnedKeys([])
        releaseExternalScopedURLs()
        updateNowPlayingInfo()
    }
    
    func playNext(_ track: TrackViewModel) {
        playNext(tracks: [track])
    }

    @MainActor
    func playNext(tracks: [TrackViewModel]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(track: tracks[0], queue: tracks, startIndex: 0)
        } else {
            let newItems = tracks.map { QueueItem(track: $0) }
            let insertIndex = min(max(0, queueIndex + 1), queue.count)
            queue.insert(contentsOf: newItems, at: insertIndex)
            if isShuffled {
                if queue.indices.contains(queueIndex),
                   let unshuffledActiveIdx = unshuffledQueue.firstIndex(where: { $0.id == queue[queueIndex].id }) {
                    unshuffledQueue.insert(contentsOf: newItems, at: unshuffledActiveIdx + 1)
                } else {
                    unshuffledQueue.append(contentsOf: newItems)
                }
            }
            refreshGaplessScheduling()
        }
    }
    
    func enqueue(_ track: TrackViewModel) {
        enqueue(tracks: [track])
    }

    @MainActor
    func enqueue(tracks: [TrackViewModel]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(track: tracks[0], queue: tracks, startIndex: 0)
        } else {
            let newItems = tracks.map { QueueItem(track: $0) }
            queue.append(contentsOf: newItems)
            if isShuffled {
                unshuffledQueue.append(contentsOf: newItems)
            }
            refreshGaplessScheduling()
        }
    }
    
    func moveInQueue(from source: IndexSet, to destination: Int) {
        // Since we are modifying the queue, we need to adjust `queueIndex` if the current playing song moves.
        guard queue.indices.contains(queueIndex) else { return }
        let currentItemId = queue[queueIndex].id
        queue.move(fromOffsets: source, toOffset: destination)
        if let newIndex = queue.firstIndex(where: { $0.id == currentItemId }) {
            queueIndex = newIndex
        }
        refreshGaplessScheduling()
    }

    @MainActor
    func jumpToQueueIndex(_ index: Int) {
        guard queue.indices.contains(index) else { return }
        startLoadingTrack(queue[index].track, at: index, context: currentContext)
    }

    func togglePlayPause() {
        let ctx = halEngine.context
        if isPlaying {
            if isAppleAtmosActive {
                atmosEngine.pause()
            } else if isSpatialActive {
                spatialEngine.pause()
            } else {
                AEC_SetIsPlaying(ctx, false)
            }
            isPlaying = false
        } else {
            if let track = currentTrack {
                if isLoadingTrack {
                    // Track is still loading/buffering — do NOT resume the stale previous engine buffer.
                    // Ensure the newly selected track starts automatically once ready.
                    pendingAutoPlayAfterLoad = true
                    updateNowPlayingInfo()
                    return
                }
                if needsDeviceReloadOnResume {
                    let frame = pendingResumeFrame
                    let sourceSR = pendingResumeSampleRate
                    needsDeviceReloadOnResume = false
                    pendingResumeFrame = nil
                    pendingResumeSampleRate = 0
                    loadGeneration &+= 1
                    loadTask?.cancel()
                    loadTask = Task {
                        await loadAndPlay(track: track, resumeAtFrame: frame, sourceSampleRate: sourceSR)
                    }
                } else if loadedEngineTrackPath != track.filePath {
                    // Active engine no longer matches `currentTrack` (e.g., previous load failed or was skipped).
                    loadTask?.cancel()
                    loadTask = Task {
                        await loadAndPlay(track: track, autoPlay: true)
                    }
                } else if isAppleAtmosActive {
                    atmosEngine.play()
                    isPlaying = atmosEngine.isPlaying
                } else if isSpatialActive {
                    if spatialEngine.didReachEOF, let track = currentTrack {
                        resetProgressUI(for: track)
                    }
                    spatialEngine.play()
                    isPlaying = spatialEngine.isPlaying
                } else {
                    isPlaying = halEngine.resumePlayback()
                }
            } else if !queue.isEmpty {
                startLoadingTrack(queue[queueIndex].track, at: queueIndex, context: currentContext)
            }
        }
        updateNowPlayingInfo()
    }
    
    func clearQueueAndStop() {
        clearQueue()
    }

    private func stopAtEndOfQueue() {
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        isLoadingTrack = false
        isPlaying = false
        isBuffering = false
        if isAppleAtmosActive {
            atmosEngine.pause()
            atmosEngine.seek(to: 0)
        } else if isSpatialActive {
            spatialEngine.pause()
            _ = spatialEngine.seek(to: 0)
        } else {
            AEC_SetIsPlaying(halEngine.context, false)
            AEC_SetCurrentFrame(halEngine.context, 0)
            pendingResumeFrame = 0
            pendingResumeSampleRate = 0
            needsDeviceReloadOnResume = true
        }
        playbackProgress = 0.0
        currentTimeString = "0:00"
        updateNowPlayingInfo()
    }

    func skipNext() {
        guard !queue.isEmpty else { return }
        let activeTrack = currentTrack ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].track : nil)
        let nextIndex = queueIndex + 1
        if Self.isSpatialTestTrack(activeTrack) && nextIndex >= queue.count {
            stopAtEndOfQueue()
        } else if nextIndex < queue.count {
            startLoadingTrack(queue[nextIndex].track, at: nextIndex, context: currentContext)
        } else if repeatMode == .all {
            startLoadingTrack(queue[0].track, at: 0, context: currentContext)
        } else {
            let generationBefore = loadGeneration
            onQueueEnded?()
            if loadGeneration == generationBefore {
                stopAtEndOfQueue()
            }
        }
    }

    func skipPrevious() {
        guard !queue.isEmpty else { return }
        let elapsed = Double(activeCurrentFrameValue) / Double(max(1, activeSampleRateValue))
        if elapsed > 3.0 {
            restartCurrentTrack()
        } else if queueIndex == 0 {
            if repeatMode == .all {
                let lastIndex = queue.count - 1
                startLoadingTrack(queue[lastIndex].track, at: lastIndex, context: currentContext)
            } else {
                restartCurrentTrack()
            }
        } else {
            let prevIndex = min(queueIndex - 1, queue.count - 1)
            startLoadingTrack(queue[prevIndex].track, at: prevIndex, context: currentContext)
        }
    }

    private func restartCurrentTrack() {
        if !isSpatialActive && !isAppleAtmosActive {
            if isPlaying, !isScrubbing, let track = currentTrack ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].track : nil) {
                AEC_SetCurrentFrame(halEngine.context, 0)
                resetProgressUI(for: track)
                startLoadingTrack(track, at: queue.indices.contains(queueIndex) ? queueIndex : 0, context: currentContext)
                return
            }
            seek(to: 0)
            return
        }

        seek(to: 0)
        if isSpatialActive && isPlaying && !spatialEngine.isPlaying,
           let track = currentTrack ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].track : nil) {
            startLoadingTrack(track, at: queue.indices.contains(queueIndex) ? queueIndex : 0, context: currentContext)
        } else if isAppleAtmosActive && isPlaying {
            atmosEngine.play()
            isPlaying = atmosEngine.isPlaying
        }
    }

    func seek(to fraction: Double) {
        let clamped = max(0.0, min(1.0, fraction))
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        if isAppleAtmosActive {
            let dur = atmosEngine.durationSeconds > 0 ? atmosEngine.durationSeconds : (currentTrack?.duration ?? 0.0)
            let targetSec = clamped * dur
            atmosEngine.seek(to: targetSec)
            if !isScrubbing {
                playbackProgress = clamped
                currentTimeString = formatTime(targetSec)
            }
        } else if isSpatialActive {
            let total = spatialEngine.totalFramesValue
            let target = Int64(clamped * Double(total))
            let ok = spatialEngine.seek(to: target)
            if ok && !isScrubbing {
                let sr = max(1, activeSampleRateValue)
                playbackProgress = clamped
                currentTimeString = formatTime(Double(target) / Double(sr))
            }
        } else {
            let total  = halEngine.totalFramesValue
            let target = UInt64(clamped * Double(total))
            if needsDeviceReloadOnResume {
                pendingResumeFrame = target
                let sr = max(1, activeSampleRateValue)
                playbackProgress = clamped
                currentTimeString = formatTime(Double(target) / Double(sr))
            }
            if !isScrubbing && nativeGaplessEnqueuedPath != nil {
                invalidateNativeGaplessEnqueue(resumeFrameOverride: target)
                return
            }
            halEngine.seek(to: target)
            AEC_SetCurrentFrame(halEngine.context, target)
        }
    }

    // MARK: - Remote Hooks & Power Management

    @MainActor
    func availableOutputDevices() -> [AudioDevice] {
        CoreAudioController.shared.getAvailableOutputDevices()
    }

    @MainActor
    func setOutputDevice(uid: String) {
        if uid == "system_default" || uid.isEmpty {
            halEngine.resetToSystemDefault()
            return
        }
        guard let dev = availableOutputDevices().first(where: { $0.uid == uid }) else {
            return
        }
        halEngine.setOutputDevice(to: dev.id, isManualOverride: true)
    }

    @MainActor
    func currentWaveformPeaks(count: Int = 48) -> [Int] {
        guard count > 0 else { return [] }
        if let path = currentTrack?.filePath, cachedWaveformPath != path {
            handleCurrentTrackChangeForWaveform(newPath: path)
        }
        return Self.resampleWaveformPeaks(cachedWaveformNormalizedPeaks, count: count)
    }

    var isRemoteSleepAssertionActive: Bool {
        remoteSleepAssertionID != nil
    }

    @MainActor
    func updateRemoteSleepAssertion(remoteEnabled: Bool, keepAwake: Bool) {
        let shouldHold = remoteEnabled && keepAwake
        if shouldHold {
            guard remoteSleepAssertionID == nil else { return }
            var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "YM Pro Remote Control Active" as CFString,
                &assertionID
            )
            if status == kIOReturnSuccess && assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
                remoteSleepAssertionID = assertionID
            } else {
                NSLog("[ytsplayer] Failed to create IOKit sleep assertion (status: \(status))")
            }
        } else {
            releaseRemoteSleepAssertion()
        }
    }

    @MainActor
    private func releaseRemoteSleepAssertion() {
        if let assertionID = remoteSleepAssertionID {
            IOPMAssertionRelease(assertionID)
            remoteSleepAssertionID = nil
        }
    }

    private func handleCurrentTrackChangeForWaveform(newPath: String?) {
        guard newPath != cachedWaveformPath else { return }
        waveformTask?.cancel()
        waveformTask = nil

        guard let path = newPath, !path.isEmpty else {
            cachedWaveformPath = newPath
            pendingWaveformPath = nil
            cachedWaveformNormalizedPeaks = []
            return
        }

        if let cached = waveformPeakCache[path] {
            cachedWaveformPath = path
            pendingWaveformPath = nil
            cachedWaveformNormalizedPeaks = cached
            return
        }

        let readablePath: String
        if CloudMediaURI.isCloudURI(path) || (currentTrack?.filePath == path && currentTrack?.isCloudTrack == true) {
            guard let track = currentTrack,
                  track.filePath == path,
                  let cachedURL = cachedCloudAudioURL(for: track) else {
                pendingWaveformPath = path
                cachedWaveformPath = nil
                cachedWaveformNormalizedPeaks = []
                return
            }
            readablePath = cachedURL.path
        } else {
            readablePath = path
        }

        cachedWaveformPath = path
        pendingWaveformPath = nil
        cachedWaveformNormalizedPeaks = []
        waveformTask = Task.detached(priority: .utility) { [weak self] in
            let peaks = Self.extractNormalizedWaveformPeaks(for: readablePath)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.cachedWaveformPath == path else { return }
                if !peaks.isEmpty {
                    self.storeWaveformPeaks(peaks, for: path)
                }
                self.cachedWaveformNormalizedPeaks = peaks
                self.waveformTask = nil
            }
        }
    }

    private func storeWaveformPeaks(_ peaks: [Float], for path: String) {
        if waveformPeakCache[path] == nil {
            waveformCacheOrder.append(path)
            if waveformCacheOrder.count > 24 {
                let evicted = waveformCacheOrder.removeFirst()
                waveformPeakCache.removeValue(forKey: evicted)
            }
        }
        waveformPeakCache[path] = peaks
    }

    nonisolated private static func extractNormalizedWaveformPeaks(for filePath: String) -> [Float] {
        guard !filePath.isEmpty, !CloudMediaURI.isCloudURI(filePath) else { return [] }
        let fileURL = URL(fileURLWithPath: filePath)

        var scopedURL: URL?
        if !FileManager.default.isReadableFile(atPath: filePath),
           let bookmarks = UserDefaults.standard.dictionary(forKey: "libraryBookmarks") as? [String: Data] {
            for (_, bookmarkData) in bookmarks {
                var isStale = false
                if let url = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    let base = url.path
                    let prefix = base.hasSuffix("/") ? base : base + "/"
                    if (filePath == base || filePath.hasPrefix(prefix)), url.startAccessingSecurityScopedResource() {
                        scopedURL = url
                        break
                    }
                }
            }
            if scopedURL == nil, fileURL.startAccessingSecurityScopedResource() {
                scopedURL = fileURL
            }
        }
        defer {
            scopedURL?.stopAccessingSecurityScopedResource()
        }

        guard FileManager.default.fileExists(atPath: filePath),
              let file = try? AVAudioFile(forReading: fileURL) else {
            return []
        }

        let format = file.processingFormat
        let totalFrames = Int(file.length)
        guard totalFrames > 0 else { return [] }

        let targetPeakCount = min(100, totalFrames)
        let strideFrames = max(1, totalFrames / targetPeakCount)
        let framesToReadPerPeak = AVAudioFrameCount(min(strideFrames, 1024))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToReadPerPeak) else {
            return []
        }

        var rawPeaks: [Float] = []
        rawPeaks.reserveCapacity(targetPeakCount)

        for i in 0..<targetPeakCount {
            if Task.isCancelled { return [] }
            do {
                file.framePosition = AVAudioFramePosition(i * strideFrames)
                buffer.frameLength = 0
                try file.read(into: buffer, frameCount: framesToReadPerPeak)
                guard let channelData = buffer.floatChannelData else {
                    rawPeaks.append(0)
                    continue
                }
                let length = Int(buffer.frameLength)
                guard length > 0 else {
                    rawPeaks.append(0)
                    continue
                }
                var sumSquare: Float = 0.0
                let samples = channelData[0]
                for j in 0..<length {
                    let sample = samples[j]
                    sumSquare += sample * sample
                }
                let rms = sqrt(sumSquare / Float(length))
                let shaped = rms.isFinite ? pow(max(0, rms), 0.45) : 0
                rawPeaks.append(shaped.isFinite ? shaped : 0)
            } catch {
                rawPeaks.append(0)
            }
        }

        guard !Task.isCancelled, !rawPeaks.isEmpty else { return [] }
        let maxPeak = rawPeaks.max() ?? 0
        guard maxPeak > 0, maxPeak.isFinite else {
            return Array(repeating: 0.0, count: rawPeaks.count)
        }
        return rawPeaks.map { max(0.0, min(1.0, $0 / maxPeak)) }
    }

    private static func resampleWaveformPeaks(_ normalized: [Float], count: Int) -> [Int] {
        guard count > 0 else { return [] }
        guard !normalized.isEmpty else {
            return Array(repeating: 24, count: count)
        }

        let toBar: (Double) -> Int = { value in
            guard value.isFinite else { return 12 }
            let clamped = min(1.0, max(0.0, value))
            let scaled = Int((12.0 + clamped * 88.0).rounded())
            return min(100, max(12, scaled))
        }

        if normalized.count == 1 {
            return Array(repeating: toBar(Double(normalized[0])), count: count)
        }

        var result: [Int] = []
        result.reserveCapacity(count)

        if normalized.count >= count {
            let total = normalized.count
            for i in 0..<count {
                let start = (i * total) / count
                let end = max(start + 1, min(total, ((i + 1) * total) / count))
                var bucketPeak: Float = 0
                for j in start..<end {
                    let val = normalized[j]
                    if val.isFinite && val > bucketPeak {
                        bucketPeak = val
                    }
                }
                result.append(toBar(Double(bucketPeak)))
            }
        } else {
            let maxIndex = normalized.count - 1
            let denom = Double(max(1, count - 1))
            for i in 0..<count {
                let pos = Double(i) * Double(maxIndex) / denom
                let lo = Int(pos)
                let hi = min(lo + 1, maxIndex)
                let frac = pos - Double(lo)
                let loVal = normalized[lo].isFinite ? Double(normalized[lo]) : 0.0
                let hiVal = normalized[hi].isFinite ? Double(normalized[hi]) : 0.0
                result.append(toBar(loVal * (1.0 - frac) + hiVal * frac))
            }
        }

        return result
    }

    // MARK: - Private

    private func loadAndPlay(
        track: TrackViewModel,
        resumeAtFrame: UInt64? = nil,
        sourceSampleRate: UInt32 = 0,
        autoPlay: Bool = true
    ) async {
        guard !Task.isCancelled else { return }
        loadGeneration &+= 1
        let myGeneration = loadGeneration
        isLoadingTrack       = true
        defer {
            if myGeneration == loadGeneration {
                isLoadingTrack = false
            }
        }
        errorMessage         = nil
        isBuffering          = true
        bufferProgress       = track.isCloudTrack ? 0.0 : 1.0
        isPlaying            = false
        pendingAutoPlayAfterLoad = autoPlay
        loadedEngineTrackPath = nil
        // Immediately silence any previously loaded engine BEFORE awaiting cloud resolution/download
        // so pressing Play mid-load never resumes the previous track.
        activeCloudStream?.cancel()
        halEngine.stopPlayback()
        if isAppleAtmosActive || atmosEngine.isPlaying {
            atmosEngine.pause()
        }
        if isSpatialActive || spatialEngine.isPlaying {
            spatialEngine.pause()
        }
        currentTrack         = track
        currentSampleRate    = track.sampleRate
        currentBitDepth      = track.bitDepth
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        if (resumeAtFrame ?? 0) == 0 {
            resetProgressUI(for: track)
        }

        let effectivePath = track.filePath
        let isCloud = track.isCloudTrack
        var securityScopedURL: URL? = nil
        defer {
            securityScopedURL?.stopAccessingSecurityScopedResource()
        }

        let effectivePlayablePath: String
        var resolvedCloudSource: CloudSourceRecord? = nil
        var activeProgressiveStream: CloudProgressiveStream? = nil

        if isCloud {
            let dbPool = self.db
            let cloudResolution = await Task.detached(priority: .userInitiated) {
                Self.resolveCloudSourceAndFileId(for: track, db: dbPool)
            }.value

            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    isBuffering = false
                    isPlaying = false
                }
                return
            }

            guard let resolvedCloud = cloudResolution else {
                isBuffering = false
                isPlaying = false
                bufferProgress = 0.0
                errorMessage = "Cloud source or track identifier could not be found. Re-sync the cloud folder in Settings."
                updateNowPlayingInfo()
                return
            }

            resolvedCloudSource = resolvedCloud.source
            let cacheKey = Self.cloudCacheKey(sourceId: resolvedCloud.source.id, fileId: resolvedCloud.fileId)
            updatePinnedCloudCacheKeys(activeTrack: track, activeKeyOverride: cacheKey)

            let fileExtension = (effectivePath as NSString).pathExtension.lowercased()
            let urlResolver = Self.makeCloudDownloadURLResolver(
                source: resolvedCloud.source,
                fileId: resolvedCloud.fileId
            )

            // 1. Already cached locally? Play instantaneously at full bit-perfect quality.
            if let alreadyCachedURL = CloudAudioCacheManager.shared.cachedFileURLIfPresent(
                cacheKey: cacheKey,
                expectedSize: resolvedCloud.expectedSize,
                fileExtension: fileExtension
            ) {
                bufferProgress = 1.0
                effectivePlayablePath = alreadyCachedURL.path
                if pendingWaveformPath == effectivePath && cachedWaveformNormalizedPeaks.isEmpty && waveformTask == nil {
                    cachedWaveformPath = nil
                    handleCurrentTrackChangeForWaveform(newPath: effectivePath)
                }
            } else if track.channels <= 2 && Self.supportsProgressiveStreaming(extension: fileExtension) {
                // 2. Stereo cloud track not cached yet: start instant progressive HTTP Range streaming!
                let stream = CloudAudioCacheManager.shared.makeProgressiveStream(
                    cacheKey: cacheKey,
                    expectedSize: resolvedCloud.expectedSize,
                    fileExtension: fileExtension,
                    urlResolver: urlResolver,
                    onBufferProgress: { [weak self] fraction, rebuffering in
                        Task { @MainActor [weak self] in
                            guard let self, self.loadGeneration == myGeneration else { return }
                            self.bufferProgress = fraction
                            self.isBuffering = rebuffering
                        }
                    },
                    onCompleted: { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.loadGeneration == myGeneration else { return }
                            self.bufferProgress = 1.0
                            self.isBuffering = false
                            if self.pendingWaveformPath == effectivePath && self.cachedWaveformNormalizedPeaks.isEmpty && self.waveformTask == nil {
                                self.cachedWaveformPath = nil
                                self.handleCurrentTrackChangeForWaveform(newPath: effectivePath)
                            }
                            if self.isPlaying {
                                self.prefetchNextCloudTrackIfNeeded(fallbackSource: resolvedCloud.source)
                            }
                        }
                    }
                )
                self.activeCloudStream = stream

                do {
                    try await stream.open()
                } catch is CancellationError {
                    if myGeneration == loadGeneration {
                        self.activeCloudStream = nil
                        isBuffering = false
                        isPlaying = false
                    }
                    return
                } catch {
                    if Task.isCancelled || myGeneration != loadGeneration || (error as? URLError)?.code == .cancelled {
                        if myGeneration == loadGeneration {
                            self.activeCloudStream = nil
                            isBuffering = false
                            isPlaying = false
                        }
                        return
                    }
                    self.activeCloudStream = nil
                    isBuffering = false
                    isPlaying = false
                    bufferProgress = 0.0
                    errorMessage = Self.userFacingCloudPlaybackError(error)
                    updateNowPlayingInfo()
                    return
                }

                if Task.isCancelled || myGeneration != loadGeneration {
                    stream.cancel()
                    if myGeneration == loadGeneration {
                        self.activeCloudStream = nil
                        isBuffering = false
                        isPlaying = false
                    }
                    return
                }

                activeProgressiveStream = stream
                bufferProgress = stream.currentBufferedFraction
                effectivePlayablePath = effectivePath
            } else {
                // 3. Multichannel/Dolby Atmos or container needing full local file: download with live progress.
                let cachedURL: URL
                do {
                    cachedURL = try await CloudAudioCacheManager.shared.resolveOrDownload(
                        cacheKey: cacheKey,
                        expectedSize: resolvedCloud.expectedSize,
                        fileExtension: fileExtension,
                        urlResolver: urlResolver,
                        onProgress: { [weak self] progress in
                            Task { @MainActor [weak self] in
                                guard let self, self.loadGeneration == myGeneration else { return }
                                self.bufferProgress = progress
                            }
                        }
                    )
                } catch is CancellationError {
                    if myGeneration == loadGeneration {
                        isBuffering = false
                        isPlaying = false
                    }
                    return
                } catch {
                    if Task.isCancelled || myGeneration != loadGeneration || (error as? URLError)?.code == .cancelled {
                        if myGeneration == loadGeneration {
                            isBuffering = false
                            isPlaying = false
                        }
                        return
                    }
                    isBuffering = false
                    isPlaying = false
                    bufferProgress = 0.0
                    errorMessage = Self.userFacingCloudPlaybackError(error)
                    updateNowPlayingInfo()
                    return
                }

                if Task.isCancelled || myGeneration != loadGeneration {
                    if myGeneration == loadGeneration {
                        isBuffering = false
                        isPlaying = false
                    }
                    return
                }

                bufferProgress = 1.0
                effectivePlayablePath = cachedURL.path
                if pendingWaveformPath == effectivePath && cachedWaveformNormalizedPeaks.isEmpty && waveformTask == nil {
                    cachedWaveformPath = nil
                    handleCurrentTrackChangeForWaveform(newPath: effectivePath)
                }
            }
        } else {
            activeCloudStream = nil
            bufferProgress = 1.0
            updatePinnedCloudCacheKeys(activeTrack: track)

            // CRITICAL: Perform synchronous file I/O and bookmark resolution on a background thread
            // to prevent locking up the main thread (beachballing) on slow network/cloud drives.
            let resolutionResult = await Task.detached { () -> (Bool, URL?) in
                let fm = FileManager.default
                if !fm.fileExists(atPath: effectivePath) {
                    return (false, nil)
                }
                
                var resolvedURL: URL? = nil
                if let bookmarks = UserDefaults.standard.dictionary(forKey: "libraryBookmarks") as? [String: Data] {
                    for (_, bookmarkData) in bookmarks {
                        var isStale = false
                        if let url = try? URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
                            if effectivePath.hasPrefix(url.path) {
                                if url.startAccessingSecurityScopedResource() {
                                    resolvedURL = url
                                    NSLog("[ytsplayer] Security scope granted via library bookmark: \(url.path)")
                                    break
                                }
                            }
                        }
                    }
                }
                
                // Fallback: If not found in bookmarks, try accessing it directly
                if resolvedURL == nil {
                    let fileURL = URL(fileURLWithPath: effectivePath)
                    if fileURL.startAccessingSecurityScopedResource() {
                        resolvedURL = fileURL
                        NSLog("[ytsplayer] Security scope granted directly on file URL")
                    }
                }
                return (true, resolvedURL)
            }.value
            
            if !resolutionResult.0 {
                isBuffering = false
                isPlaying = false
                errorMessage = "File not found or drive disconnected."
                return
            }
            
            securityScopedURL = resolutionResult.1
            
            if securityScopedURL == nil {
                let alreadyAccessible = isCoveredByRetainedExternalScope(effectivePath)
                    || FileManager.default.isReadableFile(atPath: effectivePath)
                if !alreadyAccessible {
                    NSLog("[ytsplayer] WARNING: File is outside all library folders. Requesting user access via open panel.")
                    let granted = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                        // NSOpenPanel must run on the main thread
                        DispatchQueue.main.async {
                            let panel = NSOpenPanel()
                            panel.message = "YM Pro needs permission to access this file's folder.\nPlease click \"Grant Access\" to allow playback."
                            panel.prompt = "Grant Access"
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = false
                            panel.directoryURL = URL(fileURLWithPath: effectivePath).deletingLastPathComponent()
                            panel.begin { response in
                                if response == .OK, let url = panel.url {
                                    continuation.resume(returning: url)
                                } else {
                                    continuation.resume(returning: nil)
                                }
                            }
                        }
                    }
                    
                    if let grantedURL = granted {
                        if let data = try? grantedURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                            var bookmarks = (UserDefaults.standard.dictionary(forKey: "libraryBookmarks") as? [String: Data]) ?? [:]
                            bookmarks[grantedURL.path] = data
                            UserDefaults.standard.set(bookmarks, forKey: "libraryBookmarks")
                        }
                        if grantedURL.startAccessingSecurityScopedResource() {
                            securityScopedURL = grantedURL
                            NSLog("[ytsplayer] Security scope granted after user approval: \(grantedURL.path)")
                            if cachedWaveformPath == effectivePath && cachedWaveformNormalizedPeaks.isEmpty && waveformTask == nil {
                                cachedWaveformPath = nil
                                handleCurrentTrackChangeForWaveform(newPath: effectivePath)
                            }
                        }
                    } else {
                        NSLog("[ytsplayer] User denied access — cannot play: \(effectivePath)")
                        if myGeneration == loadGeneration {
                            isBuffering = false
                            isPlaying = false
                            errorMessage = "Access denied. Please grant permission to the folder containing this file."
                        }
                        return
                    }
                }
            }

            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration { isBuffering = false }
                return
            }

            effectivePlayablePath = effectivePath
        }

        // Enrich unscanned / fallback metadata (Finder or Hierarchy unscanned files)
        let enrichedTrack: TrackViewModel
        if activeProgressiveStream != nil {
            enrichedTrack = track
        } else {
            enrichedTrack = await enrichTrackMetadataIfNeeded(track, filePath: effectivePlayablePath)
        }
        if Task.isCancelled || myGeneration != loadGeneration {
            activeProgressiveStream?.cancel()
            if myGeneration == loadGeneration { isBuffering = false }
            return
        }
        self.currentTrack = enrichedTrack
        if enrichedTrack.sampleRate > 0 { self.currentSampleRate = enrichedTrack.sampleRate }
        if enrichedTrack.bitDepth > 0 { self.currentBitDepth = enrichedTrack.bitDepth }
        if self.queue.indices.contains(self.queueIndex),
           self.queue[self.queueIndex].track.filePath == enrichedTrack.filePath {
            let existingId = self.queue[self.queueIndex].id
            let updatedItem = QueueItem(id: existingId, track: enrichedTrack)
            self.queue[self.queueIndex] = updatedItem
            if let unshuffledIdx = self.unshuffledQueue.firstIndex(where: { $0.id == existingId }) {
                self.unshuffledQueue[unshuffledIdx] = updatedItem
            }
        }
        
        // Route multichannel tracks (> 2 ch) to SpatialAudioEngine; keep stereo HAL path verbatim
        if enrichedTrack.channels > 2 {
            await halEngine.releaseForExternalEngine()
            self.isHogMode = halEngine.isHogMode
            self.activeReplayGainDB = nil
            AEC_SetTrackReplayGain(halEngine.context, 1.0)
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    stopSpatialEngineIfNeeded()
                    isBuffering = false
                    isPlaying = false
                }
                return
            }

            let spatialTargetSR = enrichedTrack.sampleRate > 0 ? Double(enrichedTrack.sampleRate) : 48_000.0
            _ = await halEngine.setHardwareSampleRate(spatialTargetSR)
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    stopSpatialEngineIfNeeded()
                    isBuffering = false
                    isPlaying = false
                }
                return
            }

            // Optional opt-in system spatial AVPlayer route for Atmos JOC tracks
            if useAppleAtmosDecoder && enrichedTrack.isAtmosJOC {
                spatialEngine.stop()
                self.isSpatialActive = false
                if atmosEngine.loadTrack(filePath: effectivePlayablePath, deviceUID: halEngine.currentDeviceUID) {
                    isBuffering = false
                    self.isAppleAtmosActive = true
                    self.loadedEngineTrackPath = enrichedTrack.filePath
                    self.activeAudioPlaybackMode = .spatialBinaural
                    atmosEngine.setVolume(Float(volume))
                    atmosEngine.setMuted(volume <= 0.0001)
                    if let resumeFrame = resumeAtFrame, resumeFrame > 0 {
                        let sr = Double(max(1, sourceSampleRate > 0 ? Int(sourceSampleRate) : enrichedTrack.sampleRate))
                        atmosEngine.seek(to: Double(resumeFrame) / sr)
                    }
                    if pendingAutoPlayAfterLoad {
                        atmosEngine.play()
                        self.isPlaying = atmosEngine.isPlaying
                        if isCloud {
                            prefetchNextCloudTrackIfNeeded(fallbackSource: resolvedCloudSource)
                        }
                    } else {
                        self.isPlaying = false
                    }
                    if enrichedTrack.id > 0 {
                        onTrackPlayed?(enrichedTrack.id)
                    }
                    updateNowPlayingInfo()
                    return
                } else {
                    atmosEngine.stop()
                    self.isAppleAtmosActive = false
                    NSLog("[ytsplayer] System Spatial AVPlayer fallback to SpatialAudioEngine: \(atmosEngine.lastError ?? "unknown")")
                }
            } else {
                let wasUsingAVPlayer = isAppleAtmosActive || atmosEngine.isLoaded || atmosEngine.isPlaying
                atmosEngine.stop()
                self.isAppleAtmosActive = false
                if wasUsingAVPlayer {
                    // Let AVPlayer's underlying AudioQueue/FigFilePlayer detach from the device
                    // before SpatialOutputAU opens it.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        if myGeneration == loadGeneration {
                            isBuffering = false
                            isPlaying = false
                        }
                        return
                    }
                }
            }

            spatialEngine.hdmiDiscreteSurroundEnabled = hdmiDiscreteSurroundEnabled
            let resolvedDeviceID = halEngine.currentDeviceID != AudioObjectID(kAudioObjectUnknown)
                ? halEngine.currentDeviceID
                : (CoreAudioController.shared.getDefaultOutputDevice() ?? AudioObjectID(kAudioObjectUnknown))
            let ok = spatialEngine.loadTrack(
                filePath: effectivePlayablePath,
                deviceID: resolvedDeviceID,
                expectedSampleRate: spatialTargetSR
            )
            isBuffering = false
            self.isHogMode = halEngine.isHogMode

            if ok {
                self.isSpatialActive = true
                self.loadedEngineTrackPath = enrichedTrack.filePath
                self.activeAudioPlaybackMode = spatialEngine.activePlaybackMode
                if spatialEngine.currentSampleRate > 0 { self.currentSampleRate = spatialEngine.currentSampleRate }
                if spatialEngine.currentBitDepth > 0 { self.currentBitDepth = spatialEngine.currentBitDepth }

                spatialEngine.setVolume(Float(volume))
                spatialEngine.setMuted(volume <= 0.0001)

                if let resumeFrame = resumeAtFrame, resumeFrame > 0 {
                    var targetFrame = resumeFrame
                    let actualSR = spatialEngine.currentSampleRate
                    if sourceSampleRate > 0 && actualSR > 0 && sourceSampleRate != UInt32(actualSR) {
                        targetFrame = UInt64((Double(resumeFrame) / Double(sourceSampleRate)) * Double(actualSR))
                    }
                    let total = UInt64(max(0, spatialEngine.totalFramesValue))
                    let clampedFrame = total > 0 ? min(targetFrame, total - 1) : targetFrame
                    if clampedFrame > 0 {
                        _ = spatialEngine.seek(to: Int64(clampedFrame))
                    }
                }

                if pendingAutoPlayAfterLoad {
                    spatialEngine.play()
                    self.isPlaying = spatialEngine.isPlaying
                    if isCloud {
                        prefetchNextCloudTrackIfNeeded(fallbackSource: resolvedCloudSource)
                    }
                } else {
                    self.isPlaying = false
                }
                if enrichedTrack.id > 0 {
                    onTrackPlayed?(enrichedTrack.id)
                }
            } else {
                spatialEngine.stop()
                self.isSpatialActive = false
                self.activeAudioPlaybackMode = .stereoBitPerfect
                self.isPlaying = false
                self.isHogMode = halEngine.isHogMode
                errorMessage = spatialEngine.lastLoadError ?? "Failed to start multichannel spatial playback."
            }
            updateNowPlayingInfo()
            return
        }

        // Stereo track (<= 2 ch): tear down spatial engine and run bit-perfect HAL path verbatim
        let wasUsingAVPlayer = isAppleAtmosActive || atmosEngine.isLoaded || atmosEngine.isPlaying
        let wasUsingSpatial = isSpatialActive || spatialEngine.isLoaded || spatialEngine.isPlaying
        stopSpatialEngineIfNeeded()
        if wasUsingAVPlayer || wasUsingSpatial {
            // Give AVPlayer's AudioQueueObject / SpatialOutputAU a brief non-blocking settle
            // window to release its CoreAudio HAL IO context before changing SR or acquiring Hog Mode.
            let settleNs: UInt64 = wasUsingAVPlayer ? 200_000_000 : 50_000_000
            try? await Task.sleep(nanoseconds: settleNs)
            if Task.isCancelled || myGeneration != loadGeneration {
                if myGeneration == loadGeneration {
                    isBuffering = false
                    isPlaying = false
                }
                return
            }
        }

        // Apply ReplayGain based on settings (skip file probe for uncached progressive streams)
        let rgMode = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off"
        var gainScalar: Float = 1.0
        var appliedReplayGainDB: Double? = nil
        if rgMode != "off" && activeProgressiveStream == nil {
            // Extract metadata on a background thread so disk I/O doesn't hang UI
            let metaResult = await Task.detached { () -> (Bool, Double, Double) in
                var meta = ExtractedTrackMetadata()
                let success = ExtractFLACMetadata((effectivePlayablePath as NSString).utf8String, &meta)
                defer { ExtractedMetadata_FreeArtwork(&meta) }
                return (success, meta.replayGainTrack, meta.replayGainAlbum)
            }.value
            
            if metaResult.0 {
                let trackGain = metaResult.1
                let albumGain = metaResult.2
                
                var targetGain = 0.0
                if rgMode == "album" && albumGain != 0.0 {
                    targetGain = albumGain
                } else if trackGain != 0.0 {
                    targetGain = trackGain
                }
                
                // Convert dB to linear scalar (10^(dB/20))
                if targetGain != 0.0 {
                    gainScalar = Float(pow(10.0, targetGain / 20.0))
                    appliedReplayGainDB = targetGain
                }
            }
        }
        self.activeReplayGainDB = appliedReplayGainDB
        AEC_SetTrackReplayGain(halEngine.context, gainScalar)
        
        // CoreAudioHALEngine prefers decoder-parsed ctx->sampleRate (> 0) over expectedSampleRate
        let targetSR = Double(enrichedTrack.sampleRate)

        let ok: Bool
        if let stream = activeProgressiveStream {
            let streamExt = (effectivePlayablePath as NSString).pathExtension.lowercased()
            let readContext = Unmanaged.passUnretained(stream).toOpaque()
            ok = await halEngine.loadStreamingTrack(
                fileExtension: streamExt,
                totalLength: stream.totalLength,
                expectedSampleRate: targetSR,
                readContext: readContext,
                readCallback: CloudProgressiveStream.cReadCallback,
                cancelCallback: { [stream] in
                    stream.cancel()
                }
            )
        } else {
            ok = await halEngine.loadTrack(filePath: effectivePlayablePath, expectedSampleRate: targetSR)
        }
        if Task.isCancelled || myGeneration != loadGeneration {
            activeProgressiveStream?.cancel()
            if myGeneration == loadGeneration {
                halEngine.stopPlayback()
                isBuffering = false
                isPlaying = false
            }
            return
        }
        isBuffering = false
        self.isHogMode = halEngine.isHogMode
        self.syncVolumeModeState()

        if ok {
            self.loadedEngineTrackPath = enrichedTrack.filePath
            let actualSR = Int(halEngine.context.pointee.sampleRate)
            let actualBD = Int(halEngine.context.pointee.bitDepth)
            if actualSR > 0 { self.currentSampleRate = actualSR }
            if actualBD > 0 { self.currentBitDepth = actualBD }

            if let resumeFrame = resumeAtFrame, resumeFrame > 0 {
                var targetFrame = resumeFrame
                if sourceSampleRate > 0 && actualSR > 0 && sourceSampleRate != UInt32(actualSR) {
                    targetFrame = UInt64((Double(resumeFrame) / Double(sourceSampleRate)) * Double(actualSR))
                }
                let total = halEngine.totalFramesValue
                let clampedFrame = total > 0 ? min(targetFrame, total - 1) : targetFrame
                if clampedFrame > 0 {
                    halEngine.seek(to: clampedFrame)
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    if Task.isCancelled || myGeneration != loadGeneration {
                        activeProgressiveStream?.cancel()
                        if myGeneration == loadGeneration {
                            halEngine.stopPlayback()
                            isPlaying = false
                        }
                        return
                    }
                    AEC_SetCurrentFrame(halEngine.context, clampedFrame)
                }
            }

            if pendingAutoPlayAfterLoad {
                if activeProgressiveStream == nil {
                    // Local / fully cached file: start IOProc immediately.
                    AEC_SetIsPlaying(halEngine.context, true)
                    isPlaying = true
                } else {
                    // Progressive stream: let the decoder worker flip ctx->isPlaying = true
                    // once the ~0.5s prebuffer fills so playback starts glitch-free.
                    isPlaying = true
                }
                if isCloud && (activeProgressiveStream == nil || activeProgressiveStream?.isFullyDownloaded == true) {
                    prefetchNextCloudTrackIfNeeded(fallbackSource: resolvedCloudSource)
                }
            } else {
                AEC_SetIsPlaying(halEngine.context, false)
                isPlaying = false
            }
            // Ephemeral tracks (id <= 0) must never trigger DB writes such as incrementPlayCount
            if pendingAutoPlayAfterLoad && enrichedTrack.id > 0 {
                onTrackPlayed?(enrichedTrack.id)
            }
        } else {
            activeProgressiveStream?.cancel()
            if activeCloudStream === activeProgressiveStream {
                activeCloudStream = nil
            }
            loadedEngineTrackPath = nil
            isPlaying = false
            NSLog("[ytsplayer] PlaybackViewModel: loadTrack returned false! Setting errorMessage for UI.")
            errorMessage = halEngine.lastLoadError ?? "Audio format not supported or hardware rejected sample rate. Enable Downsampling in Settings."
        }
        updateNowPlayingInfo()
    }

    static func supportsProgressiveStreaming(extension ext: String) -> Bool {
        switch ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "flac", "m4a", "mp4", "alac", "m4b", "mp3", "wav", "wave", "aac", "aif", "aiff", "caf":
            return true
        default:
            return false
        }
    }

    private func enrichTrackMetadataIfNeeded(_ track: TrackViewModel, filePath: String) async -> TrackViewModel {
        let ext = (filePath as NSString).pathExtension.lowercased()
        let isDolbyOrMP4 = ["mp4", "ac3", "eac3", "ec3"].contains(ext)
        let needsSpatialProbe = (isDolbyOrMP4 && (track.channels == 0 || track.codecName == nil))
            || (ext == "m4a" && track.channels == 0)
            || (track.channels > 2 && (track.codecName == nil || track.channelLayout == nil))
        let isFallback = track.sampleRate == 0
            || track.bitDepth == 0
            || track.duration <= 0
            || track.artistName == "External File"
            || track.artistName == "Unknown Artist"
            || track.albumTitle == "Finder"
            || track.albumTitle == "Unknown Album"
            || needsSpatialProbe
        guard isFallback else { return track }

        if track.id > 0, !needsSpatialProbe, let db = self.db {
            if let dbTrack = try? db.fetchTrack(byPath: track.filePath) {
                return dbTrack
            }
            if let dbTrack = try? db.fetchTrack(byId: track.id) {
                return dbTrack
            }
        }

        let extracted = await Task.detached(priority: .userInitiated) { () -> TrackViewModel in
            let url = URL(fileURLWithPath: filePath)
            var title = ""
            var artist = ""
            var album = ""
            var duration = track.duration
            var sampleRate = track.sampleRate
            var bitDepth = track.bitDepth
            var channels = track.channels
            var bitrate = track.bitrate
            var codecName = track.codecName
            var channelLayout = track.channelLayout
            var isAtmosJOC = track.isAtmosJOC
            var trackNumber = track.trackNumber
            var discNumber = track.discNumber
            var genre = track.genre
            var composer = track.composer
            var comment = track.comment
            var publisher = track.publisher
            var isrc = track.isrc
            var bpm = track.bpm
            var lyrics = track.lyrics
            var artworkPath = track.albumArtworkPath

            var meta = ExtractedTrackMetadata()
            if ExtractFLACMetadata((filePath as NSString).utf8String, &meta) {
                defer { ExtractedMetadata_FreeArtwork(&meta) }
                let readCString: (UnsafePointer<CChar>, Int) -> String = { ptr, _ in
                    String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                title = withUnsafePointer(to: meta.title) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 512) { readCString($0, 512) }
                }
                artist = withUnsafePointer(to: meta.artist) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 512) { readCString($0, 512) }
                }
                album = withUnsafePointer(to: meta.album) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 512) { readCString($0, 512) }
                }
                if meta.duration > 0 { duration = meta.duration }
                if meta.sampleRate > 0 { sampleRate = Int(meta.sampleRate) }
                if meta.bitDepth > 0 { bitDepth = Int(meta.bitDepth) }
                if meta.channels > 0 { channels = Int(meta.channels) }
                if meta.trackNumber > 0 { trackNumber = Int(meta.trackNumber) }
                if meta.discNumber > 0 { discNumber = Int(meta.discNumber) }

                let g = withUnsafePointer(to: meta.genre) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { readCString($0, 256) }
                }
                if !g.isEmpty { genre = g }
                let comp = withUnsafePointer(to: meta.composer) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { readCString($0, 256) }
                }
                if !comp.isEmpty { composer = comp }
                let comm = withUnsafePointer(to: meta.comment) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 1024) { readCString($0, 1024) }
                }
                if !comm.isEmpty { comment = comm }
                let pub = withUnsafePointer(to: meta.publisher) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { readCString($0, 256) }
                }
                if !pub.isEmpty { publisher = pub }
                let isrcStr = withUnsafePointer(to: meta.isrc) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 64) { readCString($0, 64) }
                }
                if !isrcStr.isEmpty { isrc = isrcStr }
                if meta.bpm > 0 { bpm = Int(meta.bpm) }

                if let lyricsPtr = meta.lyricsData {
                    let l = String(cString: lyricsPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !l.isEmpty { lyrics = l }
                }
                if artworkPath == nil, let cacheDir = ImageDownsampler.artworkCacheDirectory(),
                   let dataPtr = meta.artworkData, meta.artworkSize > 0 {
                    let data = Data(bytes: dataPtr, count: meta.artworkSize)
                    artworkPath = ImageDownsampler.downsampleAndCache(artworkData: data, cacheDirectory: cacheDir)
                }
            }

            // Probe Dolby/MP4/multichannel files using MultichannelMediaProber
            if needsSpatialProbe || isDolbyOrMP4 || channels == 0 || channels > 2 || ext == "m4a" {
                let probed = await MultichannelMediaProber.probe(url)
                if probed.channelCount > 0 && (channels == 0 || needsSpatialProbe || probed.channelCount > 2) {
                    channels = probed.channelCount
                }
                if let probedCodec = probed.codecName, !probedCodec.isEmpty {
                    codecName = probedCodec
                }
                if let probedLayout = probed.channelLayoutLabel, !probedLayout.isEmpty {
                    channelLayout = probedLayout
                }
                if probed.isAtmosJOC {
                    isAtmosJOC = true
                }
                if probed.sampleRate > 0 && (sampleRate == 0 || probed.channelCount > 2) {
                    sampleRate = probed.sampleRate
                }
                if probed.bitDepth > 0 && (bitDepth == 0 || probed.channelCount > 2) {
                    bitDepth = probed.bitDepth
                }
                if let probedBitrate = probed.bitrate, probedBitrate > 0 && ((bitrate ?? 0) == 0 || probed.channelCount > 2) {
                    bitrate = probedBitrate
                }
                if probed.duration > 0 && duration <= 0 {
                    duration = probed.duration
                }
            }

            // AVAudioFile fallback for audio format properties
            if sampleRate == 0 || channels == 0 || bitDepth == 0 || duration <= 0 {
                if let audioFile = try? AVAudioFile(forReading: url) {
                    let format = audioFile.fileFormat
                    if sampleRate == 0 && format.sampleRate > 0 {
                        sampleRate = Int(format.sampleRate)
                    }
                    if channels == 0 && format.channelCount > 0 {
                        channels = Int(format.channelCount)
                    }
                    if bitDepth == 0 {
                        if let depth = format.settings[AVLinearPCMBitDepthKey] as? Int, depth > 0 {
                            bitDepth = depth
                        } else {
                            bitDepth = 16
                        }
                    }
                    if duration <= 0 && format.sampleRate > 0 && audioFile.length > 0 {
                        duration = Double(audioFile.length) / format.sampleRate
                    }
                }
            }

            // AVURLAsset fallback for tags/artwork/lyrics
            if title.isEmpty || artist.isEmpty || album.isEmpty || artworkPath == nil || duration <= 0 || lyrics == nil {
                let asset = AVURLAsset(url: url)
                if duration <= 0, let assetDuration = try? await asset.load(.duration) {
                    let sec = CMTimeGetSeconds(assetDuration)
                    if sec.isFinite && sec > 0 { duration = sec }
                }
                if let commonItems = try? await asset.load(.commonMetadata) {
                    for item in commonItems {
                        guard let key = item.commonKey else { continue }
                        switch key {
                        case .commonKeyTitle:
                            if title.isEmpty, let v = try? await item.load(.stringValue) {
                                title = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        case .commonKeyArtist:
                            if artist.isEmpty, let v = try? await item.load(.stringValue) {
                                artist = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        case .commonKeyAlbumName:
                            if album.isEmpty, let v = try? await item.load(.stringValue) {
                                album = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        case .commonKeyArtwork:
                            if artworkPath == nil,
                               let data = try? await item.load(.dataValue),
                               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                                artworkPath = ImageDownsampler.downsampleAndCache(artworkData: data, cacheDirectory: cacheDir)
                            }
                        default:
                            break
                        }
                    }
                }
                if lyrics == nil, let assetLyrics = try? await asset.load(.lyrics) {
                    let trimmed = assetLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lyrics = trimmed }
                }
            }

            // Sidecar .lrc lyrics fallback (skip for cloud virtual tracks)
            if lyrics == nil && !track.isCloudTrack {
                let lrcURL = url.deletingPathExtension().appendingPathExtension("lrc")
                if FileManager.default.fileExists(atPath: lrcURL.path),
                   let rawLrc = (try? String(contentsOf: lrcURL, encoding: .utf8)) ?? (try? String(contentsOf: lrcURL, encoding: .isoLatin1)) {
                    let trimmed = rawLrc.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lyrics = trimmed }
                }
            }

            let virtualTitleFallback = ((track.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
            let resolvedTitle = !title.isEmpty
                ? title
                : (track.title.isEmpty ? (track.isCloudTrack ? virtualTitleFallback : url.deletingPathExtension().lastPathComponent) : track.title)
            let resolvedArtist: String? = {
                if !artist.isEmpty { return artist }
                if let existing = track.artistName, existing != "External File", existing != "Unknown Artist" {
                    return existing
                }
                return "Unknown Artist"
            }()
            let resolvedAlbum: String? = {
                if !album.isEmpty { return album }
                if let existing = track.albumTitle, existing != "Finder", existing != "Unknown Album" {
                    return existing
                }
                let parent: String = {
                    if track.isCloudTrack, let parsed = CloudMediaURI.parse(track.filePath) {
                        let folder = (parsed.relativePath as NSString).deletingLastPathComponent
                        return (folder as NSString).lastPathComponent
                    }
                    return url.deletingLastPathComponent().lastPathComponent
                }()
                return parent.isEmpty ? "Unknown Album" : parent
            }()

            return TrackViewModel(
                id: track.id,
                filePath: track.filePath,
                title: resolvedTitle,
                trackNumber: trackNumber,
                discNumber: discNumber,
                duration: duration,
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                artistName: resolvedArtist,
                albumTitle: resolvedAlbum,
                albumArtworkPath: artworkPath,
                lyrics: lyrics,
                fileSize: track.fileSize,
                bitrate: bitrate,
                channels: channels,
                playCount: track.playCount,
                isFavorite: track.isFavorite,
                genre: genre,
                composer: composer,
                comment: comment,
                publisher: publisher,
                isrc: isrc,
                bpm: bpm,
                codecName: codecName,
                channelLayout: channelLayout,
                isAtmosJOC: isAtmosJOC,
                cloudSourceId: track.cloudSourceId,
                cloudFileId: track.cloudFileId,
                cloudHash: track.cloudHash,
                cloudModifiedAt: track.cloudModifiedAt
            )
        }.value

        return extracted
    }

    // MARK: - 60Hz Poller

    private func startPoller() {
        pollerCancellable = Timer.publish(every: 1.0 / 60.0, tolerance: 0.002, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.syncFromEngine() }
    }

    private func handleTrackCompletion() {
        gaplessTrackEnqueued = false
        enqueuedGaplessItemId = nil
        nativeGaplessEnqueuedPath = nil
        isPlaying = false
        let activeTrack = currentTrack ?? (queue.indices.contains(queueIndex) ? queue[queueIndex].track : nil)
        if Self.isSpatialTestTrack(activeTrack) {
            stopAtEndOfQueue()
            return
        }
        if repeatMode == .one,
           let track = activeTrack {
            let targetIndex = queue.indices.contains(queueIndex) ? queueIndex : 0
            resetProgressUI(for: track)
            if isSpatialActive && spatialEngine.isLoaded {
                if spatialEngine.seek(to: 0) {
                    spatialEngine.play()
                    if spatialEngine.isPlaying {
                        isPlaying = true
                        if track.id > 0 { onTrackPlayed?(track.id) }
                        updateNowPlayingInfo()
                        return
                    }
                }
            } else if isAppleAtmosActive && atmosEngine.isLoaded {
                atmosEngine.seek(to: 0)
                atmosEngine.play()
                if atmosEngine.isPlaying {
                    isPlaying = true
                    if track.id > 0 { onTrackPlayed?(track.id) }
                    updateNowPlayingInfo()
                    return
                }
            }
            startLoadingTrack(track, at: targetIndex, context: currentContext)
        } else if queue.isEmpty {
            stopAtEndOfQueue()
        } else {
            let generationBefore = loadGeneration
            skipNext()
            if loadGeneration == generationBefore {
                stopAtEndOfQueue()
            }
        }
    }

    func syncFromEngine() {
        if isLoadingTrack {
            return
        }
        if isAppleAtmosActive {
            let currentSec = atmosEngine.currentTimeSeconds
            let dur = atmosEngine.durationSeconds > 0 ? atmosEngine.durationSeconds : (currentTrack?.duration ?? 0.0)
            let enginePlaying = atmosEngine.isPlaying
            if isPlaying != enginePlaying {
                isPlaying = enginePlaying
            }
            if dur > 0 && !isScrubbing {
                let newProgress = min(1.0, max(0.0, currentSec / dur))
                if playbackProgress != newProgress {
                    playbackProgress = newProgress
                }
            }
            let newCurrent = formatTime(currentSec)
            if currentTimeString != newCurrent { currentTimeString = newCurrent }
            let newTotal = formatTime(dur)
            if totalTimeString != newTotal { totalTimeString = newTotal }
            if isBuffering { isBuffering = false }
            return
        }

        if isSpatialActive {
            let enginePlaying = spatialEngine.isPlaying
            let currentFrame = activeCurrentFrameValue
            let totalFrames = activeTotalFramesValue
            let sampleRate = max(1, activeSampleRateValue)

            if isPlaying != enginePlaying {
                isPlaying = enginePlaying
            }
            let mode = spatialEngine.activePlaybackMode
            if activeAudioPlaybackMode != mode {
                activeAudioPlaybackMode = mode
            }
            if totalFrames > 0 && !isScrubbing {
                let newProgress = min(1.0, Double(currentFrame) / Double(totalFrames))
                if playbackProgress != newProgress {
                    playbackProgress = newProgress
                }
            }
            let newCurrent = formatTime(Double(currentFrame) / Double(sampleRate))
            if currentTimeString != newCurrent { currentTimeString = newCurrent }
            let newTotal = formatTime(Double(totalFrames) / Double(sampleRate))
            if totalTimeString != newTotal { totalTimeString = newTotal }
            if isBuffering { isBuffering = false }
            return
        }

        let enginePlaying = halEngine.isPlayingValue
        let currentFrame  = halEngine.currentFrameValue
        let totalFrames   = halEngine.totalFramesValue
        let sampleRate    = max(1, halEngine.context.pointee.sampleRate)

        // Auto-advance queue on track end
        if isPlaying && totalFrames > 0 && currentFrame >= totalFrames {
            handleTrackCompletion()
            return
        }

        if isPlaying != enginePlaying {
            isPlaying = enginePlaying
        }

        if totalFrames > 0 && !isScrubbing {
            let newProgress = min(1.0, Double(currentFrame) / Double(totalFrames))
            if playbackProgress != newProgress {
                playbackProgress = newProgress
            }
        }

        let newCurrent = formatTime(Double(currentFrame) / Double(sampleRate))
        if currentTimeString != newCurrent { currentTimeString = newCurrent }

        let newTotal = formatTime(Double(totalFrames)  / Double(sampleRate))
        if totalTimeString != newTotal { totalTimeString = newTotal }

        // Buffering indicator
        let available = RingBuffer_AvailableToRead(halEngine.context.pointee.ringBuffer)
        let capacity  = halEngine.context.pointee.ringBuffer?.pointee.capacityFrames ?? 1
        let newBuffering: Bool
        if let stream = activeCloudStream, !stream.isFullyDownloaded {
            newBuffering = !enginePlaying && pendingAutoPlayAfterLoad && available < 65536
        } else {
            newBuffering = enginePlaying && available < capacity / 10
        }
        if isBuffering != newBuffering { isBuffering = newBuffering }
        
        // Gapless Playback Logic
        if enginePlaying && !isScrubbing && totalFrames > 0 {
            let isGaplessEnabled = UserDefaults.standard.bool(forKey: "isGaplessEnabled")
            
            // 1. Detect if we just crossed the gapless boundary
            if gaplessTrackEnqueued && playbackProgress < 0.1 {
                // The C engine seamlessly looped back to 0 frame count for the new track
                gaplessTrackEnqueued = false
                let enqueuedId = enqueuedGaplessItemId
                enqueuedGaplessItemId = nil
                nativeGaplessEnqueuedPath = nil
                let targetIndex: Int? = {
                    if let enqueuedId, let idx = queue.firstIndex(where: { $0.id == enqueuedId }) {
                        return idx
                    }
                    return nextGaplessTargetIndex()
                }()
                if let targetIndex, queue.indices.contains(targetIndex) {
                    queueIndex = targetIndex
                    let nextTrack = queue[targetIndex].track
                    currentTrack = nextTrack
                    let engineSR = Int(halEngine.context.pointee.sampleRate)
                    let engineBD = Int(halEngine.context.pointee.bitDepth)
                    if engineSR > 0 { currentSampleRate = engineSR }
                    else if nextTrack.sampleRate > 0 { currentSampleRate = nextTrack.sampleRate }
                    if engineBD > 0 { currentBitDepth = engineBD }
                    else if nextTrack.bitDepth > 0 { currentBitDepth = nextTrack.bitDepth }
                    // Trigger UI updates
                    updatePinnedCloudCacheKeys(activeTrack: nextTrack)
                    if nextTrack.isCloudTrack {
                        prefetchNextCloudTrackIfNeeded()
                    }
                    updateNowPlayingInfo()
                    if nextTrack.id > 0 {
                        onTrackPlayed?(nextTrack.id)
                    }
                }
            }
            
            // 2. Enqueue next track when approaching end
            if isGaplessEnabled && !gaplessTrackEnqueued && playbackProgress > 0.95 {
                tryEnqueueNextGaplessTrack()
            }
        }
    }

    private func observeDeviceChanges() {
        deviceCancellable = NotificationCenter.default
            .publisher(for: .audioDeviceDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self = self else { return }
                let userInfo = notification.userInfo
                let wasPlaying = (userInfo?["wasPlaying"] as? Bool) ?? false
                let previousFrame = (userInfo?["previousFrame"] as? UInt64) ?? self.halEngine.currentFrameValue
                let previousSampleRate = (userInfo?["previousSampleRate"] as? UInt32) ?? UInt32(max(0, self.currentSampleRate))

                self.isHogMode = self.halEngine.isHogMode
                let incomingUID = self.halEngine.currentDeviceUID
                if self.perOutputEQLockEnabled && !self.lastEQDeviceUID.isEmpty && self.lastEQDeviceUID != incomingUID {
                    self.saveCurrentOutputEQProfileIfNeeded(
                        deviceUIDOverride: self.lastEQDeviceUID,
                        deviceNameOverride: self.lastEQDeviceName
                    )
                }
                self.applyOutputEQProfileIfAvailable(for: incomingUID)
                self.lastEQDeviceUID = incomingUID
                self.lastEQDeviceName = self.currentDeviceName
                self.syncVolumeModeState()
                if self.isAppleAtmosActive {
                    self.atmosEngine.updateOutputDeviceUID(incomingUID)
                    self.updateNowPlayingInfo()
                    return
                }
                if self.isSpatialActive {
                    if !self.isLoadingTrack {
                        self.spatialEngine.updateOutputDevice(self.halEngine.currentDeviceID)
                        self.activeAudioPlaybackMode = self.spatialEngine.activePlaybackMode
                        self.isPlaying = self.spatialEngine.isPlaying
                        self.updateNowPlayingInfo()
                    }
                    return
                }
                if self.isLoadingTrack {
                    return
                }
                let shouldResume = wasPlaying || self.isPlaying || self.isBuffering
                
                if shouldResume, let track = self.currentTrack {
                    // Seamlessly resume playback on the newly active device at the exact frame timestamp
                    self.needsDeviceReloadOnResume = false
                    self.pendingResumeFrame = nil
                    self.pendingResumeSampleRate = 0
                    self.loadGeneration &+= 1
                    self.loadTask?.cancel()
                    self.loadTask = Task {
                        await self.loadAndPlay(track: track, resumeAtFrame: previousFrame, sourceSampleRate: previousSampleRate)
                    }
                } else {
                    // If previously paused, stay paused and mark for clean reload on next Play
                    self.loadGeneration &+= 1
                    self.loadTask?.cancel()
                    self.loadTask = nil
                    self.isPlaying = false
                    self.isBuffering = false
                    if self.currentTrack != nil {
                        self.pendingResumeFrame = previousFrame
                        self.pendingResumeSampleRate = previousSampleRate
                        self.needsDeviceReloadOnResume = true
                    }
                }
            }
    }

    private func observeHogModeChanges() {
        hogCancellable = NotificationCenter.default
            .publisher(for: .hogModeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.isHogMode = self.halEngine.isHogMode
                self.syncVolumeModeState()
            }
    }

    private func observeLibraryUpdates() {
        libraryCancellable = NotificationCenter.default
            .publisher(for: Notification.Name("ytsplayer.libraryDidUpdate"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshCurrentTrackFromDB()
            }
    }

    private func refreshCurrentTrackFromDB() {
        guard let track = currentTrack, track.id > 0, let db = db else { return }
        let filePath = track.filePath
        Task.detached(priority: .utility) {
            guard let updated = try? db.fetchTrack(byPath: filePath) else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentTrack?.filePath == filePath else { return }
                self.currentTrack = updated
                if self.queue.indices.contains(self.queueIndex),
                   self.queue[self.queueIndex].track.filePath == filePath {
                    let existingId = self.queue[self.queueIndex].id
                    let updatedItem = QueueItem(id: existingId, track: updated)
                    self.queue[self.queueIndex] = updatedItem
                    if let unshuffledIdx = self.unshuffledQueue.firstIndex(where: { $0.id == existingId }) {
                        self.unshuffledQueue[unshuffledIdx] = updatedItem
                    }
                }
                self.updateNowPlayingInfo()
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let t = Int(seconds)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
    
    // MARK: - Media Keys & Control Center
    
    private func setupRemoteCommandCenter() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self = self, !self.isPlaying else { return .commandFailed }
            if self.currentTrack != nil || !self.queue.isEmpty {
                self.togglePlayPause()
                return .success
            }
            return .commandFailed
        }
        
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.isPlaying else { return .commandFailed }
            self.togglePlayPause()
            return .success
        }
        
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }
        
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.skipNext()
            return .success
        }
        
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.skipPrevious()
            return .success
        }
        
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let duration = self.currentTrack?.duration ?? 0
            if duration > 0 {
                let progress = event.positionTime / duration
                self.seek(to: progress)
            }
            return .success
        }
    }
    
    private func updateNowPlayingInfo() {
        guard currentTrack != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            if let defaults = UserDefaults(suiteName: "group.com.yonesh.ympro.mac") {
                defaults.set(false, forKey: "isPlaying")
                WidgetCenter.shared.reloadAllTimelines()
            }
            return
        }
        
        var info = [String: Any]()
        if let t = currentTrack {
            info[MPMediaItemPropertyTitle] = t.title
            info[MPMediaItemPropertyArtist] = t.artistName ?? "Unknown Artist"
            if let album = t.albumTitle {
                info[MPMediaItemPropertyAlbumTitle] = album
            }
            info[MPMediaItemPropertyPlaybackDuration] = t.duration
            if let artworkPath = t.albumArtworkPath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                let fullPath = cacheDir.appendingPathComponent(artworkPath).path
                if let nsImage = NSImage(contentsOfFile: fullPath) {
                    info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: nsImage.size) { _ in nsImage }
                }
            }
        }
        let elapsedFrames = activeCurrentFrameValue
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedFrames > 0 ? (Double(elapsedFrames) / Double(max(1, activeSampleRateValue))) : 0.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        updateWidget()
    }
    private func updateWidget() {
        let fileManager = FileManager.default
        
        // Check if the App Group is actually accessible before trying to write.
        // This prevents noisy sandbox violation logs if the developer profile
        // doesn't have the App Group entitlement fully configured.
        guard let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: "group.com.yonesh.ympro.mac") else {
            return
        }
        
        if let defaults = UserDefaults(suiteName: "group.com.yonesh.ympro.mac") {
            defaults.set(currentTrack?.title ?? "Nothing Playing", forKey: "widget_title")
            defaults.set(currentTrack?.artistName ?? "", forKey: "widget_artist")
            defaults.set(currentTrack?.albumArtworkPath ?? "", forKey: "widget_artworkPath")
            defaults.set(isPlaying, forKey: "widget_isPlaying")
        }
        
        let widgetImageURL = groupURL.appendingPathComponent("widget_artwork.jpg")
        
        if let cachePath = currentTrack?.albumArtworkPath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            let sourceURL = cacheDir.appendingPathComponent(cachePath)
            if fileManager.fileExists(atPath: sourceURL.path) {
                if fileManager.fileExists(atPath: widgetImageURL.path) {
                    try? fileManager.removeItem(at: widgetImageURL)
                }
                try? fileManager.copyItem(at: sourceURL, to: widgetImageURL)
            }
        } else {
            if fileManager.fileExists(atPath: widgetImageURL.path) {
                try? fileManager.removeItem(at: widgetImageURL)
            }
        }
        
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Cloud Audio Cache & Sync Helpers

    private nonisolated static func cloudCacheKey(sourceId: String, fileId: String) -> String {
        "\(sourceId)_\(fileId)"
    }

    private nonisolated static func resolvedCloudSourceId(for track: TrackViewModel) -> String? {
        if let sourceId = track.cloudSourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sourceId.isEmpty {
            return sourceId
        }
        return CloudMediaURI.parse(track.filePath)?.sourceId
    }

    private nonisolated static func resolveCloudIdentifiers(
        for track: TrackViewModel,
        db: DatabasePool?
    ) -> (sourceId: String, fileId: String, expectedSize: Int64?)? {
        var resolvedTrack = track
        if (resolvedTrack.cloudFileId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (resolvedTrack.cloudSourceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           let db {
            if track.id > 0, let dbTrack = try? db.fetchTrack(byId: track.id) {
                resolvedTrack = dbTrack
            } else if !track.filePath.isEmpty, let dbTrack = try? db.fetchTrack(byPath: track.filePath) {
                resolvedTrack = dbTrack
            }
        }
        guard let sourceId = resolvedCloudSourceId(for: resolvedTrack),
              let fileId = resolvedTrack.cloudFileId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fileId.isEmpty else {
            return nil
        }
        return (sourceId: sourceId, fileId: fileId, expectedSize: resolvedTrack.fileSize)
    }

    private nonisolated static func resolveCloudSourceAndFileId(
        for track: TrackViewModel,
        fallbackSource: CloudSourceRecord? = nil,
        db: DatabasePool?
    ) -> (source: CloudSourceRecord, fileId: String, expectedSize: Int64?)? {
        guard let identifiers = resolveCloudIdentifiers(for: track, db: db) else {
            return nil
        }
        if let fallbackSource, fallbackSource.id == identifiers.sourceId {
            return (source: fallbackSource, fileId: identifiers.fileId, expectedSize: identifiers.expectedSize)
        }
        guard let source = try? db?.fetchCloudSource(id: identifiers.sourceId) else {
            return nil
        }
        return (source: source, fileId: identifiers.fileId, expectedSize: identifiers.expectedSize)
    }

    private nonisolated static func makeCloudDownloadURLResolver(
        source: CloudSourceRecord,
        fileId: String
    ) -> @Sendable () async throws -> URL {
        {
            switch source.providerKind {
            case .pcloudOAuth:
                let creds: PCloudAccountCredentials?
                if let accountId = source.accountId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !accountId.isEmpty {
                    creds = try PCloudTokenStore.shared.loadCredentials(userId: accountId)
                } else {
                    creds = try PCloudTokenStore.shared.loadActiveCredentials()
                }
                guard let creds else {
                    throw PCloudAPIError.invalidToken
                }
                let trimmedHost = source.apiHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let apiHost = trimmedHost.isEmpty ? creds.apiHost : trimmedHost
                let download = try await PCloudAPIClient.shared.getFileLink(
                    apiHost: apiHost,
                    accessToken: creds.accessToken,
                    fileId: fileId
                )
                return download.url

            case .pcloudPubLink:
                let download = try await PCloudAPIClient.shared.getPubLinkDownload(
                    apiHost: source.apiHost,
                    code: source.rootIdentifier,
                    fileId: fileId
                )
                return download.url

            case nil:
                throw PCloudAPIError.unsupportedFormat
            }
        }
    }

    private nonisolated static func userFacingCloudPlaybackError(_ error: Error) -> String {
        if let pcloudError = error as? PCloudAPIError,
           let description = pcloudError.errorDescription,
           !description.isEmpty {
            return description
        }
        if let cacheError = error as? CloudAudioCacheError,
           let description = cacheError.errorDescription,
           !description.isEmpty {
            return description
        }
        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return localized.isEmpty ? "Cloud audio playback failed." : localized
    }

    private func cloudCacheKey(for track: TrackViewModel) -> String? {
        guard track.isCloudTrack,
              let sourceId = Self.resolvedCloudSourceId(for: track),
              let fileId = track.cloudFileId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fileId.isEmpty else {
            return nil
        }
        return Self.cloudCacheKey(sourceId: sourceId, fileId: fileId)
    }

    private func updatePinnedCloudCacheKeys(
        activeTrack: TrackViewModel,
        activeKeyOverride: String? = nil
    ) {
        var keys: Set<String> = []
        if let activeKeyOverride, !activeKeyOverride.isEmpty {
            keys.insert(activeKeyOverride)
        } else if let activeKey = cloudCacheKey(for: activeTrack) {
            keys.insert(activeKey)
        }
        if queue.indices.contains(queueIndex + 1),
           let nextKey = cloudCacheKey(for: queue[queueIndex + 1].track) {
            keys.insert(nextKey)
        }
        CloudAudioCacheManager.shared.setPinnedKeys(keys)
    }

    private func prefetchNextCloudTrackIfNeeded(fallbackSource: CloudSourceRecord? = nil) {
        guard queue.indices.contains(queueIndex + 1) else { return }
        let nextTrack = queue[queueIndex + 1].track
        guard nextTrack.isCloudTrack else { return }

        let dbPool = self.db
        Task.detached(priority: .utility) {
            guard let resolved = Self.resolveCloudSourceAndFileId(
                for: nextTrack,
                fallbackSource: fallbackSource,
                db: dbPool
            ) else {
                return
            }
            let cacheKey = Self.cloudCacheKey(sourceId: resolved.source.id, fileId: resolved.fileId)
            let ext = (nextTrack.filePath as NSString).pathExtension
            CloudAudioCacheManager.shared.prefetch(
                cacheKey: cacheKey,
                expectedSize: resolved.expectedSize,
                fileExtension: ext,
                urlResolver: Self.makeCloudDownloadURLResolver(
                    source: resolved.source,
                    fileId: resolved.fileId
                )
            )
        }
    }

    private nonisolated static func replaceCachedAudioFile(
        from tempFileURL: URL,
        cacheKey: String,
        fileExtension: String
    ) {
        let cache = CloudAudioCacheManager.shared
        cache.cancelPrefetch(cacheKey: cacheKey)

        let destinationURL = cache.cachedFileURL(forCacheKey: cacheKey, fileExtension: fileExtension)
        let cacheDirectory = destinationURL.deletingLastPathComponent()
        let stagingCopyURL = cacheDirectory.appendingPathComponent(".sync-\(UUID().uuidString).tmp", isDirectory: false)
        let fm = FileManager.default
        defer {
            try? fm.removeItem(at: stagingCopyURL)
        }

        do {
            if !fm.fileExists(atPath: cacheDirectory.path) {
                try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            }
            try fm.copyItem(at: tempFileURL, to: stagingCopyURL)
            let now = Date()
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: stagingCopyURL.path)

            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(
                    destinationURL,
                    withItemAt: stagingCopyURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fm.moveItem(at: stagingCopyURL, to: destinationURL)
            }
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: destinationURL.path)
            cache.trimCacheIfNeeded()
        } catch {
            NSLog("[ytsplayer] Failed to update local cloud cache entry after pCloud tag sync: \(error.localizedDescription)")
        }
    }

    private func refreshTrackReferencesInMemory(_ updatedTrack: TrackViewModel) {
        let matches: (TrackViewModel) -> Bool = { candidate in
            (updatedTrack.id > 0 && candidate.id == updatedTrack.id)
                || (!updatedTrack.filePath.isEmpty && candidate.filePath == updatedTrack.filePath)
        }

        if let active = currentTrack, matches(active) {
            currentTrack = updatedTrack
        }
        for idx in queue.indices where matches(queue[idx].track) {
            queue[idx] = QueueItem(id: queue[idx].id, track: updatedTrack)
        }
        for idx in unshuffledQueue.indices where matches(unshuffledQueue[idx].track) {
            unshuffledQueue[idx] = QueueItem(id: unshuffledQueue[idx].id, track: updatedTrack)
        }
        updateNowPlayingInfo()
    }
}
