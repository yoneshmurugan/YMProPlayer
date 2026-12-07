// RemoteProtocolModels.swift
// ytsplayer
//
// Codable, Sendable DTOs and WebSocket wire messages for YM Pro Remote.
// Privacy rule: local Track.filePath values are never included in any remote payload.

import Foundation
import CoreAudio

/// Complete remote state snapshot broadcast on initial connect and state transitions.
struct RemoteStateSnapshot: Codable, Equatable, Sendable {
    let isPlaying: Bool
    let elapsedSeconds: Double
    let durationSeconds: Double
    let progress: Double
    let isBuffering: Bool
    let isShuffled: Bool
    let repeatMode: String
    let volume: Double
    let isVolumeLocked: Bool
    let hasHardwareVolume: Bool
    let allowHardwareControl: Bool
    let hostName: String
    let signalPath: RemoteSignalPathDTO
    let devices: [RemoteDeviceDTO]
    let currentTrack: RemoteTrackDTO?
    let queue: [RemoteQueueItemDTO]
    let queueIndex: Int

    init(
        isPlaying: Bool,
        elapsedSeconds: Double,
        durationSeconds: Double,
        progress: Double,
        isBuffering: Bool,
        isShuffled: Bool,
        repeatMode: String,
        volume: Double,
        isVolumeLocked: Bool,
        hasHardwareVolume: Bool,
        allowHardwareControl: Bool,
        hostName: String,
        signalPath: RemoteSignalPathDTO,
        devices: [RemoteDeviceDTO],
        currentTrack: RemoteTrackDTO?,
        queue: [RemoteQueueItemDTO],
        queueIndex: Int
    ) {
        self.isPlaying = isPlaying
        self.elapsedSeconds = Self.nonNegativeFinite(elapsedSeconds)
        self.durationSeconds = Self.nonNegativeFinite(durationSeconds)
        self.progress = Self.clampUnit(progress)
        self.isBuffering = isBuffering
        self.isShuffled = isShuffled
        self.repeatMode = Self.sanitizedRepeatMode(repeatMode)
        self.volume = Self.clampUnit(volume)
        self.isVolumeLocked = isVolumeLocked
        self.hasHardwareVolume = hasHardwareVolume
        self.allowHardwareControl = allowHardwareControl
        self.hostName = hostName
        self.signalPath = signalPath
        self.devices = devices
        self.currentTrack = currentTrack
        self.queue = queue
        self.queueIndex = queueIndex
    }

    @MainActor
    static func from(
        playbackVM: PlaybackViewModel,
        allowHardwareControl: Bool = true,
        waveformPeaks: [Int]? = nil,
        replayGainMode: String = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off",
        outputDeviceSetting: String = UserDefaults.standard.string(forKey: "outputDeviceUID") ?? "",
        hostName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) -> RemoteStateSnapshot {
        let track = playbackVM.currentTrack
        let halEngine = playbackVM.halEngine

        let engineSampleRate = Int(halEngine.context.pointee.sampleRate)
        let activeSampleRate = Double(max(1, engineSampleRate > 0 ? engineSampleRate : playbackVM.currentSampleRate))
        let totalFrames = halEngine.totalFramesValue
        let currentFrame = halEngine.currentFrameValue

        let durationSeconds: Double
        let elapsedSeconds: Double
        let progress: Double

        if totalFrames > 0 {
            durationSeconds = nonNegativeFinite(Double(totalFrames) / activeSampleRate)
            elapsedSeconds = min(durationSeconds, nonNegativeFinite(Double(currentFrame) / activeSampleRate))
            progress = durationSeconds > 0 ? clampUnit(elapsedSeconds / durationSeconds) : 0.0
        } else if let track, track.duration.isFinite, track.duration > 0 {
            durationSeconds = nonNegativeFinite(track.duration)
            progress = clampUnit(playbackVM.playbackProgress)
            elapsedSeconds = durationSeconds * progress
        } else {
            durationSeconds = 0.0
            elapsedSeconds = 0.0
            progress = 0.0
        }

        let signalPath = RemoteSignalPathDTO.from(playbackVM: playbackVM, replayGainMode: replayGainMode)
        let devices = RemoteDeviceDTO.buildDeviceList(
            availableDevices: CoreAudioController.shared.getAvailableOutputDevices(),
            defaultDeviceID: CoreAudioController.shared.getDefaultOutputDevice(),
            activeDeviceUID: halEngine.currentDeviceUID,
            activeDeviceName: signalPath.deviceName,
            outputDeviceSetting: outputDeviceSetting
        )

        let currentTrackDTO = track.map {
            RemoteTrackDTO.from(track: $0, waveformPeaks: waveformPeaks)
        }
        let queueDTOs = playbackVM.queue.map { RemoteQueueItemDTO.from(item: $0) }
        let safeQueueIndex = playbackVM.queue.indices.contains(playbackVM.queueIndex) ? playbackVM.queueIndex : 0

        return RemoteStateSnapshot(
            isPlaying: playbackVM.isPlaying,
            elapsedSeconds: elapsedSeconds,
            durationSeconds: durationSeconds,
            progress: progress,
            isBuffering: playbackVM.isBuffering,
            isShuffled: playbackVM.isShuffled,
            repeatMode: playbackVM.repeatMode.rawValue,
            volume: playbackVM.volume,
            isVolumeLocked: playbackVM.isVolumeControlLocked,
            hasHardwareVolume: playbackVM.hasHardwareVolume,
            allowHardwareControl: allowHardwareControl,
            hostName: hostName,
            signalPath: signalPath,
            devices: devices,
            currentTrack: currentTrackDTO,
            queue: queueDTOs,
            queueIndex: safeQueueIndex
        )
    }

    static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(1.0, max(0.0, value))
    }

    static func nonNegativeFinite(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return max(0.0, value)
    }

    private static func sanitizedRepeatMode(_ mode: String) -> String {
        switch mode {
        case RepeatMode.all.rawValue: return RepeatMode.all.rawValue
        case RepeatMode.one.rawValue: return RepeatMode.one.rawValue
        default: return RepeatMode.off.rawValue
        }
    }
}

/// CoreAudio HAL signal-path telemetry payload.
struct RemoteSignalPathDTO: Codable, Equatable, Sendable {
    let qualityTitle: String
    let qualitySubtitle: String
    let sourceFormat: String
    let dspSummary: String
    let halRateSummary: String
    let clockRateLabel: String
    let ratioBadge: String?
    let deviceName: String
    let deviceUID: String
    let isBitPerfect: Bool
    let isHogMode: Bool
    let dspActive: Bool

    @MainActor
    static func from(
        playbackVM: PlaybackViewModel,
        replayGainMode: String = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off"
    ) -> RemoteSignalPathDTO {
        let track = playbackVM.currentTrack
        let dspEngineActive = playbackVM.eqEnabled || playbackVM.crossfeedEnabled

        let qualityTitle: String
        let qualitySubtitle: String
        if track == nil {
            qualityTitle = "Signal Path Idle"
            qualitySubtitle = "Play a track to inspect live audio routing"
        } else if playbackVM.currentDownsampleRatio > 1 {
            qualityTitle = "Downsampled Output"
            qualitySubtitle = "Integer sample rate division to match DAC capability"
        } else if dspEngineActive || playbackVM.activeReplayGainDB != nil {
            qualityTitle = "Enhanced (DSP Active)"
            qualitySubtitle = "Real-time 32-bit float DSP processing applied"
        } else if playbackVM.isBitPerfect {
            qualityTitle = "Lossless · Bit-Perfect"
            qualitySubtitle = "1:1 direct stream to DAC with zero software alteration"
        } else if playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            qualityTitle = "Enhanced (DSP Active)"
            qualitySubtitle = "Real-time 32-bit float DSP processing applied"
        } else {
            qualityTitle = "Lossless Signal Path"
            qualitySubtitle = "Bit-accurate decoding with clean system mixer routing"
        }

        let sourceFormat: String
        if let track {
            let format = RemoteTrackDTO.formatLabel(forFilePath: track.filePath)
            let rate = SignalPathFormatting.formatSampleRate(Double(track.sampleRate))
            let depth = track.bitDepth > 0 ? "\(track.bitDepth)-bit" : ""
            let channels = track.channels == 2 ? "Stereo" : "\(track.channels)ch"
            sourceFormat = [format, rate, depth, channels]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        } else {
            sourceFormat = "No track playing"
        }

        var dspParts: [String] = []
        if playbackVM.eqEnabled {
            let preampStr = abs(playbackVM.eqPreampDB) >= 0.05
                ? String(format: " %+.1f dB", playbackVM.eqPreampDB)
                : ""
            dspParts.append("EQ: \(playbackVM.activeEQPresetName)\(preampStr)")
        }
        if playbackVM.crossfeedEnabled {
            dspParts.append("Crossfeed")
        }
        if let rgDB = playbackVM.activeReplayGainDB {
            let rgPrefix = replayGainMode == "album" ? "Album" : "Track"
            dspParts.append("\(rgPrefix) \(String(format: "%+.1f dB", rgDB))")
        }
        if !playbackVM.isBitPerfect && playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            let pct = Int((playbackVM.volume * 100).rounded())
            dspParts.append("SW Gain \(pct)%")
        }
        let dspSummary = dspParts.isEmpty ? "Bypassed (Bit-Transparent)" : dspParts.joined(separator: " · ")

        let halRateSummary: String
        let ratioBadge: String?
        let effectiveRateHz: Double
        if playbackVM.currentSampleRate > 0 {
            let sourceRate = Double(playbackVM.currentSampleRate)
            let hwRate = playbackVM.currentHardwareSampleRate > 0 ? playbackVM.currentHardwareSampleRate : sourceRate
            effectiveRateHz = hwRate
            if playbackVM.currentDownsampleRatio > 1 {
                halRateSummary = "\(SignalPathFormatting.formatSampleRate(sourceRate)) → \(SignalPathFormatting.formatSampleRate(hwRate))"
                ratioBadge = "\(playbackVM.currentDownsampleRatio):1"
            } else {
                halRateSummary = "Native \(SignalPathFormatting.formatSampleRate(hwRate))"
                ratioBadge = "1:1"
            }
        } else if playbackVM.currentHardwareSampleRate > 0 {
            effectiveRateHz = playbackVM.currentHardwareSampleRate
            halRateSummary = "\(SignalPathFormatting.formatSampleRate(effectiveRateHz)) HAL"
            ratioBadge = nil
        } else {
            effectiveRateHz = 0
            halRateSummary = "Standby"
            ratioBadge = nil
        }

        let clockRateLabel = effectiveRateHz > 0
            ? String(format: "%.1f kHz", effectiveRateHz / 1000.0)
            : "Standby"

        let rawDeviceName = playbackVM.currentDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawDeviceName.isEmpty ? "System Output" : rawDeviceName

        return RemoteSignalPathDTO(
            qualityTitle: qualityTitle,
            qualitySubtitle: qualitySubtitle,
            sourceFormat: sourceFormat,
            dspSummary: dspSummary,
            halRateSummary: halRateSummary,
            clockRateLabel: clockRateLabel,
            ratioBadge: ratioBadge,
            deviceName: deviceName,
            deviceUID: playbackVM.halEngine.currentDeviceUID,
            isBitPerfect: playbackVM.isBitPerfect,
            isHogMode: playbackVM.isHogMode,
            dspActive: dspEngineActive
        )
    }
}

/// CoreAudio output hardware entry safe for remote device switching.
struct RemoteDeviceDTO: Codable, Equatable, Sendable {
    let uid: String
    let name: String
    let meta: String
    let isDefault: Bool
    let isSelected: Bool

    static func buildDeviceList(
        availableDevices: [AudioDevice],
        defaultDeviceID: AudioDeviceID?,
        activeDeviceUID: String,
        activeDeviceName: String,
        outputDeviceSetting: String
    ) -> [RemoteDeviceDTO] {
        let followingSystemDefault = outputDeviceSetting.isEmpty
            || outputDeviceSetting == "system_default"
            || outputDeviceSetting == "BuiltInSpeakerDevice"
            || outputDeviceSetting == "BuiltInHeadphoneOutputDevice"

        var items: [RemoteDeviceDTO] = availableDevices.map { device in
            let cleanedMeta = device.manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
            let meta = (cleanedMeta.isEmpty || cleanedMeta == "Unknown") ? "CoreAudio Output" : cleanedMeta
            let isDefault = defaultDeviceID.map { $0 == device.id } ?? false
            let isSelected = !followingSystemDefault && !device.uid.isEmpty && device.uid == activeDeviceUID
            return RemoteDeviceDTO(
                uid: device.uid,
                name: device.name,
                meta: meta,
                isDefault: isDefault,
                isSelected: isSelected
            )
        }

        items.append(RemoteDeviceDTO(
            uid: "system_default",
            name: "System Default (Auto-Switch)",
            meta: "Follow macOS · \(activeDeviceName)",
            isDefault: true,
            isSelected: followingSystemDefault
        ))
        return items
    }
}

/// Currently active track DTO (never exposes local filesystem `filePath`).
struct RemoteTrackDTO: Codable, Equatable, Sendable {
    static let waveformBarCount = 48
    static let waveformMinHeight = 12
    static let waveformMaxHeight = 100

    let id: Int64
    let title: String
    let artist: String
    let album: String?
    let formatLabel: String
    let bitDepth: Int
    let sampleRateHz: Int
    let isHiRes: Bool
    let isFavorite: Bool
    let artworkURL: String?
    let durationSeconds: Double
    let waveformPeaks: [Int]

    init(
        id: Int64,
        title: String,
        artist: String,
        album: String?,
        formatLabel: String,
        bitDepth: Int,
        sampleRateHz: Int,
        isHiRes: Bool,
        isFavorite: Bool,
        artworkURL: String?,
        durationSeconds: Double,
        waveformPeaks: [Int]
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.formatLabel = formatLabel
        self.bitDepth = max(0, bitDepth)
        self.sampleRateHz = max(0, sampleRateHz)
        self.isHiRes = isHiRes
        self.isFavorite = isFavorite
        self.artworkURL = artworkURL
        self.durationSeconds = RemoteStateSnapshot.nonNegativeFinite(durationSeconds)
        self.waveformPeaks = Self.normalizedWaveformPeaks(waveformPeaks)
    }

    static func from(track: TrackViewModel, waveformPeaks: [Int]? = nil) -> RemoteTrackDTO {
        let artist = (track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Unknown Artist"
        let album = (track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        }
        let isHiRes = track.bitDepth >= 24 || track.sampleRate >= 96000

        return RemoteTrackDTO(
            id: track.id,
            title: track.title,
            artist: artist,
            album: album,
            formatLabel: formatLabel(forFilePath: track.filePath),
            bitDepth: track.bitDepth,
            sampleRateHz: track.sampleRate,
            isHiRes: isHiRes,
            isFavorite: track.isFavorite,
            artworkURL: safeArtworkURL(forArtworkPath: track.albumArtworkPath),
            durationSeconds: track.duration,
            waveformPeaks: normalizedWaveformPeaks(waveformPeaks)
        )
    }

    static func formatLabel(forFilePath filePath: String) -> String {
        let ext = (filePath as NSString).pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        return ext.isEmpty ? "AUDIO" : ext
    }

    static func safeArtworkURL(forArtworkPath artworkPath: String?) -> String? {
        guard let artworkPath,
              let safeFilename = RemoteSecurityManager.sanitizedArtworkFilename(artworkPath) else {
            return nil
        }
        return "/api/artwork/\(safeFilename)"
    }

    static func normalizedWaveformPeaks(_ raw: [Int]?) -> [Int] {
        guard let raw, !raw.isEmpty else {
            return (0..<waveformBarCount).map { index in
                let wave = abs(sin(Double(index) * 0.42 + 0.6) * cos(Double(index) * 0.17))
                let height = 20 + Int((58.0 * wave).rounded())
                return min(waveformMaxHeight, max(waveformMinHeight, height))
            }
        }
        if raw.count == waveformBarCount {
            return raw.map { min(waveformMaxHeight, max(waveformMinHeight, $0)) }
        }

        var normalized: [Int] = []
        normalized.reserveCapacity(waveformBarCount)
        if raw.count < waveformBarCount {
            for i in 0..<waveformBarCount {
                let srcIdx = min(raw.count - 1, (i * raw.count) / waveformBarCount)
                normalized.append(min(waveformMaxHeight, max(waveformMinHeight, raw[srcIdx])))
            }
        } else {
            for i in 0..<waveformBarCount {
                let start = (i * raw.count) / waveformBarCount
                let end = max(start + 1, ((i + 1) * raw.count) / waveformBarCount)
                let slice = raw[start..<min(end, raw.count)]
                let avg = slice.reduce(0, +) / max(1, slice.count)
                normalized.append(min(waveformMaxHeight, max(waveformMinHeight, avg)))
            }
        }
        return normalized
    }

    static func normalizedWaveformPeaks(fromFloats floats: [Float]) -> [Int] {
        guard !floats.isEmpty else { return normalizedWaveformPeaks(nil) }
        let ints = floats.map { value -> Int in
            let unit = value.isFinite ? min(1.0, max(0.0, Double(value))) : 0.0
            return waveformMinHeight + Int((unit * Double(waveformMaxHeight - waveformMinHeight)).rounded())
        }
        return normalizedWaveformPeaks(ints)
    }
}

/// Queue row DTO (never exposes local filesystem `filePath`).
struct RemoteQueueItemDTO: Codable, Equatable, Sendable {
    let id: String
    let trackId: Int64
    let title: String
    let artist: String
    let formatLabel: String
    let sampleRateLabel: String
    let durationSeconds: Double
    let artworkURL: String?

    static func from(item: QueueItem) -> RemoteQueueItemDTO {
        let track = item.track
        let artist = (track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Unknown Artist"

        return RemoteQueueItemDTO(
            id: item.id.uuidString,
            trackId: track.id,
            title: track.title,
            artist: artist,
            formatLabel: RemoteTrackDTO.formatLabel(forFilePath: track.filePath),
            sampleRateLabel: SignalPathFormatting.formatSampleRate(Double(track.sampleRate)),
            durationSeconds: RemoteStateSnapshot.nonNegativeFinite(track.duration),
            artworkURL: RemoteTrackDTO.safeArtworkURL(forArtworkPath: track.albumArtworkPath)
        )
    }
}

/// Server-to-client WebSocket JSON envelope (`state`, `progress`, or `error`).
enum RemoteServerMessage: Codable, Equatable, Sendable {
    case state(RemoteStateSnapshot)
    case progress(isPlaying: Bool, elapsedSeconds: Double, durationSeconds: Double, progress: Double)
    case error(code: String, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case snapshot
        case isPlaying
        case elapsedSeconds
        case durationSeconds
        case progress
        case code
        case message
    }

    private enum MessageType: String, Codable {
        case state
        case progress
        case error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let messageType = try container.decode(MessageType.self, forKey: .type)
        switch messageType {
        case .state:
            let snapshot = try container.decode(RemoteStateSnapshot.self, forKey: .snapshot)
            self = .state(snapshot)
        case .progress:
            let isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
            let elapsedSeconds = try container.decode(Double.self, forKey: .elapsedSeconds)
            let durationSeconds = try container.decode(Double.self, forKey: .durationSeconds)
            let progress = try container.decode(Double.self, forKey: .progress)
            self = .progress(
                isPlaying: isPlaying,
                elapsedSeconds: RemoteStateSnapshot.nonNegativeFinite(elapsedSeconds),
                durationSeconds: RemoteStateSnapshot.nonNegativeFinite(durationSeconds),
                progress: RemoteStateSnapshot.clampUnit(progress)
            )
        case .error:
            let code = try container.decode(String.self, forKey: .code)
            let message = try container.decode(String.self, forKey: .message)
            self = .error(code: code, message: message)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .state(let snapshot):
            try container.encode(MessageType.state, forKey: .type)
            try container.encode(snapshot, forKey: .snapshot)
        case .progress(let isPlaying, let elapsedSeconds, let durationSeconds, let progress):
            try container.encode(MessageType.progress, forKey: .type)
            try container.encode(isPlaying, forKey: .isPlaying)
            try container.encode(RemoteStateSnapshot.nonNegativeFinite(elapsedSeconds), forKey: .elapsedSeconds)
            try container.encode(RemoteStateSnapshot.nonNegativeFinite(durationSeconds), forKey: .durationSeconds)
            try container.encode(RemoteStateSnapshot.clampUnit(progress), forKey: .progress)
        case .error(let code, let message):
            try container.encode(MessageType.error, forKey: .type)
            try container.encode(code, forKey: .code)
            try container.encode(message, forKey: .message)
        }
    }
}

/// Client-to-server WebSocket command decoded from `{"type":"command","action":"..."}`.
struct RemoteCommand: Codable, Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case togglePlay
        case next
        case previous
        case seek(fraction: Double)
        case setVolume(value: Double)
        case toggleMute
        case setShuffle(enabled: Bool?)
        case cycleRepeat
        case toggleFavorite
        case jumpToQueueIndex(index: Int)
        case moveQueueItem(from: Int, to: Int)
        case removeQueueItem(id: String)
        case clearQueue
        case setOutputDevice(uid: String)
        case setBitPerfect(enabled: Bool)
        case setHogMode(enabled: Bool)
    }

    let action: Action

    private enum CodingKeys: String, CodingKey {
        case type
        case action
        case fraction
        case value
        case enabled
        case index
        case from
        case to
        case id
        case uid
    }

    private enum ActionName: String, Codable {
        case togglePlay
        case next
        case previous
        case seek
        case setVolume
        case toggleMute
        case setShuffle
        case cycleRepeat
        case toggleFavorite
        case jumpToQueueIndex
        case moveQueueItem
        case removeQueueItem
        case clearQueue
        case setOutputDevice
        case setBitPerfect
        case setHogMode
    }

    init(action: Action) {
        switch action {
        case .seek(let fraction):
            self.action = .seek(fraction: RemoteStateSnapshot.clampUnit(fraction))
        case .setVolume(let value):
            self.action = .setVolume(value: RemoteStateSnapshot.clampUnit(value))
        default:
            self.action = action
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        guard type == "command" else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Expected message type \"command\"."
            )
        }

        let actionName = try container.decode(ActionName.self, forKey: .action)
        switch actionName {
        case .togglePlay:
            self.action = .togglePlay
        case .next:
            self.action = .next
        case .previous:
            self.action = .previous
        case .seek:
            let rawFraction = try container.decode(Double.self, forKey: .fraction)
            guard rawFraction.isFinite else {
                throw DecodingError.dataCorruptedError(
                    forKey: .fraction,
                    in: container,
                    debugDescription: "Seek fraction must be a finite number."
                )
            }
            self.action = .seek(fraction: RemoteStateSnapshot.clampUnit(rawFraction))
        case .setVolume:
            let rawValue = try container.decode(Double.self, forKey: .value)
            guard rawValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    forKey: .value,
                    in: container,
                    debugDescription: "Volume value must be a finite number."
                )
            }
            self.action = .setVolume(value: RemoteStateSnapshot.clampUnit(rawValue))
        case .toggleMute:
            self.action = .toggleMute
        case .setShuffle:
            let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            self.action = .setShuffle(enabled: enabled)
        case .cycleRepeat:
            self.action = .cycleRepeat
        case .toggleFavorite:
            self.action = .toggleFavorite
        case .jumpToQueueIndex:
            let index = try container.decode(Int.self, forKey: .index)
            self.action = .jumpToQueueIndex(index: index)
        case .moveQueueItem:
            let from = try container.decode(Int.self, forKey: .from)
            let to = try container.decode(Int.self, forKey: .to)
            self.action = .moveQueueItem(from: from, to: to)
        case .removeQueueItem:
            let id = try container.decode(String.self, forKey: .id)
            self.action = .removeQueueItem(id: id)
        case .clearQueue:
            self.action = .clearQueue
        case .setOutputDevice:
            let uid = try container.decode(String.self, forKey: .uid)
            self.action = .setOutputDevice(uid: uid)
        case .setBitPerfect:
            let enabled = try container.decode(Bool.self, forKey: .enabled)
            self.action = .setBitPerfect(enabled: enabled)
        case .setHogMode:
            let enabled = try container.decode(Bool.self, forKey: .enabled)
            self.action = .setHogMode(enabled: enabled)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("command", forKey: .type)

        switch action {
        case .togglePlay:
            try container.encode(ActionName.togglePlay, forKey: .action)
        case .next:
            try container.encode(ActionName.next, forKey: .action)
        case .previous:
            try container.encode(ActionName.previous, forKey: .action)
        case .seek(let fraction):
            try container.encode(ActionName.seek, forKey: .action)
            try container.encode(RemoteStateSnapshot.clampUnit(fraction), forKey: .fraction)
        case .setVolume(let value):
            try container.encode(ActionName.setVolume, forKey: .action)
            try container.encode(RemoteStateSnapshot.clampUnit(value), forKey: .value)
        case .toggleMute:
            try container.encode(ActionName.toggleMute, forKey: .action)
        case .setShuffle(let enabled):
            try container.encode(ActionName.setShuffle, forKey: .action)
            try container.encodeIfPresent(enabled, forKey: .enabled)
        case .cycleRepeat:
            try container.encode(ActionName.cycleRepeat, forKey: .action)
        case .toggleFavorite:
            try container.encode(ActionName.toggleFavorite, forKey: .action)
        case .jumpToQueueIndex(let index):
            try container.encode(ActionName.jumpToQueueIndex, forKey: .action)
            try container.encode(index, forKey: .index)
        case .moveQueueItem(let from, let to):
            try container.encode(ActionName.moveQueueItem, forKey: .action)
            try container.encode(from, forKey: .from)
            try container.encode(to, forKey: .to)
        case .removeQueueItem(let id):
            try container.encode(ActionName.removeQueueItem, forKey: .action)
            try container.encode(id, forKey: .id)
        case .clearQueue:
            try container.encode(ActionName.clearQueue, forKey: .action)
        case .setOutputDevice(let uid):
            try container.encode(ActionName.setOutputDevice, forKey: .action)
            try container.encode(uid, forKey: .uid)
        case .setBitPerfect(let enabled):
            try container.encode(ActionName.setBitPerfect, forKey: .action)
            try container.encode(enabled, forKey: .enabled)
        case .setHogMode(let enabled):
            try container.encode(ActionName.setHogMode, forKey: .action)
            try container.encode(enabled, forKey: .enabled)
        }
    }
}
