// BitPerfectTests.swift
// ytsplayerTests
//
// Objective bit-exact round-trip verification for YM Pro's real C audio pipeline:
//   RFC 9639 VERBATIM FLAC -> FLACDecoderWorker -> SPSCRingBuffer -> AudioDevice_RenderCallback -> Float32 -> Int16/Int24
//
// Also verifies that Bit-Perfect mode strictly bypasses BOTH softwareVolume AND trackReplayGain.

import XCTest
import CoreAudio
@testable import YM_Pro

final class BitPerfectTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BitPerfectTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - 16-bit & 24-bit End-to-End FLAC Round-Trip Tests

    func testFLAC16Bit44100RoundTripIsBitExact() throws {
        let frameCount = 2048
        let (left, right) = makeStressSamples(frameCount: frameCount, bitsPerSample: 16)
        let flacURL = try writeVerbatimStereoFLAC(
            left: left,
            right: right,
            sampleRate: 44_100,
            bitsPerSample: 16,
            filename: "stress_16bit_44k.flac"
        )

        let rendered = try decodeAndRenderThroughRealEngine(
            flacURL: flacURL,
            frameCount: frameCount,
            expectedSampleRate: 44_100,
            expectedBitDepth: 16,
            isBitPerfect: true,
            softwareVolume: 1.0,
            replayGain: 1.0
        )

        let scale: Float = 32_768.0 // 2^15
        for i in 0..<frameCount {
            let outL = rendered[i * 2]
            let outR = rendered[i * 2 + 1]
            let expectedL = Float(left[i]) / scale
            let expectedR = Float(right[i]) / scale

            XCTAssertEqual(outL.bitPattern, expectedL.bitPattern, "16-bit L float mismatch at frame \(i)")
            XCTAssertEqual(outR.bitPattern, expectedR.bitPattern, "16-bit R float mismatch at frame \(i)")
            XCTAssertEqual(Int32(outL * scale), left[i], "16-bit L integer mismatch at frame \(i)")
            XCTAssertEqual(Int32(outR * scale), right[i], "16-bit R integer mismatch at frame \(i)")
        }
    }

    func testFLAC24Bit96000RoundTripIsBitExact() throws {
        let frameCount = 2048
        let (left, right) = makeStressSamples(frameCount: frameCount, bitsPerSample: 24)
        let flacURL = try writeVerbatimStereoFLAC(
            left: left,
            right: right,
            sampleRate: 96_000,
            bitsPerSample: 24,
            filename: "stress_24bit_96k.flac"
        )

        let rendered = try decodeAndRenderThroughRealEngine(
            flacURL: flacURL,
            frameCount: frameCount,
            expectedSampleRate: 96_000,
            expectedBitDepth: 24,
            isBitPerfect: true,
            softwareVolume: 1.0,
            replayGain: 1.0
        )

        let scale: Float = 8_388_608.0 // 2^23
        for i in 0..<frameCount {
            let outL = rendered[i * 2]
            let outR = rendered[i * 2 + 1]
            let expectedL = Float(left[i]) / scale
            let expectedR = Float(right[i]) / scale

            XCTAssertEqual(outL.bitPattern, expectedL.bitPattern, "24-bit L float mismatch at frame \(i)")
            XCTAssertEqual(outR.bitPattern, expectedR.bitPattern, "24-bit R float mismatch at frame \(i)")
            XCTAssertEqual(Int32(outL * scale), left[i], "24-bit L integer mismatch at frame \(i)")
            XCTAssertEqual(Int32(outR * scale), right[i], "24-bit R integer mismatch at frame \(i)")
        }
    }

    // MARK: - Bit-Perfect Bypass Tests (ReplayGain + Software Volume)

    func testBitPerfectBypassesReplayGainAndSoftwareVolume() throws {
        let frameCount = 2048
        let (left, right) = makeStressSamples(frameCount: frameCount, bitsPerSample: 24)
        let flacURL = try writeVerbatimStereoFLAC(
            left: left,
            right: right,
            sampleRate: 48_000,
            bitsPerSample: 24,
            filename: "bypass_24bit_48k.flac"
        )

        // Even with ReplayGain at -6 dB (~0.501) and softwareVolume at 0.35,
        // Bit-Perfect mode must deliver 0-bit-error unmodified PCM samples.
        let rgScalar = Float(pow(10.0, -6.0 / 20.0))
        let rendered = try decodeAndRenderThroughRealEngine(
            flacURL: flacURL,
            frameCount: frameCount,
            expectedSampleRate: 48_000,
            expectedBitDepth: 24,
            isBitPerfect: true,
            softwareVolume: 0.35,
            replayGain: rgScalar
        )

        let scale: Float = 8_388_608.0
        for i in 0..<frameCount {
            XCTAssertEqual(Int32(rendered[i * 2] * scale), left[i], "ReplayGain/SW vol leaked into L at frame \(i)")
            XCTAssertEqual(Int32(rendered[i * 2 + 1] * scale), right[i], "ReplayGain/SW vol leaked into R at frame \(i)")
        }
    }

    func testNonBitPerfectAppliesReplayGainAndSoftwareVolume() throws {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        ctx.pointee.sampleRate = 48_000
        ctx.pointee.channels = 2
        AEC_SetIsPlaying(ctx, true)
        AEC_SetOutputGain(ctx, 1.0)
        AEC_SetEQEnabled(ctx, false)
        AEC_SetCrossfeedEnabled(ctx, false)

        let rgScalar = Float(pow(10.0, -6.0206 / 20.0)) // ~0.5x
        let swVolume: Float = 0.5
        AEC_SetIsBitPerfect(ctx, false)
        AEC_SetSoftwareVolume(ctx, swVolume)
        AEC_SetTrackReplayGain(ctx, rgScalar)

        let frames = 4
        var input: [Float] = [
            0.8, -0.8,
            0.4, -0.4,
            0.2, -0.2,
            0.0,  0.0
        ]
        XCTAssertEqual(RingBuffer_Write(ctx.pointee.ringBuffer, &input, frames), frames)
        let out = renderInterleavedStereo(ctx: ctx, frames: frames)

        let expectedFactor = swVolume * rgScalar
        XCTAssertEqual(out[0], 0.8 * expectedFactor, accuracy: 1e-5)
        XCTAssertEqual(out[1], -0.8 * expectedFactor, accuracy: 1e-5)
        XCTAssertEqual(out[2], 0.4 * expectedFactor, accuracy: 1e-5)
        XCTAssertEqual(out[3], -0.4 * expectedFactor, accuracy: 1e-5)
    }

    @MainActor
    func testSignalPathReportsReplayGainBypassedInBitPerfectMode() {
        let keys = ["isBitPerfect", "dspEqEnabled", "dspCrossfeedEnabled"]
        let previous = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        defer {
            for (k, v) in previous {
                if let v {
                    UserDefaults.standard.set(v, forKey: k)
                } else {
                    UserDefaults.standard.removeObject(forKey: k)
                }
            }
        }

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer { engine.stopPlayback() }

        vm.currentTrack = TrackViewModel(
            id: 1,
            filePath: "/tmp/test.flac",
            title: "Test Track",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            artistName: "Test Artist",
            albumTitle: "Test Album",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 2304,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
        vm.eqEnabled = false
        vm.crossfeedEnabled = false
        vm.isBitPerfect = true

        let details = SignalPathDetails.from(playbackVM: vm, replayGainMode: "album")
        XCTAssertEqual(details.qualityTitle, "Lossless · Bit-Perfect")
        XCTAssertEqual(details.dspSummary, "Bypassed (Bit-Transparent)")
        XCTAssertEqual(details.replayGainDetail, "Bypassed (Bit-Perfect)")
    }

    // MARK: - Engine Execution Helper

    private func decodeAndRenderThroughRealEngine(
        flacURL: URL,
        frameCount: Int,
        expectedSampleRate: UInt32,
        expectedBitDepth: UInt32,
        isBitPerfect: Bool,
        softwareVolume: Float,
        replayGain: Float
    ) throws -> [Float] {
        // Capacity = frameCount * 2 (power of 2) so pre-buffer threshold (half = frameCount) triggers immediately.
        let ringCapacity = frameCount * 2
        let ctx = AudioEngineContext_Create(ringCapacity)!
        defer { AudioEngineContext_Destroy(ctx) }

        ctx.pointee.downsampleRatio = 1
        AEC_SetOutputGain(ctx, 1.0)
        AEC_SetEQEnabled(ctx, false)
        AEC_SetCrossfeedEnabled(ctx, false)
        AEC_SetIsBitPerfect(ctx, isBitPerfect)
        AEC_SetSoftwareVolume(ctx, softwareVolume)
        AEC_SetTrackReplayGain(ctx, replayGain)

        guard let worker = flacURL.path.withCString({ FLACDecoder_Create($0, ctx) }) else {
            throw NSError(domain: "BitPerfectTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "FLACDecoder_Create failed"])
        }
        defer {
            FLACDecoder_Stop(worker)
            FLACDecoder_Destroy(worker)
        }

        XCTAssertEqual(ctx.pointee.sampleRate, expectedSampleRate)
        XCTAssertEqual(ctx.pointee.bitDepth, expectedBitDepth)
        XCTAssertEqual(ctx.pointee.channels, 2)
        XCTAssertEqual(AEC_GetTotalFrames(ctx), UInt64(frameCount))

        FLACDecoder_Start(worker)

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if AEC_GetIsPlaying(ctx) && RingBuffer_AvailableToRead(ctx.pointee.ringBuffer) == frameCount {
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }

        XCTAssertTrue(AEC_GetIsPlaying(ctx), "Decoder did not reach playing/pre-buffered state")
        XCTAssertEqual(RingBuffer_AvailableToRead(ctx.pointee.ringBuffer), frameCount, "Unexpected decoded frame count")

        let rendered = renderInterleavedStereo(ctx: ctx, frames: frameCount)
        XCTAssertEqual(AEC_GetCurrentFrame(ctx), UInt64(frameCount))
        return rendered
    }

    private func renderInterleavedStereo(ctx: UnsafeMutablePointer<AudioEngineContext>, frames: Int) -> [Float] {
        var output = [Float](repeating: 0.0, count: frames * 2)
        var now = AudioTimeStamp()
        var inTime = AudioTimeStamp()
        var outTime = AudioTimeStamp()

        output.withUnsafeMutableBytes { rawBytes in
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(rawBytes.count),
                    mData: rawBytes.baseAddress
                )
            )
            let status = AudioDevice_RenderCallback(0, &now, nil, &inTime, &bufferList, &outTime, ctx)
            XCTAssertEqual(status, noErr)
        }
        return output
    }

    // MARK: - Deterministic Stress Sample Generator

    private func makeStressSamples(frameCount: Int, bitsPerSample: Int) -> (left: [Int32], right: [Int32]) {
        let minVal: Int32 = -(Int32(1) << (bitsPerSample - 1))
        let maxVal: Int32 = (Int32(1) << (bitsPerSample - 1)) - 1

        // Start with exact boundary & LSB edge cases
        let edges: [Int32] = [
            0, 1, -1, 2, -2,
            minVal, maxVal,
            minVal + 1, maxVal - 1,
            minVal / 2, maxVal / 2,
            minVal / 2 + 1, maxVal / 2 - 1,
            0x5555, -0x5555
        ]

        var left = [Int32]()
        var right = [Int32]()
        left.reserveCapacity(frameCount)
        right.reserveCapacity(frameCount)

        // Deterministic xorshift32 PRNG covering the entire integer range uniformly
        var seedL: UInt32 = 0x1357_9BDF
        var seedR: UInt32 = 0x2468_ACE1
        let mask: UInt32 = (UInt32(1) << bitsPerSample) - 1
        let signBit: UInt32 = UInt32(1) << (bitsPerSample - 1)

        func nextSample(_ state: inout UInt32) -> Int32 {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            let raw = state & mask
            if (raw & signBit) != 0 {
                return Int32(bitPattern: raw | ~mask)
            }
            return Int32(raw)
        }

        for i in 0..<frameCount {
            if i < edges.count {
                left.append(edges[i])
                right.append(edges[edges.count - 1 - i])
            } else {
                left.append(nextSample(&seedL))
                right.append(nextSample(&seedR))
            }
        }
        return (left, right)
    }

    // MARK: - Minimal Pure-Swift RFC 9639 VERBATIM Stereo FLAC Writer

    private func writeVerbatimStereoFLAC(
        left: [Int32],
        right: [Int32],
        sampleRate: UInt32,
        bitsPerSample: Int,
        filename: String
    ) throws -> URL {
        precondition(left.count == right.count && !left.isEmpty && left.count <= 65535)
        precondition(bitsPerSample == 16 || bitsPerSample == 24)

        let frameCount = left.count
        var data = Data()
        data.append(contentsOf: [0x66, 0x4C, 0x61, 0x43]) // "fLaC"

        // STREAMINFO metadata block (isLast = true, type = 0, length = 34)
        data.append(contentsOf: [0x80, 0x00, 0x00, 0x22])
        appendUInt16BE(&data, UInt16(frameCount)) // minBlockSize
        appendUInt16BE(&data, UInt16(frameCount)) // maxBlockSize
        data.append(contentsOf: [0x00, 0x00, 0x00]) // minFrameSize (unknown)
        data.append(contentsOf: [0x00, 0x00, 0x00]) // maxFrameSize (unknown)

        // 20-bit sampleRate | 3-bit (channels-1) | 5-bit (bps-1) | 36-bit totalSamples
        let packed: UInt64 =
            (UInt64(sampleRate) << 44) |
            (UInt64(1) << 41) | // 2 channels -> 1
            (UInt64(bitsPerSample - 1) << 36) |
            UInt64(frameCount)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((packed >> shift) & 0xFF))
        }
        data.append(contentsOf: [UInt8](repeating: 0, count: 16)) // MD5 signature unset

        // Frame header
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xF8]) // sync code + fixed blocksize
        frame.append(0x70) // blocksize code 0111 (16-bit bs-1 follows), sample rate 0000 (from STREAMINFO)
        frame.append(0x10) // channel assignment 0001 (L/R stereo), sample size 000 (from STREAMINFO), reserved 0
        frame.append(0x00) // UTF-8 coded frame number = 0
        appendUInt16BE(&frame, UInt16(frameCount - 1))
        frame.append(flacCRC8(frame))

        // Subframe 0 (Left) & Subframe 1 (Right): VERBATIM (0b000001 << 1 = 0x02)
        appendVerbatimSubframe(&frame, samples: left, bitsPerSample: bitsPerSample)
        appendVerbatimSubframe(&frame, samples: right, bitsPerSample: bitsPerSample)

        // Frame footer: CRC-16
        appendUInt16BE(&frame, flacCRC16(frame))
        data.append(frame)

        let url = tempDir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func appendVerbatimSubframe(_ out: inout Data, samples: [Int32], bitsPerSample: Int) {
        out.append(0x02)
        if bitsPerSample == 16 {
            for s in samples {
                let u = UInt16(bitPattern: Int16(truncatingIfNeeded: s))
                appendUInt16BE(&out, u)
            }
        } else {
            for s in samples {
                let u = UInt32(bitPattern: s)
                out.append(UInt8((u >> 16) & 0xFF))
                out.append(UInt8((u >> 8) & 0xFF))
                out.append(UInt8(u & 0xFF))
            }
        }
    }

    private func appendUInt16BE(_ out: inout Data, _ value: UInt16) {
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private func flacCRC8(_ bytes: Data) -> UInt8 {
        var crc: UInt8 = 0
        for b in bytes {
            crc ^= b
            for _ in 0..<8 {
                if (crc & 0x80) != 0 {
                    crc = (crc << 1) ^ 0x07
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }

    private func flacCRC16(_ bytes: Data) -> UInt16 {
        var crc: UInt16 = 0
        for b in bytes {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x8005
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}
