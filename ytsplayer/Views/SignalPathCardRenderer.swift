// SignalPathCardRenderer.swift
// ytsplayer
//
// Renders and exports a Retina dark/glass share card summarizing the live
// CoreAudio HAL signal path for pasting or saving as a PNG image.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum SignalPathFormatting {
    static func formatSampleRate(_ hz: Double) -> String {
        guard hz > 0 else { return "–" }
        let kHz = hz / 1000.0
        if abs(kHz - kHz.rounded()) < 0.01 {
            return "\(Int(kHz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", kHz)
    }

    static func loadCachedArtwork(path: String?) -> NSImage? {
        guard let path, !path.isEmpty,
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
            return nil
        }
        let fileURL = cacheDir.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return NSImage(contentsOf: fileURL)
    }

    static func formatBitrate(_ bps: Int?) -> String? {
        guard let bps, bps > 0 else { return nil }
        let kbps = Int((Double(bps) / 1000.0).rounded())
        return kbps > 0 ? "\(kbps) kbps" : nil
    }
}

/// Shared signal path snapshot builder consumed by the Mac popover, Share Card PNG, and Remote API.
struct SignalPathDetails: Equatable, Sendable {
    let qualityTitle: String
    let qualitySubtitle: String
    let isHiRes: Bool
    let isBitPerfect: Bool
    let isHogMode: Bool
    let dspActive: Bool
    let dspEngineActive: Bool
    let sourceFormat: String
    let trackDetail: String
    let gaplessLabel: String
    let decoderName: String
    let resamplerLabel: String
    let halRateSummary: String
    let ratioBadge: String?
    let clockRateLabel: String
    let dspSummary: String
    let dspFormatLabel: String
    let equalizerDetail: String
    let crossfeedDetail: String
    let replayGainDetail: String
    let volumeDetail: String
    let buffersLabel: String
    let latencyLabel: String
    let outputModeLabel: String
    let outputFormatLabel: String
    let transportLabel: String
    let deviceName: String
    let isMultichannel: Bool
    let spatialMode: String?
    let spatialGainTrim: String?
    let codecName: String?
    let channelLayout: String?
    let isAtmosJOC: Bool
    let spatialOutputLabel: String?

    init(
        qualityTitle: String,
        qualitySubtitle: String,
        isHiRes: Bool,
        isBitPerfect: Bool,
        isHogMode: Bool,
        dspActive: Bool,
        dspEngineActive: Bool,
        sourceFormat: String,
        trackDetail: String,
        gaplessLabel: String,
        decoderName: String,
        resamplerLabel: String,
        halRateSummary: String,
        ratioBadge: String?,
        clockRateLabel: String,
        dspSummary: String,
        dspFormatLabel: String,
        equalizerDetail: String,
        crossfeedDetail: String,
        replayGainDetail: String,
        volumeDetail: String,
        buffersLabel: String,
        latencyLabel: String,
        outputModeLabel: String,
        outputFormatLabel: String,
        transportLabel: String,
        deviceName: String,
        isMultichannel: Bool = false,
        spatialMode: String? = nil,
        spatialGainTrim: String? = nil,
        codecName: String? = nil,
        channelLayout: String? = nil,
        isAtmosJOC: Bool = false,
        spatialOutputLabel: String? = nil
    ) {
        self.qualityTitle = qualityTitle
        self.qualitySubtitle = qualitySubtitle
        self.isHiRes = isHiRes
        self.isBitPerfect = isBitPerfect
        self.isHogMode = isHogMode
        self.dspActive = dspActive
        self.dspEngineActive = dspEngineActive
        self.sourceFormat = sourceFormat
        self.trackDetail = trackDetail
        self.gaplessLabel = gaplessLabel
        self.decoderName = decoderName
        self.resamplerLabel = resamplerLabel
        self.halRateSummary = halRateSummary
        self.ratioBadge = ratioBadge
        self.clockRateLabel = clockRateLabel
        self.dspSummary = dspSummary
        self.dspFormatLabel = dspFormatLabel
        self.equalizerDetail = equalizerDetail
        self.crossfeedDetail = crossfeedDetail
        self.replayGainDetail = replayGainDetail
        self.volumeDetail = volumeDetail
        self.buffersLabel = buffersLabel
        self.latencyLabel = latencyLabel
        self.outputModeLabel = outputModeLabel
        self.outputFormatLabel = outputFormatLabel
        self.transportLabel = transportLabel
        self.deviceName = deviceName
        self.isMultichannel = isMultichannel
        self.spatialMode = spatialMode
        self.spatialGainTrim = spatialGainTrim
        self.codecName = codecName
        self.channelLayout = channelLayout
        self.isAtmosJOC = isAtmosJOC
        self.spatialOutputLabel = spatialOutputLabel
    }

    @MainActor
    static func from(
        playbackVM: PlaybackViewModel,
        replayGainMode: String = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off",
        isGaplessEnabled: Bool = (UserDefaults.standard.object(forKey: "isGaplessEnabled") as? Bool) ?? true
    ) -> SignalPathDetails {
        let track = playbackVM.currentTrack

        // Spatial / Multichannel pipeline path
        if let track, playbackVM.activeAudioPlaybackMode != .stereoBitPerfect {
            let mode = playbackVM.activeAudioPlaybackMode
            let ext = (track.filePath as NSString).pathExtension.lowercased()
            let codecDisplay = track.codecName?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false ? track.codecName! : (ext.isEmpty ? "AUDIO" : ext.uppercased())
            let sourceRateHz = Double(playbackVM.activeSampleRateValue > 0 ? playbackVM.activeSampleRateValue : track.sampleRate)
            let rateStr = SignalPathFormatting.formatSampleRate(sourceRateHz)
            let layout = playbackVM.spatialChannelLayoutLabel ?? "\(track.channels) ch"
            let bitrateStr = SignalPathFormatting.formatBitrate(track.bitrate)
            let sourceParts = [codecDisplay, rateStr, layout, bitrateStr].compactMap { $0 }.filter { !$0.isEmpty }
            let sourceLine = sourceParts.joined(separator: " · ")

            let outputRateHz = playbackVM.spatialOutputSampleRate > 0 ? playbackVM.spatialOutputSampleRate : sourceRateHz
            let outRateStr = SignalPathFormatting.formatSampleRate(outputRateHz)
            let outTypeLabel = playbackVM.spatialOutputTypeLabel
            let isAtmosAV = playbackVM.isAppleAtmosActive
            let isDiscrete = (mode == .discreteSurround)
            let isSpatial = (mode == .spatialBinaural)
            let rendererLabel: String
            if isAtmosAV {
                rendererLabel = "System Spatial Route (AVPlayer)"
            } else if isDiscrete {
                rendererLabel = "Direct Multichannel LPCM Pass-Through"
            } else if isSpatial {
                switch playbackVM.spatialMode {
                case .movie: rendererLabel = "Apple AUSpatialMixer (Movie)"
                case .dryStudio: rendererLabel = "Apple AUSpatialMixer (Dry Studio · No Reverb)"
                case .default, .off: rendererLabel = "Apple AUSpatialMixer (Default)"
                }
            } else {
                rendererLabel = "ITU-R BS.775 Downmix"
            }

            let latencySeconds = playbackVM.spatialLatencySeconds
            let latencyLabel = latencySeconds > 0
                ? String(format: "%.1f ms", latencySeconds * 1000.0)
                : "–"

            let rawDeviceName = playbackVM.currentDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceName = rawDeviceName.isEmpty ? "System Output" : rawDeviceName
            let telemetry = playbackVM.halEngine.currentOutputTelemetry(
                sampleRateHz: outputRateHz > 0 ? outputRateHz : 48_000
            )
            let gainTrimLabel = playbackVM.spatialGainTrim.displayName
            let isResampling = !isAtmosAV && abs(sourceRateHz - outputRateHz) > 1.0
            let rateTransition = "\(rateStr) → \(outRateStr)"
            let ratioBadge: String = isResampling ? rateTransition : "1:1"
            let resamplerLine: String = isResampling
                ? "\(rateTransition) (\(isSpatial ? "AUSpatialMixer" : (isDiscrete ? "AUHAL" : "Linear")))"
                : "Native 1:1 (\(outRateStr))"

            let qualityTitle = isAtmosAV ? "System Spatial Route (AVPlayer)" : mode.displayName
            let qualitySubtitle: String = {
                if isAtmosAV { return "macOS system policy controls height rendering" }
                if isDiscrete { return "Untouched \(layout) LPCM direct to \(deviceName)" }
                if isSpatial { return playbackVM.spatialMode == .dryStudio ? "Dry HRTF · No Reverb · \(outTypeLabel)" : "Generic HRTF · \(outTypeLabel)" }
                return "ITU-R BS.775 2.0 downmix with soft peak limiter"
            }()
            let outputChannelLabel = isDiscrete ? "\(layout) LPCM" : "Stereo"
            let baseDecoderName = isAtmosAV
                ? "AVPlayer System Atmos Decoder"
                : (ext == "flac" ? "libFLAC Multichannel Decoder" : "CoreAudio Multichannel Decoder")
            let multichannelDecoderName = track.isCloudTrack
                ? "pCloud Stream → \(isAtmosAV ? "AVPlayer Atmos" : (ext == "flac" ? "libFLAC Multichannel" : "CoreAudio Multichannel"))"
                : baseDecoderName

            return SignalPathDetails(
                qualityTitle: qualityTitle,
                qualitySubtitle: qualitySubtitle,
                isHiRes: track.bitDepth >= 24 || track.sampleRate >= 96000,
                isBitPerfect: false,
                isHogMode: false,
                dspActive: isSpatial || isAtmosAV,
                dspEngineActive: true,
                sourceFormat: sourceLine,
                trackDetail: sourceLine,
                gaplessLabel: track.isAtmosJOC ? "ATMOS JOC · Bed Core Decode" : "Multichannel Stream",
                decoderName: multichannelDecoderName,
                resamplerLabel: resamplerLine,
                halRateSummary: isResampling ? rateTransition : "Native \(outRateStr)",
                ratioBadge: ratioBadge,
                clockRateLabel: outputRateHz > 0 ? String(format: "%.1f kHz", outputRateHz / 1000.0) : "Standby",
                dspSummary: "\(rendererLabel) · Gain Trim \(gainTrimLabel) · EQ/Crossfeed/ReplayGain: Bypassed (Spatial)",
                dspFormatLabel: (isSpatial && !isAtmosAV && playbackVM.spatialMode != .dryStudio)
                    ? "\(rendererLabel) · Generic HRTF"
                    : rendererLabel,
                equalizerDetail: "Bypassed (Spatial)",
                crossfeedDetail: "Bypassed (Spatial)",
                replayGainDetail: "Bypassed (Spatial)",
                volumeDetail: isDiscrete
                    ? "Gain Trim \(gainTrimLabel) · Discrete LPCM"
                    : (isAtmosAV ? "AVPlayer Master Volume" : "Gain Trim \(gainTrimLabel) · \(isSpatial ? "Generic HRTF" : "Soft Limiter")"),
                buffersLabel: isAtmosAV ? "AVPlayer System Buffer" : "Planar Float32 Ring · \(outTypeLabel)",
                latencyLabel: latencyLabel,
                outputModeLabel: isDiscrete
                    ? "\(outTypeLabel) · \(layout) Discrete"
                    : "\(outTypeLabel) · \(outputChannelLabel)",
                outputFormatLabel: isResampling
                    ? "\(deviceName) · \(rateTransition) · \(outputChannelLabel)"
                    : "\(deviceName) · \(outRateStr) · \(outputChannelLabel)",
                transportLabel: telemetry.transportLabel,
                deviceName: deviceName,
                isMultichannel: true,
                spatialMode: playbackVM.spatialMode.rawValue,
                spatialGainTrim: playbackVM.spatialGainTrim.rawValue,
                codecName: track.codecName,
                channelLayout: layout,
                isAtmosJOC: track.isAtmosJOC,
                spatialOutputLabel: outTypeLabel
            )
        }
        let activeReplayGain = playbackVM.isBitPerfect ? nil : playbackVM.activeReplayGainDB
        let dspEngineActive = playbackVM.eqEnabled || playbackVM.crossfeedEnabled
        let anyDSPActive = dspEngineActive
            || activeReplayGain != nil
            || (!playbackVM.isBitPerfect && playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999)

        let qualityTitle: String
        let qualitySubtitle: String
        if track == nil {
            qualityTitle = "Signal Path Idle"
            qualitySubtitle = "Play a track to inspect live audio routing"
        } else if playbackVM.currentDownsampleRatio > 1 {
            qualityTitle = "Downsampled Output"
            qualitySubtitle = "Integer \(playbackVM.currentDownsampleRatio):1 decimation to match DAC clock"
        } else if dspEngineActive || activeReplayGain != nil {
            qualityTitle = "Enhanced (32-Bit DSP)"
            qualitySubtitle = "Float32 processing pipeline before DAC output"
        } else if playbackVM.isBitPerfect {
            qualityTitle = "Lossless · Bit-Perfect"
            qualitySubtitle = "1:1 direct stream to CoreAudio HAL"
        } else if playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            qualityTitle = "Enhanced (32-Bit DSP)"
            qualitySubtitle = "Float32 gain attenuation before DAC output"
        } else {
            qualityTitle = "Lossless Signal Path"
            qualitySubtitle = "Bit-accurate decode via CoreAudio mixer"
        }

        let sourceFormat: String
        let trackDetail: String
        let isHiRes: Bool
        let decoderName: String
        if let track {
            let ext = (track.filePath as NSString).pathExtension.lowercased()
            let formatLabel = ext.isEmpty ? "AUDIO" : ext.uppercased()
            let rate = SignalPathFormatting.formatSampleRate(Double(track.sampleRate))
            let depth = track.bitDepth > 0 ? "\(track.bitDepth)-bit" : ""
            let channels = track.channels == 2 ? "2 ch" : "\(track.channels) ch"
            let bitrateStr = SignalPathFormatting.formatBitrate(track.bitrate)
            sourceFormat = [formatLabel, rate, depth, track.channels == 2 ? "Stereo" : "\(track.channels)ch"]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            trackDetail = [formatLabel, depth, rate, bitrateStr, channels]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            isHiRes = track.bitDepth >= 24 || track.sampleRate >= 96000
            let baseDecoderName = ext == "flac" ? "libFLAC Native Decoder" : "CoreAudio ExtAudioFile"
            decoderName = track.isCloudTrack
                ? "pCloud Stream → \(ext == "flac" ? "libFLAC" : "CoreAudio Decoder")"
                : baseDecoderName
        } else {
            sourceFormat = "No track playing"
            trackDetail = "No track playing"
            isHiRes = false
            decoderName = "Standby"
        }

        let gaplessLabel: String
        if !isGaplessEnabled {
            gaplessLabel = "Gapless Off"
        } else if playbackVM.isGaplessEnqueued {
            gaplessLabel = "Gapless Enqueued"
        } else {
            gaplessLabel = "Gapless Enabled"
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
        if let rgDB = activeReplayGain {
            let rgPrefix = replayGainMode == "album" ? "Album" : "Track"
            dspParts.append("\(rgPrefix) \(String(format: "%+.1f dB", rgDB))")
        }
        if !playbackVM.isBitPerfect && playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            let pct = Int((playbackVM.volume * 100).rounded())
            dspParts.append("SW Gain \(pct)%")
        }
        let dspSummary = dspParts.isEmpty ? "Bypassed (Bit-Transparent)" : dspParts.joined(separator: " · ")
        let dspFormatLabel = anyDSPActive ? "32-bit Float Active" : "Bypassed (Bit-Transparent)"

        let equalizerDetail: String
        if playbackVM.eqEnabled {
            let preampText = String(format: "%+.1f dB", playbackVM.eqPreampDB)
            equalizerDetail = "10-Band · \(playbackVM.activeEQPresetName) · Preamp \(preampText)"
        } else {
            equalizerDetail = "Off (10-Band 31.5Hz – 16kHz)"
        }

        let crossfeedDetail = playbackVM.crossfeedEnabled ? "Bauer Crossfeed On" : "Off"

        let replayGainDetail: String
        if playbackVM.isBitPerfect && (playbackVM.activeReplayGainDB != nil || replayGainMode != "off") {
            replayGainDetail = "Bypassed (Bit-Perfect)"
        } else if let rgDB = activeReplayGain {
            let modeLabel = replayGainMode == "album" ? "Album Gain" : "Track Gain"
            replayGainDetail = "\(modeLabel) (\(String(format: "%+.2f dB", rgDB)))"
        } else if replayGainMode == "off" {
            replayGainDetail = "Off"
        } else {
            replayGainDetail = "\(replayGainMode.capitalized) (No Track Tag)"
        }

        let pct = Int((playbackVM.volume * 100).rounded())
        let volumeDetail: String
        if playbackVM.isBitPerfect {
            if playbackVM.hasHardwareVolume && !playbackVM.isHogMode {
                volumeDetail = "Hardware DAC (\(pct)%)"
            } else {
                volumeDetail = "Fixed 100% (Bit-Perfect Bypass)"
            }
        } else if playbackVM.usesSoftwareVolume {
            volumeDetail = "Software 32-bit Float (\(pct)%)"
        } else {
            volumeDetail = "Hardware DAC (\(pct)%)"
        }

        let halRateSummary: String
        let ratioBadge: String?
        let resamplerLabel: String
        let effectiveRateHz: Double
        if track != nil && playbackVM.currentSampleRate > 0 {
            let sourceRate = Double(playbackVM.currentSampleRate)
            let hwRate = playbackVM.currentHardwareSampleRate > 0 ? playbackVM.currentHardwareSampleRate : sourceRate
            effectiveRateHz = hwRate
            if playbackVM.currentDownsampleRatio > 1 {
                let transition = "\(SignalPathFormatting.formatSampleRate(sourceRate)) → \(SignalPathFormatting.formatSampleRate(hwRate))"
                halRateSummary = transition
                ratioBadge = "\(playbackVM.currentDownsampleRatio):1"
                resamplerLabel = "Integer \(playbackVM.currentDownsampleRatio):1 · \(transition)"
            } else {
                let hwStr = SignalPathFormatting.formatSampleRate(hwRate)
                halRateSummary = "Native \(hwStr)"
                ratioBadge = "1:1"
                resamplerLabel = "Native 1:1 (\(hwStr) · Bypassed)"
            }
        } else if playbackVM.currentHardwareSampleRate > 0 {
            effectiveRateHz = playbackVM.currentHardwareSampleRate
            let hwStr = SignalPathFormatting.formatSampleRate(effectiveRateHz)
            halRateSummary = "\(hwStr) HAL"
            ratioBadge = nil
            resamplerLabel = track == nil ? "Standby (\(hwStr) Clock)" : "Native 1:1 (\(hwStr))"
        } else {
            effectiveRateHz = 0
            halRateSummary = "Standby"
            ratioBadge = nil
            resamplerLabel = "Standby"
        }

        let clockRateLabel = effectiveRateHz > 0
            ? String(format: "%.1f kHz", effectiveRateHz / 1000.0)
            : "Standby"

        let telemetry = playbackVM.halEngine.currentOutputTelemetry(
            sampleRateHz: effectiveRateHz > 0 ? effectiveRateHz : 44_100
        )

        var bufParts: [String] = []
        if telemetry.bufferFrameSize > 0 {
            bufParts.append("HAL \(telemetry.bufferFrameSize) frames (\(String(format: "%.1f", telemetry.bufferMs)) ms)")
        }
        if telemetry.ringBufferCapacitySeconds > 0 {
            bufParts.append("Ring \(String(format: "%.1f", telemetry.ringBufferBufferedSeconds))s / \(Int(telemetry.ringBufferCapacitySeconds.rounded()))s")
        }
        let buffersLabel = bufParts.isEmpty ? "Standby" : bufParts.joined(separator: " · ")

        let latencyLabel = telemetry.latencyMs > 0
            ? String(format: "%.1f ms (%u frames)", telemetry.latencyMs, telemetry.latencyFrames)
            : "–"

        let outputModeLabel = playbackVM.isHogMode ? "Exclusive Hog Mode" : "CoreAudio Shared HAL"

        let hwBitStr: String
        if telemetry.physicalBitDepth > 0 {
            hwBitStr = "\(telemetry.physicalBitDepth)-bit \(telemetry.physicalIsFloat ? "Float" : "Int")"
        } else {
            hwBitStr = ""
        }
        let rateStr = effectiveRateHz > 0 ? SignalPathFormatting.formatSampleRate(effectiveRateHz) : "Standby"
        let outputFormatLabel: String
        if track != nil && !hwBitStr.isEmpty {
            if anyDSPActive {
                outputFormatLabel = "32-bit Float → \(hwBitStr) · \(rateStr)"
            } else {
                outputFormatLabel = "\(hwBitStr) · \(rateStr)"
            }
        } else if !hwBitStr.isEmpty {
            outputFormatLabel = "\(hwBitStr) · \(rateStr)"
        } else {
            outputFormatLabel = rateStr
        }

        let rawDeviceName = playbackVM.currentDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawDeviceName.isEmpty ? "System Output" : rawDeviceName

        return SignalPathDetails(
            qualityTitle: qualityTitle,
            qualitySubtitle: qualitySubtitle,
            isHiRes: isHiRes,
            isBitPerfect: playbackVM.isBitPerfect,
            isHogMode: playbackVM.isHogMode,
            dspActive: anyDSPActive,
            dspEngineActive: dspEngineActive,
            sourceFormat: sourceFormat,
            trackDetail: trackDetail,
            gaplessLabel: gaplessLabel,
            decoderName: decoderName,
            resamplerLabel: resamplerLabel,
            halRateSummary: halRateSummary,
            ratioBadge: ratioBadge,
            clockRateLabel: clockRateLabel,
            dspSummary: dspSummary,
            dspFormatLabel: dspFormatLabel,
            equalizerDetail: equalizerDetail,
            crossfeedDetail: crossfeedDetail,
            replayGainDetail: replayGainDetail,
            volumeDetail: volumeDetail,
            buffersLabel: buffersLabel,
            latencyLabel: latencyLabel,
            outputModeLabel: outputModeLabel,
            outputFormatLabel: outputFormatLabel,
            transportLabel: telemetry.transportLabel,
            deviceName: deviceName
        )
    }
}

struct SignalPathCardSnapshot {
    let trackTitle: String
    let artistName: String
    let albumTitle: String?
    let artworkImage: NSImage?
    let statusTitle: String
    let statusIcon: String
    let statusColor: Color
    let isHiRes: Bool
    let isBitPerfect: Bool
    let isHogMode: Bool
    let sourceFormat: String
    let sourceBadge: String?
    let decoderName: String
    let resamplerLabel: String
    let dspSummary: String
    let dspFormatLabel: String
    let equalizerDetail: String
    let crossfeedDetail: String
    let replayGainDetail: String
    let volumeDetail: String
    let buffersLabel: String
    let dspActive: Bool
    let halRateSummary: String
    let halRatioBadge: String?
    let clockRateLabel: String
    let outputModeLabel: String
    let outputFormatSummary: String
    let latencyLabel: String
    let transportLabel: String
    let gaplessLabel: String
    let outputDeviceName: String
    let isMultichannel: Bool
    let isAtmosJOC: Bool
    let codecName: String?
    let channelLayout: String?
    let spatialMode: String?
    let sampleRateHz: Double
    let bitDepth: Int
    let channels: Int
    let eqEnabled: Bool
    let crossfeedEnabled: Bool
    let bufferFrames: UInt32
    let isSpatialActive: Bool
    let isAppleAtmosActive: Bool

    init(
        trackTitle: String,
        artistName: String,
        albumTitle: String? = nil,
        artworkImage: NSImage? = nil,
        statusTitle: String = "Lossless · Bit-Perfect",
        statusIcon: String = "checkmark.seal.fill",
        statusColor: Color = Color(red: 0.78, green: 0.52, blue: 1.0),
        isHiRes: Bool = false,
        isBitPerfect: Bool = true,
        isHogMode: Bool = false,
        sourceFormat: String = "FLAC · 24-bit · 96 kHz · 2931 kbps · 2 ch",
        sourceBadge: String? = "HI-RES",
        decoderName: String = "libFLAC Native Decoder",
        resamplerLabel: String = "Native 1:1 (96 kHz · Bypassed)",
        dspSummary: String = "Bypassed (Bit-Transparent)",
        dspFormatLabel: String = "Bypassed (Bit-Transparent)",
        equalizerDetail: String = "Off (10-Band 31.5Hz – 16kHz)",
        crossfeedDetail: String = "Off",
        replayGainDetail: String = "Off",
        volumeDetail: String = "Fixed 100% (Bit-Perfect Bypass)",
        buffersLabel: String = "Standby",
        dspActive: Bool = false,
        halRateSummary: String = "Native 96 kHz",
        halRatioBadge: String? = "1:1",
        clockRateLabel: String = "96.0 kHz",
        outputModeLabel: String = "CoreAudio Shared HAL",
        outputFormatSummary: String = "24-bit Int · 96 kHz",
        latencyLabel: String = "–",
        transportLabel: String = "CoreAudio HAL",
        gaplessLabel: String = "Gapless Enabled",
        outputDeviceName: String = "MacBook Pro Speakers",
        isMultichannel: Bool = false,
        isAtmosJOC: Bool = false,
        codecName: String? = nil,
        channelLayout: String? = nil,
        spatialMode: String? = nil,
        sampleRateHz: Double = 0,
        bitDepth: Int = 0,
        channels: Int = 2,
        eqEnabled: Bool = false,
        crossfeedEnabled: Bool = false,
        bufferFrames: UInt32 = 0,
        isSpatialActive: Bool = false,
        isAppleAtmosActive: Bool = false
    ) {
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.artworkImage = artworkImage
        self.statusTitle = statusTitle
        self.statusIcon = statusIcon
        self.statusColor = statusColor
        self.isHiRes = isHiRes
        self.isBitPerfect = isBitPerfect
        self.isHogMode = isHogMode
        self.sourceFormat = sourceFormat
        self.sourceBadge = sourceBadge
        self.decoderName = decoderName
        self.resamplerLabel = resamplerLabel
        self.dspSummary = dspSummary
        self.dspFormatLabel = dspFormatLabel
        self.equalizerDetail = equalizerDetail
        self.crossfeedDetail = crossfeedDetail
        self.replayGainDetail = replayGainDetail
        self.volumeDetail = volumeDetail
        self.buffersLabel = buffersLabel
        self.dspActive = dspActive
        self.halRateSummary = halRateSummary
        self.halRatioBadge = halRatioBadge
        self.clockRateLabel = clockRateLabel
        self.outputModeLabel = outputModeLabel
        self.outputFormatSummary = outputFormatSummary
        self.latencyLabel = latencyLabel
        self.transportLabel = transportLabel
        self.gaplessLabel = gaplessLabel
        self.outputDeviceName = outputDeviceName
        self.isMultichannel = isMultichannel
        self.isAtmosJOC = isAtmosJOC
        self.codecName = codecName
        self.channelLayout = channelLayout
        self.spatialMode = spatialMode
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.channels = channels
        self.eqEnabled = eqEnabled
        self.crossfeedEnabled = crossfeedEnabled
        self.bufferFrames = bufferFrames
        self.isSpatialActive = isSpatialActive
        self.isAppleAtmosActive = isAppleAtmosActive
    }

    @MainActor
    static func from(
        playbackVM: PlaybackViewModel,
        replayGainMode: String = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off"
    ) -> SignalPathCardSnapshot {
        let track = playbackVM.currentTrack
        let artwork = SignalPathFormatting.loadCachedArtwork(path: track?.albumArtworkPath)
        let details = SignalPathDetails.from(playbackVM: playbackVM, replayGainMode: replayGainMode)

        let statusIcon: String
        let statusColor: Color
        if track == nil {
            statusIcon = "waveform"
            statusColor = .secondary
        } else if details.isMultichannel {
            statusIcon = playbackVM.activeAudioPlaybackMode == .spatialBinaural ? "headphones" : "hifispeaker.2.fill"
            statusColor = Color(red: 0.78, green: 0.52, blue: 1.0)
        } else if playbackVM.currentDownsampleRatio > 1 {
            statusIcon = "arrow.down.right.circle.fill"
            statusColor = Color(red: 0.78, green: 0.52, blue: 1.0)
        } else if details.dspActive {
            statusIcon = "slider.horizontal.3"
            statusColor = Color(red: 0.78, green: 0.52, blue: 1.0)
        } else if details.isBitPerfect {
            statusIcon = "checkmark.seal.fill"
            statusColor = Color(red: 0.78, green: 0.52, blue: 1.0)
        } else {
            statusIcon = "checkmark.seal.fill"
            statusColor = Color(red: 0.78, green: 0.52, blue: 1.0)
        }

        let sourceBadge: String?
        if track == nil {
            sourceBadge = nil
        } else if details.isAtmosJOC {
            sourceBadge = "ATMOS"
        } else if details.isMultichannel, let layout = details.channelLayout {
            sourceBadge = layout
        } else {
            sourceBadge = details.isHiRes ? "HI-RES" : "LOSSLESS"
        }

        let effectiveRateHz: Double = {
            if let track {
                let active = playbackVM.activeSampleRateValue > 0 ? playbackVM.activeSampleRateValue : track.sampleRate
                return Double(active)
            }
            return playbackVM.currentHardwareSampleRate
        }()
        let hwRateForTel = effectiveRateHz > 0 ? effectiveRateHz : 48_000
        let telemetry = playbackVM.halEngine.currentOutputTelemetry(sampleRateHz: hwRateForTel)
        let ext = track.map { ($0.filePath as NSString).pathExtension.uppercased() } ?? nil
        let resolvedCodec: String? = {
            if let c = details.codecName?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                return c.uppercased()
            }
            return (ext?.isEmpty == false) ? ext : nil
        }()

        return SignalPathCardSnapshot(
            trackTitle: track?.title ?? "YM Pro Audio Engine",
            artistName: track?.artistName ?? (track == nil ? "Ready for Bit-Perfect Playback" : "Unknown Artist"),
            albumTitle: track?.albumTitle,
            artworkImage: artwork,
            statusTitle: details.qualityTitle,
            statusIcon: statusIcon,
            statusColor: statusColor,
            isHiRes: details.isHiRes,
            isBitPerfect: details.isBitPerfect,
            isHogMode: details.isHogMode,
            sourceFormat: details.trackDetail,
            sourceBadge: sourceBadge,
            decoderName: details.decoderName,
            resamplerLabel: details.resamplerLabel,
            dspSummary: details.dspSummary,
            dspFormatLabel: details.dspFormatLabel,
            equalizerDetail: details.equalizerDetail,
            crossfeedDetail: details.crossfeedDetail,
            replayGainDetail: details.replayGainDetail,
            volumeDetail: details.volumeDetail,
            buffersLabel: details.buffersLabel,
            dspActive: details.dspActive,
            halRateSummary: details.halRateSummary,
            halRatioBadge: details.ratioBadge,
            clockRateLabel: details.clockRateLabel,
            outputModeLabel: details.outputModeLabel,
            outputFormatSummary: details.outputFormatLabel,
            latencyLabel: details.latencyLabel,
            transportLabel: details.transportLabel,
            gaplessLabel: details.gaplessLabel,
            outputDeviceName: details.deviceName,
            isMultichannel: details.isMultichannel,
            isAtmosJOC: details.isAtmosJOC,
            codecName: resolvedCodec,
            channelLayout: details.channelLayout,
            spatialMode: details.spatialMode,
            sampleRateHz: effectiveRateHz,
            bitDepth: playbackVM.currentBitDepth > 0 ? playbackVM.currentBitDepth : (track?.bitDepth ?? 0),
            channels: track?.channels ?? 2,
            eqEnabled: playbackVM.eqEnabled,
            crossfeedEnabled: playbackVM.crossfeedEnabled,
            bufferFrames: telemetry.bufferFrameSize,
            isSpatialActive: playbackVM.isSpatialActive,
            isAppleAtmosActive: playbackVM.isAppleAtmosActive
        )
    }
}

@MainActor
struct SignalPathCardView: View {
    let snapshot: SignalPathCardSnapshot

    // Single restrained studio accent; all other chrome uses matte graphite & silver-white
    private let singleAccent = Color(red: 0.78, green: 0.56, blue: 1.0)
    private let cardSurface = Color.white.opacity(0.032)
    private let cardBorder = Color.white.opacity(0.10)
    private let hairline = Color.white.opacity(0.08)

    private var isIdle: Bool {
        snapshot.trackTitle == "YM Pro Audio Engine" && snapshot.sourceFormat.localizedCaseInsensitiveContains("No track")
    }

    private var isSpatialHighlighted: Bool {
        snapshot.isSpatialActive || snapshot.isAppleAtmosActive || (snapshot.isMultichannel && snapshot.dspActive)
    }

    var body: some View {
        ZStack {
            // Matte studio obsidian backdrop (no multi-color neon blobs)
            LinearGradient(
                colors: [
                    Color(red: 0.055, green: 0.057, blue: 0.072),
                    Color(red: 0.038, green: 0.040, blue: 0.052)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Main instrumentation chassis
            VStack(alignment: .leading, spacing: 15) {
                headerRow
                schematicSummaryCard
                specTableSection
                modePillsRow
                Spacer(minLength: 0)
                rowDivider
                footerRow
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                Color(red: 0.082, green: 0.085, blue: 0.106),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
            .padding(14)
        }
        .frame(width: SignalPathCardExporter.cardSize.width, height: SignalPathCardExporter.cardSize.height)
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 14) {
            artworkThumbnail

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("AUDIO SIGNAL PATH")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(Color.white.opacity(0.52))

                    Spacer(minLength: 4)

                    statusChip
                }

                Text(snapshot.trackTitle)
                    .font(.system(size: 17.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(subtitleLine)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var subtitleLine: String {
        if let album = snapshot.albumTitle, !album.isEmpty {
            return "\(snapshot.artistName) · \(album)"
        }
        return snapshot.artistName
    }

    private var artworkThumbnail: some View {
        Group {
            if let artworkImage = snapshot.artworkImage {
                Image(nsImage: artworkImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .padding(10)
            }
        }
        .frame(width: 66, height: 66)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.9)
        )
    }

    private var statusChip: some View {
        let active = !isIdle
        return HStack(spacing: 5) {
            Circle()
                .fill(active ? singleAccent : Color.white.opacity(0.35))
                .frame(width: 5.5, height: 5.5)
            Text(snapshot.statusTitle.uppercased())
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(0.45)
                .foregroundStyle(active ? Color.white.opacity(0.92) : Color.white.opacity(0.55))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            (active ? singleAccent.opacity(0.14) : cardSurface),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(active ? singleAccent.opacity(0.38) : cardBorder, lineWidth: 0.75)
        )
    }

    // MARK: - Top Telemetry & Node Schematic Card

    private var schematicSummaryCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(primarySampleRateText)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)

                if let bitText = primaryBitDepthText {
                    Text(bitText)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.56))
                }

                Text(primaryChannelText)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.76))

                Spacer(minLength: 4)

                clockStatusView
            }

            schematicNodeChain
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(cardBorder, lineWidth: 0.85)
        )
    }

    private var clockStatusView: some View {
        let isResampled = !isIdle && snapshot.halRatioBadge != nil && snapshot.halRatioBadge != "1:1"
        let dotColor: Color = isIdle ? Color.white.opacity(0.35) : singleAccent
        let label: String = isIdle ? "STANDBY" : (isResampled ? "RESAMPLED" : "CLOCK LOCK")
        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(0.45)
                .foregroundStyle(isIdle ? Color.white.opacity(0.52) : Color.white.opacity(0.84))
        }
    }

    private var schematicNodeChain: some View {
        let eqBypassed = snapshot.isMultichannel || (!snapshot.eqEnabled && !snapshot.crossfeedEnabled)
        let nodes: [(label: String, highlighted: Bool, dashed: Bool)] = [
            (codecNodeLabel, false, isIdle),
            (ratioNodeLabel, false, isIdle),
            (pipelineNodeLabel, !isIdle && (snapshot.isBitPerfect || isSpatialHighlighted), isIdle),
            (eqNodeLabel, !eqBypassed, eqBypassed),
            (outputShortLabel, false, isIdle)
        ]

        return HStack(spacing: 0) {
            ForEach(Array(nodes.enumerated()), id: \.offset) { idx, node in
                schematicNode(node.label, isHighlighted: node.highlighted, isDashed: node.dashed)
                if idx < nodes.count - 1 {
                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func schematicNode(_ text: String, isHighlighted: Bool, isDashed: Bool) -> some View {
        let borderColor: Color = isDashed
            ? Color.white.opacity(0.18)
            : (isHighlighted ? singleAccent.opacity(0.50) : Color.white.opacity(0.28))
        let fillColor: Color = isDashed
            ? .clear
            : (isHighlighted ? singleAccent.opacity(0.12) : Color.white.opacity(0.045))

        return Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .tracking(0.3)
            .foregroundStyle(isDashed ? Color.white.opacity(0.46) : Color.white.opacity(0.92))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                if isDashed {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(borderColor, style: StrokeStyle(lineWidth: 0.9, dash: [3, 2.2]))
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.9)
                }
            }
    }

    // MARK: - Key-Value Audiophile Spec Table

    private var specTableSection: some View {
        VStack(spacing: 0) {
            specRow("FORMAT", value: snapshot.sourceFormat)
            rowDivider
            specRow("DECODER", value: snapshot.decoderName)
            rowDivider
            specRow("RESAMPLER", value: resamplerRowValue)
            rowDivider
            specRow("PROCESSING", value: processingRowValue)
            rowDivider
            specRow("GAIN / TRIM", value: gainRowValue)
            rowDivider
            specRow("BUFFER", value: bufferRowValue)
            rowDivider
            specRow("OUTPUT", value: outputRowValue)
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(hairline)
            .frame(height: 0.75)
    }

    private func specRow(_ key: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(key)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .tracking(0.55)
                .foregroundStyle(Color.white.opacity(0.48))
                .fixedSize()

            Spacer(minLength: 8)

            Text(value)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 8.5)
    }

    // MARK: - Mode Status Pills

    private var modePillsRow: some View {
        HStack(spacing: 8) {
            modePill("BIT-PERFECT", isOn: snapshot.isBitPerfect && !snapshot.isMultichannel)
            modePill("HOG MODE", isOn: snapshot.isHogMode && !snapshot.isMultichannel)
            modePill("SPATIAL", isOn: isSpatialHighlighted)
        }
    }

    private func modePill(_ title: String, isOn: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(isOn ? singleAccent : Color.white.opacity(0.32))
                .frame(width: 5.5, height: 5.5)
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .tracking(0.45)
                .foregroundStyle(isOn ? Color.white.opacity(0.95) : Color.white.opacity(0.52))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .background(
            isOn ? singleAccent.opacity(0.12) : cardSurface,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isOn ? singleAccent.opacity(0.40) : cardBorder, lineWidth: 0.85)
        )
    }

    // MARK: - Footer

    private var footerRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .stroke(Color.white.opacity(0.16), lineWidth: 0.75)
                    )

                Text("YM Pro")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)

                Text("·")
                    .foregroundStyle(Color.white.opacity(0.35))

                Text(snapshot.isMultichannel ? "Spatial CoreAudio" : (snapshot.isBitPerfect ? "Bit-Perfect CoreAudio" : "CoreAudio HAL"))
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.55))
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if let badge = snapshot.sourceBadge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(cardSurface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(cardBorder, lineWidth: 0.75))
                }

                Text(snapshot.clockRateLabel)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.88))
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Derivation Helpers

    private var primarySampleRateText: String {
        if snapshot.sampleRateHz > 0 {
            return String(format: "%.1f kHz", snapshot.sampleRateHz / 1000.0)
        }
        if !isIdle, !snapshot.clockRateLabel.isEmpty, snapshot.clockRateLabel != "Standby", snapshot.clockRateLabel != "–" {
            return snapshot.clockRateLabel
        }
        return isIdle ? "Standby" : snapshot.halRateSummary
    }

    private var primaryBitDepthText: String? {
        if snapshot.bitDepth > 0 {
            return "\(snapshot.bitDepth)-BIT"
        }
        for token in snapshot.sourceFormat.components(separatedBy: "·") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasSuffix("-bit") {
                return trimmed.uppercased()
            }
        }
        return nil
    }

    private var primaryChannelText: String {
        if isIdle { return "2.0 CH" }
        if snapshot.isMultichannel, let layout = snapshot.channelLayout, !layout.isEmpty {
            return "\(layout) CH"
        }
        return snapshot.channels == 2 ? "2.0 CH" : "\(snapshot.channels) CH"
    }

    private var codecNodeLabel: String {
        if isIdle { return "IDLE" }
        if let codec = snapshot.codecName, !codec.isEmpty {
            return codec.uppercased()
        }
        if let first = snapshot.sourceFormat.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !first.isEmpty {
            return first.uppercased()
        }
        return "PCM"
    }

    private var ratioNodeLabel: String {
        if isIdle { return "–" }
        return snapshot.halRatioBadge?.replacingOccurrences(of: " kHz", with: "") ?? "1:1"
    }

    private var pipelineNodeLabel: String {
        if isIdle { return "STANDBY" }
        if snapshot.isMultichannel {
            return isSpatialHighlighted ? "SPATIAL" : "DOWNMIX"
        }
        if snapshot.isBitPerfect { return "BIT-PERF" }
        if snapshot.dspActive { return "DSP 32F" }
        return "DIRECT"
    }

    private var eqNodeLabel: String {
        if snapshot.isMultichannel { return "EQ OFF" }
        if snapshot.eqEnabled && snapshot.crossfeedEnabled { return "EQ+CF" }
        if snapshot.eqEnabled { return "EQ ON" }
        if snapshot.crossfeedEnabled { return "XFEED" }
        return "EQ OFF"
    }

    private var outputShortLabel: String {
        let lower = snapshot.outputDeviceName.lowercased()
        let transport = snapshot.transportLabel.lowercased()
        if lower.contains("headphone") || lower.contains("airpod") || lower.contains("ear") { return "EXT HP" }
        if transport.contains("hdmi") || lower.contains("hdmi") { return "HDMI" }
        if transport.contains("bluetooth") { return "BT" }
        if transport.contains("usb") || lower.contains("dac") { return "USB DAC" }
        if lower.contains("speaker") { return "SPKR" }
        return "DAC"
    }

    private var resamplerRowValue: String {
        if isIdle { return "Standby" }
        if snapshot.halRatioBadge == "1:1" {
            return snapshot.resamplerLabel.localizedCaseInsensitiveContains("Disabled")
                ? snapshot.resamplerLabel
                : "Disabled (\(snapshot.resamplerLabel))"
        }
        return snapshot.resamplerLabel
    }

    private var processingRowValue: String {
        if isIdle { return "Standby" }
        if snapshot.isMultichannel { return snapshot.dspFormatLabel }
        if snapshot.isBitPerfect { return "Bypassed (Bit-Transparent)" }
        return snapshot.dspSummary
    }

    private var gainRowValue: String {
        if isIdle { return "Standby" }
        return snapshot.isMultichannel
            ? "\(snapshot.volumeDetail) · EQ/RG Bypassed"
            : snapshot.volumeDetail
    }

    private var bufferRowValue: String {
        if snapshot.bufferFrames > 0 && snapshot.latencyLabel != "–" {
            return "\(snapshot.bufferFrames) spl · \(snapshot.latencyLabel) total"
        }
        if snapshot.latencyLabel != "–" {
            return "\(snapshot.buffersLabel) · \(snapshot.latencyLabel)"
        }
        return snapshot.buffersLabel
    }

    private var outputRowValue: String {
        let shortMode = snapshot.isHogMode && !snapshot.isMultichannel
            ? "Exclusive Hog"
            : (snapshot.isMultichannel ? snapshot.transportLabel : "Shared HAL")
        return "\(snapshot.outputDeviceName) · \(shortMode)"
    }
}

@MainActor
enum SignalPathCardExporter {
    static let cardSize = CGSize(width: 620, height: 616)
    static let renderScale: CGFloat = 2.0

    static func renderImage(snapshot: SignalPathCardSnapshot) -> NSImage? {
        let view = SignalPathCardView(snapshot: snapshot)
        let renderer = ImageRenderer(content: view)
        renderer.scale = renderScale
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(cardSize)

        guard let cgImage = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = cardSize
        let image = NSImage(size: cardSize)
        image.addRepresentation(rep)
        return image
    }

    static func renderImage(playbackVM: PlaybackViewModel) -> NSImage? {
        renderImage(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }

    static func pngData(snapshot: SignalPathCardSnapshot) -> Data? {
        guard let image = renderImage(snapshot: snapshot) else { return nil }
        if let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
           let data = bitmap.representation(using: .png, properties: [:]) {
            return data
        }
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    static func pngData(playbackVM: PlaybackViewModel) -> Data? {
        pngData(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }

    @discardableResult
    static func copyToPasteboard(
        snapshot: SignalPathCardSnapshot,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let image = renderImage(snapshot: snapshot),
              let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }

        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }

        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    @discardableResult
    static func copyToPasteboard(
        playbackVM: PlaybackViewModel,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        copyToPasteboard(
            snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM),
            pasteboard: pasteboard
        )
    }

    @discardableResult
    static func saveToFile(snapshot: SignalPathCardSnapshot) -> Bool {
        // Render PNG bytes upfront in case the transient popover closes when the save panel opens.
        guard let data = pngData(snapshot: snapshot) else { return false }

        let panel = NSSavePanel()
        panel.title = "Save Signal Path Card"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true

        let rawName = snapshot.trackTitle == "YM Pro Audio Engine"
            ? "YM Pro Signal Path"
            : "YM Pro - \(snapshot.trackTitle)"
        let sanitized = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(sanitized.isEmpty ? "YM Pro Signal Path" : sanitized).png"

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return false
        }

        do {
            try data.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func saveToFile(playbackVM: PlaybackViewModel) -> Bool {
        saveToFile(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }
}
