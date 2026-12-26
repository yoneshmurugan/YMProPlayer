// CloudProgressiveStream.swift
// ytsplayer
//
// Sparse-file chunked HTTP Range reader for instant-start progressive audio playback.
// Feeds background C/C++ stream decoders (FLACStreamDecoderWorker, AVStreamDecoderWorker)
// and atomically commits completed files into CloudAudioCacheManager's rolling LRU cache.

import Foundation
import Darwin

/// Thread-safe progressive HTTP Range stream backed by a sparse local `.part` file.
final class CloudProgressiveStream: @unchecked Sendable {
    static let defaultChunkSize = 262_144 // 256 KB
    static let defaultMaxConcurrentFetches = 2
    private static let maxChunkRetries = 3

    let cacheKey: String
    let fileExtension: String
    let chunkSize: Int
    let maxConcurrentFetches: Int

    private(set) var totalLength: UInt64 = 0
    private(set) var totalChunks: Int = 0

    private let session: URLSession
    private let urlResolver: @Sendable () async throws -> URL
    private let partFileURL: URL
    private let onBufferProgress: (@Sendable (Double, Bool) -> Void)?
    private let onCompleted: (@Sendable (URL) -> Void)?

    private let condition = NSCondition()
    private let fetchQueue = DispatchQueue(
        label: "com.ytsplayer.cloud-progressive-fetch",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private var fileDescriptor: Int32 = -1
    private var activeURL: URL?
    private var downloadedChunks: [Bool] = []
    private var downloadedChunkCount: Int = 0
    private var inFlightChunks: Set<Int> = []
    private var activeTasks: [Int: URLSessionDataTask] = [:]
    private var demandChunkIndex: Int = 0
    private var readCursorOffset: UInt64 = 0
    private var isCancelled: Bool = false
    private var isClosed: Bool = false
    private var isComplete: Bool = false
    private var fatalError: Error?
    private var hasNotifiedCompletion: Bool = false
    private var isRebuffering: Bool = false
    private var lastReportedProgress: Double = -1.0
    private var lastReportedRebuffer: Bool = false
    private var lastProgressEmitTime: TimeInterval = 0
    private var isRefreshingURL: Bool = false
    private var didRefreshURLSinceLastSuccess: Bool = false
    private var activeReaders: Int = 0

    init(
        cacheKey: String,
        fileExtension: String,
        expectedSize: Int64?,
        partFileURL: URL,
        chunkSize: Int = CloudProgressiveStream.defaultChunkSize,
        maxConcurrentFetches: Int = CloudProgressiveStream.defaultMaxConcurrentFetches,
        session: URLSession = .shared,
        urlResolver: @escaping @Sendable () async throws -> URL,
        onBufferProgress: (@Sendable (Double, Bool) -> Void)? = nil,
        onCompleted: (@Sendable (URL) -> Void)? = nil
    ) {
        self.cacheKey = cacheKey
        self.fileExtension = fileExtension
        self.chunkSize = max(65_536, chunkSize)
        self.maxConcurrentFetches = max(1, min(4, maxConcurrentFetches))
        self.partFileURL = partFileURL
        self.session = session
        self.urlResolver = urlResolver
        self.onBufferProgress = onBufferProgress
        self.onCompleted = onCompleted
        if let expectedSize, expectedSize > 0 {
            self.totalLength = UInt64(expectedSize)
        }
    }

    deinit {
        cancel()
        condition.lock()
        closeFileDescriptorLocked()
        let removePart = !isComplete
        let url = partFileURL
        condition.unlock()
        if removePart {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Open / Fast-Start Prebuffer

    /// Resolves the remote URL, allocates the sparse `.part` file, fetches chunk 0 (first 256 KB),
    /// and kicks off background sequential read-ahead before returning.
    func open() async throws {
        let resolvedURL = try await urlResolver()
        try Task.checkCancellation()

        // Ensure parent streaming directory exists and open writable fd.
        let fm = FileManager.default
        let dir = partFileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: partFileURL.path) {
            try? fm.removeItem(at: partFileURL)
        }

        let fd = Darwin.open(partFileURL.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw CloudAudioCacheError.fileCommitFailed("Could not open streaming buffer file (errno \(errno)).")
        }

        condition.lock()
        if isCancelled {
            Darwin.close(fd)
            condition.unlock()
            throw CancellationError()
        }
        self.fileDescriptor = fd
        self.activeURL = resolvedURL
        condition.unlock()

        // Fetch chunk 0 synchronously to discover exact Content-Range length (if unknown)
        // and guarantee FLAC STREAMINFO / M4A header atoms are locally available immediately.
        let firstEnd = (totalLength > 0)
            ? min(totalLength - 1, UInt64(chunkSize - 1))
            : UInt64(chunkSize - 1)

        let firstFetch: (data: Data, response: HTTPURLResponse)
        do {
            firstFetch = try await fetchRange(url: resolvedURL, start: 0, end: firstEnd)
        } catch {
            cancel()
            throw error
        }

        try Task.checkCancellation()

        let resolvedLength = Self.parseTotalLength(
            from: firstFetch.response,
            fallbackExpected: totalLength,
            receivedCount: firstFetch.data.count
        )
        guard resolvedLength > 0 else {
            cancel()
            throw CloudAudioCacheError.emptyDownload(url: resolvedURL)
        }

        let chunkCount = Int((resolvedLength + UInt64(chunkSize) - 1) / UInt64(chunkSize))
        guard chunkCount > 0 else {
            cancel()
            throw CloudAudioCacheError.emptyDownload(url: resolvedURL)
        }

        var completedURLToCommit: URL?

        condition.lock()
        guard !isCancelled, fileDescriptor >= 0 else {
            condition.unlock()
            throw CancellationError()
        }

        self.totalLength = resolvedLength
        self.totalChunks = chunkCount
        self.downloadedChunks = Array(repeating: false, count: chunkCount)
        self.downloadedChunkCount = 0

        // Extend logical size so sparse pwrite/pread offsets are always valid.
        _ = ftruncate(fileDescriptor, off_t(resolvedLength))

        // Write received bytes (handles both 206 partial chunk 0 and 200 full-body fallback).
        let wroteOK = writeBytesLocked(firstFetch.data, at: 0)
        if !wroteOK {
            let err = CloudAudioCacheError.fileCommitFailed("Failed writing initial stream chunk.")
            fatalError = err
            condition.broadcast()
            condition.unlock()
            throw err
        }

        let coveredChunks: Int
        if firstFetch.response.statusCode == 200 && UInt64(firstFetch.data.count) >= resolvedLength {
            coveredChunks = chunkCount
        } else {
            let fullChunks = firstFetch.data.count / chunkSize
            let coversLast = UInt64(firstFetch.data.count) >= resolvedLength
            coveredChunks = coversLast ? chunkCount : max(1, min(chunkCount, fullChunks))
        }

        for idx in 0..<coveredChunks where !downloadedChunks[idx] {
            downloadedChunks[idx] = true
            downloadedChunkCount += 1
        }

        if downloadedChunkCount >= totalChunks {
            isComplete = true
            completedURLToCommit = prepareCompletionLocked()
        } else {
            demandChunkIndex = min(totalChunks - 1, coveredChunks)
            scheduleFetchesLocked()
        }
        emitProgressLocked(force: true)
        condition.broadcast()
        condition.unlock()

        if let completedURL = completedURLToCommit {
            onCompleted?(completedURL)
        }
    }

    // MARK: - Blocking Byte-Range Read (for background C/C++ decoders)

    /// Reads up to `requestedLength` bytes at `offset` into `outBuffer`.
    /// Called strictly from background decoder GCD queues (never main thread / cooperative pool).
    /// Returns > 0 bytes copied, 0 on clean EOF, or -1 on error/cancellation.
    func readBlocking(
        offset: UInt64,
        requestedLength: Int,
        outBuffer: UnsafeMutablePointer<UInt8>
    ) -> Int64 {
        guard requestedLength > 0 else { return 0 }

        condition.lock()
        activeReaders += 1
        defer {
            activeReaders -= 1
            if isCancelled && activeReaders == 0 {
                closeFileDescriptorLocked()
            }
            condition.broadcast()
            condition.unlock()
        }

        if totalLength > 0 && offset >= totalLength {
            return 0
        }

        let availableTotal = totalLength > 0 ? (totalLength - offset) : UInt64(requestedLength)
        let bytesToRead = Int(min(UInt64(requestedLength), availableTotal))
        if bytesToRead <= 0 {
            return 0
        }

        let startChunk = Int(offset / UInt64(chunkSize))
        let endChunk = Int((offset + UInt64(bytesToRead) - 1) / UInt64(chunkSize))
        guard startChunk >= 0, startChunk < totalChunks else {
            return 0
        }
        let clampedEndChunk = min(endChunk, totalChunks - 1)

        // Update read cursor and prioritize missing chunk immediately (handles seeks cleanly).
        readCursorOffset = offset
        if !downloadedChunks[startChunk] {
            demandChunkIndex = startChunk
            isRebuffering = true
            emitProgressLocked(force: true)
            scheduleFetchesLocked(prioritizing: startChunk)
        }

        // Wait until at least the starting chunk is locally available.
        while !downloadedChunks[startChunk] {
            if isCancelled || fatalError != nil || fileDescriptor < 0 {
                return -1
            }
            demandChunkIndex = startChunk
            scheduleFetchesLocked(prioritizing: startChunk)
            condition.wait(until: Date().addingTimeInterval(0.25))
        }

        if isRebuffering {
            isRebuffering = false
            emitProgressLocked(force: true)
        }

        if isCancelled || fileDescriptor < 0 {
            return -1
        }

        // Read the contiguous prefix of locally available chunks starting at `offset`.
        var contiguousEndOffset = UInt64((startChunk + 1) * chunkSize)
        if startChunk + 1 <= clampedEndChunk {
            for idx in (startChunk + 1)...clampedEndChunk {
                if downloadedChunks[idx] {
                    contiguousEndOffset = UInt64((idx + 1) * chunkSize)
                } else {
                    break
                }
            }
        }
        if totalLength > 0 && contiguousEndOffset > totalLength {
            contiguousEndOffset = totalLength
        }

        let readableNow = Int(min(UInt64(bytesToRead), contiguousEndOffset - offset))
        guard readableNow > 0 else { return 0 }

        var totalRead = 0
        while totalRead < readableNow {
            let r = pread(
                fileDescriptor,
                outBuffer.advanced(by: totalRead),
                readableNow - totalRead,
                off_t(offset + UInt64(totalRead))
            )
            if r < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if r == 0 {
                break
            }
            totalRead += r
        }

        // Advance sequential read-ahead ahead of playback cursor.
        let nextCursorOffset = offset + UInt64(totalRead)
        readCursorOffset = max(readCursorOffset, nextCursorOffset)
        let nextChunk = min(totalChunks - 1, Int(nextCursorOffset / UInt64(chunkSize)))
        if nextChunk > demandChunkIndex {
            demandChunkIndex = nextChunk
        }
        if !isComplete {
            scheduleFetchesLocked()
        }

        return totalRead > 0 ? Int64(totalRead) : 0
    }

    // MARK: - Control & Telemetry

    func cancel() {
        condition.lock()
        let tasksToCancel = Array(activeTasks.values)
        isCancelled = true
        isClosed = true
        activeTasks.removeAll()
        inFlightChunks.removeAll()
        if activeReaders == 0 {
            closeFileDescriptorLocked()
        }
        condition.broadcast()
        condition.unlock()

        for task in tasksToCancel {
            task.cancel()
        }
    }

    var isFullyDownloaded: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isComplete
    }

    var currentBufferedFraction: Double {
        condition.lock()
        defer { condition.unlock() }
        guard totalChunks > 0 else { return 0 }
        return Double(downloadedChunkCount) / Double(totalChunks)
    }

    // MARK: - C Callback Bridge

    static let cReadCallback: CloudStreamReadCallback = { context, offset, requestedLength, outBuffer in
        guard let context, let outBuffer, requestedLength > 0 else { return -1 }
        let stream = Unmanaged<CloudProgressiveStream>.fromOpaque(context).takeUnretainedValue()
        return stream.readBlocking(offset: offset, requestedLength: requestedLength, outBuffer: outBuffer)
    }

    // MARK: - Background Chunk Scheduler (must hold `condition`)

    private func scheduleFetchesLocked(prioritizing priorityChunk: Int? = nil) {
        guard !isCancelled, !isComplete, fatalError == nil, fileDescriptor >= 0, totalChunks > 0 else {
            return
        }

        // If a seek priority chunk is requested and not yet in flight, launch it right away.
        if let priorityChunk,
           priorityChunk >= 0,
           priorityChunk < totalChunks,
           !downloadedChunks[priorityChunk],
           !inFlightChunks.contains(priorityChunk) {
            if inFlightChunks.count >= maxConcurrentFetches {
                // Cancel the farthest speculative task so the seek chunk gets immediate bandwidth.
                if let farthest = inFlightChunks.max(by: { abs($0 - priorityChunk) < abs($1 - priorityChunk) }),
                   abs(farthest - priorityChunk) > 1 {
                    activeTasks.removeValue(forKey: farthest)?.cancel()
                    inFlightChunks.remove(farthest)
                }
            }
            launchChunkFetchLocked(chunkIndex: priorityChunk)
        }

        while inFlightChunks.count < maxConcurrentFetches {
            guard let nextChunk = nextMissingChunkLocked(from: demandChunkIndex) else {
                break
            }
            launchChunkFetchLocked(chunkIndex: nextChunk)
        }
    }

    private func nextMissingChunkLocked(from start: Int) -> Int? {
        guard totalChunks > 0 else { return nil }
        let clamped = max(0, min(totalChunks - 1, start))
        // First scan forward from the current demand/playback cursor to the end.
        for idx in clamped..<totalChunks {
            if !downloadedChunks[idx] && !inFlightChunks.contains(idx) {
                return idx
            }
        }
        // Wrap around from 0 so the entire file eventually finishes and commits to the rolling cache.
        if clamped > 0 {
            for idx in 0..<clamped {
                if !downloadedChunks[idx] && !inFlightChunks.contains(idx) {
                    return idx
                }
            }
        }
        return nil
    }

    private func launchChunkFetchLocked(chunkIndex: Int) {
        guard let url = activeURL, !isCancelled, !inFlightChunks.contains(chunkIndex) else { return }

        let start = UInt64(chunkIndex) * UInt64(chunkSize)
        guard start < totalLength else { return }
        let end = min(totalLength - 1, start + UInt64(chunkSize) - 1)
        let expectedLen = Int(end - start + 1)

        inFlightChunks.insert(chunkIndex)

        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.handleChunkResponse(
                chunkIndex: chunkIndex,
                start: start,
                expectedLength: expectedLen,
                data: data,
                response: response,
                error: error,
                attempt: 0
            )
        }
        activeTasks[chunkIndex] = task
        task.resume()
    }

    private func handleChunkResponse(
        chunkIndex: Int,
        start: UInt64,
        expectedLength: Int,
        data: Data?,
        response: URLResponse?,
        error: Error?,
        attempt: Int
    ) {
        if let urlError = error as? URLError, urlError.code == .cancelled {
            condition.lock()
            activeTasks.removeValue(forKey: chunkIndex)
            inFlightChunks.remove(chunkIndex)
            if !isCancelled && !isComplete {
                scheduleFetchesLocked()
            }
            condition.broadcast()
            condition.unlock()
            return
        }

        let http = response as? HTTPURLResponse
        let statusCode = http?.statusCode ?? 0

        if error == nil, let data, (statusCode == 206 || statusCode == 200) {
            let chunkBytes: Data
            if statusCode == 200 && data.count > expectedLength {
                let sliceStart = Int(start)
                if sliceStart < data.count {
                    let sliceEnd = min(data.count, sliceStart + expectedLength)
                    chunkBytes = data.subdata(in: sliceStart..<sliceEnd)
                } else {
                    chunkBytes = Data()
                }
            } else {
                chunkBytes = data
            }

            if chunkBytes.count == expectedLength || (start + UInt64(chunkBytes.count) == totalLength) {
                var completedURLToCommit: URL?

                condition.lock()
                activeTasks.removeValue(forKey: chunkIndex)
                inFlightChunks.remove(chunkIndex)
                didRefreshURLSinceLastSuccess = false

                guard !isCancelled, fileDescriptor >= 0 else {
                    condition.broadcast()
                    condition.unlock()
                    return
                }

                if writeBytesLocked(chunkBytes, at: start) {
                    if !downloadedChunks[chunkIndex] {
                        downloadedChunks[chunkIndex] = true
                        downloadedChunkCount += 1
                    }
                    if downloadedChunkCount >= totalChunks {
                        isComplete = true
                        completedURLToCommit = prepareCompletionLocked()
                    } else {
                        scheduleFetchesLocked()
                    }
                    emitProgressLocked(force: isComplete)
                } else {
                    fatalError = CloudAudioCacheError.fileCommitFailed("Failed writing stream chunk \(chunkIndex).")
                }
                condition.broadcast()
                condition.unlock()

                if let completedURL = completedURLToCommit {
                    onCompleted?(completedURL)
                }
                return
            }
        }

        // Handle expired pCloud download link (401/403/404/410) once with URL refresh.
        if (statusCode == 401 || statusCode == 403 || statusCode == 404 || statusCode == 410),
           attempt < Self.maxChunkRetries {
            let shouldRefresh: Bool
            condition.lock()
            shouldRefresh = !isCancelled && !isRefreshingURL && !didRefreshURLSinceLastSuccess
            if shouldRefresh {
                isRefreshingURL = true
            }
            condition.unlock()

            if shouldRefresh {
                Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    let refreshed = try? await self.urlResolver()
                    self.condition.lock()
                    self.isRefreshingURL = false
                    if let refreshed {
                        self.activeURL = refreshed
                        self.didRefreshURLSinceLastSuccess = true
                    }
                    self.activeTasks.removeValue(forKey: chunkIndex)
                    self.inFlightChunks.remove(chunkIndex)
                    if !self.isCancelled && !self.isComplete {
                        self.retryChunkLocked(chunkIndex: chunkIndex, start: start, expectedLength: expectedLength, attempt: attempt + 1)
                    }
                    self.condition.broadcast()
                    self.condition.unlock()
                }
                return
            }
        }

        // Retry transient network errors with short backoff.
        if attempt < Self.maxChunkRetries {
            let delaySeconds = [0.2, 0.6, 1.5][min(attempt, 2)]
            condition.lock()
            activeTasks.removeValue(forKey: chunkIndex)
            inFlightChunks.remove(chunkIndex)
            let cancelledNow = isCancelled || isComplete
            condition.unlock()
            if !cancelledNow {
                fetchQueue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                    guard let self else { return }
                    self.condition.lock()
                    if !self.isCancelled && !self.isComplete && !self.downloadedChunks[chunkIndex] && !self.inFlightChunks.contains(chunkIndex) {
                        self.retryChunkLocked(chunkIndex: chunkIndex, start: start, expectedLength: expectedLength, attempt: attempt + 1)
                    }
                    self.condition.unlock()
                }
            }
            return
        }

        condition.lock()
        activeTasks.removeValue(forKey: chunkIndex)
        inFlightChunks.remove(chunkIndex)
        if fatalError == nil {
            if let error {
                fatalError = error
            } else if statusCode > 0, let url = activeURL {
                fatalError = CloudAudioCacheError.httpError(statusCode: statusCode, url: url)
            } else {
                fatalError = CloudAudioCacheError.fileCommitFailed("Stream chunk \(chunkIndex) failed.")
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    private func retryChunkLocked(chunkIndex: Int, start: UInt64, expectedLength: Int, attempt: Int) {
        guard let url = activeURL, !isCancelled, !isComplete, !downloadedChunks[chunkIndex] else { return }
        let end = start + UInt64(expectedLength) - 1
        inFlightChunks.insert(chunkIndex)

        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.handleChunkResponse(
                chunkIndex: chunkIndex,
                start: start,
                expectedLength: expectedLength,
                data: data,
                response: response,
                error: error,
                attempt: attempt
            )
        }
        activeTasks[chunkIndex] = task
        task.resume()
    }

    // MARK: - Low-Level Helpers

    private func writeBytesLocked(_ data: Data, at offset: UInt64) -> Bool {
        guard fileDescriptor >= 0 else { return false }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return data.isEmpty }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let w = pwrite(
                    fileDescriptor,
                    base.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten,
                    off_t(offset + UInt64(totalWritten))
                )
                if w < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalWritten += w
            }
            return true
        }
    }

    private func prepareCompletionLocked() -> URL? {
        guard !hasNotifiedCompletion else { return nil }
        hasNotifiedCompletion = true
        let active = activeTasks
        activeTasks.removeAll()
        for task in active.values {
            task.cancel()
        }
        // Keep `fileDescriptor` open even after completion so active decoders can keep
        // reading seamlessly via pread() while onCompleted copies/unlinks partFileURL.
        // The fd is closed cleanly in cancel() (when activeReaders == 0) or deinit.
        return partFileURL
    }

    private func closeFileDescriptorLocked() {
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
    }

    private func emitProgressLocked(force: Bool) {
        guard let onBufferProgress, totalChunks > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(downloadedChunkCount) / Double(totalChunks)))
        let now = CFAbsoluteTimeGetCurrent()
        let changedRebuffer = (isRebuffering != lastReportedRebuffer)
        if !force && !changedRebuffer && (now - lastProgressEmitTime < 0.12) && abs(fraction - lastReportedProgress) < 0.01 {
            return
        }
        lastReportedProgress = fraction
        lastReportedRebuffer = isRebuffering
        lastProgressEmitTime = now
        let rebuffering = isRebuffering
        onBufferProgress(fraction, rebuffering)
    }

    private func fetchRange(url: URL, start: UInt64, end: UInt64) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudAudioCacheError.httpError(statusCode: 0, url: url)
        }
        guard http.statusCode == 206 || http.statusCode == 200 else {
            throw CloudAudioCacheError.httpError(statusCode: http.statusCode, url: url)
        }
        guard !data.isEmpty else {
            throw CloudAudioCacheError.emptyDownload(url: url)
        }
        return (data, http)
    }

    private static func parseTotalLength(
        from response: HTTPURLResponse,
        fallbackExpected: UInt64,
        receivedCount: Int
    ) -> UInt64 {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slashIdx = contentRange.lastIndex(of: "/") {
            let totalString = contentRange[contentRange.index(after: slashIdx)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = UInt64(totalString), parsed > 0 {
                return parsed
            }
        }
        if fallbackExpected > 0 {
            return fallbackExpected
        }
        if response.statusCode == 200,
           let contentLength = response.value(forHTTPHeaderField: "Content-Length"),
           let parsed = UInt64(contentLength), parsed > 0 {
            return parsed
        }
        return UInt64(max(0, receivedCount))
    }
}
