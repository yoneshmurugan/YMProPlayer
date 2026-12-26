// CloudAudioCacheManager.swift
// ytsplayer
//
// Bounded, LRU auto-evicting local playback & prefetch cache for native cloud audio streams.
// Self-contained (Foundation only) so audio engines (CoreAudio HAL, Spatial, Atmos) play
// from local cached files with preserved file extensions (.flac, .m4a, .eac3, etc.).

import Foundation

enum CloudAudioCacheError: LocalizedError, Equatable, Sendable {
    case invalidCacheKey
    case httpError(statusCode: Int, url: URL)
    case emptyDownload(url: URL)
    case sizeMismatch(expected: Int64, actual: Int64)
    case fileCommitFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidCacheKey:
            return "Invalid cloud audio cache key."
        case .httpError(let statusCode, let url):
            return "Cloud audio download failed with HTTP \(statusCode) for \(url.lastPathComponent)."
        case .emptyDownload(let url):
            return "Downloaded cloud audio file was empty (\(url.lastPathComponent))."
        case .sizeMismatch(let expected, let actual):
            return "Downloaded cloud audio size mismatch (expected \(expected) bytes, received \(actual) bytes)."
        case .fileCommitFailed(let detail):
            return "Failed to store cached cloud audio file: \(detail)"
        }
    }
}

final class CloudAudioCacheManager: @unchecked Sendable {

    // MARK: - Constants & Shared Instance

    static let shared = CloudAudioCacheManager()

    static let maxCacheMBDefaultsKey = "cloudStreamCacheMaxMB"
    static let defaultMaxCacheMB: Int = 500
    static let supportedMaxCacheMBOptions: [Int] = [250, 500, 1024]

    private static let bytesPerMB: Int64 = 1_024 * 1_024

    // MARK: - Dependencies & State

    let cacheRootURL: URL
    private let stagingDirectoryURL: URL
    private let session: URLSession
    private let userDefaults: UserDefaults
    private let maxCacheBytesOverride: Int64?

    private let lock = NSLock()
    private var pinnedKeys: Set<String> = []
    private var inFlightDownloads: [String: InFlightDownload] = [:]
    private var prefetchTasks: [String: PrefetchEntry] = [:]

    // MARK: - Initialization

    init(
        cacheRootURL: URL? = nil,
        session: URLSession = .shared,
        userDefaults: UserDefaults = .standard,
        maxCacheBytesOverride: Int64? = nil
    ) {
        if let cacheRootURL {
            self.cacheRootURL = cacheRootURL
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheRootURL = cachesBase
                .appendingPathComponent("ytsplayer", isDirectory: true)
                .appendingPathComponent("CloudAudioStreamCache", isDirectory: true)
        }
        self.stagingDirectoryURL = self.cacheRootURL.appendingPathComponent(".staging", isDirectory: true)
        self.session = session
        self.userDefaults = userDefaults
        self.maxCacheBytesOverride = maxCacheBytesOverride

        try? FileManager.default.createDirectory(at: self.cacheRootURL, withIntermediateDirectories: true)
    }

    // MARK: - Configuration

    var maxCacheSizeMB: Int {
        guard let raw = userDefaults.object(forKey: Self.maxCacheMBDefaultsKey) else {
            return Self.defaultMaxCacheMB
        }
        if let number = raw as? NSNumber {
            let value = number.intValue
            return value > 0 ? value : Self.defaultMaxCacheMB
        }
        if let string = raw as? String, let parsed = Int(string.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
            return parsed
        }
        return Self.defaultMaxCacheMB
    }

    var maxCacheSizeBytes: Int64 {
        if let maxCacheBytesOverride {
            return max(0, maxCacheBytesOverride)
        }
        return Int64(maxCacheSizeMB) * Self.bytesPerMB
    }

    // MARK: - Deterministic Cache Key / Path Mapping

    static func cacheFileStem(for cacheKey: String) -> String {
        sha256Hex(cacheKey)
    }

    static func normalizedExtension(_ rawExtension: String) -> String {
        let trimmed = rawExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let withoutLeadingDots = String(trimmed.drop(while: { $0 == "." }))
        return String(withoutLeadingDots.unicodeScalars.filter { scalar in
            (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
        })
    }

    func cachedFileURL(forCacheKey cacheKey: String, fileExtension: String) -> URL {
        let stem = Self.cacheFileStem(for: cacheKey)
        let ext = Self.normalizedExtension(fileExtension)
        let filename = ext.isEmpty ? stem : "\(stem).\(ext)"
        return cacheRootURL.appendingPathComponent(filename, isDirectory: false)
    }

    // MARK: - Cache Lookup & Pinning

    func cachedFileURLIfPresent(cacheKey: String, expectedSize: Int64?, fileExtension: String) -> URL? {
        guard !cacheKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }
        return cachedFileURLIfPresentLocked(cacheKey: cacheKey, expectedSize: expectedSize, fileExtension: fileExtension)
    }

    func pinKeys(_ keys: Set<String>) {
        let validKeys = keys.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !validKeys.isEmpty else { return }

        lock.lock()
        pinnedKeys.formUnion(validKeys)
        lock.unlock()
    }

    func setPinnedKeys(_ keys: Set<String>) {
        let validKeys = Set(keys.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })

        lock.lock()
        pinnedKeys = validKeys
        lock.unlock()
    }

    func unpinKeys(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }

        lock.lock()
        pinnedKeys.subtract(keys)
        lock.unlock()
    }

    func pinnedKeysSnapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return pinnedKeys
    }

    // MARK: - Download & Prefetch

    func resolveOrDownload(
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String,
        urlResolver: @escaping @Sendable () async throws -> URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !cacheKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CloudAudioCacheError.invalidCacheKey
        }

        let waiter = InFlightWaiter(id: UUID(), onProgress: onProgress)
        enum AcquireOutcome {
            case cacheHit(URL)
            case join(InFlightDownload)
        }

        let outcome: AcquireOutcome = lock.withLock {
            if let hitURL = cachedFileURLIfPresentLocked(
                cacheKey: cacheKey,
                expectedSize: expectedSize,
                fileExtension: fileExtension
            ) {
                return .cacheHit(hitURL)
            }

            let download: InFlightDownload
            if let existing = inFlightDownloads[cacheKey] {
                download = existing
            } else {
                let created = InFlightDownload(cacheKey: cacheKey)
                inFlightDownloads[cacheKey] = created
                created.task = Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else { return }
                    await self.executeInFlightDownload(
                        created,
                        expectedSize: expectedSize,
                        fileExtension: fileExtension,
                        urlResolver: urlResolver
                    )
                }
                download = created
            }
            download.waiters[waiter.id] = waiter
            return .join(download)
        }

        let download: InFlightDownload
        switch outcome {
        case .cacheHit(let hitURL):
            onProgress?(1.0)
            return hitURL
        case .join(let joined):
            download = joined
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediateProgress: Double?
                var immediateResult: Result<URL, Error>?

                lock.lock()
                if waiter.cancelled {
                    download.waiters.removeValue(forKey: waiter.id)
                    immediateResult = .failure(CancellationError())
                } else if let completed = waiter.completedResult ?? download.result {
                    download.waiters.removeValue(forKey: waiter.id)
                    immediateResult = completed
                } else {
                    waiter.continuation = continuation
                    if download.latestProgress > 0 {
                        immediateProgress = download.latestProgress
                    }
                }
                lock.unlock()

                if let immediateResult {
                    if case .success = immediateResult {
                        onProgress?(1.0)
                    }
                    continuation.resume(with: immediateResult)
                    return
                }

                if let immediateProgress {
                    onProgress?(immediateProgress)
                }
            }
        } onCancel: {
            var continuationToCancel: CheckedContinuation<URL, Error>?
            var taskToCancel: Task<Void, Never>?

            lock.lock()
            waiter.cancelled = true
            continuationToCancel = waiter.continuation
            waiter.continuation = nil
            download.waiters.removeValue(forKey: waiter.id)

            if download.waiters.isEmpty && download.result == nil {
                if inFlightDownloads[cacheKey] === download {
                    inFlightDownloads.removeValue(forKey: cacheKey)
                }
                taskToCancel = download.task
            }
            lock.unlock()

            continuationToCancel?.resume(throwing: CancellationError())
            taskToCancel?.cancel()
        }
    }

    @discardableResult
    func prefetch(
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String,
        urlResolver: @escaping @Sendable () async throws -> URL
    ) -> Task<Void, Never> {
        guard !cacheKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Task {}
        }

        lock.lock()
        if cachedFileURLIfPresentLocked(
            cacheKey: cacheKey,
            expectedSize: expectedSize,
            fileExtension: fileExtension
        ) != nil {
            lock.unlock()
            return Task {}
        }

        if let existing = prefetchTasks[cacheKey], !existing.task.isCancelled {
            let existingTask = existing.task
            lock.unlock()
            return existingTask
        }

        let taskID = UUID()
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.clearPrefetchEntryIfMatching(cacheKey: cacheKey, taskID: taskID)
            }
            guard !Task.isCancelled else { return }
            _ = try? await self.resolveOrDownload(
                cacheKey: cacheKey,
                expectedSize: expectedSize,
                fileExtension: fileExtension,
                urlResolver: urlResolver,
                onProgress: nil
            )
        }
        prefetchTasks[cacheKey] = PrefetchEntry(id: taskID, task: task)
        lock.unlock()
        return task
    }

    func cancelPrefetch(cacheKey: String) {
        lock.lock()
        let removed = prefetchTasks.removeValue(forKey: cacheKey)
        lock.unlock()
        removed?.task.cancel()
    }

    func cancelAllPrefetches() {
        lock.lock()
        let entries = Array(prefetchTasks.values)
        prefetchTasks.removeAll()
        lock.unlock()

        for entry in entries {
            entry.task.cancel()
        }
    }

    // MARK: - Eviction & Accounting

    func trimCacheIfNeeded(maxBytesOverride: Int64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        trimCacheIfNeededLocked(maxBytesOverride: maxBytesOverride)
    }

    func currentCacheSizeBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return cacheEntriesLocked().reduce(0) { $0 + $1.size }
    }

    func clearCache() throws {
        cancelAllPrefetches()

        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRootURL.path) else {
            try fm.createDirectory(at: cacheRootURL, withIntermediateDirectories: true)
            return
        }

        let items = try fm.contentsOfDirectory(
            at: cacheRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for item in items {
            try fm.removeItem(at: item)
        }

        if inFlightDownloads.isEmpty && fm.fileExists(atPath: stagingDirectoryURL.path) {
            try? fm.removeItem(at: stagingDirectoryURL)
        }
    }

    /// Creates a sparse-file progressive HTTP Range stream backed by `.streaming/` and automatically
    /// commits the completed file into the rolling LRU cache once all chunks finish downloading.
    func makeProgressiveStream(
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String,
        urlResolver: @escaping @Sendable () async throws -> URL,
        onBufferProgress: (@Sendable (Double, Bool) -> Void)? = nil,
        onCompleted: (@Sendable (URL) -> Void)? = nil
    ) -> CloudProgressiveStream {
        let streamingDir = cacheRootURL.appendingPathComponent(".streaming", isDirectory: true)
        let partURL = streamingDir.appendingPathComponent("\(UUID().uuidString).part", isDirectory: false)
        return CloudProgressiveStream(
            cacheKey: cacheKey,
            fileExtension: fileExtension,
            expectedSize: expectedSize,
            partFileURL: partURL,
            session: session,
            urlResolver: urlResolver,
            onBufferProgress: onBufferProgress,
            onCompleted: { [weak self] completedPartURL in
                guard let self else { return }
                if let finalURL = try? self.commitCompletedStream(
                    from: completedPartURL,
                    cacheKey: cacheKey,
                    expectedSize: expectedSize,
                    fileExtension: fileExtension
                ) {
                    onCompleted?(finalURL)
                }
            }
        )
    }

    /// Atomically moves a completed progressive stream `.part` file into the rolling LRU cache
    /// and trims older unpinned entries to stay within the configured budget.
    @discardableResult
    func commitCompletedStream(
        from tempFileURL: URL,
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String
    ) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempFileURL.path) else {
            throw CloudAudioCacheError.fileCommitFailed("Completed stream file missing at \(tempFileURL.path).")
        }

        let attrs = try fm.attributesOfItem(atPath: tempFileURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard actualSize > 0 else {
            try? fm.removeItem(at: tempFileURL)
            throw CloudAudioCacheError.emptyDownload(url: tempFileURL)
        }
        if let expectedSize, expectedSize > 0, actualSize != expectedSize {
            try? fm.removeItem(at: tempFileURL)
            throw CloudAudioCacheError.sizeMismatch(expected: expectedSize, actual: actualSize)
        }

        try fm.createDirectory(at: cacheRootURL, withIntermediateDirectories: true)
        let destinationURL = cachedFileURL(forCacheKey: cacheKey, fileExtension: fileExtension)

        let stagedCopy = cacheRootURL.appendingPathComponent(".staging-commit-\(UUID().uuidString).tmp")
        do {
            try fm.copyItem(at: tempFileURL, to: stagedCopy)
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: stagedCopy)
            } else {
                try fm.moveItem(at: stagedCopy, to: destinationURL)
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)
            try? fm.removeItem(at: tempFileURL)
        } catch {
            try? fm.removeItem(at: stagedCopy)
            throw CloudAudioCacheError.fileCommitFailed(error.localizedDescription)
        }

        trimCacheIfNeeded()
        return destinationURL
    }

    // MARK: - Internal Download Execution

    private func executeInFlightDownload(
        _ download: InFlightDownload,
        expectedSize: Int64?,
        fileExtension: String,
        urlResolver: @escaping @Sendable () async throws -> URL
    ) async {
        let result: Result<URL, Error>
        do {
            let finalURL = try await performDownload(
                cacheKey: download.cacheKey,
                expectedSize: expectedSize,
                fileExtension: fileExtension,
                urlResolver: urlResolver,
                onProgress: { [weak self, weak download] progress in
                    guard let self, let download else { return }
                    self.broadcastProgress(progress, for: download)
                }
            )
            result = .success(finalURL)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                result = .failure(CancellationError())
            } else {
                result = .failure(error)
            }
        }

        let (continuationsToResume, callbacksToComplete) = lock.withLock {
            var continuations: [CheckedContinuation<URL, Error>] = []
            var callbacks: [@Sendable (Double) -> Void] = []

            if inFlightDownloads[download.cacheKey] === download {
                inFlightDownloads.removeValue(forKey: download.cacheKey)
            }
            download.result = result
            for waiter in download.waiters.values {
                waiter.completedResult = result
                if !waiter.cancelled, let continuation = waiter.continuation {
                    waiter.continuation = nil
                    continuations.append(continuation)
                    if case .success = result, let callback = waiter.onProgress {
                        callbacks.append(callback)
                    }
                }
            }
            download.waiters.removeAll()
            return (continuations, callbacks)
        }

        for callback in callbacksToComplete {
            callback(1.0)
        }
        for continuation in continuationsToResume {
            continuation.resume(with: result)
        }
    }

    private func broadcastProgress(_ progress: Double, for download: InFlightDownload) {
        lock.lock()
        download.latestProgress = max(download.latestProgress, progress)
        let callbacks = download.waiters.values.compactMap { waiter -> (@Sendable (Double) -> Void)? in
            waiter.cancelled ? nil : waiter.onProgress
        }
        lock.unlock()

        for callback in callbacks {
            callback(progress)
        }
    }

    private func performDownload(
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String,
        urlResolver: @escaping @Sendable () async throws -> URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        let remoteURL = try await urlResolver()
        try Task.checkCancellation()

        var request = URLRequest(url: remoteURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 120

        let progressDelegate = DownloadProgressDelegate(expectedSizeHint: expectedSize, onProgress: onProgress)
        defer { progressDelegate.invalidate() }

        let (downloadedTempURL, response) = try await session.download(for: request, delegate: progressDelegate)
        var tempURLConsumed = false
        defer {
            if !tempURLConsumed {
                try? FileManager.default.removeItem(at: downloadedTempURL)
            }
        }

        try Task.checkCancellation()

        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw CloudAudioCacheError.httpError(statusCode: httpResponse.statusCode, url: remoteURL)
        }

        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: downloadedTempURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        if actualSize <= 0 {
            throw CloudAudioCacheError.emptyDownload(url: remoteURL)
        }
        if let expectedSize, expectedSize > 0, actualSize != expectedSize {
            throw CloudAudioCacheError.sizeMismatch(expected: expectedSize, actual: actualSize)
        }

        let destinationURL = cachedFileURL(forCacheKey: cacheKey, fileExtension: fileExtension)
        return try commitDownloadedFile(
            from: downloadedTempURL,
            tempURLConsumed: &tempURLConsumed,
            to: destinationURL
        )
    }

    private func commitDownloadedFile(
        from downloadedTempURL: URL,
        tempURLConsumed: inout Bool,
        to destinationURL: URL
    ) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        try ensureCacheDirectoriesLocked()

        let stagingURL = stagingDirectoryURL.appendingPathComponent("\(UUID().uuidString).tmp", isDirectory: false)
        defer {
            try? fm.removeItem(at: stagingURL)
        }

        do {
            try fm.moveItem(at: downloadedTempURL, to: stagingURL)
            tempURLConsumed = true
        } catch {
            // Fall back to copy if URLSession's temp directory resides on a different volume.
            try fm.copyItem(at: downloadedTempURL, to: stagingURL)
        }

        let now = Date()
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: stagingURL.path)

        do {
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(
                    destinationURL,
                    withItemAt: stagingURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fm.moveItem(at: stagingURL, to: destinationURL)
            }
        } catch {
            throw CloudAudioCacheError.fileCommitFailed(error.localizedDescription)
        }

        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: destinationURL.path)
        trimCacheIfNeededLocked(maxBytesOverride: nil)

        return destinationURL
    }

    // MARK: - Locked Filesystem Helpers

    private func cachedFileURLIfPresentLocked(
        cacheKey: String,
        expectedSize: Int64?,
        fileExtension: String
    ) -> URL? {
        let candidateURL = cachedFileURL(forCacheKey: cacheKey, fileExtension: fileExtension)
        let fm = FileManager.default

        guard let attrs = try? fm.attributesOfItem(atPath: candidateURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else {
            return nil
        }

        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if let expectedSize, expectedSize > 0 {
            if actualSize != expectedSize {
                try? fm.removeItem(at: candidateURL)
                return nil
            }
        } else if actualSize <= 0 {
            try? fm.removeItem(at: candidateURL)
            return nil
        }

        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: candidateURL.path)
        return candidateURL
    }

    private func ensureCacheDirectoriesLocked() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheRootURL.path) {
            try fm.createDirectory(at: cacheRootURL, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: stagingDirectoryURL.path) {
            try fm.createDirectory(at: stagingDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func trimCacheIfNeededLocked(maxBytesOverride: Int64?) {
        let maxBytes = max(0, maxBytesOverride ?? maxCacheSizeBytes)
        let entries = cacheEntriesLocked()

        var totalBytes = entries.reduce(into: Int64(0)) { $0 += $1.size }
        guard totalBytes > maxBytes else { return }

        let pinnedStems = Set(pinnedKeys.map { Self.cacheFileStem(for: $0) })
        let evictable = entries
            .filter { !pinnedStems.contains($0.stem) }
            .sorted { lhs, rhs in
                if lhs.modificationDate != rhs.modificationDate {
                    return lhs.modificationDate < rhs.modificationDate
                }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }

        let fm = FileManager.default
        for entry in evictable {
            guard totalBytes > maxBytes else { break }
            do {
                try fm.removeItem(at: entry.url)
                totalBytes -= entry.size
            } catch {
                continue
            }
        }
    }

    private func cacheEntriesLocked() -> [CacheFileEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRootURL.path),
              let urls = try? fm.contentsOfDirectory(
                  at: cacheRootURL,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
              ) else {
            return []
        }

        var entries: [CacheFileEntry] = []
        entries.reserveCapacity(urls.count)

        for url in urls {
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            ),
            values.isRegularFile == true else {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let modDate = values.contentModificationDate ?? .distantPast
            let stem = url.deletingPathExtension().lastPathComponent
            entries.append(CacheFileEntry(url: url, stem: stem, size: size, modificationDate: modDate))
        }

        return entries
    }

    private func clearPrefetchEntryIfMatching(cacheKey: String, taskID: UUID) {
        lock.lock()
        if prefetchTasks[cacheKey]?.id == taskID {
            prefetchTasks.removeValue(forKey: cacheKey)
        }
        lock.unlock()
    }

    // MARK: - Pure Swift SHA-256 (Foundation-only)

    private static func sha256Hex(_ input: String) -> String {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]

        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]

        var bytes = Array(input.utf8)
        let bitLength = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 {
            bytes.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }

        @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x >> n) | (x << (32 - n))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(bytes[j]) << 24)
                    | (UInt32(bytes[j + 1]) << 16)
                    | (UInt32(bytes[j + 2]) << 8)
                    | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }

        let hexDigits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for word in h {
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(hexDigits[Int((word >> UInt32(shift)) & 0xf)])
            }
        }
        return String(bytes: out, encoding: .ascii)!
    }

    // MARK: - Private Nested Types

    private struct CacheFileEntry {
        let url: URL
        let stem: String
        let size: Int64
        let modificationDate: Date
    }

    private struct PrefetchEntry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private final class InFlightWaiter: @unchecked Sendable {
        let id: UUID
        let onProgress: (@Sendable (Double) -> Void)?
        var continuation: CheckedContinuation<URL, Error>?
        var cancelled = false
        var completedResult: Result<URL, Error>?

        init(id: UUID, onProgress: (@Sendable (Double) -> Void)?) {
            self.id = id
            self.onProgress = onProgress
        }
    }

    private final class InFlightDownload: @unchecked Sendable {
        let cacheKey: String
        var task: Task<Void, Never>?
        var waiters: [UUID: InFlightWaiter] = [:]
        var latestProgress: Double = 0
        var result: Result<URL, Error>?

        init(cacheKey: String) {
            self.cacheKey = cacheKey
        }
    }

    private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let expectedSizeHint: Int64?
        private let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var progressObservation: NSKeyValueObservation?
        private var bytesObservation: NSKeyValueObservation?
        private var lastReportedProgress: Double = -1

        init(expectedSizeHint: Int64?, onProgress: @escaping @Sendable (Double) -> Void) {
            self.expectedSizeHint = expectedSizeHint
            self.onProgress = onProgress
        }

        deinit {
            invalidate()
        }

        func invalidate() {
            lock.lock()
            let obs1 = progressObservation
            let obs2 = bytesObservation
            progressObservation = nil
            bytesObservation = nil
            lock.unlock()
            obs1?.invalidate()
            obs2?.invalidate()
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let obs1 = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
                guard let self else { return }
                let total = progress.totalUnitCount
                let completed = progress.completedUnitCount
                let fraction: Double
                if total > 0 {
                    fraction = Double(completed) / Double(total)
                } else if let expectedSizeHint = self.expectedSizeHint, expectedSizeHint > 0, completed > 0 {
                    fraction = Double(completed) / Double(expectedSizeHint)
                } else {
                    fraction = progress.fractionCompleted
                }
                self.emitProgress(fraction)
            }

            let obs2 = task.observe(\.countOfBytesReceived, options: [.new]) { [weak self] observedTask, _ in
                guard let self else { return }
                let received = observedTask.countOfBytesReceived
                let expected = observedTask.countOfBytesExpectedToReceive
                if expected > 0 {
                    self.emitProgress(Double(received) / Double(expected))
                } else if let expectedSizeHint = self.expectedSizeHint, expectedSizeHint > 0 {
                    self.emitProgress(Double(received) / Double(expectedSizeHint))
                }
            }

            lock.lock()
            progressObservation = obs1
            bytesObservation = obs2
            lock.unlock()
        }

        private func emitProgress(_ rawFraction: Double) {
            let clamped = min(max(rawFraction, 0.0), 0.999)
            var shouldNotify = false

            lock.lock()
            if clamped > lastReportedProgress + 0.005 || (lastReportedProgress < 0 && clamped >= 0) {
                lastReportedProgress = clamped
                shouldNotify = true
            }
            lock.unlock()

            if shouldNotify {
                onProgress(clamped)
            }
        }
    }
}
