// MultichannelDecoder.swift
// ytsplayer
//
// Background serial-queue multichannel decoder outputting planar Float32 PCM
// in canonical CoreAudio channel order into a MultichannelRingBuffer:
//   - .flac: MultichannelFLACDecoder (libFLAC up to 12ch, WAVEFORMATEXTENSIBLE aware)
//   - .m4a / .mp4 / .ac3 / .eac3 / .ec3 / .wav / .alac: AVAssetReader + AVAssetReaderTrackOutput
//     with AVChannelLayoutKey, and ExtAudioFile fallback (also preferred for WAVE_5_1_B / WAVE_7_1
//     layouts where AVAssetReader silently zeroes Rls/Rrs on macOS).
//
// Supports start(), stop(), race-free seek(toFrame:), and EOF drain.

import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

public final class MultichannelDecoder {

    public enum Backend: String, Sendable {
        case flac
        case avAssetReader
        case extAudioFile
    }

    public struct FormatInfo: Equatable, Sendable {
        public let sampleRate: Int
        public let bitDepth: Int
        public let channelCount: Int
        public let totalFrames: Int64
        public let channelLayoutTag: AudioChannelLayoutTag
    }

    public let fileURL: URL
    public let ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>
    public let sampleRate: Int
    public let bitDepth: Int
    public let channelCount: Int
    public let totalFrames: Int64
    public let channelLayoutTag: AudioChannelLayoutTag
    public let backend: Backend

    public var isEOF: Bool {
        if backend == .flac, let flac = flacDecoder {
            return MultichannelFLACDecoder_IsEOF(flac)
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isEOF
    }

    public var lastError: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastError
    }

    // MARK: - Private State

    private let stateLock = NSLock()
    private var _isEOF: Bool = false
    private var _isRunning: Bool = false
    private var _shouldStop: Bool = false
    private var _seekInterrupt: Bool = false
    private var _seekGeneration: UInt64 = 0
    private var _lastError: String?
    private var _currentSeekFrame: Int64 = 0

    private let queue = DispatchQueue(label: "com.ytsplayer.spatial.decoder", qos: .userInitiated)
    private var flacDecoder: OpaquePointer?
    private var extAudioFile: ExtAudioFileRef?
    private var avAsset: AVURLAsset?
    private var avTrack: AVAssetTrack?

    // MARK: - Canonical Layout Mapping

    public static func canonicalLayoutTag(for channelCount: Int) -> AudioChannelLayoutTag {
        switch channelCount {
        case 1:  return kAudioChannelLayoutTag_Mono
        case 2:  return kAudioChannelLayoutTag_Stereo
        case 3:  return kAudioChannelLayoutTag_MPEG_3_0_A
        case 4:  return kAudioChannelLayoutTag_Quadraphonic
        case 5:  return kAudioChannelLayoutTag_MPEG_5_0_A
        case 6:  return kAudioChannelLayoutTag_MPEG_5_1_A      // L, R, C, LFE, Ls, Rs
        case 7:  return kAudioChannelLayoutTag_MPEG_6_1_A      // L, R, C, LFE, Ls, Rs, Cs
        case 8:  return kAudioChannelLayoutTag_MPEG_7_1_C      // L, R, C, LFE, Ls, Rs, Rls, Rrs
        case 10: return kAudioChannelLayoutTag_Atmos_5_1_4     // L, R, C, LFE, Ls, Rs, Vhl, Vhr, Ltr, Rtr
        case 12: return kAudioChannelLayoutTag_Atmos_7_1_4     // L, R, C, LFE, Ls, Rs, Rls, Rrs, Vhl, Vhr, Ltr, Rtr
        default: return kAudioChannelLayoutTag_Unknown
        }
    }

    /// Lightweight format probe so callers can allocate MultichannelRingBuffer with exact channelCount.
    public static func probeFormat(fileURL: URL) -> FormatInfo? {
        let ext = fileURL.pathExtension.lowercased()
        if ext == "flac" {
            if let tmpRB = MCRingBuffer_Create(64, UInt32(MAX_MC_CHANNELS)),
               let flac = MultichannelFLACDecoder_Create(fileURL.path, tmpRB) {
                let ch = Int(MultichannelFLACDecoder_GetChannelCount(flac))
                let sr = Int(MultichannelFLACDecoder_GetSampleRate(flac))
                let bd = Int(MultichannelFLACDecoder_GetBitDepth(flac))
                let tf = Int64(MultichannelFLACDecoder_GetTotalFrames(flac))
                let tag = AudioChannelLayoutTag(MultichannelFLACDecoder_GetChannelLayoutTag(flac))
                MultichannelFLACDecoder_Destroy(flac)
                MCRingBuffer_Destroy(tmpRB)
                guard ch >= 1 && ch <= Int(MAX_MC_CHANNELS), sr > 0 else { return nil }
                return FormatInfo(
                    sampleRate: sr,
                    bitDepth: bd > 0 ? bd : 24,
                    channelCount: ch,
                    totalFrames: tf,
                    channelLayoutTag: tag != 0 ? tag : canonicalLayoutTag(for: ch)
                )
            }
            return nil
        }

        // Try ExtAudioFile first for fast synchronous header metadata on WAV/AC-3/E-AC-3/M4A.
        var ef: ExtAudioFileRef?
        if ExtAudioFileOpenURL(fileURL as CFURL, &ef) == noErr, let file = ef {
            defer { ExtAudioFileDispose(file) }
            var asbd = AudioStreamBasicDescription()
            var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &sz, &asbd) == noErr,
               asbd.mChannelsPerFrame >= 1,
               asbd.mChannelsPerFrame <= UInt32(MAX_MC_CHANNELS),
               asbd.mSampleRate > 0 {
                var totalFrames: Int64 = 0
                var lenSz = UInt32(MemoryLayout<Int64>.size)
                _ = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &lenSz, &totalFrames)
                let ch = Int(asbd.mChannelsPerFrame)
                return FormatInfo(
                    sampleRate: Int(asbd.mSampleRate.rounded()),
                    bitDepth: asbd.mBitsPerChannel > 0 ? Int(asbd.mBitsPerChannel) : 32,
                    channelCount: ch,
                    totalFrames: max(0, totalFrames),
                    channelLayoutTag: canonicalLayoutTag(for: ch)
                )
            }
        }

        // Fallback to AVURLAsset (e.g. MP4 variants ExtAudioFile cannot open directly).
        let asset = AVURLAsset(url: fileURL)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let fd = track.formatDescriptions.first else {
            return nil
        }
        let afd = fd as! CMAudioFormatDescription
        guard let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(afd) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let ch = Int(asbd.mChannelsPerFrame)
        guard ch >= 1 && ch <= Int(MAX_MC_CHANNELS), asbd.mSampleRate > 0 else { return nil }
        let dur = CMTimeGetSeconds(track.timeRange.duration)
        let tf = (dur.isFinite && dur > 0) ? Int64((dur * asbd.mSampleRate).rounded()) : 0
        return FormatInfo(
            sampleRate: Int(asbd.mSampleRate.rounded()),
            bitDepth: asbd.mBitsPerChannel > 0 ? Int(asbd.mBitsPerChannel) : 32,
            channelCount: ch,
            totalFrames: tf,
            channelLayoutTag: canonicalLayoutTag(for: ch)
        )
    }

    // MARK: - Init / Deinit

    public init?(fileURL: URL, ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>) {
        self.fileURL = fileURL
        self.ringBuffer = ringBuffer

        let ext = fileURL.pathExtension.lowercased()

        // 1. Multichannel FLAC via libFLAC C worker (preserves up to 12ch cleanly).
        if ext == "flac" {
            guard let flac = MultichannelFLACDecoder_Create(fileURL.path, ringBuffer) else {
                return nil
            }
            let ch = Int(MultichannelFLACDecoder_GetChannelCount(flac))
            let sr = Int(MultichannelFLACDecoder_GetSampleRate(flac))
            guard ch >= 1 && ch <= Int(MAX_MC_CHANNELS), sr > 0 else {
                MultichannelFLACDecoder_Destroy(flac)
                return nil
            }
            self.flacDecoder = flac
            self.backend = .flac
            self.sampleRate = sr
            self.bitDepth = Int(MultichannelFLACDecoder_GetBitDepth(flac))
            self.channelCount = ch
            self.totalFrames = Int64(MultichannelFLACDecoder_GetTotalFrames(flac))
            let tag = AudioChannelLayoutTag(MultichannelFLACDecoder_GetChannelLayoutTag(flac))
            self.channelLayoutTag = tag != 0 ? tag : Self.canonicalLayoutTag(for: ch)
            return
        }

        // 2. Non-FLAC formats: inspect AVAssetReader track + source channel layout.
        // Empirical macOS quirk: AVAssetReader with AVChannelLayoutKey=MPEG_5_1_A silently zeroes
        // Rls/Rrs on WAVE_5_1_B (L,R,C,LFE,Rls,Rrs). ExtAudioFile + kExtAudioFileProperty_ClientChannelLayout
        // maps WAVE_5_1_B -> MPEG_5_1_A and WAVE_7_1 -> MPEG_7_1_C cleanly.
        let asset = AVURLAsset(url: fileURL)
        let audioTrack = asset.tracks(withMediaType: .audio).first
        let sourceLayoutTag = Self.extractSourceLayoutTag(from: audioTrack)
        let hasRearOnly51 = Self.sourceHasRearInsteadOfSideSurrounds51(from: audioTrack)
        let preferExtAudioFile =
            ext == "wav" ||
            sourceLayoutTag == kAudioChannelLayoutTag_WAVE_5_1_B ||
            sourceLayoutTag == kAudioChannelLayoutTag_WAVE_7_1 ||
            hasRearOnly51 ||
            audioTrack == nil

        if !preferExtAudioFile, let track = audioTrack,
           let info = Self.extractTrackFormatInfo(track: track, fallbackURL: fileURL),
           Self.canStartAVAssetReader(asset: asset, track: track, targetLayoutTag: info.channelLayoutTag) {
            self.avAsset = asset
            self.avTrack = track
            self.backend = .avAssetReader
            self.sampleRate = info.sampleRate
            self.bitDepth = info.bitDepth
            self.channelCount = info.channelCount
            self.totalFrames = info.totalFrames
            self.channelLayoutTag = info.channelLayoutTag
            return
        }

        // 3. ExtAudioFile path (preferred for WAV / WAVE_5_1_B / WAVE_7_1, and fallback for raw streams).
        if let (fileRef, info) = Self.openExtAudioFile(url: fileURL) {
            self.extAudioFile = fileRef
            self.backend = .extAudioFile
            self.sampleRate = info.sampleRate
            self.bitDepth = info.bitDepth
            self.channelCount = info.channelCount
            self.totalFrames = info.totalFrames
            self.channelLayoutTag = info.channelLayoutTag
            return
        }

        // Final fallback: try AVAssetReader even for wav if ExtAudioFile could not open it.
        if let track = audioTrack,
           let info = Self.extractTrackFormatInfo(track: track, fallbackURL: fileURL),
           Self.canStartAVAssetReader(asset: asset, track: track, targetLayoutTag: info.channelLayoutTag) {
            self.avAsset = asset
            self.avTrack = track
            self.backend = .avAssetReader
            self.sampleRate = info.sampleRate
            self.bitDepth = info.bitDepth
            self.channelCount = info.channelCount
            self.totalFrames = info.totalFrames
            self.channelLayoutTag = info.channelLayoutTag
            return
        }

        return nil
    }

    deinit {
        stop()
        if let flac = flacDecoder {
            MultichannelFLACDecoder_Destroy(flac)
            flacDecoder = nil
        }
        if let ef = extAudioFile {
            ExtAudioFileDispose(ef)
            extAudioFile = nil
        }
    }

    // MARK: - Transport Controls

    public func start() {
        if backend == .flac, let flac = flacDecoder {
            MultichannelFLACDecoder_Start(flac)
            return
        }

        stateLock.lock()
        if _isRunning {
            stateLock.unlock()
            return
        }
        _shouldStop = false
        _seekInterrupt = false
        _isEOF = false
        _lastError = nil
        _isRunning = true
        let startFrame = _currentSeekFrame
        let generation = _seekGeneration
        stateLock.unlock()

        scheduleDecodeLoop(fromFrame: startFrame, generation: generation)
    }

    public func stop() {
        stateLock.lock()
        _seekGeneration &+= 1
        _shouldStop = true
        stateLock.unlock()

        if backend == .flac, let flac = flacDecoder {
            MultichannelFLACDecoder_Stop(flac)
            return
        }

        queue.sync { /* drain active decode loop */ }

        stateLock.lock()
        _isRunning = false
        stateLock.unlock()
    }

    @discardableResult
    public func seek(toFrame targetFrame: Int64) -> Bool {
        let clampedFrame: Int64
        if totalFrames > 0 {
            clampedFrame = max(0, min(targetFrame, totalFrames))
        } else {
            clampedFrame = max(0, targetFrame)
        }

        stateLock.lock()
        _seekGeneration &+= 1
        let seekGen = _seekGeneration
        let wasRunning = _isRunning && !_shouldStop
        _seekInterrupt = true
        stateLock.unlock()

        if backend == .flac, let flac = flacDecoder {
            return MultichannelFLACDecoder_Seek(flac, UInt64(clampedFrame))
        }

        var ok = false
        queue.sync {
            // If a newer seek/stop arrived while waiting for the queue, skip stale reposition.
            self.stateLock.lock()
            let stillCurrent = (self._seekGeneration == seekGen)
            self.stateLock.unlock()
            guard stillCurrent else { return }

            MCRingBuffer_Reset(self.ringBuffer)

            if self.backend == .extAudioFile, let ef = self.extAudioFile {
                let st = ExtAudioFileSeek(ef, clampedFrame)
                ok = (st == noErr)
                if !ok {
                    self.setError("ExtAudioFileSeek failed (\(st))")
                }
            } else {
                ok = (self.avAsset != nil && self.avTrack != nil)
            }

            self.stateLock.lock()
            if self._seekGeneration == seekGen {
                self._currentSeekFrame = clampedFrame
                self._isEOF = (self.totalFrames > 0 && clampedFrame >= self.totalFrames)
                if ok { self._lastError = nil }
                self._seekInterrupt = false
                if !wasRunning { self._isRunning = false }
            }
            self.stateLock.unlock()
        }

        if wasRunning && ok && !isEOF {
            stateLock.lock()
            let canRestart = !_shouldStop && (_seekGeneration == seekGen)
            if canRestart { _isRunning = true }
            stateLock.unlock()
            if canRestart {
                scheduleDecodeLoop(fromFrame: clampedFrame, generation: seekGen)
            }
        }

        return ok
    }

    // MARK: - Decode Loops

    private func shouldAbortLoop(expectedGeneration: UInt64) -> Bool {
        stateLock.lock()
        let abort = _shouldStop || _seekInterrupt || _seekGeneration != expectedGeneration
        stateLock.unlock()
        return abort
    }

    private func setError(_ message: String) {
        stateLock.lock()
        _lastError = message
        stateLock.unlock()
    }

    private func scheduleDecodeLoop(fromFrame startFrame: Int64, generation: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.shouldAbortLoop(expectedGeneration: generation) else { return }
            switch self.backend {
            case .flac:
                break
            case .avAssetReader:
                self.runAVAssetReaderLoop(fromFrame: startFrame, generation: generation)
            case .extAudioFile:
                self.runExtAudioFileLoop(generation: generation)
            }
            self.stateLock.lock()
            if self._seekGeneration == generation {
                self._isRunning = false
            }
            self.stateLock.unlock()
        }
    }

    private func runAVAssetReaderLoop(fromFrame startFrame: Int64, generation: UInt64) {
        guard let asset = avAsset, let track = avTrack else {
            setError("AVAssetReader missing asset or track")
            return
        }

        guard let reader = try? AVAssetReader(asset: asset) else {
            setError("Failed to create AVAssetReader")
            return
        }

        if startFrame > 0 && sampleRate > 0 {
            let startTime = CMTime(value: startFrame, timescale: CMTimeScale(sampleRate))
            reader.timeRange = CMTimeRange(start: startTime, duration: .positiveInfinity)
        }

        let outputSettings = Self.makeAVOutputSettings(targetLayoutTag: channelLayoutTag)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            setError("Cannot add AVAssetReaderTrackOutput")
            return
        }
        reader.add(output)

        guard reader.startReading() else {
            setError("AVAssetReader startReading failed: \(reader.error?.localizedDescription ?? "unknown")")
            return
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var planePtrs = [UnsafePointer<Float>?](repeating: nil, count: Int(MAX_MC_CHANNELS))
        var offsetPtrs = [UnsafePointer<Float>?](repeating: nil, count: Int(MAX_MC_CHANNELS))

        while !shouldAbortLoop(expectedGeneration: generation) {
            autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    if !shouldAbortLoop(expectedGeneration: generation) {
                        if reader.status == .completed {
                            stateLock.lock()
                            if _seekGeneration == generation { _isEOF = true }
                            stateLock.unlock()
                        } else if reader.status == .failed {
                            setError("AVAssetReader failed: \(reader.error?.localizedDescription ?? "unknown")")
                        }
                    }
                    return
                }

                // Discard stale decoded chunk if seek/stop raced with copyNextSampleBuffer().
                guard !shouldAbortLoop(expectedGeneration: generation) else { return }

                let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
                guard frameCount > 0 else { return }

                var bufferListSizeNeeded = 0
                let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    sampleBuffer,
                    bufferListSizeNeededOut: &bufferListSizeNeeded,
                    bufferListOut: nil,
                    bufferListSize: 0,
                    blockBufferAllocator: nil,
                    blockBufferMemoryAllocator: nil,
                    flags: 0,
                    blockBufferOut: nil
                )
                guard sizeStatus == noErr, bufferListSizeNeeded > 0 else { return }

                let rawABL = UnsafeMutableRawPointer.allocate(
                    byteCount: bufferListSizeNeeded,
                    alignment: MemoryLayout<AudioBufferList>.alignment
                )
                defer { rawABL.deallocate() }
                let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)
                var blockBuffer: CMBlockBuffer?

                let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    sampleBuffer,
                    bufferListSizeNeededOut: nil,
                    bufferListOut: ablPtr,
                    bufferListSize: bufferListSizeNeeded,
                    blockBufferAllocator: nil,
                    blockBufferMemoryAllocator: nil,
                    flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                    blockBufferOut: &blockBuffer
                )
                guard status == noErr else { return }

                let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
                let srcChannels = min(abl.count, Int(MAX_MC_CHANNELS))

                for c in 0..<Int(MAX_MC_CHANNELS) {
                    if c < srcChannels, let data = abl[c].mData {
                        planePtrs[c] = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                    } else {
                        planePtrs[c] = nil
                    }
                }

                writePlanesBlocking(
                    planePtrs: planePtrs,
                    offsetPtrs: &offsetPtrs,
                    srcChannelCount: UInt32(srcChannels),
                    frameCount: frameCount,
                    generation: generation
                )
            }

            if isEOF || lastError != nil {
                break
            }
        }
    }

    private func runExtAudioFileLoop(generation: UInt64) {
        guard let ef = extAudioFile else {
            setError("ExtAudioFile handle missing")
            return
        }

        let chunkFrames = 4096
        let ch = channelCount
        let planeBuffers = (0..<ch).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: chunkFrames) }
        defer { planeBuffers.forEach { $0.deallocate() } }

        let ablSize = MemoryLayout<AudioBufferList>.size + max(0, ch - 1) * MemoryLayout<AudioBuffer>.size
        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: ablSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        var planePtrs = [UnsafePointer<Float>?](repeating: nil, count: Int(MAX_MC_CHANNELS))
        for c in 0..<ch {
            planePtrs[c] = UnsafePointer(planeBuffers[c])
        }
        var offsetPtrs = [UnsafePointer<Float>?](repeating: nil, count: Int(MAX_MC_CHANNELS))

        while !shouldAbortLoop(expectedGeneration: generation) {
            ablPtr.pointee.mNumberBuffers = UInt32(ch)
            let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
            for c in 0..<ch {
                abl[c] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(chunkFrames * MemoryLayout<Float>.size),
                    mData: planeBuffers[c]
                )
            }

            var framesToRead = UInt32(chunkFrames)
            let status = ExtAudioFileRead(ef, &framesToRead, ablPtr)
            if status != noErr {
                if !shouldAbortLoop(expectedGeneration: generation) {
                    setError("ExtAudioFileRead failed (\(status))")
                }
                break
            }
            // Discard stale decoded chunk if seek/stop raced with ExtAudioFileRead().
            if shouldAbortLoop(expectedGeneration: generation) {
                break
            }
            if framesToRead == 0 {
                stateLock.lock()
                if _seekGeneration == generation { _isEOF = true }
                stateLock.unlock()
                break
            }

            writePlanesBlocking(
                planePtrs: planePtrs,
                offsetPtrs: &offsetPtrs,
                srcChannelCount: UInt32(ch),
                frameCount: Int(framesToRead),
                generation: generation
            )
        }
    }

    private func writePlanesBlocking(
        planePtrs: [UnsafePointer<Float>?],
        offsetPtrs: inout [UnsafePointer<Float>?],
        srcChannelCount: UInt32,
        frameCount: Int,
        generation: UInt64
    ) {
        var written = 0
        while written < frameCount {
            if shouldAbortLoop(expectedGeneration: generation) { return }
            for c in 0..<Int(srcChannelCount) {
                offsetPtrs[c] = planePtrs[c]?.advanced(by: written)
            }
            // Re-check generation immediately before writing into the ring buffer.
            if shouldAbortLoop(expectedGeneration: generation) { return }
            let n = offsetPtrs.withUnsafeBufferPointer { buf in
                MCRingBuffer_Write(ringBuffer, buf.baseAddress, srcChannelCount, frameCount - written)
            }
            written += n
            if written < frameCount {
                usleep(500)
            }
        }
    }

    // MARK: - Helpers

    private static func makeLayoutData(tag: AudioChannelLayoutTag) -> Data {
        var acl = AudioChannelLayout(
            mChannelLayoutTag: tag,
            mChannelBitmap: [],
            mNumberChannelDescriptions: 0,
            mChannelDescriptions: AudioChannelDescription()
        )
        return Data(bytes: &acl, count: MemoryLayout<AudioChannelLayout>.size)
    }

    private static func makeAVOutputSettings(targetLayoutTag: AudioChannelLayoutTag) -> [String: Any] {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        if targetLayoutTag != kAudioChannelLayoutTag_Unknown {
            settings[AVChannelLayoutKey] = makeLayoutData(tag: targetLayoutTag)
        }
        return settings
    }

    private static func extractSourceLayoutTag(from track: AVAssetTrack?) -> AudioChannelLayoutTag? {
        guard let fd = track?.formatDescriptions.first else { return nil }
        let afd = fd as! CMAudioFormatDescription
        var sz = 0
        guard let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(afd, sizeOut: &sz), sz >= MemoryLayout<AudioChannelLayout>.size else {
            return nil
        }
        return layoutPtr.pointee.mChannelLayoutTag
    }

    private static func sourceHasRearInsteadOfSideSurrounds51(from track: AVAssetTrack?) -> Bool {
        guard let fd = track?.formatDescriptions.first else { return false }
        let afd = fd as! CMAudioFormatDescription
        var sz = 0
        guard let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(afd, sizeOut: &sz), sz >= MemoryLayout<AudioChannelLayout>.size else {
            return false
        }
        if layoutPtr.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_WAVE_5_1_B {
            return true
        }
        guard layoutPtr.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else {
            return false
        }
        let count = Int(layoutPtr.pointee.mNumberChannelDescriptions)
        guard count == 6 else { return false }
        let raw = UnsafeRawPointer(layoutPtr)
        guard let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return false }
        var hasRear = false
        var hasSide = false
        for i in 0..<count {
            let desc = raw.advanced(by: offset + i * MemoryLayout<AudioChannelDescription>.stride)
                .load(as: AudioChannelDescription.self)
            if desc.mChannelLabel == kAudioChannelLabel_LeftSurroundDirect ||
               desc.mChannelLabel == kAudioChannelLabel_RightSurroundDirect ||
               desc.mChannelLabel == kAudioChannelLabel_RearSurroundLeft ||
               desc.mChannelLabel == kAudioChannelLabel_RearSurroundRight {
                hasRear = true
            }
            if desc.mChannelLabel == kAudioChannelLabel_LeftSurround ||
               desc.mChannelLabel == kAudioChannelLabel_RightSurround {
                hasSide = true
            }
        }
        return hasRear && !hasSide
    }

    private static func extractTrackFormatInfo(track: AVAssetTrack, fallbackURL: URL) -> FormatInfo? {
        guard let fd = track.formatDescriptions.first else { return nil }
        let afd = fd as! CMAudioFormatDescription
        guard let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(afd) else { return nil }
        let asbd = asbdPtr.pointee
        let ch = Int(asbd.mChannelsPerFrame)
        guard ch >= 1 && ch <= Int(MAX_MC_CHANNELS), asbd.mSampleRate > 0 else { return nil }

        let sr = Int(asbd.mSampleRate.rounded())
        let bd = asbd.mBitsPerChannel > 0 ? Int(asbd.mBitsPerChannel) : 32
        var totalFrames: Int64 = 0
        let durationSeconds = CMTimeGetSeconds(track.timeRange.duration)
        if durationSeconds.isFinite && durationSeconds > 0 {
            totalFrames = Int64((durationSeconds * asbd.mSampleRate).rounded())
        }
        if totalFrames <= 0 {
            var ef: ExtAudioFileRef?
            if ExtAudioFileOpenURL(fallbackURL as CFURL, &ef) == noErr, let file = ef {
                defer { ExtAudioFileDispose(file) }
                var len: Int64 = 0
                var sz = UInt32(MemoryLayout<Int64>.size)
                if ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &sz, &len) == noErr, len > 0 {
                    totalFrames = len
                }
            }
        }

        return FormatInfo(
            sampleRate: sr,
            bitDepth: bd,
            channelCount: ch,
            totalFrames: totalFrames,
            channelLayoutTag: canonicalLayoutTag(for: ch)
        )
    }

    private static func canStartAVAssetReader(
        asset: AVURLAsset,
        track: AVAssetTrack,
        targetLayoutTag: AudioChannelLayoutTag
    ) -> Bool {
        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: makeAVOutputSettings(targetLayoutTag: targetLayoutTag))
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        let started = reader.startReading()
        if started {
            reader.cancelReading()
        }
        return started
    }

    private static func openExtAudioFile(url: URL) -> (ExtAudioFileRef, FormatInfo)? {
        var ef: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &ef) == noErr, let file = ef else {
            return nil
        }

        var fileFormat = AudioStreamBasicDescription()
        var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &sz, &fileFormat) == noErr,
              fileFormat.mChannelsPerFrame >= 1,
              fileFormat.mChannelsPerFrame <= UInt32(MAX_MC_CHANNELS),
              fileFormat.mSampleRate > 0 else {
            ExtAudioFileDispose(file)
            return nil
        }

        let ch = Int(fileFormat.mChannelsPerFrame)
        let targetTag = canonicalLayoutTag(for: ch)

        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: fileFormat.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: fileFormat.mChannelsPerFrame,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard ExtAudioFileSetProperty(
            file,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientFormat
        ) == noErr else {
            ExtAudioFileDispose(file)
            return nil
        }

        if targetTag != kAudioChannelLayoutTag_Unknown {
            var acl = AudioChannelLayout(
                mChannelLayoutTag: targetTag,
                mChannelBitmap: [],
                mNumberChannelDescriptions: 0,
                mChannelDescriptions: AudioChannelDescription()
            )
            let layoutStatus = ExtAudioFileSetProperty(
                file,
                kExtAudioFileProperty_ClientChannelLayout,
                UInt32(MemoryLayout<AudioChannelLayout>.size),
                &acl
            )
            if layoutStatus != noErr {
                ExtAudioFileDispose(file)
                return nil
            }
        }

        var totalFrames: Int64 = 0
        var lenSz = UInt32(MemoryLayout<Int64>.size)
        _ = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &lenSz, &totalFrames)

        let info = FormatInfo(
            sampleRate: Int(fileFormat.mSampleRate.rounded()),
            bitDepth: fileFormat.mBitsPerChannel > 0 ? Int(fileFormat.mBitsPerChannel) : 32,
            channelCount: ch,
            totalFrames: max(0, totalFrames),
            channelLayoutTag: targetTag
        )
        return (file, info)
    }
}
