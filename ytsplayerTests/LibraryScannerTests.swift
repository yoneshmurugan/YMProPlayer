// LibraryScannerTests.swift
// ytsplayerTests

import XCTest
import AVFoundation
import GRDB
@testable import YM_Pro

final class LibraryScannerTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("YMProTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA synchronous = NORMAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let dbURL = base.appendingPathComponent("test_library.db")
        db = try DatabasePool(path: dbURL.path, configuration: config)
        try Self.createAppSchema(in: db)
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Tests

    @MainActor
    func testComplexNestedFoldersWithUnderscoreAndOverFiftyTracks() async throws {
        let libraryRoot = tempDir.appendingPathComponent("Hindi", isDirectory: true)
        let singlesDir = libraryRoot.appendingPathComponent("1Singles", isDirectory: true)
        let underscoreDir = libraryRoot.appendingPathComponent("Enna Sona (From _OK Jaanu_)", isDirectory: true)
        let underscoreSiblingDir = libraryRoot.appendingPathComponent("Enna Sona (From XOK JaanuX)", isDirectory: true)
        let albumDisc1Dir = libraryRoot.appendingPathComponent("Brahmastra/Disc 1", isDirectory: true)
        let albumDisc2Dir = libraryRoot.appendingPathComponent("Brahmastra/Disc 2", isDirectory: true)

        for dir in [singlesDir, underscoreDir, underscoreSiblingDir, albumDisc1Dir, albumDisc2Dir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Create 56 tracks (> 50-track batch size) with overlapping album/artist/year metadata
        // across subfolders to verify the batch DB foreign-key/lastInsertedRowID fix.
        for i in 1...30 {
            let fileURL = singlesDir.appendingPathComponent("Single_\(String(format: "%02d", i)).wav")
            try Self.writeWAVWithID3Tag(
                at: fileURL,
                sampleRate: 44100,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Single \(i)",
                artist: "Shared Artist",
                album: "Singles Collection",
                year: 2023
            )
        }

        let ennaURL = underscoreDir.appendingPathComponent("Enna Sona.wav")
        try Self.writeWAVWithID3Tag(
            at: ennaURL,
            sampleRate: 48000,
            bitsPerSample: 24,
            durationSeconds: 0.1,
            title: "Enna Sona",
            artist: "A. R. Rahman",
            album: "OK Jaanu",
            year: 2017
        )

        let siblingURL = underscoreSiblingDir.appendingPathComponent("Not Underscore.wav")
        try Self.writeWAVWithID3Tag(
            at: siblingURL,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Sibling Track",
            artist: "Other Artist",
            album: "Other Album",
            year: 2018
        )

        for i in 1...12 {
            let disc1URL = albumDisc1Dir.appendingPathComponent("Track_\(i).wav")
            try Self.writeWAVWithID3Tag(
                at: disc1URL,
                sampleRate: 96000,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Brahmastra D1 \(i)",
                artist: "Pritam",
                album: "Brahmastra",
                year: 2022
            )
            let disc2URL = albumDisc2Dir.appendingPathComponent("Track_\(i).wav")
            try Self.writeWAVWithID3Tag(
                at: disc2URL,
                sampleRate: 96000,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Brahmastra D2 \(i)",
                artist: "Pritam",
                album: "Brahmastra",
                year: 2022
            )
        }

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [libraryRoot])

        XCTAssertNil(scanner.lastError)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(try db.countAllTracks(), 56, "All 56 tracks across complex folders must persist without batch rollback")

        // Verify SQLite LIKE wildcard escaping for folders containing '_'
        XCTAssertEqual(try db.countAllTracks(filterPath: underscoreDir.path), 1)
        let firstUnderscoreTrack = try db.fetchFirstTrackInFolder(path: underscoreDir.path)
        XCTAssertEqual(firstUnderscoreTrack?.filePath, ennaURL.path)

        let ennaRecord = try db.fetchTrack(byPath: ennaURL.path)
        XCTAssertEqual(ennaRecord?.title, "Enna Sona")
        XCTAssertEqual(ennaRecord?.artistName, "A. R. Rahman")
        XCTAssertEqual(ennaRecord?.albumTitle, "OK Jaanu")
        XCTAssertEqual(ennaRecord?.sampleRate, 48000)
        XCTAssertEqual(ennaRecord?.bitDepth, 24)
        XCTAssertGreaterThan(ennaRecord?.duration ?? 0, 0)

        let albums = try db.fetchAlbumViewModels()
        XCTAssertTrue(albums.contains(where: { $0.title == "Brahmastra" && $0.trackCount == 24 }))
        XCTAssertTrue(albums.contains(where: { $0.title == "Singles Collection" && $0.trackCount == 30 }))
    }

    @MainActor
    func testAVFoundationFallbackAndNullYearAlbumGroupingWithoutDrop() async throws {
        let albumDir = tempDir.appendingPathComponent("Untagged Album", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)

        // Plain PCM WAV with NO ID3/TagLib metadata tags — exercises AVAudioFile/AVURLAsset + folder fallback
        let track1 = albumDir.appendingPathComponent("01 First Song.wav")
        let track2 = albumDir.appendingPathComponent("02 Second Song.wav")
        try Self.writePlainPCMWAV(at: track1, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.15)
        try Self.writePlainPCMWAV(at: track2, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.15)

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [tempDir])

        XCTAssertEqual(try db.countAllTracks(), 2)
        let t1 = try db.fetchTrack(byPath: track1.path)
        let t2 = try db.fetchTrack(byPath: track2.path)
        XCTAssertEqual(t1?.title, "01 First Song")
        XCTAssertEqual(t1?.albumTitle, "Untagged Album")
        XCTAssertEqual(t1?.sampleRate, 48000)
        XCTAssertEqual(t1?.bitDepth, 24)
        XCTAssertEqual(t2?.albumTitle, "Untagged Album")

        let albumCount = try await db.read { dbConn in
            try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Untagged Album'")
        }
        XCTAssertEqual(albumCount, 1, "Tracks with nil year in same folder/album must share one album row cleanly")
    }

    @MainActor
    func testSidecarLrcLyricsAndPreservationAcrossIncrementalRescan() async throws {
        let folder = tempDir.appendingPathComponent("Watched", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let audioURL = folder.appendingPathComponent("Midnight.wav")
        let lrcURL = folder.appendingPathComponent("Midnight.lrc")
        try Self.writeWAVWithID3Tag(
            at: audioURL,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Midnight",
            artist: "Artist One",
            album: "Night Album",
            year: 2024
        )
        try "[00:01.00]Initial sidecar lyric".write(to: lrcURL, atomically: true, encoding: .utf8)

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])

        let initialTrack = try XCTUnwrap(try db.fetchTrack(byPath: audioURL.path))
        XCTAssertEqual(initialTrack.lyrics, "[00:01.00]Initial sidecar lyric")

        // Attach playlist membership, play count, and favorite state
        let playlistId = try db.createPlaylist(name: "Test Playlist")
        try db.addTracksToPlaylist(playlistId: playlistId, trackIds: [initialTrack.id])
        try db.incrementPlayCount(forTrackId: initialTrack.id)
        let favResult = try db.toggleFavorite(forTrackId: initialTrack.id)
        XCTAssertTrue(favResult)

        // Update .lrc sidecar and trigger incremental scan on the .lrc URL
        try "[00:02.50]Updated sidecar lyric".write(to: lrcURL, atomically: true, encoding: .utf8)
        await scanner.scanFiles([lrcURL], folders: [folder])

        let updatedTrack = try XCTUnwrap(try db.fetchTrack(byPath: audioURL.path))
        XCTAssertEqual(updatedTrack.id, initialTrack.id, "Incremental update must update in-place without changing track ID")
        XCTAssertEqual(updatedTrack.lyrics, "[00:02.50]Updated sidecar lyric")
        XCTAssertEqual(updatedTrack.playCount, 1, "playCount must be preserved across incremental updates")
        XCTAssertTrue(updatedTrack.isFavorite, "isFavorite must be preserved across incremental updates")

        let playlistTracks = try db.fetchTracksForPlaylist(playlistId: playlistId)
        XCTAssertEqual(playlistTracks.map(\.id), [initialTrack.id], "playlist_tracks must not be deleted by ON CONFLICT REPLACE")
    }

    @MainActor
    func testIncrementalAdditionAndPruneMissingFiles() async throws {
        let folder = tempDir.appendingPathComponent("SyncFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let oneURL = folder.appendingPathComponent("One.wav")
        let twoURL = folder.appendingPathComponent("Two.wav")
        let threeURL = folder.appendingPathComponent("Three.wav")

        try Self.writeWAVWithID3Tag(
            at: oneURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "One", artist: "Artist A", album: "Album A", year: 2020
        )
        try Self.writeWAVWithID3Tag(
            at: twoURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Two", artist: "Artist B", album: "Album B", year: 2021
        )

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])
        XCTAssertEqual(try db.countAllTracks(), 2)

        // Add Three.wav incrementally
        try Self.writeWAVWithID3Tag(
            at: threeURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Three", artist: "Artist C", album: "Album C", year: 2022
        )
        await scanner.scanFiles([threeURL], folders: [folder])
        XCTAssertEqual(try db.countAllTracks(), 3)

        // Delete Two.wav and prune
        try FileManager.default.removeItem(at: twoURL)
        let deleted = await scanner.pruneMissingFiles(in: [folder])
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(try db.countAllTracks(), 2)
        XCTAssertNil(try db.fetchTrack(byPath: twoURL.path))
        XCTAssertNotNil(try db.fetchTrack(byPath: oneURL.path))
        XCTAssertNotNil(try db.fetchTrack(byPath: threeURL.path))

        // Orphaned Artist B / Album B should also be cleaned up
        let remainingAlbums = try db.fetchAlbumViewModels()
        XCTAssertFalse(remainingAlbums.contains(where: { $0.title == "Album B" }))
    }

    func testFileStabilityCheckRejectsZeroByteFileAndAcceptsValidFile() async throws {
        let zeroURL = tempDir.appendingPathComponent("empty.wav")
        FileManager.default.createFile(atPath: zeroURL.path, contents: Data())
        let zeroStable = await LibraryScanner.waitForFileStability(
            zeroURL,
            maxAttempts: 2,
            pollIntervalNanoseconds: 10_000_000
        )
        XCTAssertFalse(zeroStable)

        let validURL = tempDir.appendingPathComponent("ready.wav")
        try Self.writePlainPCMWAV(at: validURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.05)
        let validStable = await LibraryScanner.waitForFileStability(
            validURL,
            maxAttempts: 3,
            pollIntervalNanoseconds: 10_000_000
        )
        XCTAssertTrue(validStable)
    }

    func testID3v2USLTAndBitsPerSampleExtractionViaMetadataBridge() throws {
        let wavURL = tempDir.appendingPathComponent("uslt_24bit.wav")
        try Self.writeWAVWithID3Tag(
            at: wavURL,
            sampleRate: 96000,
            bitsPerSample: 24,
            durationSeconds: 0.1,
            title: "HiRes Song",
            artist: "Test Artist",
            album: "HiRes Album",
            year: 2025,
            lyrics: "Line 1\nLine 2"
        )

        var meta = ExtractedTrackMetadata()
        let ok = ExtractFLACMetadata(wavURL.path, &meta)
        defer { ExtractedMetadata_FreeArtwork(&meta) }

        XCTAssertTrue(ok)
        XCTAssertEqual(meta.sampleRate, 96000)
        XCTAssertEqual(meta.bitDepth, 24)
        let extractedLyrics = meta.lyricsData.map { String(cString: $0) }
        XCTAssertEqual(extractedLyrics, "Line 1\nLine 2")
    }

    // MARK: - Test Schema & Fixture Helpers

    private static func createAppSchema(in pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_schema") { db in
            try db.create(table: "artists") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique(onConflict: .ignore)
            }
            try db.create(table: "albums") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("title", .text).notNull()
                t.column("artistId", .integer).references("artists", onDelete: .cascade)
                t.column("albumArtist", .text)
                t.column("year", .integer)
                t.column("artworkCachePath", .text)
                t.uniqueKey(["title", "artistId", "year"], onConflict: .ignore)
            }
            try db.create(table: "tracks") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("filePath", .text).notNull().unique(onConflict: .replace)
                t.column("title", .text).notNull()
                t.column("albumId", .integer).references("albums", onDelete: .cascade)
                t.column("artistId", .integer).references("artists", onDelete: .cascade)
                t.column("trackNumber", .integer)
                t.column("discNumber", .integer)
                t.column("duration", .double).notNull()
                t.column("sampleRate", .integer).notNull()
                t.column("bitDepth", .integer).notNull()
                t.column("channels", .integer).notNull()
            }
        }
        migrator.registerMigration("v1_fts_setup") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE tracks_fts USING fts5(
                    title,
                    content='tracks',
                    content_rowid='id',
                    tokenize='unicode61'
                );
                CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_au AFTER UPDATE ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                END;
            """)
        }
        migrator.registerMigration("v2") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "lyrics", .text)
            }
        }
        migrator.registerMigration("v3") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "fileSize", .integer)
                t.add(column: "bitrate", .integer)
            }
        }
        migrator.registerMigration("v4_play_metrics") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "playCount", .integer).notNull().defaults(to: 0)
                t.add(column: "lastPlayedAt", .double)
            }
        }
        migrator.registerMigration("v5_playlists") { db in
            try db.create(table: "playlists") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull().defaults(to: Date())
            }
            try db.create(table: "playlist_tracks") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("playlistId", .integer).notNull().references("playlists", onDelete: .cascade)
                t.column("trackId", .integer).notNull().references("tracks", onDelete: .cascade)
                t.column("orderIndex", .integer).notNull()
                t.column("addedAt", .datetime).notNull().defaults(to: Date())
            }
        }
        migrator.registerMigration("v6_favorites") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "isFavorite", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v7_indexes") { db in
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_albumId ON tracks(albumId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_artistId ON tracks(artistId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_albums_artistId ON albums(artistId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_isFavorite ON tracks(isFavorite)")
        }
        migrator.registerMigration("v8_extra_metadata") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "genre", .text)
                t.add(column: "composer", .text)
                t.add(column: "comment", .text)
                t.add(column: "publisher", .text)
                t.add(column: "isrc", .text)
                t.add(column: "bpm", .integer)
            }
        }
        try migrator.migrate(pool)
    }

    private static func writePlainPCMWAV(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double
    ) throws {
        let data = buildPCMWAVData(
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            channels: channels,
            durationSeconds: durationSeconds,
            id3Chunk: nil
        )
        try data.write(to: url)
    }

    private static func writeWAVWithID3Tag(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double,
        title: String,
        artist: String,
        album: String,
        year: Int,
        lyrics: String? = nil
    ) throws {
        let id3 = buildID3v23Tag(
            title: title,
            artist: artist,
            album: album,
            year: String(year),
            lyrics: lyrics
        )
        let data = buildPCMWAVData(
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            channels: channels,
            durationSeconds: durationSeconds,
            id3Chunk: id3
        )
        try data.write(to: url)
    }

    private static func buildPCMWAVData(
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16,
        durationSeconds: Double,
        id3Chunk: Data?
    ) -> Data {
        let bytesPerSample = UInt32(bitsPerSample / 8)
        let frameCount = max(1, UInt32(Double(sampleRate) * durationSeconds))
        let pcmByteCount = frameCount * UInt32(channels) * bytesPerSample
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        var chunks = Data()
        // fmt  chunk
        chunks.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &chunks)
        appendLE(UInt16(1), to: &chunks) // PCM
        appendLE(channels, to: &chunks)
        appendLE(sampleRate, to: &chunks)
        appendLE(byteRate, to: &chunks)
        appendLE(blockAlign, to: &chunks)
        appendLE(bitsPerSample, to: &chunks)

        // data chunk
        chunks.append(contentsOf: "data".utf8)
        appendLE(pcmByteCount, to: &chunks)
        chunks.append(Data(count: Int(pcmByteCount)))
        if pcmByteCount % 2 == 1 {
            chunks.append(0)
        }

        if let id3Chunk {
            chunks.append(contentsOf: "id3 ".utf8)
            appendLE(UInt32(id3Chunk.count), to: &chunks)
            chunks.append(id3Chunk)
            if id3Chunk.count % 2 == 1 {
                chunks.append(0)
            }
        }

        var riff = Data()
        riff.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(4 + chunks.count), to: &riff)
        riff.append(contentsOf: "WAVE".utf8)
        riff.append(chunks)
        return riff
    }

    private static func buildID3v23Tag(
        title: String,
        artist: String,
        album: String,
        year: String,
        lyrics: String?
    ) -> Data {
        var frames = Data()
        func appendTextFrame(_ id: String, value: String) {
            var payload = Data([0x03]) // UTF-8
            payload.append(contentsOf: value.utf8)
            frames.append(contentsOf: id.utf8)
            appendBE(UInt32(payload.count), to: &frames)
            appendBE(UInt16(0), to: &frames)
            frames.append(payload)
        }
        appendTextFrame("TIT2", value: title)
        appendTextFrame("TPE1", value: artist)
        appendTextFrame("TALB", value: album)
        appendTextFrame("TYER", value: year)

        if let lyrics {
            var payload = Data([0x03]) // UTF-8
            payload.append(contentsOf: "eng".utf8)
            payload.append(0x00) // empty descriptor
            payload.append(contentsOf: lyrics.utf8)
            frames.append(contentsOf: "USLT".utf8)
            appendBE(UInt32(payload.count), to: &frames)
            appendBE(UInt16(0), to: &frames)
            frames.append(payload)
        }

        var tag = Data()
        tag.append(contentsOf: "ID3".utf8)
        tag.append(contentsOf: [0x03, 0x00, 0x00]) // v2.3.0, no flags
        tag.append(contentsOf: syncsafeBytes(UInt32(frames.count)))
        tag.append(frames)
        return tag
    }

    private static func syncsafeBytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 21) & 0x7F),
            UInt8((value >> 14) & 0x7F),
            UInt8((value >> 7) & 0x7F),
            UInt8(value & 0x7F)
        ]
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
