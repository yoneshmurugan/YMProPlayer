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

    @MainActor
    func testUpdateTrackMetadataCleansOrphansAndKeepsAlbumsPopulated() async throws {
        let folderA = tempDir.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = tempDir.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        let soloURL = folderA.appendingPathComponent("Solo.wav")
        let duo1URL = folderB.appendingPathComponent("Duo1.wav")
        let duo2URL = folderB.appendingPathComponent("Duo2.wav")

        try Self.writeWAVWithID3Tag(
            at: soloURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.2,
            title: "Solo Original", artist: "Old Solo Artist", album: "Old Solo Album", year: 2019
        )
        try Self.writeWAVWithID3Tag(
            at: duo1URL, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.25,
            title: "Duo One", artist: "Old Duo Artist", album: "Old Duo Album", year: 2020
        )
        try Self.writeWAVWithID3Tag(
            at: duo2URL, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.3,
            title: "Duo Two", artist: "Old Duo Artist", album: "Old Duo Album", year: 2020
        )

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folderA, folderB])
        XCTAssertEqual(try db.countAllTracks(), 3)

        // Verify fetchTracksTotals unfiltered and filtered
        let allTotals = try db.fetchTracksTotals()
        XCTAssertEqual(allTotals.count, 3)
        XCTAssertGreaterThan(allTotals.duration, 0.5)
        XCTAssertGreaterThan(allTotals.size, 0)

        let folderATotals = try db.fetchTracksTotals(filterPath: folderA.path)
        XCTAssertEqual(folderATotals.count, 1)
        XCTAssertLessThan(folderATotals.size, allTotals.size)

        // 1. Edit the solo-album track to a new artist & album -> old album & artist must be pruned,
        // and the updated album must remain populated and fetchable via fetchTracks(forAlbumId:).
        let soloTrack = try XCTUnwrap(try db.fetchTrack(byPath: soloURL.path))
        try db.updateTrackMetadata(
            trackId: soloTrack.id,
            title: "Solo Renamed",
            artist: "New Solo Artist",
            album: "New Solo Album",
            albumArtist: "",
            year: 2025,
            trackNumber: 3,
            genre: "Ambient",
            composer: "Composer X",
            comment: "Updated note",
            publisher: "Label Y",
            isrc: "USRC12345678",
            bpm: 120,
            artworkCachePath: nil
        )

        let albumsAfterSoloEdit = try db.fetchAlbumViewModels()
        XCTAssertFalse(albumsAfterSoloEdit.contains(where: { $0.title == "Old Solo Album" }))
        let newSoloAlbum = try XCTUnwrap(albumsAfterSoloEdit.first(where: { $0.title == "New Solo Album" }))
        XCTAssertEqual(newSoloAlbum.trackCount, 1)
        XCTAssertEqual(newSoloAlbum.artistName, "New Solo Artist")
        XCTAssertEqual(newSoloAlbum.year, 2025)

        let newSoloAlbumTracks = try db.fetchTracks(forAlbumId: newSoloAlbum.id)
        XCTAssertEqual(newSoloAlbumTracks.count, 1)
        XCTAssertEqual(newSoloAlbumTracks[0].title, "Solo Renamed")
        XCTAssertEqual(newSoloAlbumTracks[0].genre, "Ambient")
        XCTAssertEqual(newSoloAlbumTracks[0].composer, "Composer X")
        XCTAssertEqual(newSoloAlbumTracks[0].bpm, 120)

        let orphanSoloCounts = try await db.read { dbConn in
            (
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Old Solo Album'") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists WHERE name = 'Old Solo Artist'") ?? -1
            )
        }
        XCTAssertEqual(orphanSoloCounts.albums, 0)
        XCTAssertEqual(orphanSoloCounts.artists, 0)

        // 2. Edit first track of 2-track album -> old album stays with 1 track, new album gets 1 track.
        let duo1 = try XCTUnwrap(try db.fetchTrack(byPath: duo1URL.path))
        let duo2 = try XCTUnwrap(try db.fetchTrack(byPath: duo2URL.path))

        try db.updateTrackMetadata(
            trackId: duo1.id,
            title: "Duo One Moved",
            artist: "New Duo Artist",
            album: "New Duo Album",
            albumArtist: "New Duo Artist",
            year: 2026,
            trackNumber: 1,
            genre: nil, composer: nil, comment: nil, publisher: nil, isrc: nil, bpm: nil,
            artworkCachePath: nil
        )

        let albumsAfterFirstMove = try db.fetchAlbumViewModels()
        let remainingOldDuo = try XCTUnwrap(albumsAfterFirstMove.first(where: { $0.title == "Old Duo Album" }))
        let createdNewDuo = try XCTUnwrap(albumsAfterFirstMove.first(where: { $0.title == "New Duo Album" }))
        XCTAssertEqual(remainingOldDuo.trackCount, 1)
        XCTAssertEqual(createdNewDuo.trackCount, 1)
        XCTAssertEqual(try db.fetchTracks(forAlbumId: remainingOldDuo.id).map(\.id), [duo2.id])
        XCTAssertEqual(try db.fetchTracks(forAlbumId: createdNewDuo.id).map(\.id), [duo1.id])

        // Move second track too -> Old Duo Album & Old Duo Artist are now orphaned and pruned
        try db.updateTrackMetadata(
            trackId: duo2.id,
            title: "Duo Two Moved",
            artist: "New Duo Artist",
            album: "New Duo Album",
            albumArtist: "New Duo Artist",
            year: 2026,
            trackNumber: 2,
            genre: nil, composer: nil, comment: nil, publisher: nil, isrc: nil, bpm: nil,
            artworkCachePath: nil
        )

        let albumsFinal = try db.fetchAlbumViewModels()
        XCTAssertFalse(albumsFinal.contains(where: { $0.title == "Old Duo Album" }))
        let finalNewDuo = try XCTUnwrap(albumsFinal.first(where: { $0.title == "New Duo Album" }))
        XCTAssertEqual(finalNewDuo.trackCount, 2)
        XCTAssertEqual(try db.fetchTracks(forAlbumId: finalNewDuo.id).count, 2)

        let orphanDuoCounts = try await db.read { dbConn in
            (
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Old Duo Album'") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists WHERE name = 'Old Duo Artist'") ?? -1
            )
        }
        XCTAssertEqual(orphanDuoCounts.albums, 0)
        XCTAssertEqual(orphanDuoCounts.artists, 0)
    }

    func testExpandAudioURLsNaturalSortRecursiveAndDeduplication() throws {
        let root = tempDir.appendingPathComponent("DropRoot", isDirectory: true)
        let nested = root.appendingPathComponent("Disc 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let track10 = nested.appendingPathComponent("Track 10.wav")
        let track2 = nested.appendingPathComponent("Track 2.wav")
        let track1 = nested.appendingPathComponent("Track 1.wav")
        let hidden = nested.appendingPathComponent(".hidden.wav")
        let nonAudio = nested.appendingPathComponent("readme.txt")

        for url in [track10, track2, track1, hidden] {
            try Self.writePlainPCMWAV(at: url, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.05)
        }
        try "ignore".write(to: nonAudio, atomically: true, encoding: .utf8)

        // Pass both parent folder and a duplicate child URL
        let expanded = LibraryScanner.expandAudioURLs(from: [root, track2])
        XCTAssertEqual(
            expanded.map(\.lastPathComponent),
            ["Track 1.wav", "Track 2.wav", "Track 10.wav"],
            "expandAudioURLs must recursively scan, skip hidden/non-audio files, deduplicate, and natural-sort"
        )
    }

    @MainActor
    func testExtractTracksEphemeralNegativeIDsAndZeroDBWrites() async throws {
        let dropDir = tempDir.appendingPathComponent("EphemeralDrop", isDirectory: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)

        let url1 = dropDir.appendingPathComponent("01 First.wav")
        let url2 = dropDir.appendingPathComponent("02 Second.wav")
        try Self.writeWAVWithID3Tag(
            at: url1, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.1,
            title: "Ephemeral One", artist: "Temp Artist", album: "Temp Album", year: 2025
        )
        try Self.writeWAVWithID3Tag(
            at: url2, sampleRate: 96000, bitsPerSample: 24, durationSeconds: 0.1,
            title: "Ephemeral Two", artist: "Temp Artist", album: "Temp Album", year: 2025
        )

        let scanner = LibraryScanner(db: db)
        let result = await scanner.extractTracks(from: [dropDir])
        defer {
            for scoped in result.scopedURLs {
                scoped.stopAccessingSecurityScopedResource()
            }
        }

        XCTAssertEqual(result.tracks.count, 2)
        XCTAssertTrue(result.tracks.allSatisfy { $0.id < 0 }, "Ephemeral tracks must carry negative IDs")
        XCTAssertEqual(Set(result.tracks.map(\.id)).count, 2, "Ephemeral track IDs must be unique")
        XCTAssertEqual(result.tracks.map(\.title), ["Ephemeral One", "Ephemeral Two"])
        XCTAssertEqual(result.tracks[0].sampleRate, 48000)
        XCTAssertEqual(result.tracks[1].sampleRate, 96000)

        // Zero SQLite writes must occur
        let counts = try await db.read { dbConn in
            (
                tracks: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM tracks") ?? -1,
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists") ?? -1
            )
        }
        XCTAssertEqual(counts.tracks, 0)
        XCTAssertEqual(counts.albums, 0)
        XCTAssertEqual(counts.artists, 0)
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
