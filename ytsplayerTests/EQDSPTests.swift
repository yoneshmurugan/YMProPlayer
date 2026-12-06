// EQDSPTests.swift
// ytsplayerTests

import XCTest
import CoreAudio
@testable import YM_Pro

final class EQDSPTests: XCTestCase {

    private var suiteDefaults: UserDefaults!
    private var suiteName: String!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.ytsplayer.tests.eq.\(UUID().uuidString)"
        suiteDefaults = UserDefaults(suiteName: suiteName)
        suiteDefaults.removePersistentDomain(forName: suiteName)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EQDSPTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            suiteDefaults?.removePersistentDomain(forName: suiteName)
        }
        suiteDefaults = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testEQPreampAtomicAccessorAndDefault() {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        XCTAssertEqual(AudioEngine_GetEQPreampDB(ctx), 0.0, accuracy: 1e-6)
        XCTAssertEqual(ctx.pointee.eq_lastSampleRate, 0.0, accuracy: 1e-6)

        AudioEngine_SetEQPreampDB(ctx, -6.5)
        XCTAssertEqual(AudioEngine_GetEQPreampDB(ctx), -6.5, accuracy: 1e-5)

        AudioEngine_SetEQPreampDB(ctx, 3.25)
        XCTAssertEqual(AudioEngine_GetEQPreampDB(ctx), 3.25, accuracy: 1e-5)
    }

    func testRenderCallbackAppliesPreampOnlyWhenEQEnabled() {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        ctx.pointee.sampleRate = 48_000
        ctx.pointee.channels = 2
        AEC_SetIsPlaying(ctx, true)
        AEC_SetIsBitPerfect(ctx, false)
        AEC_SetSoftwareVolume(ctx, 1.0)
        AEC_SetTrackReplayGain(ctx, 1.0)
        AudioEngine_SetEQPreampDB(ctx, -6.0206) // ~0.5x linear amplitude

        let frames = 4
        var input: [Float] = [
            0.8, -0.8,
            0.6, -0.6,
            0.4, -0.4,
            0.2, -0.2
        ]

        // 1. With EQ disabled, eqPreampDB must NOT attenuate output
        AEC_SetEQEnabled(ctx, false)
        XCTAssertEqual(RingBuffer_Write(ctx.pointee.ringBuffer, &input, frames), frames)
        let outDisabled = renderInterleavedStereo(ctx: ctx, frames: frames)
        XCTAssertEqual(outDisabled[0], 0.8, accuracy: 1e-4)
        XCTAssertEqual(outDisabled[1], -0.8, accuracy: 1e-4)

        // 2. With EQ enabled and flat 0 dB band gains, preamp attenuates cleanly
        AEC_SetEQEnabled(ctx, true)
        for band in 0..<10 {
            AEC_SetEQBandGain(ctx, Int32(band), 0.0)
        }
        XCTAssertEqual(RingBuffer_Write(ctx.pointee.ringBuffer, &input, frames), frames)
        let outEnabled = renderInterleavedStereo(ctx: ctx, frames: frames)
        let expectedScale = powf(10.0, -6.0206 / 20.0)
        XCTAssertEqual(outEnabled[0], 0.8 * expectedScale, accuracy: 1e-4)
        XCTAssertEqual(outEnabled[1], -0.8 * expectedScale, accuracy: 1e-4)
        XCTAssertEqual(outEnabled[6], 0.2 * expectedScale, accuracy: 1e-4)
    }

    func testRenderCallbackRecalculatesBiquadCoefficientsOnSampleRateChangeWithConstantGains() {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        ctx.pointee.channels = 2
        AEC_SetIsPlaying(ctx, true)
        AEC_SetIsBitPerfect(ctx, false)
        AEC_SetSoftwareVolume(ctx, 1.0)
        AEC_SetTrackReplayGain(ctx, 1.0)
        AEC_SetEQEnabled(ctx, true)

        // Set a constant non-zero gain on band 5 (1 kHz) and band 9 (16 kHz)
        AEC_SetEQBandGain(ctx, 5, 6.0)
        AEC_SetEQBandGain(ctx, 9, 4.0)

        let frames = 16
        var silence = [Float](repeating: 0.25, count: frames * 2)

        // Render at 44.1 kHz first
        ctx.pointee.sampleRate = 44_100
        XCTAssertEqual(RingBuffer_Write(ctx.pointee.ringBuffer, &silence, frames), frames)
        _ = renderInterleavedStereo(ctx: ctx, frames: frames)

        XCTAssertEqual(ctx.pointee.eq_lastSampleRate, 44_100.0, accuracy: 1e-3)
        let b0_44k_1k = ctx.pointee.eq_b0.5
        let b1_44k_1k = ctx.pointee.eq_b1.5
        let a1_44k_1k = ctx.pointee.eq_a1.5
        let b1_44k_16k = ctx.pointee.eq_b1.9

        // Switch sample rate to 96 kHz WITHOUT touching EQ band gains
        ctx.pointee.sampleRate = 96_000
        XCTAssertEqual(RingBuffer_Write(ctx.pointee.ringBuffer, &silence, frames), frames)
        _ = renderInterleavedStereo(ctx: ctx, frames: frames)

        XCTAssertEqual(ctx.pointee.eq_lastSampleRate, 96_000.0, accuracy: 1e-3)
        let b0_96k_1k = ctx.pointee.eq_b0.5
        let b1_96k_1k = ctx.pointee.eq_b1.5
        let a1_96k_1k = ctx.pointee.eq_a1.5
        let b1_96k_16k = ctx.pointee.eq_b1.9

        XCTAssertNotEqual(b0_44k_1k, b0_96k_1k, accuracy: 1e-4, "b0 at 1 kHz must recalculate when sample rate changes")
        XCTAssertNotEqual(b1_44k_1k, b1_96k_1k, accuracy: 1e-3, "b1 at 1 kHz must recalculate when sample rate changes")
        XCTAssertNotEqual(a1_44k_1k, a1_96k_1k, accuracy: 1e-3, "a1 at 1 kHz must recalculate when sample rate changes")
        XCTAssertNotEqual(b1_44k_16k, b1_96k_16k, accuracy: 1e-3, "b1 at 16 kHz must recalculate when sample rate changes")

        // Verify analytical biquad b1 = -2*cos(w0)/(1 + alpha/A) for 1 kHz at 96 kHz
        let fs: Float = 96_000.0
        let f0: Float = 1_000.0
        let A = powf(10.0, 6.0 / 40.0)
        let w0 = 2.0 * Float.pi * f0 / fs
        let alpha = sinf(w0) / (2.0 * 1.41)
        let expectedB1 = (-2.0 * cosf(w0)) / (1.0 + alpha / A)
        XCTAssertEqual(b1_96k_1k, expectedB1, accuracy: 1e-5)
    }

    @MainActor
    func testEQPresetStoreBundleDecodeSearchAndAutoPreamp() {
        let store = EQPresetStore(userDefaults: suiteDefaults, bundle: Bundle.main)

        XCTAssertGreaterThanOrEqual(store.bundledPresets.count, 50, "AutoEQPresets.json should decode full preset catalog")
        XCTAssertTrue(store.bundledPresets.allSatisfy { $0.gains.count == 10 })

        let hd600Matches = store.searchPresets(query: "sennheiser 600", category: .headphone)
        XCTAssertTrue(hd600Matches.contains { $0.id == "sennheiser-hd600" })

        let iemMatches = store.searchPresets(query: "blessing", category: .iem)
        XCTAssertFalse(iemMatches.isEmpty)
        XCTAssertTrue(iemMatches.allSatisfy { $0.category == .iem })

        // autoPreampDB calculations
        XCTAssertEqual(EQPresetStore.autoPreampDB(for: [0, 0, -2, 0, 0, 0, 0, 0, 0, 0]), 0.0, accuracy: 1e-4)
        XCTAssertEqual(EQPresetStore.autoPreampDB(for: [5.6, 4.2, 0, -1, 0, 0, 0, 0, 0, 0]), -5.6, accuracy: 1e-4)
        XCTAssertEqual(EQPresetStore.autoPreampDB(for: [18.0, 0, 0, 0, 0, 0, 0, 0, 0, 0]), -15.0, accuracy: 1e-4)
    }

    @MainActor
    func testEQPresetStoreCustomPersistenceAndAPOImport() throws {
        let store1 = EQPresetStore(userDefaults: suiteDefaults, bundle: Bundle.main)
        let saved = store1.saveCustomPreset(
            name: "Late Night Reference",
            preampDB: -3.5,
            gains: [3.5, 2.0, 0, 0, 0, 1.0, 1.5, 0, -1.0, -1.5]
        )
        XCTAssertTrue(store1.isCustomPreset(saved))

        let store2 = EQPresetStore(userDefaults: suiteDefaults, bundle: Bundle.main)
        XCTAssertTrue(store2.customPresets.contains { $0.id == saved.id && $0.name == "Late Night Reference" })

        // Import EqualizerAPO GraphicEQ .txt
        let apoURL = tempDir.appendingPathComponent("Test_Headphone_APO.txt")
        let apoText = """
        Preamp: -4.2 dB
        GraphicEQ: 31.5 4.0; 63 3.0; 125 1.0; 250 0.0; 500 0.0; 1000 0.5; 2000 1.5; 4000 2.0; 8000 -1.0; 16000 0.5
        """
        try apoText.write(to: apoURL, atomically: true, encoding: .utf8)

        let imported = try store2.importEqualizerAPO(from: apoURL)
        XCTAssertEqual(imported.name, "Test Headphone APO")
        XCTAssertEqual(imported.preampDB, -4.2, accuracy: 0.05)
        XCTAssertEqual(imported.gains.count, 10)
        XCTAssertEqual(imported.gains[0], 4.0, accuracy: 0.1)
        XCTAssertEqual(imported.gains[8], -1.0, accuracy: 0.1)

        store2.deleteCustomPreset(id: saved.id)
        XCTAssertFalse(store2.customPresets.contains { $0.id == saved.id })
    }

    // MARK: - Helpers

    private func renderInterleavedStereo(ctx: UnsafeMutablePointer<AudioEngineContext>, frames: Int) -> [Float] {
        var output = [Float](repeating: 0, count: frames * 2)
        let byteSize = UInt32(output.count * MemoryLayout<Float>.size)

        let ablPtr = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(ablPtr.unsafeMutablePointer) }

        output.withUnsafeMutableBytes { rawBuf in
            ablPtr[0] = AudioBuffer(
                mNumberChannels: 2,
                mDataByteSize: byteSize,
                mData: rawBuf.baseAddress
            )
            var now = AudioTimeStamp()
            let status = AudioDevice_RenderCallback(0, &now, nil, nil, ablPtr.unsafeMutablePointer, &now, ctx)
            XCTAssertEqual(status, noErr)
        }
        return output
    }
}
