// PlaybackDefaultsTests.swift
// ytsplayerTests

import XCTest
import AppKit
import CoreAudio
import GRDB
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
        "isGaplessEnabled",
        "perOutputEQLockEnabled",
        "perOutputEQProfilesJSON",
        "dspEqGains",
        "dspEqPreampDB",
        "dspEqPresetName",
        "useAppleAtmosDecoder",
        "hdmiDiscreteSurroundEnabled",
        "spatialAudioMode",
        "spatialGainTrim",
        "spatialLastEnabledMode"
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

    @MainActor
    func testShuffleAvoidsIdentityOrderOnSmallQueuesAndPlayPreservesShuffle() {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        // toggleShuffle() on 3 tracks keeps active at index 0 and changes order of remaining 2 tracks
        let threeTracks = Self.makeTestTracks(count: 3)
        vm.play(track: threeTracks[0], queue: threeTracks, startIndex: 0)
        vm.toggleShuffle()

        XCTAssertTrue(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.queue.first?.track.id, threeTracks[0].id)
        XCTAssertNotEqual(vm.queue.map(\.track.id), threeTracks.map(\.id), "Shuffle on 3 tracks must avoid returning identical order")
        XCTAssertEqual(vm.unshuffledQueue.map(\.track.id), threeTracks.map(\.id))

        // play(track:queue:startIndex:) from the same unshuffled list preserves shuffle and jumps to matching shuffled item
        let savedShuffledIDs = vm.queue.map(\.id)
        let targetTrack = threeTracks[2]
        let expectedItemId = vm.unshuffledQueue[2].id
        vm.play(track: targetTrack, queue: threeTracks, startIndex: 2)

        XCTAssertTrue(vm.isShuffled, "Playing a track from the current unshuffled list must preserve shuffle")
        XCTAssertEqual(vm.queue.map(\.id), savedShuffledIDs, "Shuffled queue order must remain unchanged when jumping inside same list")
        XCTAssertEqual(vm.queue[vm.queueIndex].id, expectedItemId)

        // play(track:queue:startIndex:) with a new queue while shuffled preserves shuffle, puts clicked track at index 0
        let newTracks = Self.makeTestTracks(count: 5, idOffset: 100)
        vm.play(track: newTracks[3], queue: newTracks, startIndex: 3)

        XCTAssertTrue(vm.isShuffled, "Playing a new list while shuffled must keep shuffle enabled")
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.queue.first?.track.id, newTracks[3].id)
        XCTAssertEqual(vm.unshuffledQueue.map(\.track.id), newTracks.map(\.id))
        XCTAssertNotEqual(
            vm.queue.dropFirst().map(\.track.id),
            newTracks.filter { $0.id != newTracks[3].id }.map(\.id),
            "Remaining tracks in new shuffled queue must avoid identity order"
        )

        // playShuffled() on 2 tracks avoids identity order
        let twoTracks = Self.makeTestTracks(count: 2, idOffset: 200)
        vm.playShuffled(tracks: twoTracks)

        XCTAssertTrue(vm.isShuffled)
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.unshuffledQueue.map(\.track.id), twoTracks.map(\.id))
        XCTAssertNotEqual(vm.queue.map(\.track.id), twoTracks.map(\.id), "playShuffled() on 2 tracks must visibly change order")
    }

    @MainActor
    func testPlayNextInsertsAfterActiveAndSyncsUnshuffledQueue() {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 3)
        let injected1 = Self.makeTestTracks(count: 1, idOffset: 50)[0]
        let injected2 = Self.makeTestTracks(count: 1, idOffset: 60)[0]

        // playNext on empty queue starts with that track
        vm.playNext(tracks[0])
        XCTAssertEqual(vm.queue.map(\.track.id), [tracks[0].id])
        XCTAssertEqual(vm.queueIndex, 0)

        // Replace with 3-track queue and insert after active index 1
        vm.play(track: tracks[1], queue: tracks, startIndex: 1)
        vm.playNext(injected1)
        XCTAssertEqual(vm.queue.map(\.track.id), [tracks[0].id, tracks[1].id, injected1.id, tracks[2].id])
        XCTAssertEqual(vm.queueIndex, 1)

        // While shuffled, playNext inserts right after active item in both queue and unshuffledQueue
        vm.toggleShuffle()
        let activeItemId = vm.queue[vm.queueIndex].id
        vm.playNext(injected2)

        XCTAssertEqual(vm.queue[vm.queueIndex + 1].track.id, injected2.id)
        if let unshuffledActiveIdx = vm.unshuffledQueue.firstIndex(where: { $0.id == activeItemId }) {
            XCTAssertEqual(vm.unshuffledQueue[unshuffledActiveIdx + 1].track.id, injected2.id)
        } else {
            XCTFail("Active item must exist in unshuffledQueue")
        }
    }

    @MainActor
    func testSingleTrackRepeatModesAndEndOfQueueStopsCleanly() async throws {
        UserDefaults.standard.removeObject(forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let single = Self.makeTestTracks(count: 1)
        vm.play(track: single[0], queue: single, startIndex: 0)
        try await Task.sleep(nanoseconds: 50_000_000)

        var queueEndedCount = 0
        vm.onQueueEnded = { queueEndedCount += 1 }

        // .off EOF stops cleanly, clears AEC_GetIsPlaying (no 15Hz EOF loop), resets progress to 0
        vm.repeatMode = .off
        vm.currentTrack = single[0]
        vm.isPlaying = true
        AEC_SetIsPlaying(engine.context, true)
        AEC_SetTotalFrames(engine.context, 44_100 * 10)
        AEC_SetCurrentFrame(engine.context, 44_100 * 10)

        vm.syncFromEngine()

        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertFalse(vm.isPlaying)
        XCTAssertFalse(AEC_GetIsPlaying(engine.context), "stopAtEndOfQueue must clear C engine isPlaying flag")
        XCTAssertEqual(vm.playbackProgress, 0.0, accuracy: 0.0001)
        XCTAssertEqual(vm.currentTimeString, "0:00")
        XCTAssertEqual(AEC_GetCurrentFrame(engine.context), 0)

        // Subsequent poll must not re-fire EOF / onQueueEnded
        vm.syncFromEngine()
        XCTAssertEqual(queueEndedCount, 1)

        // .all on single track wraps to index 0 without invoking onQueueEnded
        vm.repeatMode = .all
        vm.skipNext()
        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertEqual(vm.queueIndex, 0)
        try await Task.sleep(nanoseconds: 50_000_000)

        vm.skipPrevious()
        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertEqual(vm.queueIndex, 0)
        try await Task.sleep(nanoseconds: 50_000_000)

        // .one on single track reloads index 0 on EOF without invoking onQueueEnded
        vm.repeatMode = .one
        vm.currentTrack = single[0]
        vm.isPlaying = true
        AEC_SetTotalFrames(engine.context, 44_100 * 10)
        AEC_SetCurrentFrame(engine.context, 44_100 * 10)

        vm.syncFromEngine()

        XCTAssertEqual(queueEndedCount, 1)
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.currentTrack?.id, single[0].id)
        try await Task.sleep(nanoseconds: 50_000_000)

        // .off skipPrevious at index 0 with elapsed <= 3s restarts track at 0 instead of wrapping
        vm.repeatMode = .off
        vm.currentSampleRate = 44_100
        AEC_SetTotalFrames(engine.context, 44_100 * 60)
        AEC_SetCurrentFrame(engine.context, 44_100 * 2)
        vm.skipPrevious()
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(engine.currentFrameValue, 0)
    }

    @MainActor
    func testRepeatAllAndShuffleWrapping() async throws {
        UserDefaults.standard.removeObject(forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 4)
        vm.play(track: tracks[0], queue: tracks, startIndex: 0)
        vm.toggleShuffle()
        vm.repeatMode = .all
        try await Task.sleep(nanoseconds: 50_000_000)

        let shuffledIDs = vm.queue.map(\.track.id)

        // Wrap backwards from index 0 to last track in shuffled order
        vm.currentSampleRate = 44_100
        AEC_SetTotalFrames(engine.context, 44_100 * 60)
        AEC_SetCurrentFrame(engine.context, 44_100)
        vm.skipPrevious()

        XCTAssertEqual(vm.queueIndex, 3)
        XCTAssertEqual(vm.queue[vm.queueIndex].track.id, shuffledIDs[3])
        try await Task.sleep(nanoseconds: 50_000_000)

        // Wrap forwards from last track to index 0 in shuffled order
        vm.skipNext()
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.queue[vm.queueIndex].track.id, shuffledIDs[0])
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    @MainActor
    func testGaplessEligibilityInvalidationAndRepeatOneOverride() async throws {
        UserDefaults.standard.set(true, forKey: "isGaplessEnabled")
        UserDefaults.standard.set("off", forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let flac1 = Self.makeTestTracks(count: 1, idOffset: 0, sampleRate: 44_100, channels: 2, fileExtension: "flac")[0]
        let flac2 = Self.makeTestTracks(count: 1, idOffset: 1, sampleRate: 44_100, channels: 2, fileExtension: "flac")[0]
        let flac96 = Self.makeTestTracks(count: 1, idOffset: 2, sampleRate: 96_000, channels: 2, fileExtension: "flac")[0]
        let flacMulti = Self.makeTestTracks(count: 1, idOffset: 3, sampleRate: 44_100, channels: 6, fileExtension: "flac")[0]
        let mp3Next = Self.makeTestTracks(count: 1, idOffset: 4, sampleRate: 44_100, channels: 2, fileExtension: "mp3")[0]

        func primeNearEOF(track: TrackViewModel, queue: [TrackViewModel], index: Int = 0) async throws {
            vm.play(track: track, queue: queue, startIndex: index)
            try await Task.sleep(nanoseconds: 50_000_000)
            vm.currentTrack = track
            vm.currentSampleRate = track.sampleRate
            vm.isPlaying = true
            vm.playbackProgress = 0.96
            AEC_SetIsPlaying(engine.context, true)
            AEC_SetTotalFrames(engine.context, UInt64(track.sampleRate) * 100)
            AEC_SetCurrentFrame(engine.context, UInt64(track.sampleRate) * 96)
            vm.syncFromEngine()
        }

        // Ineligible: non-FLAC next track
        try await primeNearEOF(track: flac1, queue: [flac1, mp3Next])
        XCTAssertFalse(vm.isGaplessEnqueued, "Non-FLAC transitions must not set gaplessTrackEnqueued")

        // Ineligible: mismatched sample rate
        try await primeNearEOF(track: flac1, queue: [flac1, flac96])
        XCTAssertFalse(vm.isGaplessEnqueued, "Mismatched sample rates must not set gaplessTrackEnqueued")

        // Ineligible: multichannel next track
        try await primeNearEOF(track: flac1, queue: [flac1, flacMulti])
        XCTAssertFalse(vm.isGaplessEnqueued, "Multichannel tracks must not enter stereo gapless enqueue")

        // Eligible: matching stereo FLAC -> FLAC near EOF
        try await primeNearEOF(track: flac1, queue: [flac1, flac2])
        XCTAssertTrue(vm.isGaplessEnqueued, "Matching stereo FLAC -> FLAC past 95% must enqueue gapless")

        // Repeat One override retains native gapless enqueue (pointing at current FLAC track)
        vm.repeatMode = .one
        XCTAssertTrue(vm.isGaplessEnqueued, "Switching to Repeat One with active native FLAC enqueue must override with current track")

        // Switching from Repeat .all (last track) to .off invalidates gapless enqueue
        vm.repeatMode = .all
        try await primeNearEOF(track: flac2, queue: [flac1, flac2], index: 1)
        XCTAssertTrue(vm.isGaplessEnqueued, "Last track under Repeat All should enqueue index 0 gaplessly")
        vm.repeatMode = .off
        XCTAssertFalse(vm.isGaplessEnqueued, "Switching from Repeat All to Off at last track must clear gapless enqueue")

        // Non-scrubbing seek invalidates gapless enqueue
        try await primeNearEOF(track: flac1, queue: [flac1, flac2])
        XCTAssertTrue(vm.isGaplessEnqueued)
        vm.isScrubbing = false
        vm.seek(to: 0.25)
        XCTAssertFalse(vm.isGaplessEnqueued, "Seeking must clear gapless enqueue flag")

        // Toggling shuffle moves active flac2 from index 1 -> 0 and refreshes gapless enqueue to flac1
        vm.repeatMode = .all
        try await primeNearEOF(track: flac2, queue: [flac1, flac2], index: 1)
        XCTAssertTrue(vm.isGaplessEnqueued)
        vm.repeatMode = .off
        XCTAssertFalse(vm.isGaplessEnqueued)
        vm.toggleShuffle()
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertTrue(vm.isGaplessEnqueued, "Shuffling last track to index 0 near EOF should re-enqueue the new next FLAC track")

        // clearQueue resets shuffle & gapless state cleanly
        vm.clearQueue()
        XCTAssertFalse(vm.isShuffled)
        XCTAssertFalse(vm.isGaplessEnqueued)

        // Removing queued next track clears gapless enqueue
        try await primeNearEOF(track: flac1, queue: [flac1, flac2])
        XCTAssertTrue(vm.isGaplessEnqueued)
        vm.removeFromQueue(at: 1)
        XCTAssertFalse(vm.isGaplessEnqueued)
    }

    @MainActor
    func testEQDisabledForSpatialInspectorTabAndQuickPicksCache() {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        // InspectorPanelTab defaults and transitions
        XCTAssertEqual(InspectorPanelTab.queue.rawValue, "queue")
        XCTAssertEqual(InspectorPanelTab.lyrics.rawValue, "lyrics")
        XCTAssertEqual(vm.inspectorTab, .queue)
        vm.inspectorTab = .lyrics
        XCTAssertEqual(vm.inspectorTab, .lyrics)
        vm.inspectorTab = .queue
        XCTAssertEqual(vm.inspectorTab, .queue)

        // ListenNowQuickPicksCache defaults and assignment
        let emptyCache = ListenNowQuickPicksCache()
        XCTAssertTrue(emptyCache.tracks.isEmpty)
        XCTAssertEqual(emptyCache.totalTrackCount, 0)
        XCTAssertNil(vm.listenNowQuickPicksCache)
        let picks = Self.makeTestTracks(count: 3)
        vm.listenNowQuickPicksCache = ListenNowQuickPicksCache(tracks: picks, totalTrackCount: 42)
        XCTAssertEqual(vm.listenNowQuickPicksCache?.tracks.map(\.id), picks.map(\.id))
        XCTAssertEqual(vm.listenNowQuickPicksCache?.totalTrackCount, 42)

        // isEQDisabledForSpatial rules
        let stereo = Self.makeTestTracks(count: 1, sampleRate: 44_100, channels: 2, fileExtension: "flac")[0]
        let multichannel = Self.makeTestTracks(count: 1, idOffset: 10, sampleRate: 48_000, channels: 6, fileExtension: "m4a")[0]

        vm.currentTrack = nil
        XCTAssertFalse(vm.isEQDisabledForSpatial)

        vm.currentTrack = stereo
        XCTAssertFalse(vm.isEQDisabledForSpatial)

        vm.currentTrack = multichannel
        XCTAssertTrue(vm.isEQDisabledForSpatial)

        // Returning to stereo re-enables EQ
        vm.currentTrack = stereo
        XCTAssertFalse(vm.isEQDisabledForSpatial)

        // Empty Finder paths must safely no-op
        PlaybackViewModel.showInFinder(path: "")
        PlaybackViewModel.showInFinder(path: "   ")
        PlaybackViewModel.showInFinder(paths: [])
    }

    func testEnhancedLRCAppleMusicLrcRedSRTWebVTTAndPlainLyricsParsing() {
        // Example A: Apple Music / Paxsenix inline word timestamps + metadata + v1:
        let exampleA = """
        [ti:hate that i made you love me]
        [ar:Ariana Grande]
        [by:Mornye via Paxsenix API (source: Apple Music)]

        v1: <00:10.112>i <00:11.371>can't <00:11.653>tell <00:12.021>you <00:12.371>why<00:13.497>
        v1: <00:13.580>but <00:13.852>something <00:14.602>inside<00:15.882>
        """
        let parsedA = LyricsOverlayView.parseLyrics(exampleA)
        XCTAssertEqual(parsedA.count, 2)
        XCTAssertEqual(parsedA[0].time ?? -1, 10.112, accuracy: 0.001)
        XCTAssertEqual(parsedA[0].text, "i can't tell you why")
        XCTAssertEqual(parsedA[1].time ?? -1, 13.580, accuracy: 0.001)
        XCTAssertEqual(parsedA[1].text, "but something inside")

        // Example B: lrc.red zero-space word tags with duplicate adjacent timestamps
        let exampleB = """
        [ti:Oxytocin]
        [ar:Billie Eilish]
        [by:Mornye via Paxsenix API (source: lrc.red)]

        v1:<00:16.255>Can't<00:16.535><00:16.535>take<00:16.796><00:16.796>it<00:16.995><00:16.995>back<00:17.272><00:17.272>once<00:17.515><00:17.515>it's<00:17.715><00:17.715>been<00:17.967><00:17.967>set<00:18.476><00:18.476>in<00:18.923><00:18.923>mo<00:19.355><00:19.355>tion<00:20.199>
        """
        let parsedB = LyricsOverlayView.parseLyrics(exampleB)
        XCTAssertEqual(parsedB.count, 1)
        XCTAssertEqual(parsedB[0].time ?? -1, 16.255, accuracy: 0.001)
        XCTAssertEqual(parsedB[0].text, "Can't take it back once it's been set in mo tion")

        // Metadata + [offset:500] (positive shifts earlier, clamped >= 0) + multi-timestamp + [bg:]
        let multiLRC = """
        [offset:500]
        [00:00.20]Intro line
        [00:12.00][01:15.00]Chorus [bg:echo]
        [00:05.00]Middle line
        """
        let parsedMulti = LyricsOverlayView.parseLyrics(multiLRC)
        XCTAssertEqual(parsedMulti.count, 4)
        XCTAssertEqual(parsedMulti[0].time ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(parsedMulti[0].text, "Intro line")
        XCTAssertEqual(parsedMulti[1].time ?? -1, 4.5, accuracy: 0.001)
        XCTAssertEqual(parsedMulti[1].text, "Middle line")
        XCTAssertEqual(parsedMulti[2].time ?? -1, 11.5, accuracy: 0.001)
        XCTAssertEqual(parsedMulti[2].text, "Chorus echo")
        XCTAssertEqual(parsedMulti[3].time ?? -1, 74.5, accuracy: 0.001)
        XCTAssertEqual(parsedMulti[3].text, "Chorus echo")

        // SRT cues (sequence numbers stripped, comma fractional seconds supported)
        let srt = """
        1
        00:00:02,250 --> 00:00:04,500
        First SRT line

        2
        00:01:05,000 --> 00:01:08,000
        Second line part A
        part B
        """
        let parsedSRT = LyricsOverlayView.parseLyrics(srt)
        XCTAssertEqual(parsedSRT.count, 2)
        XCTAssertEqual(parsedSRT[0].time ?? -1, 2.25, accuracy: 0.001)
        XCTAssertEqual(parsedSRT[0].text, "First SRT line")
        XCTAssertEqual(parsedSRT[1].time ?? -1, 65.0, accuracy: 0.001)
        XCTAssertEqual(parsedSRT[1].text, "Second line part A part B")

        // WebVTT cues (header + NOTE block dropped, inline tags stripped)
        let vtt = """
        WEBVTT

        NOTE Ignore this metadata block

        00:00:03.500 --> 00:00:06.000
        <i><v Singer>Hello world</v></i>
        """
        let parsedVTT = LyricsOverlayView.parseLyrics(vtt)
        XCTAssertEqual(parsedVTT.count, 1)
        XCTAssertEqual(parsedVTT[0].time ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(parsedVTT[0].text, "Hello world")

        // Plain unsynced lyrics
        let plain = "Line one\nLine two"
        let parsedPlain = LyricsOverlayView.parseLyrics(plain)
        XCTAssertEqual(parsedPlain.count, 2)
        XCTAssertNil(parsedPlain[0].time)
        XCTAssertEqual(parsedPlain[0].text, "Line one")
        XCTAssertNil(parsedPlain[1].time)
        XCTAssertEqual(parsedPlain[1].text, "Line two")

        // Empty / nil lyrics
        XCTAssertTrue(LyricsOverlayView.parseLyrics(nil).isEmpty)
        XCTAssertTrue(LyricsOverlayView.parseLyrics("").isEmpty)
    }

    @MainActor
    func testSpatialAudioMasterTogglePersistenceAndModeRestoration() {
        UserDefaults.standard.removeObject(forKey: "spatialLastEnabledMode")
        UserDefaults.standard.set(SpatialAudioMode.off.rawValue, forKey: SpatialAudioMode.userDefaultsKey)
        UserDefaults.standard.set(false, forKey: SpatialAudioMode.useAppleAtmosDecoderKey)

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        XCTAssertFalse(vm.isSpatialAudioEnabled)
        XCTAssertEqual(vm.spatialMode, .off)

        // Turning ON with no prior saved mode defaults to .dryStudio
        vm.setSpatialAudioEnabled(true)
        XCTAssertTrue(vm.isSpatialAudioEnabled)
        XCTAssertEqual(vm.spatialMode, .dryStudio)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "spatialLastEnabledMode"), SpatialAudioMode.dryStudio.rawValue)

        // Selecting .movie persists as last enabled mode
        vm.spatialMode = .movie
        XCTAssertEqual(UserDefaults.standard.string(forKey: "spatialLastEnabledMode"), SpatialAudioMode.movie.rawValue)

        // Turning OFF clears both spatialMode and useAppleAtmosDecoder while remembering .movie
        vm.useAppleAtmosDecoder = true
        vm.setSpatialAudioEnabled(false)
        XCTAssertFalse(vm.isSpatialAudioEnabled)
        XCTAssertEqual(vm.spatialMode, .off)
        XCTAssertFalse(vm.useAppleAtmosDecoder)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "spatialLastEnabledMode"), SpatialAudioMode.movie.rawValue)

        // Turning ON restores .movie
        vm.setSpatialAudioEnabled(true)
        XCTAssertTrue(vm.isSpatialAudioEnabled)
        XCTAssertEqual(vm.spatialMode, .movie)

        // Even if spatialMode is .off, useAppleAtmosDecoder = true keeps master toggle ON; disabling clears it
        vm.spatialMode = .off
        vm.useAppleAtmosDecoder = true
        XCTAssertTrue(vm.isSpatialAudioEnabled)
        vm.setSpatialAudioEnabled(false)
        XCTAssertFalse(vm.isSpatialAudioEnabled)
        XCTAssertFalse(vm.useAppleAtmosDecoder)
        XCTAssertEqual(vm.spatialMode, .off)
    }

    @MainActor
    func testRepeatOneProgressResetAndSkipPreviousRestartHonestIsPlaying() async throws {
        UserDefaults.standard.set("one", forKey: "repeatMode")

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let tracks = Self.makeTestTracks(count: 2)
        vm.play(track: tracks[0], queue: tracks, startIndex: 0)
        try await Task.sleep(nanoseconds: 50_000_000)

        // Simulate track sitting at EOF (100% / 0:18) under Repeat One
        vm.currentTrack = tracks[0]
        vm.currentSampleRate = 44_100
        vm.playbackProgress = 1.0
        vm.currentTimeString = "0:18"
        vm.isPlaying = true
        AEC_SetTotalFrames(engine.context, 44_100 * 18)
        AEC_SetCurrentFrame(engine.context, 44_100 * 18)

        vm.syncFromEngine()

        // Progress UI must reset immediately to 0:00 without waiting for async reload
        XCTAssertEqual(vm.queueIndex, 0)
        XCTAssertEqual(vm.progressState.playbackProgress, 0.0, accuracy: 0.0001)
        XCTAssertEqual(vm.playbackProgress, 0.0, accuracy: 0.0001)
        XCTAssertEqual(vm.currentTimeString, "0:00")

        // After nonexistent file fails to load, isPlaying must be false honestly
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(vm.isPlaying)

        // skipPrevious() while paused at >3s synchronously resets frame to 0 and keeps isPlaying false
        vm.currentSampleRate = 44_100
        AEC_SetTotalFrames(engine.context, 44_100 * 60)
        AEC_SetCurrentFrame(engine.context, 44_100 * 5)
        vm.skipPrevious()
        XCTAssertEqual(engine.currentFrameValue, 0)
        XCTAssertFalse(vm.isPlaying)

        // skipPrevious() while playing at >3s triggers restartCurrentTrack(), resets UI to 0:00, and honestly clears isPlaying on load failure
        vm.currentTrack = tracks[0]
        vm.playbackProgress = 0.4
        vm.currentTimeString = "0:24"
        vm.isPlaying = true
        AEC_SetCurrentFrame(engine.context, 44_100 * 24)
        vm.skipPrevious()

        XCTAssertEqual(engine.currentFrameValue, 0)
        XCTAssertEqual(vm.progressState.playbackProgress, 0.0, accuracy: 0.0001)
        XCTAssertEqual(vm.currentTimeString, "0:00")

        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(vm.isPlaying, "Failed reload on Previous must leave isPlaying false instead of stuck playing")
    }

    @MainActor
    func testBitPerfectAndHogAutoDisableEQAndCrossfeedWithoutRollback() {
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "perOutputEQLockEnabled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.setHogMode(false)
            engine.stopPlayback()
        }

        // Start with EQ & Crossfeed active
        vm.eqEnabled = true
        vm.crossfeedEnabled = true
        XCTAssertTrue(vm.eqEnabled)
        XCTAssertTrue(vm.crossfeedEnabled)
        XCTAssertFalse(vm.isBitPerfect)

        // Enabling Bit-Perfect must auto-disable EQ & Crossfeed without rolling back Bit-Perfect
        vm.isBitPerfect = true
        XCTAssertTrue(vm.isBitPerfect)
        XCTAssertFalse(vm.eqEnabled)
        XCTAssertFalse(vm.crossfeedEnabled)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "isBitPerfect"), true)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "dspEqEnabled"), false)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "dspCrossfeedEnabled"), false)

        // Explicitly setting EQ / Crossfeed to false must never clobber Bit-Perfect
        vm.eqEnabled = false
        vm.crossfeedEnabled = false
        XCTAssertTrue(vm.isBitPerfect)

        // Enabling EQ turns off Bit-Perfect; enabling Hog Mode then auto-disables EQ & Crossfeed cleanly
        vm.eqEnabled = true
        vm.crossfeedEnabled = true
        XCTAssertFalse(vm.isBitPerfect)

        vm.setHogMode(true)
        XCTAssertFalse(vm.eqEnabled)
        XCTAssertFalse(vm.crossfeedEnabled)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "hogModeEnabled"), true)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "dspEqEnabled"), false)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "dspCrossfeedEnabled"), false)

        if vm.isHogMode {
            vm.eqEnabled = false
            vm.crossfeedEnabled = false
            XCTAssertTrue(vm.isHogMode, "Setting EQ/Crossfeed false must never clobber Hog Mode")
        }
    }

    @MainActor
    func testSidebarPipelineModeLabelAcrossStereoAndMultichannelStates() async throws {
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "perOutputEQLockEnabled", "useAppleAtmosDecoder", "hdmiDiscreteSurroundEnabled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        let suiteName = "com.ytsplayer.tests.sidebar.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suiteDefaults.removePersistentDomain(forName: suiteName)
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let engine = CoreAudioHALEngine()
        let spatialEngine = SpatialAudioEngine(defaults: suiteDefaults)
        let vm = PlaybackViewModel(halEngine: engine, spatialEngine: spatialEngine)
        defer {
            vm.clearQueueAndStop()
            vm.setHogMode(false)
            engine.stopPlayback()
        }

        // Stereo states
        vm.isBitPerfect = false
        vm.setHogMode(false)
        vm.eqEnabled = false
        vm.crossfeedEnabled = false
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "Direct")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "gray")

        vm.eqEnabled = true
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "EQ · DSP")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "blue")

        vm.eqEnabled = false
        vm.crossfeedEnabled = true
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "Crossfeed · DSP")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "blue")

        vm.eqEnabled = true
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "EQ · Crossfeed")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "blue")

        vm.isBitPerfect = true
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "Bit-Perfect")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "purple")

        vm.setHogMode(true)
        if vm.isHogMode {
            XCTAssertEqual(vm.sidebarPipelineModeLabel, "Bit-Perfect · Hog")
            XCTAssertEqual(vm.sidebarPipelineDotColorKey, "orange")

            vm.isBitPerfect = false
            XCTAssertEqual(vm.sidebarPipelineModeLabel, "Hog Mode")
            XCTAssertEqual(vm.sidebarPipelineDotColorKey, "orange")
        }

        // Multichannel states via 6ch WAV fixture
        let temp6ch = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_6ch_sidebar_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temp6ch) }
        try Self.writeSilentWAV(at: temp6ch, sampleRate: 48_000, bitsPerSample: 16, channels: 6, durationSeconds: 0.6)

        vm.useAppleAtmosDecoder = false
        vm.hdmiDiscreteSurroundEnabled = false
        vm.spatialMode = .default

        let multiTrack = TrackViewModel(
            id: 700,
            filePath: temp6ch.path,
            title: "6ch Sidebar Check",
            trackNumber: 1,
            discNumber: 1,
            duration: 0.6,
            sampleRate: 48_000,
            bitDepth: 16,
            artistName: "Test Artist",
            albumTitle: "Test Album",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 768_000,
            channels: 6,
            playCount: 0,
            isFavorite: false,
            codecName: "E-AC-3",
            channelLayout: "5.1",
            isAtmosJOC: true
        )

        vm.play(track: multiTrack, queue: [multiTrack], startIndex: 0)
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && !vm.isSpatialActive {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try XCTSkipIf(!vm.isSpatialActive, "SpatialAudioEngine unavailable on current output device")
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "Spatial")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "cyan")

        vm.spatialMode = .off
        XCTAssertEqual(vm.sidebarPipelineModeLabel, "Downmix")
        XCTAssertEqual(vm.sidebarPipelineDotColorKey, "cyan")
    }

    @MainActor
    func testNavigationGetInfoCopyAndToggleFavoriteWithTempDB() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YMProNavTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = Configuration()
        config.busyMode = .timeout(5.0)
        let db = try DatabasePool(path: tempDir.appendingPathComponent("nav_test.db").path, configuration: config)
        try AppDatabase.migrate(db)

        let (artistId, albumId, trackId) = try db.write { conn -> (Int64, Int64, Int64) in
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Daft Punk')")
            let aId = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Discovery', ?, 2001)", arguments: [aId])
            let alId = conn.lastInsertedRowID
            try conn.execute(
                sql: """
                    INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, isFavorite)
                    VALUES ('/music/one_more_time.flac', 'One More Time', ?, ?, 1, 1, 320.0, 44100, 16, 2, 0)
                    """,
                arguments: [alId, aId]
            )
            return (aId, alId, conn.lastInsertedRowID)
        }

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine, db: db)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let scannedTrack = TrackViewModel(
            id: trackId,
            filePath: "/music/one_more_time.flac",
            title: "One More Time",
            trackNumber: 1,
            discNumber: 1,
            duration: 320.0,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "Daft Punk",
            albumTitle: "Discovery",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 900_000,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )

        // Direct ID lookup
        vm.navigateToAlbum(for: scannedTrack)
        XCTAssertEqual(vm.requestedAlbumNavigation?.id, albumId)
        XCTAssertEqual(vm.requestedAlbumNavigation?.title, "Discovery")
        vm.requestedAlbumNavigation = nil

        vm.navigateToArtist(for: scannedTrack)
        XCTAssertEqual(vm.requestedArtistNavigation?.id, artistId)
        XCTAssertEqual(vm.requestedArtistNavigation?.name, "Daft Punk")
        vm.requestedArtistNavigation = nil

        // Fallback lookup by title/artist name when id == 0
        let fallbackTrack = TrackViewModel(
            id: 0,
            filePath: "/external/other.flac",
            title: "One More Time",
            trackNumber: 1,
            discNumber: 1,
            duration: 320.0,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "daft punk",
            albumTitle: "discovery",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 0,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
        vm.navigateToAlbum(for: fallbackTrack)
        XCTAssertEqual(vm.requestedAlbumNavigation?.id, albumId)
        vm.requestedAlbumNavigation = nil

        vm.navigateToArtist(for: fallbackTrack)
        XCTAssertEqual(vm.requestedArtistNavigation?.id, artistId)
        vm.requestedArtistNavigation = nil

        // Unknown external track safely no-ops
        let unknownTrack = TrackViewModel(
            id: 0,
            filePath: "/external/unknown.flac",
            title: "Mystery",
            trackNumber: 1,
            discNumber: 1,
            duration: 120.0,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "No Such Artist",
            albumTitle: "No Such Album",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 0,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
        vm.navigateToAlbum(for: unknownTrack)
        vm.navigateToArtist(for: unknownTrack)
        XCTAssertNil(vm.requestedAlbumNavigation)
        XCTAssertNil(vm.requestedArtistNavigation)

        // openGetInfo
        vm.openGetInfo(for: scannedTrack)
        XCTAssertEqual(vm.requestedGetInfoTrack?.id, trackId)

        // copyTrackInfo (save & restore pasteboard)
        let pb = NSPasteboard.general
        let savedPasteboard = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let savedPasteboard {
                pb.setString(savedPasteboard, forType: .string)
            }
        }
        vm.copyTrackInfo(scannedTrack)
        XCTAssertEqual(pb.string(forType: .string), "One More Time — Daft Punk (Discovery)")

        // toggleFavorite(for:) flips DB + currentTrack + queue + posts .libraryDidUpdate
        vm.queue = [QueueItem(track: scannedTrack)]
        vm.currentTrack = scannedTrack
        var libraryNotifCount = 0
        let observer = NotificationCenter.default.addObserver(forName: .libraryDidUpdate, object: nil, queue: .main) { _ in
            libraryNotifCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        vm.toggleFavorite(for: scannedTrack)
        XCTAssertEqual(vm.currentTrack?.isFavorite, true)
        XCTAssertEqual(vm.queue.first?.track.isFavorite, true)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [trackId]) }, true)
        XCTAssertEqual(libraryNotifCount, 1)

        vm.toggleFavorite(for: scannedTrack)
        XCTAssertEqual(vm.currentTrack?.isFavorite, false)
        XCTAssertEqual(vm.queue.first?.track.isFavorite, false)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [trackId]) }, false)
        XCTAssertEqual(libraryNotifCount, 2)
    }

    @MainActor
    func testSpatialTestTracksNeverRepeatUnderRepeatOneOrAll() async throws {
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        for testId in [Int64(-9001), Int64(-9002)] {
            let testTrack = TrackViewModel(
                id: testId,
                filePath: "/nonexistent/spatial_test_\(testId).flac",
                title: "Spatial Test \(testId)",
                trackNumber: 1,
                discNumber: 1,
                duration: 2.8,
                sampleRate: 48_000,
                bitDepth: 24,
                artistName: "YM Pro",
                albumTitle: "Spatial Test",
                albumArtworkPath: nil,
                fileSize: nil,
                bitrate: nil,
                channels: 6,
                playCount: 0,
                isFavorite: false,
                codecName: "FLAC",
                channelLayout: "5.1",
                isAtmosJOC: false
            )

            for mode in [RepeatMode.one, RepeatMode.all] {
                vm.repeatMode = mode
                vm.queue = [QueueItem(track: testTrack)]
                vm.queueIndex = 0
                vm.currentTrack = testTrack
                vm.isPlaying = true
                AEC_SetIsPlaying(engine.context, true)
                AEC_SetTotalFrames(engine.context, 48_000 * 3)
                AEC_SetCurrentFrame(engine.context, 48_000 * 3)

                // EOF completion must stop cleanly once without mutating repeatMode
                vm.syncFromEngine()
                XCTAssertEqual(vm.repeatMode, mode, "Spatial test track must never mutate saved repeatMode")
                XCTAssertFalse(vm.isPlaying)
                XCTAssertFalse(AEC_GetIsPlaying(engine.context))
                XCTAssertEqual(vm.playbackProgress, 0.0, accuracy: 0.0001)
                XCTAssertEqual(vm.currentTimeString, "0:00")

                // skipNext() at end of queue must also stop instead of wrapping under .all
                vm.isPlaying = true
                AEC_SetIsPlaying(engine.context, true)
                vm.skipNext()
                XCTAssertEqual(vm.repeatMode, mode)
                XCTAssertFalse(vm.isPlaying)
                XCTAssertFalse(AEC_GetIsPlaying(engine.context))
            }
        }
    }

    private static func makeTestTracks(
        count: Int,
        idOffset: Int64 = 0,
        sampleRate: Int = 44_100,
        channels: Int = 2,
        fileExtension: String = "flac"
    ) -> [TrackViewModel] {
        (1...count).map { idx in
            let id = idOffset + Int64(idx)
            return TrackViewModel(
                id: id,
                filePath: "/nonexistent/test_track_\(id).\(fileExtension)",
                title: "Track \(id)",
                trackNumber: idx,
                discNumber: 1,
                duration: 180.0 + Double(idx),
                sampleRate: sampleRate,
                bitDepth: 16,
                artistName: "Artist",
                albumTitle: "Album",
                albumArtworkPath: nil,
                lyrics: nil,
                fileSize: 10_000_000,
                bitrate: 900_000,
                channels: channels,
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
