// LibraryScanner.swift
// ytsplayer
//
// Recursively scans music folders for supported audio files,
// extracts metadata via TagLib (with AVURLAsset / AVAudioFile and .lrc fallbacks),
// downsamples artwork, and upserts safely into the GRDB database.

import Foundation
import GRDB
import CryptoKit
import AVFoundation
import CoreMedia

public let supportedAudioExtensions: Set<String> = [
    "flac", "mp3", "wav", "m4a", "aac", "alac", "mp4", "ac3", "eac3", "ec3"
]

enum ScanThrottleMode: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case localFast = "localFast"
    case cloudSafe = "cloudSafe"

    static let userDefaultsKey = "libraryScanThrottleMode"
    static let lightweightCloudScanDefaultsKey = "libraryLightweightCloudScan"

    var displayName: String {
        switch self {
        case .auto: return "Auto (Recommended)"
        case .localFast: return "Local Fast (5x)"
        case .cloudSafe: return "Cloud Safe (1x)"
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> ScanThrottleMode {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let mode = ScanThrottleMode(rawValue: raw) else {
            return .auto
        }
        return mode
    }
}

struct ScanExecutionProfile: Equatable, Sendable {
    let isCloudSafe: Bool
    let concurrency: Int
    let batchSize: Int
    let interFileDelayNanoseconds: UInt64
    let interBatchDelayNanoseconds: UInt64
    let lightweightCloudMode: Bool

    static let localFast = ScanExecutionProfile(
        isCloudSafe: false,
        concurrency: 5,
        batchSize: 50,
        interFileDelayNanoseconds: 0,
        interBatchDelayNanoseconds: 0,
        lightweightCloudMode: false
    )

    static func cloudSafe(lightweight: Bool = false) -> ScanExecutionProfile {
        ScanExecutionProfile(
            isCloudSafe: true,
            concurrency: 1,
            batchSize: 12,
            interFileDelayNanoseconds: 100_000_000,
            interBatchDelayNanoseconds: 150_000_000,
            lightweightCloudMode: lightweight
        )
    }

    static func resolve(
        for folders: [URL],
        defaults: UserDefaults = .standard,
        remoteDetector: (URL) -> Bool = { LibraryScanner.isRemoteOrCloudVolume($0) }
    ) -> ScanExecutionProfile {
        let mode = ScanThrottleMode.load(from: defaults)
        let lightweight = defaults.bool(forKey: ScanThrottleMode.lightweightCloudScanDefaultsKey)
        switch mode {
        case .localFast:
            return .localFast
        case .cloudSafe:
            return .cloudSafe(lightweight: lightweight)
        case .auto:
            let hasRemote = folders.contains(where: remoteDetector)
            return hasRemote ? .cloudSafe(lightweight: lightweight) : .localFast
        }
    }
}

struct ScanMountAnchor: Equatable, Sendable {
    let folderURL: URL
    let initialMountPoint: String?
    let initialFileSystemType: String?
}

private enum EphemeralTrackIDGenerator {
    private static let lock = NSLock()
    private static var nextId: Int64 = -1

    static func next() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextId
        nextId -= 1
        return id
    }
}

@MainActor
final class LibraryScanner: ObservableObject {
    static let shared = LibraryScanner(db: AppDatabase.shared)

    @Published var isScanning: Bool = false
    @Published var isPaused: Bool = false
    @Published var pauseReason: String? = nil
    @Published var isCloudSafeActive: Bool = false
    @Published var progress: Double = 0.0          // 0.0 – 1.0
    @Published var scannedCount: Int = 0
    @Published var totalCount: Int = 0
    @Published var lastError: String?

    private let db: DatabasePool
    private let cacheDir: URL?
    private var scanTask: Task<Void, Never>?
    private var spatialBackfillTask: Task<Void, Never>?
    private var activeScanID: UUID?
    private var retainedPlaylistScopedURLs: [URL] = []

    private final class ScanControlState: @unchecked Sendable {
        private let lock = NSLock()
        private var _pauseRequested = false

        var isPauseRequested: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _pauseRequested
        }

        func requestPause() {
            lock.lock()
            _pauseRequested = true
            lock.unlock()
        }
    }

    private struct PausedScanState: Sendable {
        let remainingFiles: [URL]
        let targetFolders: [URL]
        let mountAnchors: [ScanMountAnchor]
        let overwriteAlbumArtwork: Bool
        let profileOverride: ScanExecutionProfile?
    }

    private var scanControlState = ScanControlState()
    private var pausedScanState: PausedScanState?

    private nonisolated static let externalSecurityBookmarksKey = "externalSecurityBookmarks"
    private nonisolated static let spatialMetadataBackfillKey = "didBackfillSpatialAudioMetadata_v1"
    private nonisolated static let spatialDolbyContainerExtensions: [String] = [
        "m4a", "mp4", "ac3", "eac3", "ec3"
    ]
    private nonisolated static let maxConcurrentExtractions = 5
    private nonisolated static let fallbackTimeoutSeconds: TimeInterval = 8.0

    init(db: DatabasePool) {
        self.db = db
        self.cacheDir = ImageDownsampler.artworkCacheDirectory()
    }

    // MARK: - Cloud / Remote Mount Detection

    private nonisolated static let remoteFileSystemKeywords: [String] = [
        "pcloudfs", "macfuse", "osxfuse", "fuse-t", "fuse", "webdav", "smbfs", "smb", "afpfs", "afp", "nfs", "cifs", "ftpfs"
    ]

    nonisolated static func fileSystemMountInfo(for url: URL) -> (mountPoint: String, fsType: String)? {
        var stat = statfs()
        guard statfs(url.standardizedFileURL.path, &stat) == 0 else { return nil }
        let fsType = withUnsafePointer(to: &stat.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let mountPoint = withUnsafePointer(to: &stat.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return (mountPoint: mountPoint, fsType: fsType)
    }

    nonisolated static func isRemoteOrCloudVolume(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        let lowerPath = standardized.path.lowercased()
        if lowerPath.contains("/pcloud drive") || lowerPath.contains("/drime") {
            return true
        }

        // Walk up to the nearest existing path component if the leaf isn't mounted/created yet.
        let fm = FileManager.default
        var probeURL = standardized
        while !fm.fileExists(atPath: probeURL.path), probeURL.path != "/" {
            let parent = probeURL.deletingLastPathComponent()
            if parent.path == probeURL.path { break }
            probeURL = parent
        }

        if let mountInfo = fileSystemMountInfo(for: probeURL) {
            let fsLower = mountInfo.fsType.lowercased()
            if remoteFileSystemKeywords.contains(where: { fsLower.contains($0) }) {
                return true
            }
        }

        if let values = try? probeURL.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey]) {
            if values.volumeIsLocal == false {
                return true
            }
            if let desc = values.volumeLocalizedFormatDescription?.lowercased(),
               remoteFileSystemKeywords.contains(where: { desc.contains($0) }) {
                return true
            }
        }

        return false
    }

    nonisolated static func captureMountAnchors(for folders: [URL]) -> [ScanMountAnchor] {
        let fm = FileManager.default
        return folders.compactMap { rawFolder in
            let folder = rawFolder.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            let info = fileSystemMountInfo(for: folder)
            return ScanMountAnchor(
                folderURL: folder,
                initialMountPoint: info?.mountPoint,
                initialFileSystemType: info?.fsType
            )
        }
    }

    nonisolated static func detectDisconnectedMount(in anchors: [ScanMountAnchor]) -> URL? {
        let fm = FileManager.default
        for anchor in anchors {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: anchor.folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                return anchor.folderURL
            }
            guard let currentInfo = fileSystemMountInfo(for: anchor.folderURL) else {
                return anchor.folderURL
            }
            if let expectedMount = anchor.initialMountPoint,
               !expectedMount.isEmpty,
               currentInfo.mountPoint != expectedMount {
                return anchor.folderURL
            }
            if let expectedFS = anchor.initialFileSystemType,
               !expectedFS.isEmpty,
               currentInfo.fsType != expectedFS {
                return anchor.folderURL
            }
        }
        return nil
    }

    // MARK: - Public API

    func startScan(folders: [URL]) {
        scanTask?.cancel()
        pausedScanState = nil
        isPaused = false
        pauseReason = nil
        scanControlState = ScanControlState()
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        scanTask = Task { [weak self] in
            await self?.runScan(folders: folders, scanID: scanID, profileOverride: nil)
        }
    }

    func pauseScan() {
        guard isScanning else { return }
        scanControlState.requestPause()
    }

    private func beginResumeIfMounted() -> (paused: PausedScanState, accessedFolders: [URL])? {
        guard !isScanning, let paused = pausedScanState else { return nil }

        let accessedFolders = Self.startSecurityScope(for: paused.targetFolders)
        let missingMount = Self.detectDisconnectedMount(in: paused.mountAnchors)
        if missingMount != nil || paused.targetFolders.allSatisfy({
            var isDir: ObjCBool = false
            return !FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDir) || !isDir.boolValue
        }) {
            Self.stopSecurityScope(for: accessedFolders)
            let name = missingMount?.lastPathComponent ?? paused.targetFolders.first?.lastPathComponent ?? "drive"
            isPaused = true
            pauseReason = "Drive disconnected (\(name)) — remount and click Resume"
            return nil
        }

        pausedScanState = nil
        isPaused = false
        pauseReason = nil
        scanControlState = ScanControlState()
        return (paused, accessedFolders)
    }

    func resumeScan() {
        guard let ready = beginResumeIfMounted() else { return }
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        scanTask = Task { [weak self] in
            await self?.runResumedScan(ready.paused, accessedFolders: ready.accessedFolders, scanID: scanID)
        }
    }

    func resumeScanAsync() async {
        guard let ready = beginResumeIfMounted() else { return }
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        await runResumedScan(ready.paused, accessedFolders: ready.accessedFolders, scanID: scanID)
    }

    func startIncrementalScan(
        urls: [URL],
        folders: [URL],
        onUnstable: (([URL]) -> Void)? = nil
    ) {
        scanTask?.cancel()
        pausedScanState = nil
        isPaused = false
        pauseReason = nil
        scanControlState = ScanControlState()
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        scanTask = Task { [weak self] in
            guard let self = self else { return }
            self.scannedCount = 0
            self.progress = 0.0
            self.lastError = nil
            defer {
                if self.activeScanID == scanID {
                    self.isScanning = false
                }
            }

            let accessedFolders = Self.startSecurityScope(for: folders)
            defer { Self.stopSecurityScope(for: accessedFolders) }

            let unstable = await self.scanFilesInternal(urls, folders: folders)
            guard !Task.isCancelled else { return }
            _ = await self.pruneMissingFilesInternal(in: folders)
            self.progress = 1.0

            if !unstable.isEmpty && !Task.isCancelled {
                onUnstable?(unstable)
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        spatialBackfillTask?.cancel()
        scanControlState = ScanControlState()
        pausedScanState = nil
        activeScanID = nil
        isPaused = false
        pauseReason = nil
        isCloudSafeActive = false
        isScanning = false
    }

    // MARK: - Cloud Source Sync (pCloud Direct API)

    private nonisolated static let maxConcurrentCloudExtractions = 3
    private nonisolated static let cloudUpsertBatchSize = 12

    @discardableResult
    func syncCloudSource(
        _ source: CloudSourceRecord,
        apiClient: PCloudAPIClient = .shared,
        tokenStore: PCloudTokenStore = .shared
    ) async throws -> Int {
        try await syncCloudSourceInternal(
            source,
            prefetchedPubLink: nil,
            apiClient: apiClient,
            tokenStore: tokenStore,
            manageScannerState: true
        )
    }

    @discardableResult
    func syncCloudSource(
        _ source: CloudSourceRecord,
        prefetchedEntries: [PCloudRemoteEntry],
        resolvedAPIHost: String,
        apiClient: PCloudAPIClient = .shared,
        tokenStore: PCloudTokenStore = .shared
    ) async throws -> Int {
        try await syncCloudSourceInternal(
            source,
            prefetchedPubLink: (apiHost: resolvedAPIHost, entries: prefetchedEntries),
            apiClient: apiClient,
            tokenStore: tokenStore,
            manageScannerState: true
        )
    }

    @discardableResult
    func syncAllCloudSources(
        apiClient: PCloudAPIClient = .shared,
        tokenStore: PCloudTokenStore = .shared
    ) async throws -> Int {
        let sources = try await Task.detached(priority: .utility) { [db = self.db] in
            try db.fetchCloudSources()
        }.value

        scanTask?.cancel()
        pausedScanState = nil
        isPaused = false
        pauseReason = nil
        scanControlState = ScanControlState()

        let syncID = UUID()
        activeScanID = syncID
        isScanning = true
        isCloudSafeActive = false
        progress = 0.0
        scannedCount = 0
        totalCount = 0
        lastError = nil

        defer {
            if activeScanID == syncID {
                isScanning = false
                isCloudSafeActive = false
            }
        }

        guard !sources.isEmpty else {
            progress = 1.0
            return 0
        }

        var totalUpserted = 0
        var firstError: Error? = nil

        for source in sources {
            try Task.checkCancellation()
            guard activeScanID == syncID else {
                throw CancellationError()
            }
            do {
                let count = try await syncCloudSourceInternal(
                    source,
                    prefetchedPubLink: nil,
                    apiClient: apiClient,
                    tokenStore: tokenStore,
                    manageScannerState: false,
                    parentSyncID: syncID
                )
                totalUpserted += count
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error.localizedDescription
                if firstError == nil {
                    firstError = error
                }
            }
        }

        progress = 1.0
        if let firstError {
            throw firstError
        }
        return totalUpserted
    }

    private struct CloudAudioCandidate: Sendable {
        let entry: PCloudRemoteEntry
        let virtualPath: String
    }

    private enum CloudExtractionOutcome: Sendable {
        case extracted((ArtistRecord, AlbumRecord, TrackRecord))
        case skippedNonAudio
        case failed(Error)
    }

    private func syncCloudSourceInternal(
        _ source: CloudSourceRecord,
        prefetchedPubLink: (apiHost: String, entries: [PCloudRemoteEntry])?,
        apiClient: PCloudAPIClient,
        tokenStore: PCloudTokenStore,
        manageScannerState: Bool,
        parentSyncID: UUID? = nil
    ) async throws -> Int {
        let syncID: UUID
        if manageScannerState {
            scanTask?.cancel()
            pausedScanState = nil
            isPaused = false
            pauseReason = nil
            scanControlState = ScanControlState()
            syncID = UUID()
            activeScanID = syncID
            isScanning = true
            isCloudSafeActive = false
            progress = 0.0
            scannedCount = 0
            totalCount = 0
            lastError = nil
        } else {
            syncID = parentSyncID ?? activeScanID ?? UUID()
        }

        defer {
            if manageScannerState && activeScanID == syncID {
                isScanning = false
                isCloudSafeActive = false
            }
        }

        do {
            try Task.checkCancellation()
            guard activeScanID == syncID else { throw CancellationError() }

            guard let providerKind = source.providerKind else {
                throw PCloudAPIError.unsupportedFormat
            }

            let resolvedCredentials: PCloudAccountCredentials?
            let resolvedAPIHost: String
            let remoteEntries: [PCloudRemoteEntry]

            switch providerKind {
            case .pcloudOAuth:
                let creds = try Self.resolveOAuthCredentials(for: source, tokenStore: tokenStore)
                let host = source.apiHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? creds.apiHost
                    : source.apiHost
                let listing = try await apiClient.listFolder(
                    apiHost: host,
                    accessToken: creds.accessToken,
                    folderId: source.rootIdentifier,
                    recursive: true
                )
                resolvedCredentials = creds
                resolvedAPIHost = host
                remoteEntries = listing.entries

            case .pcloudPubLink:
                resolvedCredentials = nil
                if let prefetchedPubLink {
                    resolvedAPIHost = prefetchedPubLink.apiHost
                    remoteEntries = prefetchedPubLink.entries
                } else {
                    let target = Self.makePubLinkTarget(for: source)
                    let listing = try await apiClient.showPubLink(target: target)
                    resolvedAPIHost = listing.apiHost
                    remoteEntries = listing.entries
                }
            }

            try Task.checkCancellation()
            guard activeScanID == syncID else { throw CancellationError() }

            var audioCandidates: [CloudAudioCandidate] = []
            var seenFileIds = Set<String>()
            audioCandidates.reserveCapacity(remoteEntries.count)

            for entry in remoteEntries {
                guard !entry.isFolder,
                      !entry.fileId.isEmpty,
                      !entry.name.hasPrefix(".") else {
                    continue
                }
                let ext = (entry.name as NSString).pathExtension.lowercased()
                guard supportedAudioExtensions.contains(ext) else { continue }
                guard seenFileIds.insert(entry.fileId).inserted else { continue }

                let virtualPath = CloudMediaURI.virtualPath(
                    sourceId: source.id,
                    relativePath: entry.relativeFolderPath,
                    fileName: entry.name
                )
                audioCandidates.append(CloudAudioCandidate(entry: entry, virtualPath: virtualPath))
            }

            audioCandidates.sort {
                $0.virtualPath.localizedStandardCompare($1.virtualPath) == .orderedAscending
            }

            let remoteFileIds = Set(audioCandidates.map(\.entry.fileId))
            let (existingIndex, existingPathsByFileId) = try await Task.detached(priority: .utility) { [db = self.db] in
                let index = try db.fetchCloudTrackIndex(forSourceId: source.id)
                let pathMap = try db.read { dbConn -> [String: String] in
                    let rows = try Row.fetchAll(
                        dbConn,
                        sql: """
                            SELECT cloudFileId, filePath
                            FROM tracks
                            WHERE cloudSourceId = ? AND cloudFileId IS NOT NULL AND cloudFileId != ''
                            """,
                        arguments: [source.id]
                    )
                    var map: [String: String] = [:]
                    map.reserveCapacity(rows.count)
                    for row in rows {
                        if let fileId = row["cloudFileId"] as String?,
                           let filePath = row["filePath"] as String? {
                            map[fileId] = filePath
                        }
                    }
                    return map
                }
                return (index, pathMap)
            }.value

            try Task.checkCancellation()
            guard activeScanID == syncID else { throw CancellationError() }

            let removedTrackIds = existingIndex
                .filter { !remoteFileIds.contains($0.key) }
                .map(\.value.trackId)

            var didMutateLibrary = false
            if !removedTrackIds.isEmpty {
                try await Task.detached(priority: .utility) { [db = self.db] in
                    try db.write { dbConn in
                        let chunkSize = 500
                        for start in stride(from: 0, to: removedTrackIds.count, by: chunkSize) {
                            let end = min(start + chunkSize, removedTrackIds.count)
                            let chunk = Array(removedTrackIds[start..<end])
                            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                            try dbConn.execute(
                                sql: "DELETE FROM playlist_tracks WHERE trackId IN (\(placeholders))",
                                arguments: StatementArguments(chunk)
                            )
                            try dbConn.execute(
                                sql: "DELETE FROM tracks WHERE id IN (\(placeholders))",
                                arguments: StatementArguments(chunk)
                            )
                        }
                        try Self.cleanupOrphanedAlbumsAndArtists(in: dbConn)
                    }
                }.value
                didMutateLibrary = true
            }

            var pendingItems: [CloudAudioCandidate] = []
            var movedItems: [(trackId: Int64, newPath: String, modifiedAt: Double?)] = []
            var skippedCount = 0

            for item in audioCandidates {
                let entry = item.entry
                if let existing = existingIndex[entry.fileId],
                   existing.fileSize == entry.size,
                   (entry.hash == nil || existing.cloudHash == entry.hash) {
                    skippedCount += 1
                    if existingPathsByFileId[entry.fileId] != item.virtualPath {
                        movedItems.append((
                            trackId: existing.trackId,
                            newPath: item.virtualPath,
                            modifiedAt: entry.modifiedAt
                        ))
                    }
                } else if entry.size > 0 {
                    pendingItems.append(item)
                } else {
                    skippedCount += 1
                }
            }

            if !movedItems.isEmpty {
                try await Task.detached(priority: .utility) { [db = self.db] in
                    try db.write { dbConn in
                        if movedItems.count > 1 {
                            for moved in movedItems {
                                let staging = "ymcloud://__moving__/\(moved.trackId)/\(UUID().uuidString)"
                                try dbConn.execute(
                                    sql: "UPDATE tracks SET filePath = ? WHERE id = ?",
                                    arguments: [staging, moved.trackId]
                                )
                            }
                        }
                        for moved in movedItems {
                            try dbConn.execute(
                                sql: "UPDATE tracks SET filePath = ?, cloudModifiedAt = ? WHERE id = ?",
                                arguments: [moved.newPath, moved.modifiedAt, moved.trackId]
                            )
                        }
                    }
                }.value
                didMutateLibrary = true
            }

            totalCount = audioCandidates.count
            scannedCount = skippedCount
            progress = totalCount > 0 ? min(1.0, Double(scannedCount) / Double(totalCount)) : 1.0

            var upsertedCount = 0
            var firstNonFatalError: Error? = nil
            let cacheDir = self.cacheDir
            let batchSize = Self.cloudUpsertBatchSize
            let lightweightCloudMode = UserDefaults.standard.bool(
                forKey: ScanThrottleMode.lightweightCloudScanDefaultsKey
            )

            for chunkStart in stride(from: 0, to: pendingItems.count, by: batchSize) {
                try Task.checkCancellation()
                guard activeScanID == syncID else { throw CancellationError() }

                let chunkEnd = min(chunkStart + batchSize, pendingItems.count)
                let chunk = Array(pendingItems[chunkStart..<chunkEnd])

                let batchResult = try await Task.detached(priority: .utility) {
                    try await Self.extractCloudRecordsConcurrently(
                        from: chunk,
                        source: source,
                        providerKind: providerKind,
                        credentials: resolvedCredentials,
                        resolvedAPIHost: resolvedAPIHost,
                        apiClient: apiClient,
                        cacheDir: cacheDir,
                        lightweightCloudMode: lightweightCloudMode,
                        maxConcurrency: Self.maxConcurrentCloudExtractions
                    )
                }.value

                try Task.checkCancellation()
                guard activeScanID == syncID else { throw CancellationError() }

                if let batchErr = batchResult.firstError {
                    lastError = batchErr.localizedDescription
                    if firstNonFatalError == nil {
                        firstNonFatalError = batchErr
                    }
                }

                if !batchResult.records.isEmpty {
                    let chunkError = await persistBatchRecords(batchResult.records, overwriteAlbumArtwork: false)
                    if let chunkError {
                        lastError = chunkError
                    }
                    upsertedCount += batchResult.records.count
                    didMutateLibrary = true
                }

                scannedCount += chunk.count
                if totalCount > 0 {
                    progress = min(1.0, Double(scannedCount) / Double(totalCount))
                }
            }

            if upsertedCount == 0 && skippedCount == 0 && !pendingItems.isEmpty, let firstNonFatalError {
                throw firstNonFatalError
            }

            let syncedAt = Date().timeIntervalSince1970
            try await Task.detached(priority: .utility) { [db = self.db] in
                if resolvedAPIHost != source.apiHost {
                    var updatedSource = source
                    updatedSource.apiHost = resolvedAPIHost
                    updatedSource.lastSyncedAt = syncedAt
                    try db.upsertCloudSource(updatedSource)
                } else {
                    try db.updateCloudSourceSyncTimestamp(id: source.id, syncedAt: syncedAt)
                }
            }.value

            if didMutateLibrary && db.hasPreservedUserDataSnapshot() {
                _ = try? await Task.detached(priority: .utility) { [db = self.db] in
                    try db.restorePreservedUserDataSnapshotIfPresent()
                }.value
            }

            if manageScannerState {
                progress = 1.0
            }

            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
            return upsertedCount
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    private nonisolated static func resolveOAuthCredentials(
        for source: CloudSourceRecord,
        tokenStore: PCloudTokenStore
    ) throws -> PCloudAccountCredentials {
        let accountId = source.accountId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let credentials: PCloudAccountCredentials?
        if !accountId.isEmpty {
            credentials = try tokenStore.loadCredentials(userId: accountId)
        } else {
            credentials = try tokenStore.loadActiveCredentials()
        }
        guard let credentials else {
            throw PCloudAPIError.invalidToken
        }
        return credentials
    }

    private nonisolated static func makePubLinkTarget(for source: CloudSourceRecord) -> PCloudPubLinkTarget {
        let preferredRegion = PCloudRegion(host: source.apiHost)
        if let parsed = try? PCloudPubLinkTarget.parse(source.rootIdentifier) {
            return PCloudPubLinkTarget(
                code: parsed.code,
                preferredRegion: preferredRegion ?? parsed.preferredRegion,
                originalURLString: parsed.originalURLString
            )
        }
        return PCloudPubLinkTarget(
            code: source.rootIdentifier,
            preferredRegion: preferredRegion,
            originalURLString: source.rootIdentifier
        )
    }

    private nonisolated static func isFatalCloudSyncError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        guard let apiError = error as? PCloudAPIError else {
            return false
        }
        switch apiError {
        case .invalidToken, .linkNotFound, .trafficLimitExceeded, .missingClientID, .authCancelled, .invalidRedirect, .unsupportedFormat:
            return true
        case .httpError, .apiError:
            return false
        }
    }

    private nonisolated static func extractCloudRecordsConcurrently(
        from items: [CloudAudioCandidate],
        source: CloudSourceRecord,
        providerKind: CloudProviderKind,
        credentials: PCloudAccountCredentials?,
        resolvedAPIHost: String,
        apiClient: PCloudAPIClient,
        cacheDir: URL?,
        lightweightCloudMode: Bool,
        maxConcurrency: Int
    ) async throws -> (records: [(ArtistRecord, AlbumRecord, TrackRecord)], firstError: Error?) {
        guard !items.isEmpty else { return ([], nil) }
        let limit = max(1, min(maxConcurrency, items.count))

        return try await withThrowingTaskGroup(
            of: (Int, CloudExtractionOutcome).self,
            returning: (records: [(ArtistRecord, AlbumRecord, TrackRecord)], firstError: Error?).self
        ) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < items.count else { return }
                let idx = nextIndex
                nextIndex += 1
                let item = items[idx]
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    let outcome = try await Self.extractCloudRecord(
                        for: item,
                        source: source,
                        providerKind: providerKind,
                        credentials: credentials,
                        resolvedAPIHost: resolvedAPIHost,
                        apiClient: apiClient,
                        cacheDir: cacheDir,
                        lightweightCloudMode: lightweightCloudMode
                    )
                    return (idx, outcome)
                }
            }

            for _ in 0..<limit {
                enqueueNext()
            }

            var ordered: [(Int, (ArtistRecord, AlbumRecord, TrackRecord))] = []
            ordered.reserveCapacity(items.count)
            var firstError: Error? = nil

            while let (idx, outcome) = try await group.next() {
                switch outcome {
                case .extracted(let record):
                    ordered.append((idx, record))
                case .skippedNonAudio:
                    break
                case .failed(let error):
                    if isFatalCloudSyncError(error) {
                        group.cancelAll()
                        throw error
                    }
                    if firstError == nil {
                        firstError = error
                    }
                }
                enqueueNext()
            }

            ordered.sort { $0.0 < $1.0 }
            return (records: ordered.map(\.1), firstError: firstError)
        }
    }

    private nonisolated static let cloudSpatialContainerExtensions: Set<String> = [
        "m4a", "mp4", "mov", "ac3", "eac3", "ec3"
    ]

    private nonisolated static func fallbackCodecName(forExtension ext: String) -> String? {
        switch ext {
        case "ac3": return "AC-3"
        case "eac3", "ec3": return "E-AC-3"
        case "flac": return "FLAC"
        case "alac": return "ALAC"
        case "aac": return "AAC"
        case "mp3": return "MP3"
        case "wav": return "PCM"
        default: return nil
        }
    }

    private nonisolated static func probeCloudSpatialMetadata(
        downloadURL: URL,
        fileExtension: String,
        entrySize: Int64,
        apiClient: PCloudAPIClient
    ) async -> AudioStreamProbeResult {
        let empty = AudioStreamProbeResult(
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
        guard !Task.isCancelled else { return empty }

        let hasCustomProtocols = !(apiClient.session.configuration.protocolClasses ?? []).isEmpty
        let canUseDirectAVAsset = !hasCustomProtocols
            || downloadURL.isFileURL
            || downloadURL.host == "127.0.0.1"
            || downloadURL.host == "localhost"

        if canUseDirectAVAsset {
            let directResult = await MultichannelMediaProber.probe(
                downloadURL,
                timeoutSeconds: Self.fallbackTimeoutSeconds
            )
            if Task.isCancelled {
                return empty
            }
            if directResult.codecName != nil
                || directResult.channelCount > 0
                || directResult.sampleRate > 0
                || directResult.hasVideoTrack {
                return directResult
            }
        }

        // CoreAudio's AudioFileOpenURL requires file:// URLs for raw .ac3/.eac3/.ec3 bitstreams,
        // and custom URLProtocol mocks in tests do not intercept AVURLAsset's internal HTTP stack.
        // Fall back to a bounded HTTP Range slice via apiClient when needed.
        let isRawDolby = (fileExtension == "ac3" || fileExtension == "eac3" || fileExtension == "ec3")
        let maxBoundedProbeBytes: Int64 = isRawDolby ? 262_144 : (hasCustomProtocols ? 4_194_304 : 0)
        guard maxBoundedProbeBytes > 0, entrySize > 0 else {
            return empty
        }

        let sliceLength = Int(min(entrySize, maxBoundedProbeBytes))
        guard sliceLength > 0,
              let headerData = try? await apiClient.readByteRange(url: downloadURL, offset: 0, length: sliceLength),
              !headerData.isEmpty,
              !Task.isCancelled else {
            return empty
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud_probe_\(UUID().uuidString).\(fileExtension)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try headerData.write(to: tempURL, options: .atomic)
        } catch {
            return empty
        }

        let localProbe = await MultichannelMediaProber.probe(
            tempURL,
            timeoutSeconds: Self.fallbackTimeoutSeconds
        )
        var adjustedDuration = localProbe.duration
        if isRawDolby,
           entrySize > Int64(headerData.count),
           let bitrate = localProbe.bitrate, bitrate > 0 {
            adjustedDuration = Double(entrySize * 8) / Double(bitrate)
        }
        return AudioStreamProbeResult(
            codecName: localProbe.codecName,
            channelCount: localProbe.channelCount,
            channelLayoutLabel: localProbe.channelLayoutLabel,
            sampleRate: localProbe.sampleRate,
            bitDepth: localProbe.bitDepth,
            bitrate: localProbe.bitrate,
            isAtmosJOC: localProbe.isAtmosJOC,
            hasVideoTrack: localProbe.hasVideoTrack,
            duration: adjustedDuration
        )
    }

    private nonisolated static func extractCloudRecord(
        for item: CloudAudioCandidate,
        source: CloudSourceRecord,
        providerKind: CloudProviderKind,
        credentials: PCloudAccountCredentials?,
        resolvedAPIHost: String,
        apiClient: PCloudAPIClient,
        cacheDir: URL?,
        lightweightCloudMode: Bool = false
    ) async throws -> CloudExtractionOutcome {
        do {
            let downloadURL: PCloudDownloadURL
            switch providerKind {
            case .pcloudOAuth:
                guard let credentials else {
                    throw PCloudAPIError.invalidToken
                }
                downloadURL = try await apiClient.getFileLink(
                    apiHost: resolvedAPIHost,
                    accessToken: credentials.accessToken,
                    fileId: item.entry.fileId
                )
            case .pcloudPubLink:
                downloadURL = try await apiClient.getPubLinkDownload(
                    apiHost: resolvedAPIHost,
                    code: source.rootIdentifier,
                    fileId: item.entry.fileId
                )
            }

            let virtualFileName = item.entry.name
            let totalLength = UInt64(max(0, item.entry.size))
            let (extractedFields, readError) = try await apiClient.runMetadataExtractionOffCooperativePool(
                url: downloadURL.url
            ) { cb, ctx, readContext in
                var meta = ExtractedTrackMetadata()
                let ok = ExtractMetadataFromStream(virtualFileName, totalLength, cb, ctx, &meta)
                defer { ExtractedMetadata_FreeArtwork(&meta) }
                let extracted = Self.readTagLibFields(from: &meta, succeeded: ok)
                return (extracted, readContext.lastError)
            }

            if let readError {
                NSLog("[LibraryScanner] Cloud range read failed for %@: %@", item.entry.name, String(describing: readError))
                if isFatalCloudSyncError(readError) {
                    throw readError
                }
                return .failed(readError)
            }

            try Task.checkCancellation()

            var fields = extractedFields
            let ext = (item.entry.name as NSString).pathExtension.lowercased()
            let isSpatialOrDolbyContainer = Self.cloudSpatialContainerExtensions.contains(ext)
            let isRawDolby = (ext == "ac3" || ext == "eac3" || ext == "ec3")
            let hasTagLibCoreMetadata = fields.succeeded
                && !fields.title.isEmpty
                && fields.sampleRate > 0
                && fields.duration > 0
                && fields.channels > 0
            let skipProbeInLightweightCloud = lightweightCloudMode
                && hasTagLibCoreMetadata
                && ext != "mp4"
                && ext != "ac3"
                && ext != "eac3"
                && ext != "ec3"
                && fields.channels <= 2

            var codecName: String? = nil
            var channelLayout: String? = nil
            var isAtmosJOC = false
            var probedBitrate: Int? = nil
            var detectedVideoTrack = false

            if !skipProbeInLightweightCloud && isSpatialOrDolbyContainer {
                let probe = await Self.probeCloudSpatialMetadata(
                    downloadURL: downloadURL.url,
                    fileExtension: ext,
                    entrySize: item.entry.size,
                    apiClient: apiClient
                )
                try Task.checkCancellation()
                detectedVideoTrack = probe.hasVideoTrack
                if probe.sampleRate > 0 && (fields.sampleRate == 0 || probe.channelCount > 2) {
                    fields.sampleRate = probe.sampleRate
                }
                if probe.channelCount > 0 && (fields.channels == 0 || probe.channelCount > 2) {
                    fields.channels = probe.channelCount
                }
                if probe.duration > 0 && fields.duration <= 0 {
                    fields.duration = probe.duration
                }
                if probe.bitDepth > 0 && (fields.bitDepth == 0 || probe.channelCount > 2) {
                    fields.bitDepth = probe.bitDepth
                }
                probedBitrate = probe.bitrate
                codecName = probe.codecName
                channelLayout = probe.channelLayoutLabel
                isAtmosJOC = probe.isAtmosJOC
            } else if fields.channels > 2 {
                codecName = Self.fallbackCodecName(forExtension: ext)
                channelLayout = MultichannelMediaProber.channelLayoutLabel(
                    layoutTag: nil,
                    channelCount: fields.channels
                )
            }

            if ext == "mp4" && (detectedVideoTrack || ((fields.succeeded || codecName != nil) && fields.channels <= 0 && fields.sampleRate <= 0)) {
                return .skippedNonAudio
            }

            if isRawDolby {
                let upperName = item.entry.name.uppercased()
                if codecName == nil {
                    codecName = Self.fallbackCodecName(forExtension: ext)
                }
                if fields.channels <= 0 {
                    if upperName.contains("7.1.4") {
                        fields.channels = 12
                    } else if upperName.contains("7.1") {
                        fields.channels = 8
                    } else {
                        fields.channels = 6
                    }
                }
                if channelLayout == nil && fields.channels > 0 {
                    channelLayout = MultichannelMediaProber.channelLayoutLabel(
                        layoutTag: nil,
                        channelCount: fields.channels
                    )
                }
                if !isAtmosJOC && (ext == "eac3" || ext == "ec3") {
                    if upperName.contains("ATMOS") || upperName.contains("JOC") {
                        isAtmosJOC = true
                    }
                }
                if fields.sampleRate <= 0 {
                    fields.sampleRate = 48_000
                }
                if fields.duration <= 0 && item.entry.size > 0 {
                    let estBitrate = (probedBitrate ?? 0) > 0 ? probedBitrate! : (ext == "ac3" ? 448_000 : 768_000)
                    fields.duration = Double(item.entry.size * 8) / Double(estBitrate)
                }
            }

            let folderSegments = item.entry.relativeFolderPath
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
            let fallbackAlbum = folderSegments.last ?? (source.displayName.isEmpty ? "Unknown Album" : source.displayName)
            let stemName = (item.entry.name as NSString).deletingPathExtension
            let fallbackTitle = stemName.isEmpty ? item.entry.name : stemName

            let artist = cleanArtistName(fields.rawArtist)
            let albumArtist = cleanArtistName(fields.rawAlbumArtist)

            var artworkFilename: String? = nil
            if let cacheDir, let artworkData = fields.artworkData, !artworkData.isEmpty {
                artworkFilename = ImageDownsampler.downsampleAndCache(
                    artworkData: artworkData,
                    cacheDirectory: cacheDir
                )
            }

            let finalAlbum = fields.album.isEmpty ? fallbackAlbum : fields.album
            let finalTitle = fields.title.isEmpty ? fallbackTitle : fields.title
            let finalArtist = !artist.isEmpty ? artist : (!albumArtist.isEmpty ? albumArtist : "Unknown Artist")
            let finalBitDepth = fields.bitDepth > 0 ? fields.bitDepth : 16
            let bitrate: Int? = probedBitrate ?? ((item.entry.size > 0 && fields.duration > 0)
                ? Int(Double(item.entry.size * 8) / fields.duration)
                : nil)

            let artistRecord = ArtistRecord(name: finalArtist)
            let albumRecord = AlbumRecord(
                title: finalAlbum,
                albumArtist: albumArtist.isEmpty ? nil : albumArtist,
                year: fields.year,
                artworkCachePath: artworkFilename
            )
            let trackRecord = TrackRecord(
                filePath: item.virtualPath,
                title: finalTitle,
                trackNumber: fields.trackNumber,
                discNumber: fields.discNumber,
                duration: fields.duration,
                sampleRate: fields.sampleRate,
                bitDepth: finalBitDepth,
                channels: fields.channels,
                lyrics: fields.lyrics,
                fileSize: item.entry.size,
                bitrate: bitrate,
                genre: fields.genre.isEmpty ? nil : fields.genre,
                composer: fields.composer.isEmpty ? nil : fields.composer,
                comment: fields.comment.isEmpty ? nil : fields.comment,
                publisher: fields.publisher.isEmpty ? nil : fields.publisher,
                isrc: fields.isrc.isEmpty ? nil : fields.isrc,
                bpm: fields.bpm,
                codecName: codecName,
                channelLayout: channelLayout,
                isAtmosJOC: isAtmosJOC,
                cloudSourceId: source.id,
                cloudFileId: item.entry.fileId,
                cloudHash: item.entry.hash,
                cloudModifiedAt: item.entry.modifiedAt
            )

            return .extracted((artistRecord, albumRecord, trackRecord))
        } catch {
            if isFatalCloudSyncError(error) {
                throw error
            }
            NSLog("[LibraryScanner] Cloud metadata extraction failed for %@: %@", item.entry.name, String(describing: error))
            return .failed(error)
        }
    }

    // MARK: - One-Time Spatial Metadata Backfill

    /// Starts a lightweight one-time background backfill populating `codecName`,
    /// `channelLayout`, and `isAtmosJOC` for previously imported tracks without
    /// modifying play history, favorites, playlists, or track IDs.
    func startSpatialMetadataBackfillIfNeeded(defaults: UserDefaults = .standard) {
        guard spatialBackfillTask == nil,
              !defaults.bool(forKey: Self.spatialMetadataBackfillKey) else {
            return
        }
        spatialBackfillTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            _ = await self.backfillSpatialMetadataIfNeeded(defaults: defaults)
            self.spatialBackfillTask = nil
        }
    }

    /// Idempotently probes existing rows where `codecName IS NULL` across spatial-capable
    /// containers (`m4a`, `mp4`, `ac3`, `eac3`, `ec3`, `flac`, `wav`, `alac`) and updates
    /// only spatial metadata columns (plus missing channel count / bitrate).
    @discardableResult
    func backfillSpatialMetadataIfNeeded(
        defaults: UserDefaults = .standard,
        force: Bool = false
    ) async -> Int {
        if !force && defaults.bool(forKey: Self.spatialMetadataBackfillKey) {
            return 0
        }

        let db = self.db
        let lightweightCloud = defaults.bool(forKey: ScanThrottleMode.lightweightCloudScanDefaultsKey)
        let updatedCount = await Task.detached(priority: .utility) { () -> Int in
            let candidates: [(id: Int64, filePath: String)]
            do {
                candidates = try await db.read { dbConn in
                    let likeClauses = Self.spatialDolbyContainerExtensions
                        .map { "LOWER(filePath) LIKE '%.\($0)'" }
                        .joined(separator: " OR ")
                    let rows = try Row.fetchAll(
                        dbConn,
                        sql: """
                            SELECT id, filePath
                            FROM tracks
                            WHERE codecName IS NULL
                              AND cloudSourceId IS NULL
                              AND filePath NOT LIKE 'ymcloud://%'
                              AND (channels > 2 OR channels <= 0 OR \(likeClauses))
                            """
                    )
                    return rows.compactMap { row -> (Int64, String)? in
                        guard let id = row["id"] as Int64?,
                              let path = row["filePath"] as String? else {
                            return nil
                        }
                        return (id, path)
                    }
                }
            } catch {
                NSLog("[LibraryScanner] Spatial backfill query failed: %@", String(describing: error))
                return 0
            }

            let fm = FileManager.default
            var updated = 0

            for candidate in candidates {
                if Task.isCancelled { break }
                if CloudMediaURI.isCloudURI(candidate.filePath) { continue }
                let candidateURL = URL(fileURLWithPath: candidate.filePath)
                let isRemote = Self.isRemoteOrCloudVolume(candidateURL)
                if isRemote && lightweightCloud {
                    let ext = candidateURL.pathExtension.lowercased()
                    if ext != "ac3" && ext != "eac3" && ext != "ec3" {
                        continue
                    }
                }
                guard fm.fileExists(atPath: candidate.filePath) else { continue }

                let probe = await MultichannelMediaProber.probe(candidateURL)
                if isRemote {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard probe.codecName != nil || probe.channelLayoutLabel != nil || probe.isAtmosJOC else {
                    continue
                }

                do {
                    try await db.write { dbConn in
                        try dbConn.execute(
                            sql: """
                                UPDATE tracks
                                SET codecName = ?,
                                    channelLayout = ?,
                                    isAtmosJOC = ?,
                                    channels = CASE WHEN channels <= 0 AND ? > 0 THEN ? ELSE channels END,
                                    bitrate = CASE WHEN (bitrate IS NULL OR bitrate <= 0) AND ? > 0 THEN ? ELSE bitrate END
                                WHERE id = ? AND codecName IS NULL
                                """,
                            arguments: [
                                probe.codecName,
                                probe.channelLayoutLabel,
                                probe.isAtmosJOC,
                                probe.channelCount,
                                probe.channelCount,
                                probe.bitrate ?? 0,
                                probe.bitrate ?? 0,
                                candidate.id
                            ]
                        )
                    }
                    updated += 1
                } catch {
                    NSLog("[LibraryScanner] Spatial backfill update failed for %@: %@", candidate.filePath, String(describing: error))
                }
            }

            return updated
        }.value

        if !Task.isCancelled {
            defaults.set(true, forKey: Self.spatialMetadataBackfillKey)
        }

        if updatedCount > 0 {
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
        return updatedCount
    }

    // MARK: - Core Scan Logic

    func scan(folders: [URL], profileOverride: ScanExecutionProfile? = nil) async {
        pausedScanState = nil
        isPaused = false
        pauseReason = nil
        scanControlState = ScanControlState()
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        await runScan(folders: folders, scanID: scanID, profileOverride: profileOverride)
    }

    private func runScan(folders: [URL], scanID: UUID, profileOverride: ScanExecutionProfile?) async {
        scannedCount = 0
        progress = 0.0
        lastError = nil
        let profile = profileOverride ?? ScanExecutionProfile.resolve(for: folders)
        isCloudSafeActive = profile.isCloudSafe
        let control = scanControlState
        defer {
            if activeScanID == scanID {
                isScanning = false
                if !isPaused {
                    isCloudSafeActive = false
                }
            }
        }

        let accessedFolders = Self.startSecurityScope(for: folders)
        defer { Self.stopSecurityScope(for: accessedFolders) }

        let mountAnchors = Self.captureMountAnchors(for: folders)
        if mountAnchors.isEmpty {
            let unavailableName = folders.first?.lastPathComponent ?? "drive"
            pauseReason = "Drive disconnected (\(unavailableName)) — remount and click Re-scan"
            lastError = pauseReason
            return
        }

        let entries = await discoverAudioFiles(in: folders)
        totalCount = entries.count

        guard !Task.isCancelled else { return }
        if let disconnected = Self.detectDisconnectedMount(in: mountAnchors) {
            pausedScanState = PausedScanState(
                remainingFiles: entries.map(\.url),
                targetFolders: folders,
                mountAnchors: mountAnchors,
                overwriteAlbumArtwork: false,
                profileOverride: profileOverride
            )
            pauseReason = "Drive disconnected (\(disconnected.lastPathComponent)) — remount and click Resume"
            isPaused = true
            return
        }

        let (pendingFiles, skippedCount) = await filterUnchangedFiles(entries)
        scannedCount = skippedCount
        progress = totalCount > 0 ? Double(scannedCount) / Double(totalCount) : 1.0

        guard !Task.isCancelled else { return }

        if !pendingFiles.isEmpty {
            let completed = await processAudioFiles(
                pendingFiles,
                targetFolders: folders,
                mountAnchors: mountAnchors,
                overwriteAlbumArtwork: false,
                profile: profile,
                profileOverride: profileOverride,
                control: control
            )
            if !completed {
                return
            }
        }

        guard !Task.isCancelled, !isPaused else { return }
        _ = await pruneMissingFilesInternal(in: folders)

        if db.hasPreservedUserDataSnapshot() {
            _ = try? await Task.detached(priority: .utility) { [db = self.db] in
                try db.restorePreservedUserDataSnapshotIfPresent()
            }.value
        }

        progress = 1.0
    }

    private func runResumedScan(_ paused: PausedScanState, accessedFolders: [URL], scanID: UUID) async {
        let profile = paused.profileOverride ?? ScanExecutionProfile.resolve(for: paused.targetFolders)
        isCloudSafeActive = profile.isCloudSafe
        let control = scanControlState
        defer {
            Self.stopSecurityScope(for: accessedFolders)
            if activeScanID == scanID {
                isScanning = false
                if !isPaused {
                    isCloudSafeActive = false
                }
            }
        }

        let freshAnchors = Self.captureMountAnchors(for: paused.targetFolders)
        let activeAnchors = freshAnchors.isEmpty ? paused.mountAnchors : freshAnchors

        if !paused.remainingFiles.isEmpty {
            let completed = await processAudioFiles(
                paused.remainingFiles,
                targetFolders: paused.targetFolders,
                mountAnchors: activeAnchors,
                overwriteAlbumArtwork: paused.overwriteAlbumArtwork,
                profile: profile,
                profileOverride: paused.profileOverride,
                control: control
            )
            if !completed {
                return
            }
        }

        guard !Task.isCancelled, !isPaused else { return }
        _ = await pruneMissingFilesInternal(in: paused.targetFolders)

        if db.hasPreservedUserDataSnapshot() {
            _ = try? await Task.detached(priority: .utility) { [db = self.db] in
                try db.restorePreservedUserDataSnapshotIfPresent()
            }.value
        }

        progress = 1.0
    }

    func scanFiles(_ urls: [URL], folders: [URL]) async {
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        scannedCount = 0
        progress = 0.0
        lastError = nil
        defer {
            if activeScanID == scanID {
                isScanning = false
            }
        }

        let accessedFolders = Self.startSecurityScope(for: folders)
        defer { Self.stopSecurityScope(for: accessedFolders) }

        _ = await scanFilesInternal(urls, folders: folders)
        if !Task.isCancelled {
            progress = 1.0
        }
    }

    @discardableResult
    func pruneMissingFiles(in folders: [URL]) async -> Int {
        let accessedFolders = Self.startSecurityScope(for: folders)
        defer { Self.stopSecurityScope(for: accessedFolders) }
        return await pruneMissingFilesInternal(in: folders)
    }

    // MARK: - External File/Folder Drops (Colibri-style)

    /// Expands dropped file and folder URLs into naturally sorted, deduplicated supported audio URLs.
    nonisolated static func expandAudioURLs(from urls: [URL]) -> [URL] {
        expandAudioURLsInternal(from: urls, manageSecurityScope: true)
    }

    private nonisolated static func expandAudioURLsInternal(
        from urls: [URL],
        manageSecurityScope: Bool
    ) -> [URL] {
        let accessed = manageSecurityScope ? startSecurityScope(for: urls) : []
        defer {
            if manageSecurityScope {
                stopSecurityScope(for: accessed)
            }
        }

        let fm = FileManager.default
        var collected: [URL] = []

        func appendIfSupported(_ fileURL: URL) {
            let name = fileURL.lastPathComponent
            guard !name.hasPrefix("."),
                  supportedAudioExtensions.contains(fileURL.pathExtension.lowercased()) else {
                return
            }
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true { return }
            collected.append(fileURL.standardizedFileURL)
        }

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                continue
            }

            if isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    while let next = enumerator.nextObject() as? URL {
                        appendIfSupported(next)
                    }
                }
            } else {
                appendIfSupported(url)
            }
        }

        collected.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        var deduplicated: [URL] = []
        var seenPaths = Set<String>()
        deduplicated.reserveCapacity(collected.count)
        for url in collected {
            if seenPaths.insert(url.path).inserted {
                deduplicated.append(url)
            }
        }
        return deduplicated
    }

    private nonisolated static func nextEphemeralTrackId() -> Int64 {
        EphemeralTrackIDGenerator.next()
    }

    /// Extracts TrackViewModels for ephemeral playback (negative unique IDs, zero SQLite writes).
    /// Returns the extracted tracks along with any security-scoped URLs started for caller retention.
    func extractTracks(from urls: [URL]) async -> (tracks: [TrackViewModel], scopedURLs: [URL]) {
        let scopedURLs = Self.startSecurityScope(for: urls)
        let cacheDir = self.cacheDir
        let profile = ScanExecutionProfile.resolve(for: urls)

        let tracks = await Task.detached(priority: .userInitiated) { () -> [TrackViewModel] in
            let audioURLs = Self.expandAudioURLsInternal(from: urls, manageSecurityScope: false)
            guard !audioURLs.isEmpty else { return [] }

            var result: [TrackViewModel] = []
            result.reserveCapacity(audioURLs.count)

            for url in audioURLs {
                if Task.isCancelled { break }
                guard let (artistRec, albumRec, trackRec) = await Self.extractRecord(for: url, cacheDir: cacheDir, profile: profile) else {
                    continue
                }
                let track = TrackViewModel(
                    id: Self.nextEphemeralTrackId(),
                    filePath: trackRec.filePath,
                    title: trackRec.title,
                    trackNumber: trackRec.trackNumber,
                    discNumber: trackRec.discNumber,
                    duration: trackRec.duration,
                    sampleRate: trackRec.sampleRate,
                    bitDepth: trackRec.bitDepth,
                    artistName: artistRec.name,
                    albumTitle: albumRec.title,
                    albumArtworkPath: albumRec.artworkCachePath,
                    lyrics: trackRec.lyrics,
                    fileSize: trackRec.fileSize,
                    bitrate: trackRec.bitrate,
                    channels: trackRec.channels,
                    playCount: 0,
                    isFavorite: false,
                    genre: trackRec.genre,
                    composer: trackRec.composer,
                    comment: trackRec.comment,
                    publisher: trackRec.publisher,
                    isrc: trackRec.isrc,
                    bpm: trackRec.bpm,
                    codecName: trackRec.codecName,
                    channelLayout: trackRec.channelLayout,
                    isAtmosJOC: trackRec.isAtmosJOC
                )
                result.append(track)
            }
            return result
        }.value

        return (tracks: tracks, scopedURLs: scopedURLs)
    }

    /// Imports external audio files/folders into the library DB and adds them to the given playlist.
    @discardableResult
    func importExternalURLsForPlaylist(_ urls: [URL], intoPlaylistId playlistId: Int64) async throws -> Int {
        let accessed = Self.startSecurityScope(for: urls)
        var existingPaths = Set(retainedPlaylistScopedURLs.map { $0.standardizedFileURL.path })
        for url in accessed {
            let path = url.standardizedFileURL.path
            if existingPaths.insert(path).inserted {
                retainedPlaylistScopedURLs.append(url)
            }
        }
        Self.saveExternalSecurityBookmarks(for: urls)

        let cacheDir = self.cacheDir
        let db = self.db
        let profile = ScanExecutionProfile.resolve(for: urls)

        let importedCount = try await Task.detached(priority: .utility) { () -> Int in
            let audioURLs = Self.expandAudioURLsInternal(from: urls, manageSecurityScope: false)
            guard !audioURLs.isEmpty else { return 0 }

            let records = await Self.extractRecordsConcurrently(
                from: audioURLs,
                cacheDir: cacheDir,
                maxConcurrency: profile.concurrency,
                profile: profile
            )
            guard !records.isEmpty else { return 0 }

            var importedTrackIds: [Int64] = []
            importedTrackIds.reserveCapacity(records.count)

            try await db.write { dbConn in
                for (artistRec, albumRec, trackRec) in records {
                    try Self.upsertTrackRecord(
                        in: dbConn,
                        artistRec: artistRec,
                        albumRec: albumRec,
                        trackRec: trackRec,
                        overwriteAlbumArtwork: false
                    )
                    if let trackId = try Int64.fetchOne(
                        dbConn,
                        sql: "SELECT id FROM tracks WHERE filePath = ?",
                        arguments: [trackRec.filePath]
                    ) {
                        importedTrackIds.append(trackId)
                    }
                }
            }

            if playlistId >= 0 && !importedTrackIds.isEmpty {
                try db.addTracksToPlaylist(playlistId: playlistId, trackIds: importedTrackIds)
            }

            return importedTrackIds.count
        }.value

        if importedCount > 0 {
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
        return importedCount
    }

    private nonisolated static func saveExternalSecurityBookmarks(for urls: [URL]) {
        var bookmarks = (UserDefaults.standard.dictionary(forKey: externalSecurityBookmarksKey) as? [String: Data]) ?? [:]
        var changed = false
        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            if let data = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                bookmarks[url.path] = data
                changed = true
            }
        }
        if changed {
            UserDefaults.standard.set(bookmarks, forKey: externalSecurityBookmarksKey)
        }
    }

    nonisolated static func restoreExternalSecurityBookmarks() -> [URL] {
        guard let bookmarks = UserDefaults.standard.dictionary(forKey: externalSecurityBookmarksKey) as? [String: Data] else {
            return []
        }
        var restored: [URL] = []
        for (_, data) in bookmarks {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), url.startAccessingSecurityScopedResource() {
                restored.append(url)
            }
        }
        return restored
    }

    // MARK: - Incremental Scan & Stability

    private func scanFilesInternal(_ urls: [URL], folders: [URL]) async -> [URL] {
        let candidateURLs = await Self.resolveChangedAudioURLs(from: urls)
        var resolvedURLs: [URL] = []
        resolvedURLs.reserveCapacity(candidateURLs.count)
        for candidate in candidateURLs {
            if Task.isCancelled { break }
            if candidate.pathExtension.lowercased() == "mp4" {
                let probe = await MultichannelMediaProber.probe(candidate)
                if probe.hasVideoTrack || probe.channelCount <= 0 {
                    continue
                }
            }
            resolvedURLs.append(candidate)
        }
        guard !resolvedURLs.isEmpty, !Task.isCancelled else { return [] }

        let (stableURLs, unstableURLs) = await Self.partitionStableFiles(resolvedURLs)
        totalCount = stableURLs.count
        guard !stableURLs.isEmpty, !Task.isCancelled else {
            return unstableURLs
        }

        let profile = ScanExecutionProfile.resolve(for: folders)
        isCloudSafeActive = profile.isCloudSafe
        let mountAnchors = Self.captureMountAnchors(for: folders)
        await processAudioFiles(
            stableURLs,
            targetFolders: folders,
            mountAnchors: mountAnchors,
            overwriteAlbumArtwork: true,
            profile: profile,
            profileOverride: nil,
            control: scanControlState
        )
        return unstableURLs
    }

    private nonisolated static func extractRecordsConcurrently(
        from urls: [URL],
        cacheDir: URL?,
        maxConcurrency: Int = maxConcurrentExtractions,
        profile: ScanExecutionProfile = .localFast
    ) async -> [(ArtistRecord, AlbumRecord, TrackRecord)] {
        guard !urls.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, urls.count))

        return await withTaskGroup(
            of: (Int, (ArtistRecord, AlbumRecord, TrackRecord)?).self,
            returning: [(ArtistRecord, AlbumRecord, TrackRecord)].self
        ) { group in
            var nextIndex = 0
            for _ in 0..<limit {
                if Task.isCancelled { break }
                let idx = nextIndex
                nextIndex += 1
                let url = urls[idx]
                group.addTask(priority: .utility) {
                    guard !Task.isCancelled else { return (idx, nil) }
                    return (idx, await Self.extractRecord(for: url, cacheDir: cacheDir, profile: profile))
                }
            }

            var ordered: [(Int, (ArtistRecord, AlbumRecord, TrackRecord))] = []
            ordered.reserveCapacity(urls.count)

            for await (idx, record) in group {
                if let record {
                    ordered.append((idx, record))
                }
                if !Task.isCancelled, nextIndex < urls.count {
                    let next = nextIndex
                    nextIndex += 1
                    let url = urls[next]
                    group.addTask(priority: .utility) {
                        guard !Task.isCancelled else { return (next, nil) }
                        return (next, await Self.extractRecord(for: url, cacheDir: cacheDir, profile: profile))
                    }
                }
            }

            ordered.sort { $0.0 < $1.0 }
            return ordered.map(\.1)
        }
    }

    private func filterUnchangedFiles(
        _ entries: [(url: URL, fileSize: Int64?)]
    ) async -> (pending: [URL], skippedCount: Int) {
        guard !entries.isEmpty else { return ([], 0) }
        let cacheDir = self.cacheDir
        return await Task.detached(priority: .utility) { [db = self.db] in
            let indexedTracks: [String: (fileSize: Int64, artworkPath: String?)]
            do {
                indexedTracks = try await db.read { dbConn in
                    var map: [String: (fileSize: Int64, artworkPath: String?)] = [:]
                    let rows = try Row.fetchAll(
                        dbConn,
                        sql: """
                            SELECT t.filePath, t.fileSize, a.artworkCachePath
                            FROM tracks t
                            LEFT JOIN albums a ON a.id = t.albumId
                            WHERE t.fileSize IS NOT NULL AND t.fileSize > 0
                              AND t.cloudSourceId IS NULL
                              AND t.filePath NOT LIKE 'ymcloud://%'
                            """
                    )
                    for row in rows {
                        if let path = row["filePath"] as String?,
                           let size = row["fileSize"] as Int64? {
                            let artworkPath = row["artworkCachePath"] as String?
                            map[path] = (fileSize: size, artworkPath: artworkPath)
                        }
                    }
                    return map
                }
            } catch {
                NSLog("[LibraryScanner] Failed to read indexed track sizes: %@", String(describing: error))
                return (entries.map(\.url), 0)
            }

            guard !indexedTracks.isEmpty else {
                return (entries.map(\.url), 0)
            }

            let fm = FileManager.default
            var artworkExistsCache: [String: Bool] = [:]
            var pending: [URL] = []
            pending.reserveCapacity(entries.count)
            var skippedCount = 0

            for entry in entries {
                if Task.isCancelled { break }
                if CloudMediaURI.isCloudURI(entry.url.absoluteString) || CloudMediaURI.isCloudURI(entry.url.path) {
                    continue
                }
                guard let known = indexedTracks[entry.url.path] else {
                    pending.append(entry.url)
                    continue
                }

                // If SQLite references an artwork file that is missing on disk,
                // re-extract this track so album art is rebuilt automatically.
                if let artworkPath = known.artworkPath, !artworkPath.isEmpty, let cacheDir {
                    let exists: Bool
                    if let cached = artworkExistsCache[artworkPath] {
                        exists = cached
                    } else {
                        let found = fm.fileExists(atPath: cacheDir.appendingPathComponent(artworkPath).path)
                        artworkExistsCache[artworkPath] = found
                        exists = found
                    }
                    if !exists {
                        pending.append(entry.url)
                        continue
                    }
                }

                let diskSize: Int64?
                if let prefetched = entry.fileSize {
                    diskSize = prefetched
                } else if let attrs = try? fm.attributesOfItem(atPath: entry.url.path),
                          let raw = attrs[.size] as? NSNumber {
                    diskSize = raw.int64Value
                } else {
                    diskSize = nil
                }

                if let diskSize, diskSize > 0, diskSize == known.fileSize {
                    skippedCount += 1
                } else {
                    pending.append(entry.url)
                }
            }

            return (pending, skippedCount)
        }.value
    }

    @discardableResult
    private func processAudioFiles(
        _ files: [URL],
        targetFolders: [URL],
        mountAnchors: [ScanMountAnchor],
        overwriteAlbumArtwork: Bool,
        profile: ScanExecutionProfile,
        profileOverride: ScanExecutionProfile?,
        control: ScanControlState
    ) async -> Bool {
        let batchSize = max(1, profile.batchSize)
        let cacheDir = self.cacheDir

        for chunkStart in stride(from: 0, to: files.count, by: batchSize) {
            if Task.isCancelled { return false }
            let chunkEnd = min(chunkStart + batchSize, files.count)
            let chunk = Array(files[chunkStart..<chunkEnd])

            if control.isPauseRequested {
                pauseScanWithState(
                    remainingFiles: Array(files[chunkStart..<files.count]),
                    targetFolders: targetFolders,
                    mountAnchors: mountAnchors,
                    overwriteAlbumArtwork: overwriteAlbumArtwork,
                    profileOverride: profileOverride,
                    reason: "Scan paused — click Resume to continue"
                )
                return false
            }

            if let disconnected = Self.detectDisconnectedMount(in: mountAnchors) {
                pauseScanWithState(
                    remainingFiles: Array(files[chunkStart..<files.count]),
                    targetFolders: targetFolders,
                    mountAnchors: mountAnchors,
                    overwriteAlbumArtwork: overwriteAlbumArtwork,
                    profileOverride: profileOverride,
                    reason: "Drive disconnected (\(disconnected.lastPathComponent)) — remount and click Resume"
                )
                return false
            }

            var records: [(ArtistRecord, AlbumRecord, TrackRecord)] = []
            var completedCount = 0
            var interruptedIndex: Int? = nil
            var interruptionReason: String? = nil

            if profile.concurrency <= 1 {
                records.reserveCapacity(chunk.count)
                for (offset, fileURL) in chunk.enumerated() {
                    let globalIdx = chunkStart + offset
                    if Task.isCancelled { return false }

                    if control.isPauseRequested {
                        interruptedIndex = globalIdx
                        interruptionReason = "Scan paused — click Resume to continue"
                        break
                    }
                    if let disconnected = Self.detectDisconnectedMount(in: mountAnchors) {
                        interruptedIndex = globalIdx
                        interruptionReason = "Drive disconnected (\(disconnected.lastPathComponent)) — remount and click Resume"
                        break
                    }

                    let rec = await Task.detached(priority: .utility) { () -> (ArtistRecord, AlbumRecord, TrackRecord)? in
                        await Self.extractRecord(for: fileURL, cacheDir: cacheDir, profile: profile)
                    }.value

                    if Task.isCancelled { return false }

                    if let disconnected = Self.detectDisconnectedMount(in: mountAnchors) {
                        if let rec {
                            records.append(rec)
                            completedCount += 1
                            interruptedIndex = globalIdx + 1
                        } else {
                            interruptedIndex = globalIdx
                        }
                        interruptionReason = "Drive disconnected (\(disconnected.lastPathComponent)) — remount and click Resume"
                        break
                    }
                    if control.isPauseRequested {
                        if let rec {
                            records.append(rec)
                            completedCount += 1
                            interruptedIndex = globalIdx + 1
                        } else {
                            interruptedIndex = globalIdx
                        }
                        interruptionReason = "Scan paused — click Resume to continue"
                        break
                    }

                    if let rec {
                        records.append(rec)
                    }
                    completedCount += 1

                    if profile.interFileDelayNanoseconds > 0, offset + 1 < chunk.count {
                        try? await Task.sleep(nanoseconds: profile.interFileDelayNanoseconds)
                    }
                }
            } else {
                records = await Task.detached(priority: .utility) { () -> [(ArtistRecord, AlbumRecord, TrackRecord)] in
                    await Self.extractRecordsConcurrently(
                        from: chunk,
                        cacheDir: cacheDir,
                        maxConcurrency: profile.concurrency,
                        profile: profile
                    )
                }.value

                if Task.isCancelled { return false }
                if let disconnected = Self.detectDisconnectedMount(in: mountAnchors) {
                    interruptedIndex = chunkStart + records.count
                    interruptionReason = "Drive disconnected (\(disconnected.lastPathComponent)) — remount and click Resume"
                } else {
                    completedCount = chunk.count
                }
            }

            if !records.isEmpty {
                let chunkError = await persistBatchRecords(records, overwriteAlbumArtwork: overwriteAlbumArtwork)
                if let chunkError {
                    lastError = chunkError
                }
            }

            if completedCount > 0 {
                scannedCount += completedCount
                if totalCount > 0 {
                    progress = min(1.0, Double(scannedCount) / Double(totalCount))
                }
            }

            if let interruptionReason {
                let resumeStart = min(files.count, interruptedIndex ?? chunkEnd)
                pauseScanWithState(
                    remainingFiles: Array(files[resumeStart..<files.count]),
                    targetFolders: targetFolders,
                    mountAnchors: mountAnchors,
                    overwriteAlbumArtwork: overwriteAlbumArtwork,
                    profileOverride: profileOverride,
                    reason: interruptionReason
                )
                return false
            }

            if profile.interBatchDelayNanoseconds > 0, chunkEnd < files.count {
                try? await Task.sleep(nanoseconds: profile.interBatchDelayNanoseconds)
            }
        }

        return !Task.isCancelled && !isPaused
    }

    private func pauseScanWithState(
        remainingFiles: [URL],
        targetFolders: [URL],
        mountAnchors: [ScanMountAnchor],
        overwriteAlbumArtwork: Bool,
        profileOverride: ScanExecutionProfile?,
        reason: String
    ) {
        pausedScanState = PausedScanState(
            remainingFiles: remainingFiles,
            targetFolders: targetFolders,
            mountAnchors: mountAnchors,
            overwriteAlbumArtwork: overwriteAlbumArtwork,
            profileOverride: profileOverride
        )
        pauseReason = reason
        isPaused = true
    }

    private func persistBatchRecords(
        _ records: [(ArtistRecord, AlbumRecord, TrackRecord)],
        overwriteAlbumArtwork: Bool
    ) async -> String? {
        await Task.detached(priority: .utility) { [db = self.db] () -> String? in
            do {
                try db.write { dbConn in
                    for (artistRec, albumRec, trackRec) in records {
                        do {
                            try dbConn.inSavepoint {
                                try Self.upsertTrackRecord(
                                    in: dbConn,
                                    artistRec: artistRec,
                                    albumRec: albumRec,
                                    trackRec: trackRec,
                                    overwriteAlbumArtwork: overwriteAlbumArtwork
                                )
                                return .commit
                            }
                        } catch {
                            NSLog("[LibraryScanner] Failed to upsert track %@: %@", trackRec.filePath, String(describing: error))
                        }
                    }
                }
                return nil
            } catch {
                NSLog("[LibraryScanner] Batch write failed: %@", String(describing: error))
                return error.localizedDescription
            }
        }.value
    }

    private func pruneMissingFilesInternal(in folders: [URL]) async -> Int {
        await Task.detached(priority: .utility) { [db = self.db] () -> Int in
            let fm = FileManager.default
            var deletedCount = 0

            do {
                try db.write { dbConn in
                    for folder in folders {
                        var isDir: ObjCBool = false
                        // Only prune inside folders whose root is currently mounted and reachable.
                        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                            continue
                        }

                        let folderPrefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
                        let pattern = Self.escapeSQLLike(folderPrefix) + "%"
                        let rows = try Row.fetchAll(
                            dbConn,
                            sql: """
                                SELECT id, filePath FROM tracks
                                WHERE filePath LIKE ? ESCAPE '\\'
                                  AND cloudSourceId IS NULL
                                  AND filePath NOT LIKE 'ymcloud://%'
                                """,
                            arguments: [pattern]
                        )

                        for row in rows {
                            guard let trackId = row["id"] as Int64?,
                                  let filePath = row["filePath"] as String? else {
                                continue
                            }
                            if !fm.fileExists(atPath: filePath) {
                                try dbConn.execute(sql: "DELETE FROM tracks WHERE id = ?", arguments: [trackId])
                                deletedCount += 1
                            }
                        }
                    }

                    if deletedCount > 0 {
                        try Self.cleanupOrphanedAlbumsAndArtists(in: dbConn)
                    }
                }
            } catch {
                NSLog("[LibraryScanner] pruneMissingFiles failed: %@", String(describing: error))
            }

            return deletedCount
        }.value
    }

    // MARK: - Security Scope & File Discovery

    private nonisolated static func startSecurityScope(for urls: [URL]) -> [URL] {
        urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    private nonisolated static func stopSecurityScope(for urls: [URL]) {
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func discoverAudioFiles(in folders: [URL]) async -> [(url: URL, fileSize: Int64?)] {
        await Task.detached(priority: .utility) {
            var results: [(url: URL, fileSize: Int64?)] = []
            var seenPaths = Set<String>()
            let fm = FileManager.default

            for folder in folders {
                if let enumerator = fm.enumerator(
                    at: folder,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    while let next = enumerator.nextObject() as? URL {
                        if Task.isCancelled { break }
                        let ext = next.pathExtension.lowercased()
                        guard !next.lastPathComponent.hasPrefix("."),
                              supportedAudioExtensions.contains(ext) else {
                            continue
                        }
                        let fileSize = (try? next.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
                        let standardized = next.standardizedFileURL
                        if seenPaths.insert(standardized.path).inserted {
                            results.append((url: standardized, fileSize: fileSize))
                        }
                    }
                }
            }

            results.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
            return results
        }.value
    }

    private nonisolated static func resolveChangedAudioURLs(from urls: [URL]) async -> [URL] {
        await Task.detached(priority: .utility) {
            var results: [URL] = []
            var seenPaths = Set<String>()
            let fm = FileManager.default

            func appendIfAudio(_ fileURL: URL) {
                let name = fileURL.lastPathComponent
                guard !name.hasPrefix("."),
                      supportedAudioExtensions.contains(fileURL.pathExtension.lowercased()) else {
                    return
                }
                let standardized = fileURL.standardizedFileURL
                if seenPaths.insert(standardized.path).inserted {
                    results.append(standardized)
                }
            }

            for rawURL in urls {
                let url = rawURL.standardizedFileURL
                if url.pathExtension.lowercased() == "lrc" {
                    let stem = url.deletingPathExtension()
                    for ext in supportedAudioExtensions {
                        let lower = stem.appendingPathExtension(ext)
                        if fm.fileExists(atPath: lower.path) {
                            appendIfAudio(lower)
                        }
                        let upper = stem.appendingPathExtension(ext.uppercased())
                        if fm.fileExists(atPath: upper.path) {
                            appendIfAudio(upper)
                        }
                    }
                    continue
                }

                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                    continue
                }

                if isDir.boolValue {
                    if let enumerator = fm.enumerator(
                        at: url,
                        includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]
                    ) {
                        while let next = enumerator.nextObject() as? URL {
                            appendIfAudio(next)
                        }
                    }
                } else {
                    appendIfAudio(url)
                }
            }

            results.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            return results
        }.value
    }

    private nonisolated static func partitionStableFiles(_ urls: [URL]) async -> (stable: [URL], unstable: [URL]) {
        await Task.detached(priority: .utility) {
            await withTaskGroup(of: (Int, URL, Bool).self) { group in
                for (index, url) in urls.enumerated() {
                    group.addTask {
                        let stable = await waitForFileStability(url)
                        return (index, url, stable)
                    }
                }

                var results: [(Int, URL, Bool)] = []
                results.reserveCapacity(urls.count)
                for await item in group {
                    results.append(item)
                }
                results.sort { $0.0 < $1.0 }

                let fm = FileManager.default
                var stableURLs: [URL] = []
                var unstableURLs: [URL] = []
                for (_, url, stable) in results {
                    if stable {
                        stableURLs.append(url)
                    } else if fm.fileExists(atPath: url.path) {
                        unstableURLs.append(url)
                    }
                }
                return (stableURLs, unstableURLs)
            }
        }.value
    }

    nonisolated static func waitForFileStability(
        _ url: URL,
        maxAttempts: Int = 8,
        pollIntervalNanoseconds: UInt64 = 150_000_000
    ) async -> Bool {
        let fm = FileManager.default
        var previousSize: Int64? = nil

        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return false }
            guard fm.fileExists(atPath: url.path),
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? Int64 else {
                return false
            }

            if size > 0, let prev = previousSize, prev == size {
                return true
            }
            previousSize = size

            if attempt + 1 < maxAttempts {
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            }
        }
        return false
    }

    // MARK: - Metadata Extraction & Fallbacks

    private struct TagLibExtractedFields: Sendable {
        var succeeded: Bool = false
        var title: String = ""
        var rawArtist: String = ""
        var album: String = ""
        var rawAlbumArtist: String = ""
        var year: Int? = nil
        var trackNumber: Int? = nil
        var discNumber: Int? = nil
        var duration: Double = 0
        var sampleRate: Int = 0
        var bitDepth: Int = 0
        var channels: Int = 0
        var lyrics: String? = nil
        var artworkData: Data? = nil
        var genre: String = ""
        var composer: String = ""
        var comment: String = ""
        var publisher: String = ""
        var isrc: String = ""
        var bpm: Int? = nil
    }

    private nonisolated static func extractTagLibFields(for url: URL) -> TagLibExtractedFields {
        var meta = ExtractedTrackMetadata()
        let success = ExtractFLACMetadata(url.path, &meta)
        defer { ExtractedMetadata_FreeArtwork(&meta) }
        return readTagLibFields(from: &meta, succeeded: success)
    }

    private nonisolated static func readTagLibFields(
        from meta: inout ExtractedTrackMetadata,
        succeeded: Bool
    ) -> TagLibExtractedFields {
        var fields = TagLibExtractedFields()
        fields.succeeded = succeeded
        guard succeeded else { return fields }

        fields.title = readFixedCString(meta.title, capacity: 512)
        fields.rawArtist = readFixedCString(meta.artist, capacity: 512)
        fields.album = readFixedCString(meta.album, capacity: 512)
        fields.rawAlbumArtist = readFixedCString(meta.albumArtist, capacity: 512)
        fields.year = meta.year > 0 ? Int(meta.year) : nil
        fields.trackNumber = meta.trackNumber > 0 ? Int(meta.trackNumber) : nil
        fields.discNumber = meta.discNumber > 0 ? Int(meta.discNumber) : nil
        fields.duration = meta.duration
        fields.sampleRate = Int(meta.sampleRate)
        fields.bitDepth = Int(meta.bitDepth)
        fields.channels = Int(meta.channels)

        if let lyricsC = meta.lyricsData {
            let trimmed = String(cString: lyricsC).trimmingCharacters(in: .whitespacesAndNewlines)
            fields.lyrics = trimmed.isEmpty ? nil : trimmed
        }

        if let artworkPtr = meta.artworkData, meta.artworkSize > 0 {
            fields.artworkData = Data(bytes: artworkPtr, count: meta.artworkSize)
        }

        fields.genre = readFixedCString(meta.genre, capacity: 256)
        fields.composer = readFixedCString(meta.composer, capacity: 256)
        fields.comment = readFixedCString(meta.comment, capacity: 1024)
        fields.publisher = readFixedCString(meta.publisher, capacity: 256)
        fields.isrc = readFixedCString(meta.isrc, capacity: 64)
        fields.bpm = meta.bpm > 0 ? Int(meta.bpm) : nil

        return fields
    }

    private nonisolated static func readFixedCString<T>(_ tuple: T, capacity: Int) -> String {
        withUnsafePointer(to: tuple) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { cStr in
                String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private nonisolated static func extractRecord(
        for url: URL,
        cacheDir: URL?,
        profile: ScanExecutionProfile = .localFast
    ) async -> (ArtistRecord, AlbumRecord, TrackRecord)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        var fields = extractTagLibFields(for: url)
        let ext = url.pathExtension.lowercased()
        let isDolbyOrMP4Container = ["m4a", "mp4", "ac3", "eac3", "ec3"].contains(ext)
        let hasTagLibCoreMetadata = fields.succeeded
            && !fields.title.isEmpty
            && fields.sampleRate > 0
            && fields.duration > 0
            && fields.channels > 0

        let needsAudioProps = !fields.succeeded || fields.sampleRate == 0 || fields.duration <= 0 || fields.channels == 0 || fields.bitDepth == 0
        // Do NOT re-open the file with AVAudioFile / AVURLAsset solely because cover art or lyrics
        // are absent when TagLib already succeeded and extracted title, sample rate, and duration.
        let needsCoreTags = !hasTagLibCoreMetadata && (
            !fields.succeeded || fields.title.isEmpty || (fields.rawArtist.isEmpty && fields.album.isEmpty)
        )

        if needsAudioProps || needsCoreTags {
            await populateAVFoundationFallbacks(
                for: url,
                into: &fields,
                loadMetadata: needsCoreTags || !fields.succeeded
            )
        }

        // Probe Dolby / MP4 / multichannel streams for codec, layout, and Atmos JOC metadata.
        // In optional Lightweight Cloud mode, skip extra container re-probes when TagLib already
        // succeeded with stereo/core properties (except raw Dolby or video-prone .mp4 containers).
        var codecName: String? = nil
        var channelLayout: String? = nil
        var isAtmosJOC = false
        var probedBitrate: Int? = nil
        var detectedVideoTrack = false

        let skipProbeInLightweightCloud = profile.lightweightCloudMode
            && hasTagLibCoreMetadata
            && ext != "mp4"
            && ext != "ac3"
            && ext != "eac3"
            && ext != "ec3"
            && fields.channels <= 2

        if !skipProbeInLightweightCloud && (isDolbyOrMP4Container || fields.channels > 2) {
            let probe = await MultichannelMediaProber.probe(url)
            detectedVideoTrack = probe.hasVideoTrack
            if fields.sampleRate == 0 && probe.sampleRate > 0 {
                fields.sampleRate = probe.sampleRate
            }
            if fields.channels == 0 && probe.channelCount > 0 {
                fields.channels = probe.channelCount
            }
            if fields.duration <= 0 && probe.duration > 0 {
                fields.duration = probe.duration
            }
            if fields.bitDepth == 0 && probe.bitDepth > 0 {
                fields.bitDepth = probe.bitDepth
            }
            probedBitrate = probe.bitrate
            codecName = probe.codecName
            channelLayout = probe.channelLayoutLabel
            isAtmosJOC = probe.isAtmosJOC
        }

        // Skip video containers or MP4 files without an audio stream.
        if ext == "mp4" && (detectedVideoTrack || fields.channels <= 0) {
            return nil
        }

        // Sidecar .lrc lyrics fallback when embedded lyrics are missing (skipped in Lightweight Cloud mode).
        if fields.lyrics == nil && !profile.lightweightCloudMode {
            fields.lyrics = loadSidecarLyrics(for: url)
        }

        let artist = cleanArtistName(fields.rawArtist)
        let albumArtist = cleanArtistName(fields.rawAlbumArtist)

        var artworkFilename: String? = nil
        if let cacheDir, let artworkData = fields.artworkData, !artworkData.isEmpty {
            artworkFilename = ImageDownsampler.downsampleAndCache(
                artworkData: artworkData,
                cacheDirectory: cacheDir
            )
        }

        let fallbackAlbum = url.deletingLastPathComponent().lastPathComponent
        let finalAlbum = fields.album.isEmpty ? (fallbackAlbum.isEmpty ? "Unknown Album" : fallbackAlbum) : fields.album
        let finalTitle = fields.title.isEmpty ? url.deletingPathExtension().lastPathComponent : fields.title
        let finalBitDepth = fields.bitDepth > 0 ? fields.bitDepth : 16

        let artistRecord = ArtistRecord(name: artist.isEmpty ? "Unknown Artist" : artist)
        let albumRecord = AlbumRecord(
            title: finalAlbum,
            albumArtist: albumArtist.isEmpty ? nil : albumArtist,
            year: fields.year,
            artworkCachePath: artworkFilename
        )

        var fileSize: Int64? = nil
        var bitrate: Int? = probedBitrate
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            fileSize = size
            if bitrate == nil && fields.duration > 0 {
                bitrate = Int(Double(size * 8) / fields.duration)
            }
        }

        let trackRecord = TrackRecord(
            filePath: url.path,
            title: finalTitle,
            trackNumber: fields.trackNumber,
            discNumber: fields.discNumber,
            duration: fields.duration,
            sampleRate: fields.sampleRate,
            bitDepth: finalBitDepth,
            channels: fields.channels,
            lyrics: fields.lyrics,
            fileSize: fileSize,
            bitrate: bitrate,
            genre: fields.genre.isEmpty ? nil : fields.genre,
            composer: fields.composer.isEmpty ? nil : fields.composer,
            comment: fields.comment.isEmpty ? nil : fields.comment,
            publisher: fields.publisher.isEmpty ? nil : fields.publisher,
            isrc: fields.isrc.isEmpty ? nil : fields.isrc,
            bpm: fields.bpm,
            codecName: codecName,
            channelLayout: channelLayout,
            isAtmosJOC: isAtmosJOC
        )

        return (artistRecord, albumRecord, trackRecord)
    }

    private final class FallbackTimeoutState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var completedFields: TagLibExtractedFields?
        private var continuation: CheckedContinuation<TagLibExtractedFields?, Never>?
        private var workTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        func setContinuation(_ cont: CheckedContinuation<TagLibExtractedFields?, Never>) {
            lock.lock()
            if finished {
                let result = completedFields
                lock.unlock()
                cont.resume(returning: result)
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

        func complete(with result: TagLibExtractedFields?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            completedFields = result
            let cont = continuation
            continuation = nil
            let work = workTask
            let timer = timerTask
            workTask = nil
            timerTask = nil
            lock.unlock()

            work?.cancel()
            timer?.cancel()
            cont?.resume(returning: result)
        }
    }

    private nonisolated static func populateAVFoundationFallbacks(
        for url: URL,
        into fields: inout TagLibExtractedFields,
        loadMetadata: Bool,
        timeoutSeconds: TimeInterval = fallbackTimeoutSeconds
    ) async {
        guard !Task.isCancelled else { return }

        let initialFields = fields
        let asset = AVURLAsset(url: url)
        let state = FallbackTimeoutState()
        let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)

        let updatedFields: TagLibExtractedFields? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.setContinuation(continuation)

                let workTask = Task.detached(priority: .utility) {
                    var localFields = initialFields
                    // 1. AVAudioFile for fast, accurate PCM/ALAC/FLAC/WAV stream properties
                    if let audioFile = try? AVAudioFile(forReading: url) {
                        let format = audioFile.fileFormat
                        if localFields.sampleRate == 0 && format.sampleRate > 0 {
                            localFields.sampleRate = Int(format.sampleRate)
                        }
                        if localFields.channels == 0 && format.channelCount > 0 {
                            localFields.channels = Int(format.channelCount)
                        }
                        if localFields.duration <= 0 && format.sampleRate > 0 && audioFile.length > 0 {
                            localFields.duration = Double(audioFile.length) / format.sampleRate
                        }
                        if localFields.bitDepth == 0 {
                            localFields.bitDepth = bitDepth(from: format.streamDescription.pointee, settings: format.settings)
                        }
                    }

                    guard !Task.isCancelled else {
                        state.complete(with: localFields)
                        return
                    }

                    await populateAVURLAssetFallbacks(asset: asset, into: &localFields, loadMetadata: loadMetadata)
                    state.complete(with: localFields)
                }

                let timerTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanos)
                        asset.cancelLoading()
                        NSLog("[LibraryScanner] Timed out reading AVFoundation fallback for %@", url.lastPathComponent)
                        state.complete(with: nil)
                    } catch {
                        // Cancelled cleanly once extraction completed.
                    }
                }

                state.setTasks(work: workTask, timer: timerTask)
            }
        } onCancel: {
            asset.cancelLoading()
            state.complete(with: nil)
        }

        if let updatedFields {
            fields = updatedFields
        }
    }

    private nonisolated static func populateAVURLAssetFallbacks(
        asset: AVURLAsset,
        into fields: inout TagLibExtractedFields,
        loadMetadata: Bool
    ) async {
        // 2. AVURLAsset for container duration, format descriptions, tags, artwork, and lyrics
        if fields.duration <= 0, let cmDuration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(cmDuration)
            if seconds.isFinite && seconds > 0 {
                fields.duration = seconds
            }
        }
        guard !Task.isCancelled else { return }

        if fields.sampleRate == 0 || fields.channels == 0 || fields.bitDepth == 0 {
            if let audioTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first,
               let formatDescriptions = try? await audioTrack.load(.formatDescriptions) {
                for desc in formatDescriptions {
                    if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                        if fields.sampleRate == 0 && asbd.mSampleRate > 0 {
                            fields.sampleRate = Int(asbd.mSampleRate)
                        }
                        if fields.channels == 0 && asbd.mChannelsPerFrame > 0 {
                            fields.channels = Int(asbd.mChannelsPerFrame)
                        }
                        if fields.bitDepth == 0 {
                            fields.bitDepth = bitDepth(from: asbd, settings: nil)
                        }
                    }
                }
            }
        }

        guard loadMetadata, !Task.isCancelled else { return }

        if fields.lyrics == nil, let assetLyrics = try? await asset.load(.lyrics) {
            let trimmed = assetLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                fields.lyrics = trimmed
            }
        }
        guard !Task.isCancelled else { return }

        let commonItems = (try? await asset.load(.commonMetadata)) ?? []
        let allItems = (try? await asset.load(.metadata)) ?? []

        for item in commonItems + allItems {
            if Task.isCancelled { return }
            guard let identifier = item.identifier else { continue }
            switch identifier {
            case .commonIdentifierTitle, .iTunesMetadataSongName, .id3MetadataTitleDescription:
                if fields.title.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.title = str
                }
            case .commonIdentifierArtist, .iTunesMetadataArtist, .id3MetadataLeadPerformer:
                if fields.rawArtist.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.rawArtist = str
                }
            case .commonIdentifierAlbumName, .iTunesMetadataAlbum, .id3MetadataAlbumTitle:
                if fields.album.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.album = str
                }
            case .iTunesMetadataAlbumArtist, .id3MetadataBand:
                if fields.rawAlbumArtist.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.rawAlbumArtist = str
                }
            case .commonIdentifierArtwork, .iTunesMetadataCoverArt, .id3MetadataAttachedPicture:
                if fields.artworkData == nil, let data = await loadData(from: item), !data.isEmpty {
                    fields.artworkData = data
                }
            case .iTunesMetadataLyrics, .id3MetadataUnsynchronizedLyric:
                if fields.lyrics == nil, let str = await loadTrimmedString(from: item) {
                    fields.lyrics = str
                }
            case .commonIdentifierType, .iTunesMetadataUserGenre, .id3MetadataContentType:
                if fields.genre.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.genre = str
                }
            case .commonIdentifierCreator, .iTunesMetadataComposer, .id3MetadataComposer:
                if fields.composer.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.composer = str
                }
            case .commonIdentifierDescription, .iTunesMetadataUserComment, .id3MetadataComments:
                if fields.comment.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.comment = str
                }
            case .commonIdentifierPublisher, .iTunesMetadataPublisher, .id3MetadataPublisher:
                if fields.publisher.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.publisher = str
                }
            case .id3MetadataInternationalStandardRecordingCode:
                if fields.isrc.isEmpty, let str = await loadTrimmedString(from: item) {
                    fields.isrc = str
                }
            case .commonIdentifierCreationDate, .iTunesMetadataReleaseDate, .id3MetadataRecordingTime, .id3MetadataYear:
                if fields.year == nil {
                    if let str = await loadTrimmedString(from: item),
                       let parsedYear = parseYear(from: str) {
                        fields.year = parsedYear
                    } else if let date = try? await item.load(.dateValue) {
                        let yr = Calendar(identifier: .gregorian).component(.year, from: date)
                        if yr > 0 { fields.year = yr }
                    }
                }
            case .iTunesMetadataTrackNumber, .id3MetadataTrackNumber:
                if fields.trackNumber == nil, let num = await loadTrackOrDiscNumber(from: item) {
                    fields.trackNumber = num
                }
            case .iTunesMetadataDiscNumber, .id3MetadataPartOfASet:
                if fields.discNumber == nil, let num = await loadTrackOrDiscNumber(from: item) {
                    fields.discNumber = num
                }
            case .iTunesMetadataBeatsPerMin, .id3MetadataBeatsPerMinute:
                if fields.bpm == nil, let num = await loadTrackOrDiscNumber(from: item) {
                    fields.bpm = num
                }
            default:
                break
            }
        }
    }

    private nonisolated static func bitDepth(
        from asbd: AudioStreamBasicDescription,
        settings: [String: Any]?
    ) -> Int {
        if let pcmDepth = settings?[AVLinearPCMBitDepthKey] as? Int, pcmDepth > 0 {
            return pcmDepth
        }
        if asbd.mBitsPerChannel > 0 {
            return Int(asbd.mBitsPerChannel)
        }
        if asbd.mFormatID == kAudioFormatAppleLossless {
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

    private nonisolated static func loadTrimmedString(from item: AVMetadataItem) async -> String? {
        if let str = try? await item.load(.stringValue) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let value = try? await item.load(.value) as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private nonisolated static func loadData(from item: AVMetadataItem) async -> Data? {
        if let data = try? await item.load(.dataValue) {
            return data
        }
        if let data = try? await item.load(.value) as? Data {
            return data
        }
        return nil
    }

    private nonisolated static func loadTrackOrDiscNumber(from item: AVMetadataItem) async -> Int? {
        if let str = try? await item.load(.stringValue) {
            let first = str.split(separator: "/").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let value = Int(first), value > 0 {
                return value
            }
        }
        if let num = try? await item.load(.numberValue), num.intValue > 0 {
            return num.intValue
        }
        if let data = try? await item.load(.dataValue), data.count >= 4 {
            let bytes = [UInt8](data)
            let val = (Int(bytes[2]) << 8) | Int(bytes[3])
            return val > 0 ? val : nil
        }
        return nil
    }

    private nonisolated static func parseYear(from text: String) -> Int? {
        let digits = text.prefix(4)
        if digits.count == 4, let year = Int(digits), year > 0 {
            return year
        }
        return nil
    }

    private nonisolated static func loadSidecarLyrics(for audioURL: URL) -> String? {
        let fm = FileManager.default
        let base = audioURL.deletingPathExtension()
        for ext in ["lrc", "LRC"] {
            let lrcURL = base.appendingPathExtension(ext)
            guard fm.fileExists(atPath: lrcURL.path),
                  let data = try? Data(contentsOf: lrcURL) else {
                continue
            }
            let decoded = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(data: data, encoding: .isoLatin1)
            if let trimmed = decoded?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    // MARK: - String & SQL Helpers

    private nonisolated static func cleanArtistName(_ name: String) -> String {
        var cleaned = name
        let delimiters = [";", "/", " feat.", " ft.", " feat ", " ft ", ", ", " & ", "&"]
        for d in delimiters {
            if let first = cleaned.components(separatedBy: d).first, !first.isEmpty {
                if (d == ", " || d == " & " || d == "&") && (cleaned.contains("The Creator") || cleaned.contains("Wind & Fire") || cleaned.contains("Hall & Oates") || cleaned.contains("Crosby, Stills")) {
                    continue
                }
                cleaned = String(first).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned
    }

    private nonisolated static func normalizeArtistName(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ".", with: "")
    }

    nonisolated static func escapeSQLLike(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: - Database Upsert

    private nonisolated static func cleanupOrphanedAlbumsAndArtists(in dbConn: Database) throws {
        try dbConn.execute(sql: """
            DELETE FROM albums
            WHERE NOT EXISTS (
                SELECT 1 FROM tracks WHERE tracks.albumId = albums.id
            )
        """)
        try dbConn.execute(sql: """
            DELETE FROM artists
            WHERE NOT EXISTS (
                SELECT 1 FROM tracks WHERE tracks.artistId = artists.id
            )
            AND NOT EXISTS (
                SELECT 1 FROM albums WHERE albums.artistId = artists.id
            )
        """)
    }

    private nonisolated static func cloudFolderPrefix(for virtualPath: String) -> String {
        if let parsed = CloudMediaURI.parse(virtualPath) {
            let root = CloudMediaURI.virtualRoot(sourceId: parsed.sourceId)
            if let lastSlash = parsed.relativePath.lastIndex(of: "/") {
                let relDir = String(parsed.relativePath[..<lastSlash])
                return relDir.isEmpty ? "\(root)/" : "\(root)/\(relDir)/"
            }
            return "\(root)/"
        }
        if let lastSlash = virtualPath.lastIndex(of: "/") {
            return String(virtualPath[...lastSlash])
        }
        return virtualPath.hasSuffix("/") ? virtualPath : virtualPath + "/"
    }

    private nonisolated static func upsertTrackRecord(
        in dbConn: Database,
        artistRec: ArtistRecord,
        albumRec: AlbumRecord,
        trackRec: TrackRecord,
        overwriteAlbumArtwork: Bool
    ) throws {
        // 1. Upsert Track Artist
        let normTrackArtist = normalizeArtistName(artistRec.name)
        let trackArtistId: Int64
        if let existing = try Int64.fetchOne(
            dbConn,
            sql: "SELECT id FROM artists WHERE name = ? OR REPLACE(REPLACE(LOWER(name), ' ', ''), '.', '') = ? LIMIT 1",
            arguments: [artistRec.name, normTrackArtist]
        ) {
            trackArtistId = existing
        } else {
            var trackArtist = artistRec
            try trackArtist.insert(dbConn)
            if dbConn.lastInsertedRowID > 0 {
                trackArtistId = dbConn.lastInsertedRowID
            } else if let fetched = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = ? LIMIT 1", arguments: [artistRec.name]) {
                trackArtistId = fetched
            } else {
                throw DatabaseError(message: "Failed to resolve track artist ID for \(artistRec.name)")
            }
        }

        // 2. Check for existing Track by cloud identity or filePath before album resolution
        let existingTrack: TrackRecord?
        if let cloudSourceId = trackRec.cloudSourceId,
           let cloudFileId = trackRec.cloudFileId,
           !cloudFileId.isEmpty,
           let byCloudId = try TrackRecord.fetchOne(
               dbConn,
               sql: "SELECT * FROM tracks WHERE cloudSourceId = ? AND cloudFileId = ? LIMIT 1",
               arguments: [cloudSourceId, cloudFileId]
           ) {
            existingTrack = byCloudId
        } else {
            existingTrack = try TrackRecord.fetchOne(
                dbConn,
                sql: "SELECT * FROM tracks WHERE filePath = ?",
                arguments: [trackRec.filePath]
            )
        }

        // 3. Resolve Album Artist
        let resolvedAlbumArtistName = albumRec.albumArtist ?? artistRec.name
        let normAlbumArtist = normalizeArtistName(resolvedAlbumArtistName)
        let albumArtistId: Int64
        if let existing = try Int64.fetchOne(
            dbConn,
            sql: "SELECT id FROM artists WHERE name = ? OR REPLACE(REPLACE(LOWER(name), ' ', ''), '.', '') = ? LIMIT 1",
            arguments: [resolvedAlbumArtistName, normAlbumArtist]
        ) {
            albumArtistId = existing
        } else {
            var albumArtist = ArtistRecord(name: resolvedAlbumArtistName)
            try albumArtist.insert(dbConn)
            if dbConn.lastInsertedRowID > 0 {
                albumArtistId = dbConn.lastInsertedRowID
            } else if let fetched = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = ? LIMIT 1", arguments: [resolvedAlbumArtistName]) {
                albumArtistId = fetched
            } else {
                throw DatabaseError(message: "Failed to resolve album artist ID for \(resolvedAlbumArtistName)")
            }
        }

        // 4. Resolve existing Album by folder-grouping (escaped LIKE) OR exact (title, artistId, year)
        let folderPrefix: String
        if trackRec.cloudSourceId != nil || CloudMediaURI.isCloudURI(trackRec.filePath) {
            folderPrefix = cloudFolderPrefix(for: trackRec.filePath)
        } else {
            let folderPath = URL(fileURLWithPath: trackRec.filePath).deletingLastPathComponent().path
            folderPrefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        }
        let escapedFolderPattern = escapeSQLLike(folderPrefix) + "%"

        let folderAlbum = try AlbumRecord.fetchOne(dbConn, sql: """
            SELECT a.* FROM albums a
            JOIN tracks t ON t.albumId = a.id
            WHERE a.title = ?
            AND t.filePath LIKE ? ESCAPE '\\'
            LIMIT 1
        """, arguments: [albumRec.title, escapedFolderPattern])

        let matchedAlbum: AlbumRecord?
        if let folderAlbum {
            matchedAlbum = folderAlbum
        } else {
            matchedAlbum = try AlbumRecord.fetchOne(dbConn, sql: """
                SELECT * FROM albums
                WHERE title = ? AND artistId IS ? AND year IS ?
                LIMIT 1
            """, arguments: [albumRec.title, albumArtistId, albumRec.year])
        }

        let finalAlbumId: Int64
        if let existingAlbum = matchedAlbum, let existingId = existingAlbum.id {
            finalAlbumId = existingId
            if let newArtwork = albumRec.artworkCachePath,
               existingAlbum.artworkCachePath != newArtwork {
                let missingExistingArt = existingAlbum.artworkCachePath == nil || existingAlbum.artworkCachePath?.isEmpty == true
                if missingExistingArt || (overwriteAlbumArtwork && existingTrack != nil) {
                    try dbConn.execute(
                        sql: "UPDATE albums SET artworkCachePath = ? WHERE id = ?",
                        arguments: [newArtwork, finalAlbumId]
                    )
                }
            }
        } else {
            var album = albumRec
            album.artistId = albumArtistId
            try album.insert(dbConn)
            if dbConn.lastInsertedRowID > 0 {
                finalAlbumId = dbConn.lastInsertedRowID
            } else if let fetched = try Int64.fetchOne(
                dbConn,
                sql: "SELECT id FROM albums WHERE title = ? AND artistId IS ? AND year IS ? LIMIT 1",
                arguments: [album.title, album.artistId, album.year]
            ) {
                finalAlbumId = fetched
            } else {
                throw DatabaseError(message: "Failed to resolve album ID for \(album.title)")
            }
        }

        // 5. Upsert Track (update in-place when existingTrack exists to preserve id, playlist_tracks & play metrics)
        var track = trackRec
        track.albumId = finalAlbumId
        track.artistId = trackArtistId
        track.cloudSourceId = trackRec.cloudSourceId
        track.cloudFileId = trackRec.cloudFileId
        track.cloudHash = trackRec.cloudHash
        track.cloudModifiedAt = trackRec.cloudModifiedAt

        if let existingTrack, let existingId = existingTrack.id {
            track.id = existingId
            track.playCount = existingTrack.playCount
            track.lastPlayedAt = existingTrack.lastPlayedAt
            track.isFavorite = existingTrack.isFavorite
            try track.update(dbConn)
        } else {
            try track.insert(dbConn)
        }
    }

    func clearDatabase(options: ClearDatabaseOptions) async {
        if options.clearLibraryIndex {
            cancelScan()
            scannedCount = 0
            totalCount = 0
            progress = 0
        }

        if options.clearCloudSources {
            CloudAudioCacheManager.shared.cancelAllPrefetches()
            try? CloudAudioCacheManager.shared.clearCache()
        }

        let db = self.db
        await Task.detached(priority: .utility) {
            do {
                try db.clearDatabase(options: options)
            } catch {
                NSLog("[LibraryScanner] clearDatabase failed: %@", String(describing: error))
            }
        }.value

        if let cacheDir = self.cacheDir,
           options.clearAlbumArtworkCache || options.clearArtistPhotoCache {
            let clearAlbumArt = options.clearAlbumArtworkCache
            let clearArtistArt = options.clearArtistPhotoCache
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard let urls = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else {
                    return
                }
                for url in urls {
                    let isArtistPhoto = url.lastPathComponent.hasPrefix("artist_")
                    if (isArtistPhoto && clearArtistArt) || (!isArtistPhoto && clearAlbumArt) {
                        try? fm.removeItem(at: url)
                    }
                }
            }.value
        }

        let defaults = UserDefaults.standard
        if options.resetAudioAndSpatialPrefs {
            let keys = [
                SpatialAudioMode.userDefaultsKey,
                SpatialGainTrim.userDefaultsKey,
                SpatialAudioMode.hdmiDiscreteSurroundKey,
                SpatialAudioMode.useAppleAtmosDecoderKey,
                "spatialLastEnabledMode",
                "isBitPerfect",
                "hogModeEnabled",
                "isGaplessEnabled",
                "replayGainMode",
                "repeatMode"
            ]
            for key in keys {
                defaults.removeObject(forKey: key)
            }
        }
        if options.resetEQAndOutputLockPrefs {
            let keys = [
                "dspEqEnabled",
                "dspCrossfeedEnabled",
                "dspEqGains",
                "dspEqPreampDB",
                "dspEqPresetName",
                OutputEQProfileStore.enabledDefaultsKey,
                OutputEQProfileStore.profilesDefaultsKey
            ]
            for key in keys {
                defaults.removeObject(forKey: key)
            }
        }
        if options.clearLibraryIndex && options.clearOnlineAlbumMetadata {
            defaults.removeObject(forKey: Self.spatialMetadataBackfillKey)
        }
    }

    func clearLibraryAndCache() async {
        cancelScan()

        // Clear DB
        try? await Task.detached(priority: .utility) { [db = self.db] in
            try? db.clearLibrary()
        }.value

        // Clear stream cache
        CloudAudioCacheManager.shared.cancelAllPrefetches()
        try? CloudAudioCacheManager.shared.clearCache()

        // Clear artwork cache
        if let cacheDir = self.cacheDir {
            let fm = FileManager.default
            if let urls = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
                for url in urls {
                    try? fm.removeItem(at: url)
                }
            }
        }

        scannedCount = 0
        totalCount = 0
        progress = 0
    }
}
