// PlaybackDefaultsTests.swift
// ytsplayerTests

import XCTest
@testable import YM_Pro

final class PlaybackDefaultsTests: XCTestCase {

    private static let trackedKeys = [
        "isBitPerfect",
        "hogModeEnabled",
        "dspEqEnabled",
        "dspCrossfeedEnabled",
        "allowDownsampling",
        "outputDeviceUID",
        "outputDeviceID"
    ]

    private var savedDefaults: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = [:]
        for key in Self.trackedKeys {
            if let existing = UserDefaults.standard.object(forKey: key) {
                savedDefaults[key] = existing
            }
        }
    }

    override func tearDownWithError() throws {
        for key in Self.trackedKeys {
            if let value = savedDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        try super.tearDownWithError()
    }

    func testCContextDefaultsBitPerfectToFalse() {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        XCTAssertFalse(AEC_GetIsBitPerfect(ctx), "AudioEngineContext must default isBitPerfect to false")
        XCTAssertEqual(AEC_GetSoftwareVolume(ctx), 1.0)
    }

    @MainActor
    func testFreshPlaybackDefaultsAreDisabled() {
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        let engine = CoreAudioHALEngine()
        defer {
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }
        let vm = PlaybackViewModel(halEngine: engine)

        XCTAssertFalse(vm.isBitPerfect, "isBitPerfect should default to false on first open")
        XCTAssertFalse(vm.isHogMode, "isHogMode should default to false on first open")
        XCTAssertFalse(engine.isBitPerfect)
        XCTAssertFalse(engine.isHogMode)
        XCTAssertFalse(vm.isVolumeControlLocked)
    }

    @MainActor
    func testBitPerfectAndHogPersistenceAcrossReinitialization() {
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        let engine1 = CoreAudioHALEngine()
        let vm1 = PlaybackViewModel(halEngine: engine1)

        vm1.isBitPerfect = true
        XCTAssertEqual(UserDefaults.standard.object(forKey: "isBitPerfect") as? Bool, true)
        XCTAssertTrue(engine1.isBitPerfect)

        vm1.setHogMode(true)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "hogModeEnabled") as? Bool, true)

        let engine2 = CoreAudioHALEngine()
        let vm2 = PlaybackViewModel(halEngine: engine2)
        defer {
            vm2.setHogMode(false)
            engine2.stopPlayback()
        }

        XCTAssertTrue(vm2.isBitPerfect, "isBitPerfect=true must persist across new PlaybackViewModel instances")
        XCTAssertEqual(UserDefaults.standard.object(forKey: "hogModeEnabled") as? Bool, true)
    }

    @MainActor
    func testVolumeControlLockRulesAndSoftwareMuteBehavior() {
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.setHogMode(false)
            engine.stopPlayback()
        }

        // 1. Neither mode active -> unlocked, software volume + mute work cleanly
        XCTAssertFalse(vm.isVolumeControlLocked)
        vm.volume = 0.8
        XCTAssertEqual(engine.softwareVolume, 0.8, accuracy: 0.001)

        vm.adjustVolume(by: -0.3)
        XCTAssertEqual(vm.volume, 0.5, accuracy: 0.01)
        XCTAssertEqual(engine.softwareVolume, 0.5, accuracy: 0.01)

        vm.toggleHardwareMute()
        XCTAssertEqual(vm.volume, 0.0, accuracy: 0.001)
        XCTAssertEqual(engine.softwareVolume, 0.0, accuracy: 0.001, "Mute in software volume mode must mute softwareVolume")

        vm.toggleHardwareMute()
        XCTAssertEqual(vm.volume, 0.5, accuracy: 0.01)
        XCTAssertEqual(engine.softwareVolume, 0.5, accuracy: 0.01)

        // 2. Only Bit-Perfect active -> locked ONLY when !hasHardwareVolume
        vm.isBitPerfect = true
        XCTAssertEqual(vm.isVolumeControlLocked, !vm.hasHardwareVolume)

        // 3. Only Hog Mode active -> unlocked if Hog Mode was acquired
        vm.isBitPerfect = false
        vm.setHogMode(true)
        if vm.isHogMode {
            XCTAssertFalse(vm.isVolumeControlLocked, "Hog Mode alone must NOT lock volume controls")

            // 4. Both Bit-Perfect AND Hog Mode active -> locked!
            vm.isBitPerfect = true
            XCTAssertTrue(vm.isVolumeControlLocked, "Bit-Perfect + Hog Mode together MUST lock volume controls")

            let lockedValue = vm.volume
            let targetWhenLocked = lockedValue > 0.5 ? 0.2 : 0.8
            vm.volume = targetWhenLocked
            XCTAssertEqual(vm.volume, lockedValue, accuracy: 0.001, "Locked volume setter must revert")

            vm.adjustVolume(by: -0.25)
            XCTAssertEqual(vm.volume, lockedValue, accuracy: 0.001, "adjustVolume must no-op when locked")
        }
    }

    @MainActor
    func testUnsupportedSampleRateOptionARefusalAndAutoDownsample() async throws {
        let engine = CoreAudioHALEngine()
        defer {
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        try XCTSkipIf(!engine.isValidOutputDevice(engine.currentDeviceID), "No valid output audio device available")
        try XCTSkipIf(engine.isSampleRateSupported(192_000), "Active output device natively supports 192 kHz")

        let tempWAV = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_192khz_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        try Self.writeSilentWAV(at: tempWAV, sampleRate: 192_000, bitsPerSample: 24, durationSeconds: 0.15)

        // Option A: Auto-Downsample OFF -> must refuse silent wrong-speed playback even if caller passed 44100
        UserDefaults.standard.set(false, forKey: "allowDownsampling")
        let failed = await engine.loadTrack(filePath: tempWAV.path, expectedSampleRate: 44_100)
        XCTAssertFalse(failed, "Option A must refuse 192kHz track on lower-max hardware when Auto-Downsample is OFF")
        XCTAssertNotNil(engine.lastLoadError)
        XCTAssertTrue(engine.lastLoadError?.localizedCaseInsensitiveContains("192") == true)

        // Auto-Downsample ON -> if 96kHz is supported, must downsample 2x cleanly to 96kHz
        if engine.isSampleRateSupported(96_000) {
            UserDefaults.standard.set(true, forKey: "allowDownsampling")
            let ok = await engine.loadTrack(filePath: tempWAV.path, expectedSampleRate: 44_100)
            XCTAssertTrue(ok, "192kHz track should downsample 2x to 96kHz when Auto-Downsample is ON")
            XCTAssertNil(engine.lastLoadError)
            XCTAssertEqual(engine.context.pointee.downsampleRatio, 2)
            XCTAssertEqual(engine.context.pointee.sampleRate, 96_000)
        }
    }

    private static func writeSilentWAV(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double
    ) throws {
        let bytesPerSample = UInt32(bitsPerSample / 8)
        let frameCount = max(1, UInt32(Double(sampleRate) * durationSeconds))
        let pcmByteCount = frameCount * UInt32(channels) * bytesPerSample
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + pcmByteCount))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(pcmByteCount)
        data.append(Data(count: Int(pcmByteCount)))
        try data.write(to: url)
    }
}
