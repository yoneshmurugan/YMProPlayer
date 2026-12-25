// PlaybackDefaultsTests.swift
// ytsplayerTests

import XCTest
import CoreAudio
@testable import YM_Pro

final class PlaybackDefaultsTests: XCTestCase {

    private static let trackedKeys = [
        "isBitPerfect",
        "hogModeEnabled",
        "dspEqEnabled",
        "dspCrossfeedEnabled",
        "allowDownsampling",
        "outputDeviceUID",
        "outputDeviceID",
        "repeatMode",
        "perOutputEQLockEnabled",
        "perOutputEQProfilesJSON",
        "dspEqGains",
        "dspEqPreampDB",
        "dspEqPresetName",
        "useAppleAtmosDecoder",
        "hdmiDiscreteSurroundEnabled"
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
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "perOutputEQLockEnabled", "useAppleAtmosDecoder"] {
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
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "perOutputEQLockEnabled", "useAppleAtmosDecoder"] {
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
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "perOutputEQLockEnabled", "useAppleAtmosDecoder"] {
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

    @MainActor
    func testPlaybackViewModelShuffleToggleAndOrderPreservation() async throws {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 12)
        vm.play(track: tracks[3], queue: tracks, startIndex: 3)

        XCTAssertFalse(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 3)
        XCTAssertEqual(vm.queue.map(\.track.id), tracks.map(\.id))

        let activeItemId = vm.queue[3].id
        vm.toggleShuffle()

        XCTAssertTrue(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 0, "Enabling shuffle must keep active item at index 0")
        XCTAssertEqual(vm.queue.first?.id, activeItemId)
        XCTAssertEqual(vm.unshuffledQueue.map(\.track.id), tracks.map(\.id), "Original queue order must be preserved")
        XCTAssertEqual(Set(vm.queue.map(\.id)), Set(vm.unshuffledQueue.map(\.id)))

        vm.toggleShuffle()

        XCTAssertFalse(vm.isShuffled)
        XCTAssertTrue(vm.unshuffledQueue.isEmpty)
        XCTAssertEqual(vm.queue.map(\.track.id), tracks.map(\.id), "Disabling shuffle must restore original order")
        XCTAssertEqual(vm.queueIndex, 3, "queueIndex must realign to active item on unshuffle")
        XCTAssertEqual(vm.queue[vm.queueIndex].id, activeItemId)
    }

    @MainActor
    func testPlaybackViewModelPlayShuffled() {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 10)
        vm.playShuffled(tracks: tracks)

        XCTAssertTrue(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.queue.count, tracks.count)
        XCTAssertEqual(vm.unshuffledQueue.map(\.track.id), tracks.map(\.id))
        XCTAssertEqual(Set(vm.queue.map(\.track.id)), Set(tracks.map(\.id)))

        let activeItemId = vm.queue[0].id
        vm.toggleShuffle()
        XCTAssertFalse(vm.isShuffled)
        XCTAssertEqual(vm.queue.map(\.track.id), tracks.map(\.id))
        XCTAssertEqual(vm.queue[vm.queueIndex].id, activeItemId)
    }

    @MainActor
    func testPlaybackViewModelRemoveFromQueueAndClearQueue() {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 5)
        vm.play(track: tracks[2], queue: tracks, startIndex: 2)
        XCTAssertEqual(vm.queueIndex, 2)

        // Remove item before active index -> queueIndex decrements
        let firstItemId = vm.queue[0].id
        vm.removeFromQueue(itemId: firstItemId)
        XCTAssertEqual(vm.queue.count, 4)
        XCTAssertEqual(vm.queueIndex, 1)
        XCTAssertEqual(vm.queue[vm.queueIndex].track.id, tracks[2].id)

        // Remove item after active index -> queueIndex stays unchanged
        vm.removeFromQueue(at: 3)
        XCTAssertEqual(vm.queue.count, 3)
        XCTAssertEqual(vm.queueIndex, 1)

        // Removing while shuffled also removes from unshuffledQueue
        vm.toggleShuffle()
        XCTAssertEqual(vm.queue.count, 3)
        XCTAssertEqual(vm.unshuffledQueue.count, 3)
        let trailingId = vm.queue[2].id
        vm.removeFromQueue(itemId: trailingId)
        XCTAssertEqual(vm.queue.count, 2)
        XCTAssertEqual(vm.unshuffledQueue.count, 2)
        XCTAssertFalse(vm.unshuffledQueue.contains(where: { $0.id == trailingId }))

        // Clear queue resets everything cleanly
        vm.clearQueue()
        XCTAssertTrue(vm.queue.isEmpty)
        XCTAssertTrue(vm.unshuffledQueue.isEmpty)
        XCTAssertFalse(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertNil(vm.currentTrack)
        XCTAssertFalse(vm.isPlaying)
    }

    func testRenderCallbackHandlesNonInterleavedAndMultiChannelBuffers() {
        let ctx = AudioEngineContext_Create(1024)!
        defer { AudioEngineContext_Destroy(ctx) }

        AEC_SetIsPlaying(ctx, true)
        AEC_SetIsBitPerfect(ctx, true)

        let frames = 4
        var inputStereo: [Float] = [
            0.25, -0.5,
            0.50, -0.25,
            0.75, -0.125,
            1.00,  0.125
        ]
        let written = RingBuffer_Write(ctx.pointee.ringBuffer, &inputStereo, frames)
        XCTAssertEqual(written, frames)

        // Multi-buffer non-interleaved 4-channel output (e.g. multi-channel USB DAC)
        let ablPtr = AudioBufferList.allocate(maximumBuffers: 4)
        defer { free(ablPtr.unsafeMutablePointer) }

        var ch0 = [Float](repeating: 99, count: frames)
        var ch1 = [Float](repeating: 99, count: frames)
        var ch2 = [Float](repeating: 99, count: frames)
        var ch3 = [Float](repeating: 99, count: frames)

        let byteSize = UInt32(frames * MemoryLayout<Float>.size)
        ch0.withUnsafeMutableBytes { p0 in
            ch1.withUnsafeMutableBytes { p1 in
                ch2.withUnsafeMutableBytes { p2 in
                    ch3.withUnsafeMutableBytes { p3 in
                        ablPtr[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: p0.baseAddress)
                        ablPtr[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: p1.baseAddress)
                        ablPtr[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: p2.baseAddress)
                        ablPtr[3] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: p3.baseAddress)

                        var now = AudioTimeStamp()
                        let status = AudioDevice_RenderCallback(0, &now, nil, nil, ablPtr.unsafeMutablePointer, &now, ctx)
                        XCTAssertEqual(status, noErr)
                    }
                }
            }
        }

        XCTAssertEqual(ch0, [0.25, 0.50, 0.75, 1.00])
        XCTAssertEqual(ch1, [-0.5, -0.25, -0.125, 0.125])
        XCTAssertEqual(ch2, [0, 0, 0, 0], "Unused non-interleaved channel 2 must be zeroed")
        XCTAssertEqual(ch3, [0, 0, 0, 0], "Unused non-interleaved channel 3 must be zeroed")
    }

    @MainActor
    func testRepeatModeCyclingAndPersistence() {
        UserDefaults.standard.removeObject(forKey: "repeatMode")

        let engine1 = CoreAudioHALEngine()
        let vm1 = PlaybackViewModel(halEngine: engine1)
        defer {
            _ = engine1.setHogModeSafe(false)
            engine1.stopPlayback()
        }

        XCTAssertEqual(vm1.repeatMode, .off, "RepeatMode must default to .off")
        XCTAssertEqual(RepeatMode.off.systemImage, "repeat")
        XCTAssertEqual(RepeatMode.all.systemImage, "repeat")
        XCTAssertEqual(RepeatMode.one.systemImage, "repeat.1")

        vm1.cycleRepeatMode()
        XCTAssertEqual(vm1.repeatMode, .all)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "repeatMode"), "all")

        vm1.cycleRepeatMode()
        XCTAssertEqual(vm1.repeatMode, .one)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "repeatMode"), "one")

        let engine2 = CoreAudioHALEngine()
        let vm2 = PlaybackViewModel(halEngine: engine2)
        defer {
            _ = engine2.setHogModeSafe(false)
            engine2.stopPlayback()
        }

        XCTAssertEqual(vm2.repeatMode, .one, "RepeatMode must persist across PlaybackViewModel instances")

        vm2.cycleRepeatMode()
        XCTAssertEqual(vm2.repeatMode, .off)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "repeatMode"), "off")
    }

    @MainActor
    func testSkipNextAndPreviousQueueWrappingUnderRepeatAll() async throws {
        UserDefaults.standard.removeObject(forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 3)
        vm.play(track: tracks[2], queue: tracks, startIndex: 2)
        try await Task.sleep(nanoseconds: 50_000_000)

        var queueEndedCount = 0
        vm.onQueueEnded = { queueEndedCount += 1 }

        // Under .off, skipNext() at end of queue invokes onQueueEnded without wrapping
        vm.skipNext()
        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertEqual(vm.queueIndex, 2)

        // Under .all, skipNext() at end of queue wraps to index 0
        vm.repeatMode = .all
        vm.skipNext()
        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertEqual(vm.queueIndex, 0, "skipNext() at end of queue must wrap to index 0 under .all")
        try await Task.sleep(nanoseconds: 50_000_000)

        // Under .all with elapsed > 3s, skipPrevious() restarts current track instead of wrapping
        vm.currentSampleRate = 44_100
        AEC_SetTotalFrames(engine.context, 44_100 * 60)
        AEC_SetCurrentFrame(engine.context, 44_100 * 5)
        vm.skipPrevious()
        XCTAssertEqual(vm.queueIndex, 0, "skipPrevious() with elapsed > 3s must restart current track")
        XCTAssertEqual(engine.currentFrameValue, 0)

        // Under .all with elapsed <= 3s at index 0, skipPrevious() wraps to last track
        AEC_SetCurrentFrame(engine.context, 44_100 * 2)
        vm.skipPrevious()
        XCTAssertEqual(vm.queueIndex, 2, "skipPrevious() at index 0 with elapsed <= 3s must wrap to queue.count - 1 under .all")
    }

    @MainActor
    func testSyncFromEngineRepeatOneReloadsCurrentTrackWithoutAdvancing() async throws {
        UserDefaults.standard.removeObject(forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 3)
        vm.play(track: tracks[1], queue: tracks, startIndex: 1)
        try await Task.sleep(nanoseconds: 50_000_000)

        var queueEndedCount = 0
        vm.onQueueEnded = { queueEndedCount += 1 }

        // EOF under .one must reload current track at queueIndex 1 without advancing
        vm.repeatMode = .one
        vm.currentTrack = tracks[1]
        vm.isPlaying = true
        AEC_SetTotalFrames(engine.context, 44_100)
        AEC_SetCurrentFrame(engine.context, 44_100)

        vm.syncFromEngine()

        XCTAssertEqual(vm.queueIndex, 1, "EOF under RepeatMode.one must keep queueIndex on the current track")
        XCTAssertEqual(vm.currentTrack?.id, tracks[1].id)
        XCTAssertEqual(queueEndedCount, 0)
        try await Task.sleep(nanoseconds: 50_000_000)

        // EOF under .off advances to the next track via skipNext()
        vm.repeatMode = .off
        vm.currentTrack = tracks[1]
        vm.isPlaying = true
        AEC_SetTotalFrames(engine.context, 44_100)
        AEC_SetCurrentFrame(engine.context, 44_100)

        vm.syncFromEngine()

        XCTAssertEqual(vm.queueIndex, 2, "EOF under RepeatMode.off must advance to next track")
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    private static func makeTestTracks(count: Int) -> [TrackViewModel] {
        (1...count).map { idx in
            TrackViewModel(
                id: Int64(idx),
                filePath: "/nonexistent/test_track_\(idx).flac",
                title: "Track \(idx)",
                trackNumber: idx,
                discNumber: 1,
                duration: 180.0 + Double(idx),
                sampleRate: 44_100,
                bitDepth: 16,
                artistName: "Artist",
                albumTitle: "Album",
                albumArtworkPath: nil,
                lyrics: nil,
                fileSize: 10_000_000,
                bitrate: 900_000,
                channels: 2,
                playCount: 0,
                isFavorite: false,
                genre: nil,
                composer: nil,
                comment: nil,
                publisher: nil,
                isrc: nil,
                bpm: nil
            )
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
