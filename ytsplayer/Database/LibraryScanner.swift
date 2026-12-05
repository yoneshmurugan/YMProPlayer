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

public let supportedAudioExtensions: Set<String> = ["flac", "mp3", "wav", "m4a", "aac", "alac"]

@MainActor
final class LibraryScanner: ObservableObject {
    @Published var isScanning: Bool = false
    @Published var progress: Double = 0.0          // 0.0 – 1.0
    @Published var scannedCount: Int = 0
    @Published var totalCount: Int = 0
    @Published var lastError: String?

    private let db: DatabasePool
    private let cacheDir: URL?
    private var scanTask: Task<Void, Never>?
    private var activeScanID: UUID?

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
        activeScanID = nil
        isScanning = false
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

        let files = await discoverAudioFiles(in: folders)
        totalCount = files.count

        guard !Task.isCancelled else { return }

        if totalCount > 0 {
            await processAudioFiles(files, overwriteAlbumArtwork: false)
        }

        guard !Task.isCancelled else { return }
        _ = await pruneMissingFilesInternal(in: folders)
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

    // MARK: - Incremental Scan & Stability

    private func scanFilesInternal(_ urls: [URL], folders: [URL]) async -> [URL] {
        let resolvedURLs = await Self.resolveChangedAudioURLs(from: urls)
        guard !resolvedURLs.isEmpty, !Task.isCancelled else { return [] }

        let (stableURLs, unstableURLs) = await Self.partitionStableFiles(resolvedURLs)
        totalCount = stableURLs.count
        guard !stableURLs.isEmpty, !Task.isCancelled else {
            return unstableURLs
        }

        await processAudioFiles(stableURLs, overwriteAlbumArtwork: true)
        return unstableURLs
    }

    private func processAudioFiles(_ files: [URL], overwriteAlbumArtwork: Bool) async {
        let batchSize = 50
        let cacheDir = self.cacheDir

        for chunkStart in stride(from: 0, to: files.count, by: batchSize) {
            if Task.isCancelled { break }
            let chunk = Array(files[chunkStart..<min(chunkStart + batchSize, files.count)])

            let records = await Task.detached(priority: .utility) { () -> [(ArtistRecord, AlbumRecord, TrackRecord)] in
                var extracted: [(ArtistRecord, AlbumRecord, TrackRecord)] = []
                extracted.reserveCapacity(chunk.count)
                for url in chunk {
                    if Task.isCancelled { break }
                    if let record = await Self.extractRecord(for: url, cacheDir: cacheDir) {
                        extracted.append(record)
                    }
                }
                return extracted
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

    private func discoverAudioFiles(in folders: [URL]) async -> [URL] {
        await Task.detached(priority: .utility) {
            var results: [URL] = []
            var seenPaths = Set<String>()
            let fm = FileManager.default

            for folder in folders {
                if let enumerator = fm.enumerator(
                    at: folder,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    while let next = enumerator.nextObject() as? URL {
                        let ext = next.pathExtension.lowercased()
                        guard !next.lastPathComponent.hasPrefix("."),
                              supportedAudioExtensions.contains(ext) else {
                            continue
                        }
                        let standardized = next.standardizedFileURL
                        if seenPaths.insert(standardized.path).inserted {
                            results.append(standardized)
                        }
                    }
                }
            }

            results.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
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

        let needsAudioProps = !fields.succeeded || fields.sampleRate == 0 || fields.duration <= 0 || fields.channels == 0 || fields.bitDepth == 0
        let needsTags = !fields.succeeded || (ext != "flac" && (fields.title.isEmpty || fields.rawArtist.isEmpty || fields.album.isEmpty || fields.artworkData == nil || fields.lyrics == nil))

        if needsAudioProps || needsTags {
            await populateAVFoundationFallbacks(for: url, into: &fields, loadMetadata: needsTags || !fields.succeeded)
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
        var bitrate: Int? = nil
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            fileSize = size
            if fields.duration > 0 {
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
            bpm: fields.bpm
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
