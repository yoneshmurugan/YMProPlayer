// CloudStreamingTests.swift
// ytsplayerTests
//
// Offline unit tests for progressive chunked HTTP Range streaming,
// FLACStreamDecoderWorker, AVStreamDecoderWorker, and the Next→Play regression bug.

import XCTest
import Foundation
import AVFoundation
import GRDB
@testable import YM_Pro

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    func get() -> T { lock.withLock { storage } }
    func set(_ value: T) { lock.withLock { storage = value } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&storage) } }
}

private final class MockStreamURLProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockStreamURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self.handler
        }()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CloudStreamingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockStreamURLProtocol.reset()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YMProCloudStreamTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        MockStreamURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func parseRangeHeader(_ header: String?, totalLength: Int) -> (Int, Int) {
        guard let header, header.hasPrefix("bytes=") else {
            return (0, totalLength - 1)
        }
        let spec = header.dropFirst("bytes=".count)
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        let start = Int(parts.first ?? "0") ?? 0
        let end = (parts.count > 1 && !parts[1].isEmpty) ? (Int(parts[1]) ?? (totalLength - 1)) : (totalLength - 1)
        return (max(0, start), min(totalLength - 1, end))
    }

    private func makeRangeResponse(url: URL, payload: Data, request: URLRequest) -> (HTTPURLResponse, Data) {
        let (start, end) = parseRangeHeader(request.value(forHTTPHeaderField: "Range"), totalLength: payload.count)
        let slice = payload.subdata(in: start..<(end + 1))
        let response = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Range": "bytes \(start)-\(end)/\(payload.count)",
                "Content-Length": "\(slice.count)",
                "Accept-Ranges": "bytes"
            ]
        )!
        return (response, slice)
    }

    private func makeStereoWAVData(durationSeconds: Double = 2.0, sampleRate: Double = 44_100) throws -> Data {
        let url = tempDir.appendingPathComponent("fixture.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        let frameCount = AVAudioFrameCount(durationSeconds * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "CloudStreamingTests", code: 1)
        }
        buffer.frameLength = frameCount
        let left = buffer.floatChannelData![0]
        let right = buffer.floatChannelData![1]
        for i in 0..<Int(frameCount) {
            let v = sinf(2.0 * .pi * 440.0 * Float(i) / Float(sampleRate)) * 0.25
            left[i] = v
            right[i] = v
        }
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
            )
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    func testProgressiveStreamFastStartSeekAndCacheCommit() async throws {
        // 1 MB synthetic payload (16 chunks at 64 KB)
        let chunkSize = 65_536
        let totalSize = 16 * chunkSize
        var payload = Data(count: totalSize)
        payload.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<totalSize {
                ptr[i] = UInt8((i * 31 + (i >> 8)) & 0xFF)
            }
        }

        let streamURL = URL(string: "https://mock.pcloud.test/audio/track.bin")!
        let fetchedRanges = LockedValue<[Int]>([])
        let committedExp = expectation(description: "cache committed")
        let committedURLBox = LockedValue<URL?>(nil)

        MockStreamURLProtocol.handler = { req in
            let (start, end) = self.parseRangeHeader(req.value(forHTTPHeaderField: "Range"), totalLength: totalSize)
            fetchedRanges.mutate { $0.append(start / chunkSize) }
            let slice = payload.subdata(in: start..<(end + 1))
            let resp = HTTPURLResponse(
                url: streamURL,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(totalSize)",
                    "Content-Length": "\(slice.count)"
                ]
            )!
            return (resp, slice)
        }

        let cache = CloudAudioCacheManager(
            cacheRootURL: tempDir.appendingPathComponent("cache", isDirectory: true),
            session: MockStreamURLProtocol.makeSession(),
            userDefaults: UserDefaults(suiteName: "CloudStreamTest-\(UUID().uuidString)")!
        )

        let partURL = tempDir.appendingPathComponent("part-\(UUID().uuidString).part")
        let stream = CloudProgressiveStream(
            cacheKey: "src_file1",
            fileExtension: "bin",
            expectedSize: nil,
            partFileURL: partURL,
            chunkSize: chunkSize,
            maxConcurrentFetches: 1,
            session: MockStreamURLProtocol.makeSession(),
            urlResolver: { streamURL },
            onCompleted: { url in
                let saved = try? cache.commitCompletedStream(
                    from: url,
                    cacheKey: "src_file1",
                    expectedSize: Int64(totalSize),
                    fileExtension: "bin"
                )
                committedURLBox.set(saved)
                committedExp.fulfill()
            }
        )

        try await stream.open()
        XCTAssertEqual(stream.totalLength, UInt64(totalSize))
        XCTAssertEqual(stream.totalChunks, 16)

        // Read bytes near the end (seek jump) and verify exact byte fidelity
        let readOffset = UInt64(14 * chunkSize + 123)
        var out = [UInt8](repeating: 0, count: 512)
        let n = out.withUnsafeMutableBytes { buf in
            stream.readBlocking(
                offset: readOffset,
                requestedLength: 512,
                outBuffer: buf.baseAddress!.assumingMemoryBound(to: UInt8.self)
            )
        }
        XCTAssertEqual(n, 512)
        let expectedSlice = Array(payload[Int(readOffset)..<Int(readOffset + 512)])
        XCTAssertEqual(out, expectedSlice)

        await fulfillment(of: [committedExp], timeout: 5.0)
        let committedURL = committedURLBox.get()
        XCTAssertNotNil(committedURL)
        XCTAssertTrue(stream.isFullyDownloaded)
        let cachedData = try Data(contentsOf: committedURL!)
        XCTAssertEqual(cachedData, payload)
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_file1", expectedSize: Int64(totalSize), fileExtension: "bin"))

        let firstChunk = fetchedRanges.get().first
        XCTAssertEqual(firstChunk, 0, "Fast-start open() must fetch chunk 0 first")
    }

    func testProgressiveStreamCancelUnblocksWaitingReaderImmediately() async throws {
        let totalSize = 8 * 65_536
        let streamURL = URL(string: "https://mock.pcloud.test/audio/slow.bin")!
        let chunk0 = Data(repeating: 0xAB, count: 65_536)
        let releaseGate = NSCondition()
        let releasedBox = LockedValue<Bool>(false)

        MockStreamURLProtocol.handler = { req in
            let (start, end) = self.parseRangeHeader(req.value(forHTTPHeaderField: "Range"), totalLength: totalSize)
            if start == 0 {
                let resp = HTTPURLResponse(
                    url: streamURL,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes 0-\(end)/\(totalSize)"]
                )!
                return (resp, chunk0)
            }
            // Stall non-zero chunks until released (broadcast wakes ALL blocked threads immediately)
            releaseGate.lock()
            let deadline = Date().addingTimeInterval(5.0)
            while !releasedBox.get() && Date() < deadline {
                releaseGate.wait(until: deadline)
            }
            releaseGate.unlock()
            throw URLError(.cancelled)
        }

        let stream = CloudProgressiveStream(
            cacheKey: "src_slow",
            fileExtension: "bin",
            expectedSize: Int64(totalSize),
            partFileURL: tempDir.appendingPathComponent("slow.part"),
            chunkSize: 65_536,
            maxConcurrentFetches: 1,
            session: MockStreamURLProtocol.makeSession(),
            urlResolver: { streamURL }
        )
        try await stream.open()

        let readFinished = expectation(description: "blocked read unblocked on cancel")
        let readResultBox = LockedValue<Int64>(999)
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 128)
            let result = buf.withUnsafeMutableBytes { raw in
                stream.readBlocking(
                    offset: UInt64(5 * 65_536),
                    requestedLength: 128,
                    outBuffer: raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                )
            }
            readResultBox.set(result)
            readFinished.fulfill()
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        stream.cancel()
        releaseGate.withLock {
            releasedBox.set(true)
            releaseGate.broadcast()
        }

        await fulfillment(of: [readFinished], timeout: 2.0)
        XCTAssertEqual(readResultBox.get(), -1)
    }

    func testFLACStreamDecoderWorkerDecodesViaProgressiveStream() async throws {
        let flacURL = URL(fileURLWithPath: "/Users/yonesh/Projects/Player/TestAudio/04_Precision_Ring_5_1.flac")
        let flacData = try Data(contentsOf: flacURL)
        let remoteURL = URL(string: "https://mock.pcloud.test/audio/ring.flac")!

        MockStreamURLProtocol.handler = { req in
            self.makeRangeResponse(url: remoteURL, payload: flacData, request: req)
        }

        let stream = CloudProgressiveStream(
            cacheKey: "src_flac",
            fileExtension: "flac",
            expectedSize: Int64(flacData.count),
            partFileURL: tempDir.appendingPathComponent("ring.part"),
            chunkSize: 65_536,
            maxConcurrentFetches: 2,
            session: MockStreamURLProtocol.makeSession(),
            urlResolver: { remoteURL }
        )
        try await stream.open()

        let ctx = AudioEngineContext_Create(1_048_576)!
        defer { AudioEngineContext_Destroy(ctx) }
        ctx.pointee.downsampleRatio = 1

        let readContext = Unmanaged.passUnretained(stream).toOpaque()
        guard let worker = FLACStreamDecoder_Create(
            stream.totalLength,
            CloudProgressiveStream.cReadCallback,
            readContext,
            ctx
        ) else {
            XCTFail("FLACStreamDecoder_Create returned nil")
            return
        }

        XCTAssertEqual(ctx.pointee.sampleRate, 48_000)
        XCTAssertEqual(ctx.pointee.bitDepth, 24)
        XCTAssertEqual(ctx.pointee.channels, 6)
        XCTAssertGreaterThan(AEC_GetTotalFrames(ctx), 0)

        FLACStreamDecoder_Start(worker)
        let deadline = Date().addingTimeInterval(3.0)
        while !AEC_GetIsPlaying(ctx) && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let availFrames = RingBuffer_AvailableToRead(ctx.pointee.ringBuffer)
        XCTAssertTrue(
            AEC_GetIsPlaying(ctx),
            "FLACStreamDecoderWorker should fill ~0.5s prebuffer and flip isPlaying=true (avail=\(availFrames), sr=\(ctx.pointee.sampleRate), ch=\(ctx.pointee.channels), total=\(AEC_GetTotalFrames(ctx)), buffered=\(stream.currentBufferedFraction))"
        )
        XCTAssertGreaterThan(availFrames, 0)

        XCTAssertTrue(FLACStreamDecoder_Seek(worker, 24_000))
        try await Task.sleep(nanoseconds: 100_000_000)

        stream.cancel()
        FLACStreamDecoder_Stop(worker)
        FLACStreamDecoder_Destroy(worker)
    }

    func testAVStreamDecoderWorkerDecodesWAVViaProgressiveStream() async throws {
        let wavData = try makeStereoWAVData(durationSeconds: 2.0, sampleRate: 44_100)
        let remoteURL = URL(string: "https://mock.pcloud.test/audio/fixture.wav")!

        MockStreamURLProtocol.handler = { req in
            self.makeRangeResponse(url: remoteURL, payload: wavData, request: req)
        }

        let stream = CloudProgressiveStream(
            cacheKey: "src_wav",
            fileExtension: "wav",
            expectedSize: Int64(wavData.count),
            partFileURL: tempDir.appendingPathComponent("fixture.part"),
            chunkSize: 65_536,
            maxConcurrentFetches: 2,
            session: MockStreamURLProtocol.makeSession(),
            urlResolver: { remoteURL }
        )
        try await stream.open()

        let ctx = AudioEngineContext_Create(1_048_576)!
        defer { AudioEngineContext_Destroy(ctx) }
        ctx.pointee.downsampleRatio = 1

        let readContext = Unmanaged.passUnretained(stream).toOpaque()
        guard let worker = AVStreamDecoder_Create(
            stream.totalLength,
            kAudioFileWAVEType,
            CloudProgressiveStream.cReadCallback,
            readContext,
            ctx
        ) else {
            XCTFail("AVStreamDecoder_Create returned nil")
            return
        }

        XCTAssertEqual(ctx.pointee.sampleRate, 44_100)
        XCTAssertEqual(ctx.pointee.channels, 2)
        XCTAssertGreaterThan(AEC_GetTotalFrames(ctx), 0)

        AVStreamDecoder_Start(worker)
        let deadline = Date().addingTimeInterval(3.0)
        while !AEC_GetIsPlaying(ctx) && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(AEC_GetIsPlaying(ctx), "AVStreamDecoderWorker should fill ~0.5s prebuffer and flip isPlaying=true")
        XCTAssertGreaterThan(RingBuffer_AvailableToRead(ctx.pointee.ringBuffer), 0)

        XCTAssertTrue(AVStreamDecoder_Seek(worker, 22_050))
        try await Task.sleep(nanoseconds: 100_000_000)

        stream.cancel()
        AVStreamDecoder_Stop(worker)
        AVStreamDecoder_Destroy(worker)
    }

    @MainActor
    func testNextThenPlayDuringCloudLoadDoesNotResumePreviousTrack() async throws {
        let localWAV = tempDir.appendingPathComponent("local.wav")
        try makeStereoWAVData(durationSeconds: 1.5, sampleRate: 44_100).write(to: localWAV)

        let dbURL = tempDir.appendingPathComponent("next_play_test.db")
        let db = try DatabasePool(path: dbURL.path)
        try AppDatabase.migrate(db)
        try db.upsertCloudSource(
            CloudSourceRecord(
                id: "test_cloud",
                provider: CloudProviderKind.pcloudPubLink.rawValue,
                apiHost: "api.pcloud.com",
                rootIdentifier: "TESTCODE",
                displayName: "Test Cloud",
                virtualRoot: CloudMediaURI.virtualRoot(sourceId: "test_cloud")
            )
        )

        let trackA = TrackViewModel(
            id: 1,
            filePath: localWAV.path,
            title: "Track A",
            trackNumber: 1,
            discNumber: 1,
            duration: 1.5,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 1_411_200,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
        let trackB = TrackViewModel(
            id: 2,
            filePath: CloudMediaURI.virtualPath(sourceId: "test_cloud", relativePath: "", fileName: "song.flac"),
            title: "Cloud Track B",
            trackNumber: 2,
            discNumber: 1,
            duration: 180.0,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 1_000_000,
            bitrate: 900_000,
            channels: 2,
            playCount: 0,
            isFavorite: false,
            cloudSourceId: "test_cloud",
            cloudFileId: "99999"
        )

        let hal = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: hal, db: db)
        defer { vm.clearQueue() }

        vm.play(track: trackA, queue: [trackA, trackB], startIndex: 0)
        try await Task.sleep(nanoseconds: 250_000_000)

        // Skip to Track B (which enters loading state while cloud lookup runs/fails)
        vm.skipNext()
        XCTAssertEqual(vm.currentTrack?.filePath, trackB.filePath)
        // Pressing Play immediately after Next MUST NOT resume Track A
        vm.togglePlayPause()
        XCTAssertNotEqual(vm.currentTrack?.filePath, trackA.filePath)
        XCTAssertFalse(
            vm.isPlaying && hal.isPlayingValue && vm.currentTrack?.id == trackB.id && hal.context.pointee.sampleRate == 44_100,
            "Previous track audio engine must not resume when pressing Play after Next"
        )
    }
}
