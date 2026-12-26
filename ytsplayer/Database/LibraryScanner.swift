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

    private nonisolated static let externalSecurityBookmarksKey = "externalSecurityBookmarks"
    private nonisolated static let spatialMetadataBackfillKey = "didBackfillSpatialAudioMetadata_v1"
    private nonisolated static let spatialBackfillExtensions: [String] = [
        "m4a", "mp4", "ac3", "eac3", "ec3", "flac", "wav", "alac"
    ]
    private nonisolated static let maxConcurrentExtractions = 5

    init(db: DatabasePool) {
        self.db = db
        self.cacheDir = ImageDownsampler.artworkCacheDirectory()
    }

    // MARK: - Public API

    func startScan(folders: [URL]) {
        scanTask?.cancel()
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        scanTask = Task { [weak self] in
            await self?.runScan(folders: folders, scanID: scanID)
        }
    }

    func startIncrementalScan(
        urls: [URL],
        folders: [URL],
        onUnstable: (([URL]) -> Void)? = nil
    ) {
        scanTask?.cancel()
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
        activeScanID = nil
        isScanning = false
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
        let updatedCount = await Task.detached(priority: .utility) { () -> Int in
            let candidates: [(id: Int64, filePath: String)]
            do {
                candidates = try await db.read { dbConn in
                    let likeClauses = Self.spatialBackfillExtensions
                        .map { "LOWER(filePath) LIKE '%.\($0)'" }
                        .joined(separator: " OR ")
                    let rows = try Row.fetchAll(
                        dbConn,
                        sql: """
                            SELECT id, filePath
                            FROM tracks
                            WHERE codecName IS NULL
                              AND (\(likeClauses))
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
                guard fm.fileExists(atPath: candidate.filePath) else { continue }

                let probe = await MultichannelMediaProber.probe(URL(fileURLWithPath: candidate.filePath))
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

    func scan(folders: [URL]) async {
        let scanID = UUID()
        activeScanID = scanID
        isScanning = true
        await runScan(folders: folders, scanID: scanID)
    }

    private func runScan(folders: [URL], scanID: UUID) async {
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

        let entries = await discoverAudioFiles(in: folders)
        totalCount = entries.count

        guard !Task.isCancelled else { return }

        let (pendingFiles, skippedCount) = await filterUnchangedFiles(entries)
        scannedCount = skippedCount
        progress = totalCount > 0 ? Double(scannedCount) / Double(totalCount) : 1.0

        guard !Task.isCancelled else { return }

        if !pendingFiles.isEmpty {
            await processAudioFiles(pendingFiles, overwriteAlbumArtwork: false)
        }

        guard !Task.isCancelled else { return }
        _ = await pruneMissingFilesInternal(in: folders)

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

        let tracks = await Task.detached(priority: .userInitiated) { () -> [TrackViewModel] in
            let audioURLs = Self.expandAudioURLsInternal(from: urls, manageSecurityScope: false)
            guard !audioURLs.isEmpty else { return [] }

            var result: [TrackViewModel] = []
            result.reserveCapacity(audioURLs.count)

            for url in audioURLs {
                if Task.isCancelled { break }
                guard let (artistRec, albumRec, trackRec) = await Self.extractRecord(for: url, cacheDir: cacheDir) else {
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

        let importedCount = try await Task.detached(priority: .utility) { () -> Int in
            let audioURLs = Self.expandAudioURLsInternal(from: urls, manageSecurityScope: false)
            guard !audioURLs.isEmpty else { return 0 }

            let records = await Self.extractRecordsConcurrently(from: audioURLs, cacheDir: cacheDir)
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

        await processAudioFiles(stableURLs, overwriteAlbumArtwork: true)
        return unstableURLs
    }

    private nonisolated static func extractRecordsConcurrently(
        from urls: [URL],
        cacheDir: URL?,
        maxConcurrency: Int = maxConcurrentExtractions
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
                    return (idx, await Self.extractRecord(for: url, cacheDir: cacheDir))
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
                        return (next, await Self.extractRecord(for: url, cacheDir: cacheDir))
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

    private func processAudioFiles(_ files: [URL], overwriteAlbumArtwork: Bool) async {
        let batchSize = 50
        let cacheDir = self.cacheDir

        for chunkStart in stride(from: 0, to: files.count, by: batchSize) {
            if Task.isCancelled { break }
            let chunk = Array(files[chunkStart..<min(chunkStart + batchSize, files.count)])

            let records = await Task.detached(priority: .utility) { () -> [(ArtistRecord, AlbumRecord, TrackRecord)] in
                await Self.extractRecordsConcurrently(from: chunk, cacheDir: cacheDir)
            }.value

            if Task.isCancelled { break }

            let chunkError: String? = await Task.detached(priority: .utility) { [db = self.db] () -> String? in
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

            if let chunkError {
                lastError = chunkError
            }

            scannedCount += chunk.count
            if totalCount > 0 {
                progress = Double(scannedCount) / Double(totalCount)
            }
        }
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
                            sql: "SELECT id, filePath FROM tracks WHERE filePath LIKE ? ESCAPE '\\'",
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
                        try dbConn.execute(sql: """
                            DELETE FROM albums
                            WHERE id NOT IN (SELECT DISTINCT albumId FROM tracks WHERE albumId IS NOT NULL)
                        """)
                        try dbConn.execute(sql: """
                            DELETE FROM artists
                            WHERE id NOT IN (SELECT DISTINCT artistId FROM tracks WHERE artistId IS NOT NULL)
                              AND id NOT IN (SELECT DISTINCT artistId FROM albums WHERE artistId IS NOT NULL)
                        """)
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
        let candidateEntries = await Task.detached(priority: .utility) {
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

        var filtered: [(url: URL, fileSize: Int64?)] = []
        filtered.reserveCapacity(candidateEntries.count)
        for entry in candidateEntries {
            if Task.isCancelled { break }
            if entry.url.pathExtension.lowercased() == "mp4" {
                let probe = await MultichannelMediaProber.probe(entry.url)
                if probe.hasVideoTrack || probe.channelCount <= 0 {
                    continue
                }
            }
            filtered.append(entry)
        }
        return filtered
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

    private struct TagLibExtractedFields {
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
        var fields = TagLibExtractedFields()
        var meta = ExtractedTrackMetadata()
        let success = ExtractFLACMetadata(url.path, &meta)
        defer { ExtractedMetadata_FreeArtwork(&meta) }

        fields.succeeded = success
        guard success else { return fields }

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
        cacheDir: URL?
    ) async -> (ArtistRecord, AlbumRecord, TrackRecord)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        var fields = extractTagLibFields(for: url)
        let ext = url.pathExtension.lowercased()
        let isDolbyOrMP4Container = ["m4a", "mp4", "ac3", "eac3", "ec3"].contains(ext)

        let needsAudioProps = !fields.succeeded || fields.sampleRate == 0 || fields.duration <= 0 || fields.channels == 0 || fields.bitDepth == 0
        let needsTags = !fields.succeeded || (ext != "flac" && (fields.title.isEmpty || fields.rawArtist.isEmpty || fields.album.isEmpty || fields.artworkData == nil || fields.lyrics == nil))

        if needsAudioProps || needsTags {
            await populateAVFoundationFallbacks(for: url, into: &fields, loadMetadata: needsTags || !fields.succeeded)
        }

        // Probe Dolby / MP4 / multichannel streams for codec, layout, and Atmos JOC metadata.
        var codecName: String? = nil
        var channelLayout: String? = nil
        var isAtmosJOC = false
        var probedBitrate: Int? = nil

        if isDolbyOrMP4Container || fields.channels > 2 {
            let probe = await MultichannelMediaProber.probe(url)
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

        // Skip video-only containers without an audio stream.
        if ext == "mp4" && fields.channels <= 0 {
            return nil
        }

        // Sidecar .lrc lyrics fallback when embedded lyrics are missing
        if fields.lyrics == nil {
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

    private nonisolated static func populateAVFoundationFallbacks(
        for url: URL,
        into fields: inout TagLibExtractedFields,
        loadMetadata: Bool
    ) async {
        // 1. AVAudioFile for fast, accurate PCM/ALAC/FLAC/WAV stream properties
        if let audioFile = try? AVAudioFile(forReading: url) {
            let format = audioFile.fileFormat
            if fields.sampleRate == 0 && format.sampleRate > 0 {
                fields.sampleRate = Int(format.sampleRate)
            }
            if fields.channels == 0 && format.channelCount > 0 {
                fields.channels = Int(format.channelCount)
            }
            if fields.duration <= 0 && format.sampleRate > 0 && audioFile.length > 0 {
                fields.duration = Double(audioFile.length) / format.sampleRate
            }
            if fields.bitDepth == 0 {
                fields.bitDepth = bitDepth(from: format.streamDescription.pointee, settings: format.settings)
            }
        }

        // 2. AVURLAsset for container duration, format descriptions, tags, artwork, and lyrics
        let asset = AVURLAsset(url: url)

        if fields.duration <= 0, let cmDuration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(cmDuration)
            if seconds.isFinite && seconds > 0 {
                fields.duration = seconds
            }
        }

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

        guard loadMetadata else { return }

        if fields.lyrics == nil, let assetLyrics = try? await asset.load(.lyrics) {
            let trimmed = assetLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                fields.lyrics = trimmed
            }
        }

        let commonItems = (try? await asset.load(.commonMetadata)) ?? []
        let allItems = (try? await asset.load(.metadata)) ?? []

        for item in commonItems + allItems {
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

        // 2. Check for existing Track by filePath before album resolution
        let existingTrack = try TrackRecord.fetchOne(
            dbConn,
            sql: "SELECT * FROM tracks WHERE filePath = ?",
            arguments: [trackRec.filePath]
        )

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
        let folderPath = URL(fileURLWithPath: trackRec.filePath).deletingLastPathComponent().path
        let folderPrefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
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
