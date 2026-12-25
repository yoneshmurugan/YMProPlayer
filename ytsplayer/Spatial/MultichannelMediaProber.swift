// MultichannelMediaProber.swift
// ytsplayer
//
// Probes audio files via AVURLAsset + AudioToolbox to detect codec, channel
// count/layout, bitrate, Atmos E-AC-3 JOC (via dec3 box / complexity index),
// and real video tracks (distinguished from embedded album artwork).

import Foundation
import AVFoundation
import AudioToolbox
import CoreMedia

public enum MultichannelMediaProber {

    /// Maps a CoreAudio `AudioFormatID` FourCC to a concise display name.
    public static func codecName(for formatID: AudioFormatID) -> String? {
        switch formatID {
        case kAudioFormatAC3:
            return "AC-3"
        case kAudioFormatEnhancedAC3:
            return "E-AC-3"
        case kAudioFormatFLAC:
            return "FLAC"
        case kAudioFormatAppleLossless:
            return "ALAC"
        case kAudioFormatLinearPCM:
            return "PCM"
        case kAudioFormatMPEG4AAC,
             kAudioFormatMPEG4AAC_HE,
             kAudioFormatMPEG4AAC_HE_V2,
             kAudioFormatMPEG4AAC_LD,
             kAudioFormatMPEG4AAC_ELD,
             kAudioFormatMPEG4AAC_ELD_SBR,
             kAudioFormatMPEG4AAC_Spatial:
            return "AAC"
        case kAudioFormatMPEGLayer3:
            return "MP3"
        case kAudioFormatOpus:
            return "Opus"
        default:
            let chars = fourCCString(formatID)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return chars.isEmpty ? nil : chars.uppercased()
        }
    }

    /// Maps a CoreAudio `AudioChannelLayoutTag` (with channel-count fallback)
    /// to a human-readable layout label such as `"2.0"`, `"5.1"`, `"7.1"`, or `"7.1.4"`.
    public static func channelLayoutLabel(
        layoutTag: AudioChannelLayoutTag?,
        channelCount: Int
    ) -> String? {
        if let tag = layoutTag,
           tag != kAudioChannelLayoutTag_Unknown,
           tag != kAudioChannelLayoutTag_UseChannelDescriptions,
           tag != kAudioChannelLayoutTag_UseChannelBitmap {
            switch tag {
            case kAudioChannelLayoutTag_Mono:
                return "1.0"
            case kAudioChannelLayoutTag_Stereo,
                 kAudioChannelLayoutTag_StereoHeadphones,
                 kAudioChannelLayoutTag_MatrixStereo,
                 kAudioChannelLayoutTag_MidSide,
                 kAudioChannelLayoutTag_XY,
                 kAudioChannelLayoutTag_Binaural:
                return "2.0"
            case kAudioChannelLayoutTag_ITU_2_1:
                return "2.1"
            case kAudioChannelLayoutTag_MPEG_3_0_A,
                 kAudioChannelLayoutTag_MPEG_3_0_B:
                return "3.0"
            case kAudioChannelLayoutTag_Quadraphonic,
                 kAudioChannelLayoutTag_MPEG_4_0_A,
                 kAudioChannelLayoutTag_MPEG_4_0_B:
                return "4.0"
            case kAudioChannelLayoutTag_MPEG_5_0_A,
                 kAudioChannelLayoutTag_MPEG_5_0_B,
                 kAudioChannelLayoutTag_MPEG_5_0_C,
                 kAudioChannelLayoutTag_MPEG_5_0_D:
                return "5.0"
            case kAudioChannelLayoutTag_MPEG_5_1_A,
                 kAudioChannelLayoutTag_MPEG_5_1_B,
                 kAudioChannelLayoutTag_MPEG_5_1_C,
                 kAudioChannelLayoutTag_MPEG_5_1_D,
                 kAudioChannelLayoutTag_WAVE_5_1_B:
                return "5.1"
            case kAudioChannelLayoutTag_EAC_6_0_A:
                return "6.0"
            case kAudioChannelLayoutTag_MPEG_6_1_A,
                 kAudioChannelLayoutTag_EAC3_6_1_A,
                 kAudioChannelLayoutTag_EAC3_6_1_B,
                 kAudioChannelLayoutTag_EAC3_6_1_C,
                 kAudioChannelLayoutTag_DTS_6_1_A,
                 kAudioChannelLayoutTag_DTS_6_1_B,
                 kAudioChannelLayoutTag_DTS_6_1_C,
                 kAudioChannelLayoutTag_DTS_6_1_D,
                 kAudioChannelLayoutTag_WAVE_6_1:
                return "6.1"
            case kAudioChannelLayoutTag_EAC_7_0_A:
                return "7.0"
            case kAudioChannelLayoutTag_MPEG_7_1_A,
                 kAudioChannelLayoutTag_MPEG_7_1_B,
                 kAudioChannelLayoutTag_MPEG_7_1_C,
                 kAudioChannelLayoutTag_Emagic_Default_7_1,
                 kAudioChannelLayoutTag_SMPTE_DTV,
                 kAudioChannelLayoutTag_EAC3_7_1_A,
                 kAudioChannelLayoutTag_EAC3_7_1_B,
                 kAudioChannelLayoutTag_EAC3_7_1_C,
                 kAudioChannelLayoutTag_EAC3_7_1_D,
                 kAudioChannelLayoutTag_EAC3_7_1_E,
                 kAudioChannelLayoutTag_EAC3_7_1_F,
                 kAudioChannelLayoutTag_EAC3_7_1_G,
                 kAudioChannelLayoutTag_EAC3_7_1_H,
                 kAudioChannelLayoutTag_WAVE_7_1:
                return "7.1"
            case kAudioChannelLayoutTag_Atmos_5_1_2:
                return "5.1.2"
            case kAudioChannelLayoutTag_Atmos_5_1_4:
                return "5.1.4"
            case kAudioChannelLayoutTag_Atmos_7_1_2:
                return "7.1.2"
            case kAudioChannelLayoutTag_Atmos_7_1_4:
                return "7.1.4"
            case kAudioChannelLayoutTag_Atmos_9_1_6:
                return "9.1.6"
            default:
                break
            }
        }

        switch channelCount {
        case ...0:
            return nil
        case 1:
            return "1.0"
        case 2:
            return "2.0"
        case 3:
            return "2.1"
        case 4:
            return "4.0"
        case 5:
            return "5.0"
        case 6:
            return "5.1"
        case 7:
            return "6.1"
        case 8:
            return "7.1"
        case 10:
            return "5.1.4"
        case 12:
            return "7.1.4"
        case 16:
            return "9.1.6"
        default:
            return "\(channelCount)ch"
        }
    }

    /// Default timeout for `AVURLAsset` metadata loading so stalled network mounts never hang UI or scans.
    public static let defaultProbeTimeoutSeconds: TimeInterval = 8.0

    /// Probes an audio (or MP4) URL for stream metadata, Dolby Atmos JOC signaling,
    /// and whether a real video track (distinct from embedded artwork) is present.
    public static func probe(
        _ url: URL,
        timeoutSeconds: TimeInterval = defaultProbeTimeoutSeconds
    ) async -> AudioStreamProbeResult {
        var codec: String? = nil
        var formatID: AudioFormatID = 0
        var channelCount: Int = 0
        var layoutTag: AudioChannelLayoutTag? = nil
        var sampleRate: Int = 0
        var bitDepth: Int = 0
        var bitrate: Int? = nil
        var isAtmosJOC: Bool = false
        var hasVideoTrack: Bool = false
        var duration: Double = 0
        var timedOut = false

        let assetResult = await probeAVAssetWithTimeout(url: url, timeoutSeconds: timeoutSeconds)
        switch assetResult {
        case .completed(let avInfo):
            codec = avInfo.codec
            formatID = avInfo.formatID
            channelCount = avInfo.channelCount
            layoutTag = avInfo.layoutTag
            sampleRate = avInfo.sampleRate
            bitDepth = avInfo.bitDepth
            bitrate = avInfo.bitrate
            isAtmosJOC = avInfo.isAtmosJOC
            hasVideoTrack = avInfo.hasVideoTrack
            duration = avInfo.duration
        case .timedOut:
            timedOut = true
        case .cancelled:
            return AudioStreamProbeResult(
                codecName: nil,
                channelCount: 0,
                channelLayoutLabel: nil,
                sampleRate: 0,
                bitDepth: 0,
                bitrate: nil,
                isAtmosJOC: false,
                hasVideoTrack: false,
                duration: 0
            )
        }

        // 3. AudioToolbox AudioFileOpenURL fallback / enrichment (raw .ac3/.eac3/.ec3
        //    and bitrate/layout/magic-cookie metadata missing from AVURLAsset).
        //    Skip synchronous AudioFileOpenURL if AVURLAsset timed out on a stalled mount.
        let needsAudioFileFallback = !timedOut && (
            (codec == nil || channelCount == 0 || sampleRate == 0 || duration <= 0 || bitrate == nil || layoutTag == nil)
            || ((formatID == kAudioFormatEnhancedAC3 || url.pathExtension.lowercased() == "eac3" || url.pathExtension.lowercased() == "ec3") && !isAtmosJOC)
        )

        if needsAudioFileFallback {
            let afInfo = probeWithAudioFile(url)
            if formatID == 0, let afFmt = afInfo.formatID {
                formatID = afFmt
            }
            if codec == nil, let afCodec = afInfo.codecName {
                codec = afCodec
            }
            if channelCount == 0, let afChannels = afInfo.channelCount, afChannels > 0 {
                channelCount = afChannels
            }
            if sampleRate == 0, let afRate = afInfo.sampleRate, afRate > 0 {
                sampleRate = afRate
            }
            if bitDepth == 0, let afDepth = afInfo.bitDepth, afDepth > 0 {
                bitDepth = afDepth
            }
            if duration <= 0, let afDur = afInfo.duration, afDur > 0 {
                duration = afDur
            }
            if bitrate == nil, let afBitrate = afInfo.bitrate, afBitrate > 0 {
                bitrate = afBitrate
            }
            if layoutTag == nil, let afTag = afInfo.layoutTag, afTag != kAudioChannelLayoutTag_Unknown {
                layoutTag = afTag
            }
            if !isAtmosJOC && (formatID == kAudioFormatEnhancedAC3 || codec == "E-AC-3") {
                if let cookie = afInfo.magicCookie, parseDEC3BoxForAtmosJOC(data: cookie) {
                    isAtmosJOC = true
                }
            }
        }

        // 4. Query AudioFormatGetProperty for richer format info when needed
        //    (for example confirming channel count from layout tag).
        if channelCount == 0, let tag = layoutTag {
            var count: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var mutableTag = tag
            if AudioFormatGetProperty(
                kAudioFormatProperty_NumberOfChannelsForLayout,
                UInt32(MemoryLayout<AudioChannelLayoutTag>.size),
                &mutableTag,
                &size,
                &count
            ) == noErr, count > 0 {
                channelCount = Int(count)
            }
        }

        let label = channelLayoutLabel(layoutTag: layoutTag, channelCount: channelCount)

        return AudioStreamProbeResult(
            codecName: codec,
            channelCount: channelCount,
            channelLayoutLabel: label,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            bitrate: bitrate,
            isAtmosJOC: isAtmosJOC,
            hasVideoTrack: hasVideoTrack,
            duration: duration
        )
    }

    private struct AVAssetProbeInfo: Sendable {
        var codec: String? = nil
        var formatID: AudioFormatID = 0
        var channelCount: Int = 0
        var layoutTag: AudioChannelLayoutTag? = nil
        var sampleRate: Int = 0
        var bitDepth: Int = 0
        var bitrate: Int? = nil
        var isAtmosJOC: Bool = false
        var hasVideoTrack: Bool = false
        var duration: Double = 0
    }

    private enum AVAssetProbeOutcome: Sendable {
        case completed(AVAssetProbeInfo)
        case timedOut
        case cancelled
    }

    private final class ProbeTimeoutState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var completedOutcome: AVAssetProbeOutcome?
        private var continuation: CheckedContinuation<AVAssetProbeOutcome, Never>?
        private var workTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        func setContinuation(_ cont: CheckedContinuation<AVAssetProbeOutcome, Never>) {
            lock.lock()
            if finished {
                let outcome = completedOutcome ?? .cancelled
                lock.unlock()
                cont.resume(returning: outcome)
                return
            }
            continuation = cont
            lock.unlock()
        }

        func setTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                work.cancel()
                timer.cancel()
                return
            }
            workTask = work
            timerTask = timer
            lock.unlock()
        }

        func complete(with outcome: AVAssetProbeOutcome) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            completedOutcome = outcome
            let cont = continuation
            continuation = nil
            let work = workTask
            let timer = timerTask
            workTask = nil
            timerTask = nil
            lock.unlock()

            work?.cancel()
            timer?.cancel()
            cont?.resume(returning: outcome)
        }
    }

    private static func probeAVAssetWithTimeout(
        url: URL,
        timeoutSeconds: TimeInterval
    ) async -> AVAssetProbeOutcome {
        guard !Task.isCancelled else { return .cancelled }

        let asset = AVURLAsset(url: url)
        let state = ProbeTimeoutState()
        let clampedTimeout = max(0.05, timeoutSeconds)
        let timeoutNanos = UInt64(clampedTimeout * 1_000_000_000)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.setContinuation(continuation)

                let workTask = Task.detached(priority: .utility) {
                    let info = await probeAVAsset(asset)
                    if Task.isCancelled {
                        state.complete(with: .cancelled)
                    } else {
                        state.complete(with: .completed(info))
                    }
                }

                let timerTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanos)
                        asset.cancelLoading()
                        state.complete(with: .timedOut)
                    } catch {
                        // Sleep cancelled because probe completed or parent cancelled.
                    }
                }

                state.setTasks(work: workTask, timer: timerTask)
            }
        } onCancel: {
            asset.cancelLoading()
            state.complete(with: .cancelled)
        }
    }

    private static func probeAVAsset(_ asset: AVURLAsset) async -> AVAssetProbeInfo {
        var info = AVAssetProbeInfo()

        if let cmDuration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(cmDuration)
            if seconds.isFinite && seconds > 0 {
                info.duration = seconds
            }
        }
        guard !Task.isCancelled else { return info }

        // 1. Distinguish real video tracks from embedded album art / attached pics.
        if let videoTracks = try? await asset.loadTracks(withMediaType: .video) {
            for track in videoTracks {
                if Task.isCancelled { return info }
                if await isRealVideoTrack(track) {
                    info.hasVideoTrack = true
                    break
                }
            }
        }
        guard !Task.isCancelled else { return info }

        // 2. On multi-track containers (.mp4/.m4a), pick the highest channel-count
        //    enabled audio track (tie-breaking by sample rate, then bitrate).
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
           !audioTracks.isEmpty {
            var bestCandidate: (isEnabled: Bool, info: AVAssetProbeInfo)? = nil

            for audioTrack in audioTracks {
                if Task.isCancelled { return info }
                let isEnabled = (try? await audioTrack.load(.isEnabled)) ?? true
                let candidate = await extractAudioTrackInfo(audioTrack, baseDuration: info.duration, hasVideoTrack: info.hasVideoTrack)
                if let currentBest = bestCandidate {
                    if isBetterAudioTrack(candidate, isEnabled: isEnabled, than: currentBest.info, bestIsEnabled: currentBest.isEnabled) {
                        bestCandidate = (isEnabled, candidate)
                    }
                } else {
                    bestCandidate = (isEnabled, candidate)
                }
            }

            if let winner = bestCandidate {
                info = winner.info
            }
        }

        return info
    }

    private static func isBetterAudioTrack(
        _ candidate: AVAssetProbeInfo,
        isEnabled: Bool,
        than best: AVAssetProbeInfo,
        bestIsEnabled: Bool
    ) -> Bool {
        if isEnabled != bestIsEnabled {
            return isEnabled
        }
        if candidate.channelCount != best.channelCount {
            return candidate.channelCount > best.channelCount
        }
        if candidate.sampleRate != best.sampleRate {
            return candidate.sampleRate > best.sampleRate
        }
        return (candidate.bitrate ?? 0) > (best.bitrate ?? 0)
    }

    private static func extractAudioTrackInfo(
        _ audioTrack: AVAssetTrack,
        baseDuration: Double,
        hasVideoTrack: Bool
    ) async -> AVAssetProbeInfo {
        var info = AVAssetProbeInfo()
        info.duration = baseDuration
        info.hasVideoTrack = hasVideoTrack

        if let estRate = try? await audioTrack.load(.estimatedDataRate),
           estRate.isFinite && estRate > 0 {
            info.bitrate = Int(estRate.rounded())
        }

        if let formatDescriptions = try? await audioTrack.load(.formatDescriptions),
           let desc = formatDescriptions.first {
            info.formatID = CMFormatDescriptionGetMediaSubType(desc)
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                if info.formatID == 0 {
                    info.formatID = asbd.mFormatID
                }
                if asbd.mSampleRate.isFinite && asbd.mSampleRate > 0 {
                    info.sampleRate = Int(asbd.mSampleRate.rounded())
                }
                info.channelCount = Int(asbd.mChannelsPerFrame)
                info.bitDepth = resolveBitDepth(from: asbd)
            }

            var layoutSize = 0
            if let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(desc, sizeOut: &layoutSize),
               layoutSize >= MemoryLayout<AudioChannelLayout>.size {
                let tag = layoutPtr.pointee.mChannelLayoutTag
                if tag != kAudioChannelLayoutTag_Unknown {
                    info.layoutTag = tag
                    if info.channelCount == 0 {
                        let tagChannels = Int(AudioChannelLayoutTag_GetNumberOfChannels(tag))
                        if tagChannels > 0 {
                            info.channelCount = tagChannels
                        }
                    }
                }
            }

            if info.formatID != 0 {
                info.codec = codecName(for: info.formatID)
            }

            if info.formatID == kAudioFormatEnhancedAC3 || info.codec == "E-AC-3" {
                info.isAtmosJOC = detectAtmosJOC(in: desc)
            }
        }

        return info
    }

    /// Parses an MP4 `dec3` (`EC3SpecificBox`) — either the full box starting with
    /// `[size:4]['dec3':4]` or the raw box payload — and checks ETSI TS 103 420
    /// `flag_ec3_extension_type_a` + `complexity_index_type_a > 0` for Atmos JOC.
    public static func parseDEC3BoxForAtmosJOC(data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 5 else { return false }

        let payload: ArraySlice<UInt8>
        if bytes.count >= 13,
           bytes[4] == 0x64, bytes[5] == 0x65, bytes[6] == 0x63, bytes[7] == 0x33 { // "dec3"
            let boxSize = Int(readBEUInt32(bytes, at: 0))
            guard boxSize >= 13, boxSize <= bytes.count else { return false }
            payload = bytes[8..<boxSize]
        } else {
            payload = bytes[...]
        }

        let start = payload.startIndex
        guard payload.count >= 5 else { return false }

        // Bits 0..12: data_rate (13 bits), bits 13..15: num_ind_sub (3 bits).
        let numIndSub = Int(payload[start + 1] & 0x07)
        let substreamCount = numIndSub + 1
        var offset = start + 2

        for _ in 0..<substreamCount {
            guard offset + 3 <= payload.endIndex else { return false }
            // Byte +2: reserved(3) | num_dep_sub(4) | (chan_loc msb or reserved)(1)
            let numDepSub = (payload[offset + 2] >> 1) & 0x0F
            offset += (numDepSub > 0) ? 4 : 3
            guard offset <= payload.endIndex else { return false }
        }

        // ETSI TS 103 420 §4.2: reserved(7) | flag_ec3_extension_type_a(1) | complexity_index_type_a(8)
        guard payload.endIndex - offset >= 2 else { return false }
        let flagByte = payload[offset]
        let complexityIndex = payload[offset + 1]
        let flagExtTypeA = (flagByte & 0x01) == 1
        return flagExtTypeA && complexityIndex > 0
    }

    // MARK: - Private Helpers

    private static let stillImageSubTypes: Set<FourCharCode> = [
        0x6A706567, // 'jpeg'
        0x706E6720, // 'png '
        0x67696620, // 'gif '
        0x74696666, // 'tiff'
        0x626D7020, // 'bmp '
        0x69636E73, // 'icns'
        0x68656963, // 'heic'
        0x68656966  // 'heif'
    ]

    private static func isRealVideoTrack(_ track: AVAssetTrack) async -> Bool {
        let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
        guard naturalSize.width > 0 && naturalSize.height > 0 else {
            return false
        }

        let formatDescriptions = (try? await track.load(.formatDescriptions)) ?? []
        let subTypes = formatDescriptions.map { CMFormatDescriptionGetMediaSubType($0) }
        let isStillImage = !subTypes.isEmpty && subTypes.allSatisfy { stillImageSubTypes.contains($0) }

        if isStillImage {
            let isEnabled = (try? await track.load(.isEnabled)) ?? true
            let fps = (try? await track.load(.nominalFrameRate)) ?? 0
            let timeRange = (try? await track.load(.timeRange)) ?? .zero
            let durationSec = CMTimeGetSeconds(timeRange.duration)
            if !isEnabled || fps <= 1.0 || !durationSec.isFinite || durationSec <= 0.1 {
                return false
            }
        }

        return true
    }

    private static func detectAtmosJOC(in desc: CMAudioFormatDescription) -> Bool {
        // 1. Magic cookie directly carries the 'dec3' box on macOS CoreMedia for E-AC-3.
        var magicSize = 0
        if let magicPtr = CMAudioFormatDescriptionGetMagicCookie(desc, sizeOut: &magicSize),
           magicSize >= 5 {
            let cookieData = Data(bytes: magicPtr, count: magicSize)
            if parseDEC3BoxForAtmosJOC(data: cookieData) {
                return true
            }
        }

        // 2. Inspect CoreMedia format description extensions.
        if let extensions = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
            if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
               let dec3Data = atoms["dec3"] as? Data,
               parseDEC3BoxForAtmosJOC(data: dec3Data) {
                return true
            }

            if let verbatim = extensions["VerbatimISOSampleEntry"] as? Data,
               let dec3Box = extractDEC3Box(fromISOSampleEntry: verbatim),
               parseDEC3BoxForAtmosJOC(data: dec3Box) {
                return true
            }

            if let formatName = extensions[kCMFormatDescriptionExtension_FormatName as String] as? String {
                let upper = formatName.uppercased()
                if upper.contains("ATMOS") || upper.contains("JOC") {
                    return true
                }
            }
        }

        return false
    }

    private static func extractDEC3Box(fromISOSampleEntry data: Data) -> Data? {
        let bytes = [UInt8](data)
        // Minimum AudioSampleEntry header is 36 bytes (8 box hdr + 28 AudioSampleEntry v0).
        guard bytes.count > 36 else { return nil }

        // Check QuickTime SoundSampleDescription version at offset 16 (uint16 BE).
        let version = (Int(bytes[16]) << 8) | Int(bytes[17])
        var offset = (version == 1) ? 52 : (version == 2 ? 72 : 36)
        if offset > bytes.count {
            offset = 36
        }

        while offset + 8 <= bytes.count {
            let boxSize = Int(readBEUInt32(bytes, at: offset))
            guard boxSize >= 8, offset + boxSize <= bytes.count else { break }
            if bytes[offset + 4] == 0x64,
               bytes[offset + 5] == 0x65,
               bytes[offset + 6] == 0x63,
               bytes[offset + 7] == 0x33 { // "dec3"
                return Data(bytes[offset..<(offset + boxSize)])
            }
            offset += boxSize
        }
        return nil
    }

    private struct AudioFileProbeInfo {
        var formatID: AudioFormatID?
        var codecName: String?
        var channelCount: Int?
        var sampleRate: Int?
        var bitDepth: Int?
        var duration: Double?
        var bitrate: Int?
        var layoutTag: AudioChannelLayoutTag?
        var magicCookie: Data?
    }

    private static func probeWithAudioFile(_ url: URL) -> AudioFileProbeInfo {
        var info = AudioFileProbeInfo()
        var audioFile: AudioFileID?
        let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile)
        guard status == noErr, let af = audioFile else {
            return info
        }
        defer { AudioFileClose(af) }

        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioFileGetProperty(af, kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr {
            if asbd.mFormatID != 0 {
                info.formatID = asbd.mFormatID
                info.codecName = codecName(for: asbd.mFormatID)
            }
            if asbd.mSampleRate.isFinite && asbd.mSampleRate > 0 {
                info.sampleRate = Int(asbd.mSampleRate.rounded())
            }
            if asbd.mChannelsPerFrame > 0 {
                info.channelCount = Int(asbd.mChannelsPerFrame)
            }
            let depth = resolveBitDepth(from: asbd)
            if depth > 0 {
                info.bitDepth = depth
            }
        }

        var estDuration: Float64 = 0
        var durSize = UInt32(MemoryLayout<Float64>.size)
        if AudioFileGetProperty(af, kAudioFilePropertyEstimatedDuration, &durSize, &estDuration) == noErr,
           estDuration.isFinite && estDuration > 0 {
            info.duration = estDuration
        }

        var bitRate: UInt32 = 0
        var brSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioFileGetProperty(af, kAudioFilePropertyBitRate, &brSize, &bitRate) == noErr,
           bitRate > 0 {
            info.bitrate = Int(bitRate)
        }

        var layoutSize: UInt32 = 0
        if AudioFileGetPropertyInfo(af, kAudioFilePropertyChannelLayout, &layoutSize, nil) == noErr,
           layoutSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) {
            let raw = UnsafeMutableRawPointer.allocate(
                byteCount: Int(layoutSize),
                alignment: MemoryLayout<AudioChannelLayout>.alignment
            )
            defer { raw.deallocate() }
            if AudioFileGetProperty(af, kAudioFilePropertyChannelLayout, &layoutSize, raw) == noErr {
                let tag = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee.mChannelLayoutTag
                if tag != kAudioChannelLayoutTag_Unknown {
                    info.layoutTag = tag
                }
            }
        }

        var cookieSize: UInt32 = 0
        if AudioFileGetPropertyInfo(af, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr,
           cookieSize > 0 {
            var cookie = Data(count: Int(cookieSize))
            let cookieStatus = cookie.withUnsafeMutableBytes { buf -> OSStatus in
                guard let base = buf.baseAddress else { return -1 }
                return AudioFileGetProperty(af, kAudioFilePropertyMagicCookieData, &cookieSize, base)
            }
            if cookieStatus == noErr {
                info.magicCookie = cookie.prefix(Int(cookieSize))
            }
        }

        return info
    }

    private static func resolveBitDepth(from asbd: AudioStreamBasicDescription) -> Int {
        if asbd.mBitsPerChannel > 0 {
            return Int(asbd.mBitsPerChannel)
        }
        if asbd.mFormatID == kAudioFormatAppleLossless || asbd.mFormatID == kAudioFormatFLAC {
            switch asbd.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: return 16
            case kAppleLosslessFormatFlag_20BitSourceData: return 20
            case kAppleLosslessFormatFlag_24BitSourceData: return 24
            case kAppleLosslessFormatFlag_32BitSourceData: return 32
            default: break
            }
        }
        return 0
    }

    private static func readBEUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    private static func fourCCString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }
}
